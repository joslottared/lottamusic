import Foundation

/// Credits, release details and every cover of a song or album, from
/// MusicBrainz (open music database) and the Cover Art Archive.
struct MusicInfo: Codable, Sendable, Equatable {
    struct Credit: Codable, Sendable, Hashable {
        var role: String
        var names: [String]
    }

    struct Picture: Codable, Sendable, Hashable, Identifiable {
        var url: String
        var thumb: String
        /// "Portada", "Contraportada", or an edition: "2019 · México · CD".
        var label: String
        var id: String { url }
    }

    var recordingId: String?
    var releaseId: String?
    var title: String
    var artistCredit: String
    var firstReleased: String?
    var albumTitle: String?
    var releaseDetail: String?
    var label: String?
    var isrc: String?
    var genres: [String]
    var credits: [Credit]
    var albumCredits: [Credit]
    /// Art of the matched release: front, back, booklet…
    var artwork: [Picture]
    /// Fronts of the album's other editions.
    var editions: [Picture]

    var pageURL: URL? {
        if let recordingId { return URL(string: "https://musicbrainz.org/recording/\(recordingId)") }
        if let releaseId { return URL(string: "https://musicbrainz.org/release/\(releaseId)") }
        return nil
    }
}

enum MusicBrainz {
    static let settingKey = "lotta.info.musicbrainz"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }
}

/// Looks up and caches MusicInfo (on disk: found for 30 days, not found for 7).
actor MusicInfoStore {
    static let shared = MusicInfoStore()

    enum Result: Sendable, Equatable {
        case found(MusicInfo)
        case notFound
        /// MusicBrainz is overloaded right now (it says "busy"): try again later.
        case busy
        /// No internet, or MusicBrainz didn't answer.
        case failed
    }

    private struct Cached: Codable {
        var info: MusicInfo?
        var date: Date
    }

    private let dir: URL = {
        let url = Storage.root.appendingPathComponent("MusicBrainz", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private var memory: [String: Result] = [:]
    private var running: [String: Task<Result, Never>] = [:]

    func info(for item: BaseItem, refresh: Bool = false) async -> Result {
        let key = (item.isAlbum ? "a-" : "t-") + item.id
        if !refresh {
            if let m = memory[key], m != .failed, m != .busy { return m }
            if let c = readCache(key) {
                let maxAge: TimeInterval = c.info == nil ? 7 * 86400 : 30 * 86400
                let result: Result = c.info.map { .found($0) } ?? .notFound
                // Stale entries are still shown offline.
                let fresh = Date().timeIntervalSince(c.date) < maxAge
                let online = await isOnline()
                if fresh || !online {
                    memory[key] = result
                    return result
                }
            }
        }
        if let task = running[key] { return await task.value }
        let task = Task { await Self.lookup(item) }
        running[key] = task
        let result = await task.value
        running[key] = nil
        memory[key] = result
        switch result {
        case .found(let info): writeCache(key, Cached(info: info, date: Date()))
        case .notFound: writeCache(key, Cached(info: nil, date: Date()))
        case .failed, .busy: break
        }
        return result
    }

    func clearAll() {
        memory = [:]
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func isOnline() async -> Bool {
        await MainActor.run { AppModel.shared.network.hasNetwork }
    }

    private func readCache(_ key: String) -> Cached? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(key + ".json")) else { return nil }
        return try? JSONDecoder().decode(Cached.self, from: data)
    }

    private func writeCache(_ key: String, _ value: Cached) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: dir.appendingPathComponent(key + ".json"), options: .atomic)
    }

    // MARK: - Lookup

    private static func lookup(_ item: BaseItem) async -> Result {
        do {
            // MusicBrainz ids from the file's tags, if Jellyfin has them.
            var ids: [String: [String: String]] = [:]
            let online = await MainActor.run { AppModel.shared.network.isOnline }
            if online, let client = ClientBox.shared.client {
                let wanted = [item.id] + (item.isTrack ? [item.albumId].compactMap { $0 } : [])
                ids = (try? await client.providerIds(itemIds: wanted)) ?? [:]
            }
            let mine = ids[item.id] ?? [:]
            let albumIds = item.isAlbum ? mine : item.albumId.flatMap { ids[$0] } ?? [:]
            let taggedRelease = albumIds["MusicBrainzAlbum"]

            if item.isAlbum {
                guard let releaseId = try await taggedRelease.asyncOr({ try await MBAPI.findRelease(item) }) else {
                    return .notFound
                }
                return try await build(recording: nil, releaseId: releaseId, item: item)
            }

            var recording: MBRecording?
            for key in ["MusicBrainzRecording", "MusicBrainzTrack"] {
                guard recording == nil, let id = mine[key] else { continue }
                recording = try await MBAPI.recording(id)
                if recording == nil, let found = try await MBAPI.recordingId(forTrack: id) {
                    recording = try await MBAPI.recording(found)
                }
            }
            if recording == nil, let id = try await MBAPI.findRecording(item) {
                recording = try await MBAPI.recording(id)
            }
            guard let recording else { return .notFound }
            let releaseId = taggedRelease ?? MBAPI.bestRelease(recording.releases ?? [], album: item.album)
            return try await build(recording: recording, releaseId: releaseId, item: item)
        } catch MBError.busy {
            return .busy
        } catch {
            return .failed
        }
    }

    private static func build(recording: MBRecording?, releaseId: String?, item: BaseItem) async throws -> Result {
        var release: MBRelease?
        if let releaseId { release = try await MBAPI.release(releaseId) }

        var editions: [MusicInfo.Picture] = []
        if let group = release?.releaseGroup?.id {
            let others = (try? await MBAPI.releases(inGroup: group)) ?? []
            editions = others
                .filter { $0.coverArtArchive?.front == true && $0.id != release?.id }
                .sorted { ($0.date ?? "9999") < ($1.date ?? "9999") }
                .prefix(40)
                .map {
                    MusicInfo.Picture(url: "https://coverartarchive.org/release/\($0.id)/front-1200",
                                      thumb: "https://coverartarchive.org/release/\($0.id)/front-250",
                                      label: MBAPI.detail($0))
                }
        }
        var artwork: [MusicInfo.Picture] = []
        if let release, (release.coverArtArchive?.count ?? 0) > 0 {
            artwork = (try? await MBAPI.coverArt(release: release.id)) ?? []
        }

        let credits = MBAPI.credits(from: recording?.relations ?? [])
        let albumCredits = MBAPI.credits(from: release?.relations ?? [])
        let tags = (recording?.genres ?? []) + (release?.releaseGroup?.genres ?? [])
        var seen = Set<String>()
        let genres = tags.sorted { ($0.count ?? 0) > ($1.count ?? 0) }
            .map(\.name)
            .filter { seen.insert($0.lowercased()).inserted }
            .prefix(6)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }

        let label = release?.labelInfo?.first.map { li in
            [li.label?.name, li.catalogNumber.flatMap { $0 == "[none]" ? nil : $0 }]
                .compactMap { $0 }.joined(separator: " · ")
        }

        let info = MusicInfo(
            recordingId: recording?.id,
            releaseId: release?.id,
            title: recording?.title ?? release?.title ?? item.title,
            artistCredit: MBAPI.artistLine(recording?.artistCredit ?? release?.artistCredit) ?? item.trackArtist,
            firstReleased: MBAPI.prettyDate(recording?.firstReleaseDate ?? release?.releaseGroup?.firstReleaseDate),
            albumTitle: release?.title,
            releaseDetail: release.map(MBAPI.detail),
            label: label?.isEmpty == false ? label : nil,
            isrc: recording?.isrcs?.first,
            genres: Array(genres),
            credits: credits,
            albumCredits: albumCredits,
            artwork: artwork,
            editions: editions
        )
        return .found(info)
    }
}

private extension Optional where Wrapped == String {
    func asyncOr(_ f: () async throws -> String?) async rethrows -> String? {
        if let self { return self }
        return try await f()
    }
}

// MARK: - API

private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

struct MBNamed: Decodable, Sendable { let id: String?; let name: String? }
struct MBTag: Decodable, Sendable { let name: String; let count: Int? }
struct MBArtistCredit: Decodable, Sendable { let name: String?; let joinphrase: String?; let artist: MBNamed? }
struct MBReleaseGroup: Decodable, Sendable {
    let id: String
    let firstReleaseDate: String?
    let genres: [MBTag]?
}
struct MBLabelInfo: Decodable, Sendable { let catalogNumber: String?; let label: MBNamed? }
struct MBMedium: Decodable, Sendable { let format: String? }
struct MBCoverArt: Decodable, Sendable { let front: Bool?; let count: Int? }
struct MBWork: Decodable, Sendable { let title: String?; let relations: [MBRelation]? }
struct MBRelation: Decodable, Sendable {
    let type: String
    let targetType: String?
    let attributes: [String]?
    let artist: MBNamed?
    let label: MBNamed?
    let work: MBWork?
}
struct MBRelease: Decodable, Sendable {
    let id: String
    let title: String?
    let date: String?
    let country: String?
    let status: String?
    let disambiguation: String?
    let releaseGroup: MBReleaseGroup?
    let labelInfo: [MBLabelInfo]?
    let media: [MBMedium]?
    let coverArtArchive: MBCoverArt?
    let artistCredit: [MBArtistCredit]?
    let relations: [MBRelation]?
    let score: Int?
}
struct MBRecording: Decodable, Sendable {
    let id: String
    let title: String?
    let length: Int?
    let score: Int?
    let firstReleaseDate: String?
    let artistCredit: [MBArtistCredit]?
    let isrcs: [String]?
    let genres: [MBTag]?
    let releases: [MBRelease]?
    let relations: [MBRelation]?
}

/// MusicBrainz asks for at most one request per second.
private actor MBThrottle {
    static let shared = MBThrottle()
    private var next = Date.distantPast

    func wait() async {
        let now = Date()
        let at = max(now, next)
        next = at.addingTimeInterval(1.1)
        let delay = at.timeIntervalSince(now)
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
    }
}

enum MBError: Error { case busy }

enum MBAPI {
    private static let base = URL(string: "https://musicbrainz.org/ws/2/")!
    /// MusicBrainz asks apps to say who they are and how to reach them.
    private static let userAgent = "Lotta/\(JellyfinClient.clientVersion) ( https://github.com/joslottared/lottamusic )"

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        // "first-release-date" → firstReleaseDate
        d.keyDecodingStrategy = .custom { keys in
            let parts = keys.last!.stringValue.split(separator: "-")
            let name = parts.enumerated().map { i, p in
                i == 0 ? String(p) : p.prefix(1).uppercased() + p.dropFirst()
            }.joined()
            return AnyKey(name)
        }
        return d
    }()

    /// nil on 404.
    private static func get<T: Decodable>(_ path: String, _ query: [String: String]) async throws -> T? {
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        comps.queryItems = (query.merging(["fmt": "json"]) { a, _ in a })
            .sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 15
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // MusicBrainz answers 503 ("busy") when it's overloaded or we went
        // too fast: wait longer each time (or as long as it asks) and retry.
        let waits: [Double] = [2, 4, 8]
        for attempt in 0...waits.count {
            await MBThrottle.shared.wait()
            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 200
            if code == 404 || code == 400 { return nil }
            if code == 503 || code == 429 || code == 502 {
                guard attempt < waits.count else { throw MBError.busy }
                let asked = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 0
                try? await Task.sleep(for: .seconds(min(15, max(waits[attempt], asked))))
                continue
            }
            guard (200..<300).contains(code) else { throw JellyfinError.badStatus(code) }
            return try decoder.decode(T.self, from: data)
        }
        throw MBError.busy
    }

    static func recording(_ id: String) async throws -> MBRecording? {
        try await get("recording/\(id)", [
            "inc": "artist-credits+artist-rels+work-rels+work-level-rels+label-rels+isrcs+genres+releases+release-groups",
        ])
    }

    static func release(_ id: String) async throws -> MBRelease? {
        try await get("release/\(id)", ["inc": "artist-credits+artist-rels+labels+release-groups+genres+media"])
    }

    static func releases(inGroup id: String) async throws -> [MBRelease] {
        struct R: Decodable { let releases: [MBRelease]? }
        let r: R? = try await get("release", ["release-group": id, "inc": "media", "limit": "100"])
        return r?.releases ?? []
    }

    /// Recording id from a release-track id (some taggers store that one).
    static func recordingId(forTrack id: String) async throws -> String? {
        struct R: Decodable { let recordings: [MBRecording]? }
        let r: R? = try await get("recording", ["query": "tid:\(id)", "limit": "1"])
        return r?.recordings?.first?.id
    }

    private static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: " ").replacingOccurrences(of: "\"", with: " ") + "\""
    }

    private static func fold(_ s: String) -> String { LibraryStore.fold(s) }

    static func findRecording(_ item: BaseItem) async throws -> String? {
        struct R: Decodable { let recordings: [MBRecording]? }
        let title = LyricsQuery.withoutExtras(item.title)
        let artist = LyricsQuery.mainArtist(item.trackArtist)
        let query = "recording:\(quoted(title)) AND artist:\(quoted(artist))"
        guard let r: R = try await get("recording", ["query": query, "limit": "15"]) else { return nil }
        let wantAlbum = item.album.map(fold)
        var best: (id: String, points: Double)?
        for rec in r.recordings ?? [] where (rec.score ?? 0) >= 75 {
            var points = Double(rec.score ?? 0)
            if let d = item.duration, let len = rec.length {
                let diff = abs(d - Double(len) / 1000)
                if diff < 3 { points += 30 } else if diff < 8 { points += 10 } else { points -= 40 }
            }
            if let wantAlbum {
                let titles = (rec.releases ?? []).map { fold($0.title ?? "") }
                if titles.contains(wantAlbum) { points += 40 }
            }
            if best == nil || points > best!.points { best = (rec.id, points) }
        }
        return best?.id
    }

    /// MusicBrainz id of an artist by name (exact name match only).
    static func artistId(name: String) async throws -> String? {
        struct R: Decodable { struct A: Decodable { let id: String; let name: String?; let score: Int? }; let artists: [A]? }
        guard let r: R = try await get("artist", ["query": "artist:\(quoted(name))", "limit": "5"]) else { return nil }
        let want = fold(name)
        return r.artists?.first { fold($0.name ?? "") == want && ($0.score ?? 0) >= 90 }?.id
    }

    /// The artist's Wikidata item ("Q…"), from its MusicBrainz links.
    static func wikidataId(artistId: String) async throws -> String? {
        struct R: Decodable {
            struct Rel: Decodable { struct U: Decodable { let resource: String? }; let type: String?; let url: U? }
            let relations: [Rel]?
        }
        guard let r: R = try await get("artist/\(artistId)", ["inc": "url-rels"]) else { return nil }
        let url = r.relations?.first { $0.type == "wikidata" }?.url?.resource
        return url?.split(separator: "/").last.map(String.init)
    }

    static func findRelease(_ album: BaseItem) async throws -> String? {
        struct R: Decodable { let releases: [MBRelease]? }
        var query = "release:\(quoted(album.title))"
        if let a = album.albumArtist { query += " AND artist:\(quoted(LyricsQuery.mainArtist(a)))" }
        guard let r: R = try await get("release", ["query": query, "limit": "15"]) else { return nil }
        let candidates = (r.releases ?? []).filter { ($0.score ?? 0) >= 80 }
        return bestRelease(candidates, album: album.title, year: album.productionYear) ?? candidates.first?.id
    }

    /// The release that best matches the album: same title, official, oldest.
    static func bestRelease(_ releases: [MBRelease], album: String?, year: Int? = nil) -> String? {
        let want = album.map(fold)
        return releases.max { a, b in rank(a, want, year) < rank(b, want, year) }?.id
    }

    private static func rank(_ r: MBRelease, _ want: String?, _ year: Int?) -> Double {
        var p = 0.0
        if let want, fold(r.title ?? "") == want { p += 100 }
        if r.status == "Official" { p += 20 }
        if r.coverArtArchive?.front == true { p += 10 }
        if let year, let y = r.date.flatMap({ Int($0.prefix(4)) }), y == year { p += 15 }
        // Earlier is usually the original.
        if let y = r.date.flatMap({ Int($0.prefix(4)) }) { p -= Double(y - 1900) / 100 }
        return p
    }

    static func coverArt(release id: String) async throws -> [MusicInfo.Picture] {
        struct R: Decodable {
            struct Image: Decodable {
                let image: String
                let thumbnails: [String: String]?
                let types: [String]?
                let comment: String?
            }
            let images: [Image]
        }
        var req = URLRequest(url: URL(string: "https://coverartarchive.org/release/\(id)")!)
        req.timeoutInterval = 15
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        let images = try JSONDecoder().decode(R.self, from: data).images
        return images.map { img in
            let thumb = img.thumbnails?["500"] ?? img.thumbnails?["large"] ?? img.image
            let kind = (img.types ?? []).map { artTypes[$0] ?? $0 }.joined(separator: ", ")
            var label = kind.isEmpty ? "Imagen" : kind
            if let c = img.comment, !c.isEmpty { label += " · " + c }
            return MusicInfo.Picture(url: https(img.image), thumb: https(thumb), label: label)
        }
    }

    private static func https(_ s: String) -> String {
        s.hasPrefix("http://") ? "https://" + s.dropFirst(7) : s
    }

    private static let artTypes = [
        "Front": "Portada", "Back": "Contraportada", "Booklet": "Librillo", "Medium": "Disco",
        "Tray": "Bandeja", "Spine": "Lomo", "Liner": "Notas", "Sticker": "Sticker", "Poster": "Póster",
        "Track": "Pista", "Obi": "Obi", "Watermark": "Marca de agua", "Raw/Unedited": "Sin editar",
    ]

    // MARK: Formatting

    static func artistLine(_ credit: [MBArtistCredit]?) -> String? {
        guard let credit, !credit.isEmpty else { return nil }
        return credit.map { ($0.name ?? $0.artist?.name ?? "") + ($0.joinphrase ?? "") }.joined()
    }

    private static let esMX = Locale(identifier: "es_MX")

    static func prettyDate(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        let f = DateFormatter()
        f.locale = esMX
        f.dateFormat = s.count >= 10 ? "yyyy-MM-dd" : s.count >= 7 ? "yyyy-MM" : "yyyy"
        guard let d = f.date(from: s) else { return s }
        let out = DateFormatter()
        out.locale = esMX
        out.setLocalizedDateFormatFromTemplate(s.count >= 10 ? "d MMMM yyyy" : s.count >= 7 ? "MMMM yyyy" : "yyyy")
        return out.string(from: d)
    }

    private static let formats = [
        "Digital Media": "Digital", "Vinyl": "Vinilo", "12\" Vinyl": "Vinilo", "7\" Vinyl": "Vinilo 7\"",
        "10\" Vinyl": "Vinilo 10\"", "Cassette": "Casete", "Enhanced CD": "CD", "CD-R": "CD-R",
    ]

    /// "2019 · México · CD"
    static func detail(_ r: MBRelease) -> String {
        var parts: [String] = []
        if let y = r.date?.prefix(4), !y.isEmpty { parts.append(String(y)) }
        if let c = r.country {
            switch c {
            case "XW": parts.append("Mundial")
            case "XE": parts.append("Europa")
            default: parts.append(esMX.localizedString(forRegionCode: c) ?? c)
            }
        }
        var seen = Set<String>()
        let media = (r.media ?? []).compactMap(\.format).map { formats[$0] ?? $0 }.filter { seen.insert($0).inserted }
        if !media.isEmpty { parts.append(media.joined(separator: " + ")) }
        if let d = r.disambiguation, !d.isEmpty { parts.append(d) }
        return parts.isEmpty ? (r.title ?? "Edición") : parts.joined(separator: " · ")
    }

    // MARK: Credits

    private static let instruments = [
        "guitar": "Guitarra", "electric guitar": "Guitarra eléctrica", "acoustic guitar": "Guitarra acústica",
        "bass guitar": "Bajo", "bass": "Bajo", "electric bass guitar": "Bajo eléctrico", "double bass": "Contrabajo",
        "drums": "Batería", "drum set": "Batería", "percussion": "Percusión", "piano": "Piano",
        "keyboard": "Teclados", "synthesizer": "Sintetizador", "organ": "Órgano", "violin": "Violín",
        "viola": "Viola", "cello": "Violonchelo", "strings": "Cuerdas", "saxophone": "Saxofón",
        "trumpet": "Trompeta", "trombone": "Trombón", "flute": "Flauta", "harmonica": "Armónica",
        "accordion": "Acordeón", "ukulele": "Ukulele", "mandolin": "Mandolina", "banjo": "Banjo",
        "harp": "Arpa", "clarinet": "Clarinete", "horn": "Corno", "brass": "Metales", "tuba": "Tuba",
        "drum machine": "Caja de ritmos", "turntables": "Tornamesas", "vibraphone": "Vibráfono",
        "tambourine": "Pandereta", "congas": "Congas", "bongos": "Bongós", "requinto": "Requinto",
        "bajo sexto": "Bajo sexto", "vihuela": "Vihuela", "guitarrón": "Guitarrón", "charango": "Charango",
        "cuatro": "Cuatro", "marimba": "Marimba", "timbales": "Timbales", "güiro": "Güiro",
    ]

    private static func role(_ r: MBRelation) -> String? {
        let attrs = Set(r.attributes ?? [])
        switch r.type {
        case "composer": return "Composición"
        case "lyricist": return "Letra"
        case "writer": return "Autoría"
        case "librettist": return "Libreto"
        case "translator": return "Traducción"
        case "arranger", "instrument arranger", "vocal arranger", "orchestrator": return "Arreglos"
        case "producer": return attrs.contains("executive") ? "Producción ejecutiva" : "Producción"
        case "mix", "mix-DJ": return "Mezcla"
        case "recording": return "Grabación"
        case "engineer", "sound", "audio", "balance": return "Ingeniería"
        case "mastering": return "Masterización"
        case "editor": return "Edición"
        case "programming": return "Programación"
        case "remixer": return "Remix"
        case "conductor": return "Dirección"
        case "performing orchestra": return "Orquesta"
        case "chorus master": return "Dirección de coro"
        case "vocal":
            if attrs.contains("background vocals") || attrs.contains("choir vocals") { return "Coros" }
            if attrs.contains("spoken vocals") { return "Voz hablada" }
            return "Voz"
        case "instrument":
            guard let a = r.attributes?.first(where: { !["additional", "guest", "solo"].contains($0) }) else {
                return "Instrumentos"
            }
            return instruments[a] ?? a.prefix(1).uppercased() + a.dropFirst()
        case "performer": return "Intérprete"
        case "publishing": return "Editorial"
        case "design", "graphic design": return "Diseño"
        case "design/illustration", "illustration": return "Ilustración"
        case "photography": return "Fotografía"
        case "art direction": return "Dirección de arte"
        case "liner notes": return "Notas"
        case "copyright", "phonographic copyright": return "Derechos"
        case "booking", "artists and repertoire", "legal representation", "creative direction": return nil
        case "misc", "performance", "samples material", "remix", "cover": return nil
        default: return r.type.prefix(1).uppercased() + r.type.dropFirst()
        }
    }

    private static let order = [
        "Voz", "Coros", "Voz hablada", "Intérprete", "Composición", "Letra", "Autoría", "Libreto", "Traducción",
        "Producción", "Producción ejecutiva", "Arreglos",
        // Instruments go here.
        "Instrumentos", "Programación", "Orquesta", "Dirección", "Dirección de coro", "Remix",
        "Mezcla", "Grabación", "Ingeniería", "Edición", "Masterización", "Editorial",
        "Dirección de arte", "Diseño", "Ilustración", "Fotografía", "Notas", "Derechos",
    ]

    /// Role → names, from artist relationships (and the works' composers/lyricists).
    static func credits(from relations: [MBRelation]) -> [MusicInfo.Credit] {
        var byRole: [String: [String]] = [:]
        func add(_ r: MBRelation) {
            guard let role = role(r), let name = r.artist?.name ?? r.label?.name else { return }
            if !(byRole[role]?.contains(name) ?? false) { byRole[role, default: []].append(name) }
        }
        for r in relations {
            if r.targetType == "work" {
                r.work?.relations?.forEach(add)
            } else if r.targetType == "artist" || r.targetType == "label" {
                add(r)
            }
        }
        let instrumentSlot = order.firstIndex(of: "Instrumentos")!
        return byRole
            .map { MusicInfo.Credit(role: $0.key, names: $0.value) }
            .sorted { a, b in
                let ia = order.firstIndex(of: a.role) ?? instrumentSlot
                let ib = order.firstIndex(of: b.role) ?? instrumentSlot
                return ia != ib ? ia < ib : a.role < b.role
            }
    }
}

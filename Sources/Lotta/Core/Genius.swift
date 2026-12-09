import Foundation

/// What Genius knows about a song: the story behind it, samples and covers,
/// and the explanations of its lines (annotations). Genius's API doesn't
/// give lyrics text: those keep coming from Jellyfin / LRCLIB.
struct GeniusInfo: Codable, Sendable, Equatable {
    struct Relation: Codable, Sendable, Equatable, Hashable {
        var label: String
        var songs: [String]
    }

    struct Note: Codable, Sendable, Equatable, Hashable {
        var text: String
        /// Written or confirmed by the artist.
        var verified: Bool
        var votes: Int
    }

    struct Referent: Codable, Sendable, Equatable, Identifiable {
        var id: Int
        /// The lines this explains, as they appear on Genius.
        var fragment: String
        var notes: [Note]
    }

    var songId: Int
    var url: String
    var title: String
    var about: String?
    var releaseDate: String?
    var relations: [Relation]
    var referents: [Referent]

    /// Lyric line id → the annotation that explains it.
    func referents(for lyrics: Lyrics) -> [Int: Referent] {
        let frags = referents.map { r in (r, r.fragment.split(separator: "\n").map { Self.norm(String($0)) }.filter { !$0.isEmpty }) }
        var out: [Int: Referent] = [:]
        for line in lyrics.lines {
            let l = Self.norm(line.text)
            guard l.count >= 4 else { continue }
            for (r, lines) in frags {
                let hit = lines.contains { f in
                    f == l || (l.count >= 12 && f.contains(l)) || (f.count >= 12 && l.contains(f))
                }
                if hit { out[line.id] = r; break }
            }
        }
        return out
    }

    /// Lowercase, no accents or punctuation, single spaces.
    static func norm(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }
}

enum Genius {
    static let tokenKey = "lotta.genius.token"

    static var token: String? {
        let t = UserDefaults.standard.string(forKey: tokenKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return t?.isEmpty == false ? t : nil
    }
}

actor GeniusStore {
    static let shared = GeniusStore()

    enum Result: Sendable, Equatable {
        case found(GeniusInfo)
        case notFound
        /// No token in Ajustes.
        case noToken
        /// Genius rejected the token.
        case badToken
        case failed
    }

    private struct Cached: Codable {
        var info: GeniusInfo?
        var date: Date
    }

    private let dir: URL = {
        let url = Storage.root.appendingPathComponent("Genius", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private var memory: [String: Result] = [:]
    private var running: [String: Task<Result, Never>] = [:]

    func info(for item: BaseItem, refresh: Bool = false) async -> Result {
        guard let token = Genius.token else { return .noToken }
        if !refresh {
            if let m = memory[item.id], case .found = m { return m }
            if let m = memory[item.id], m == .notFound { return m }
            if let c = read(item.id) {
                let maxAge: TimeInterval = c.info == nil ? 7 * 86400 : 14 * 86400
                let fresh = Date().timeIntervalSince(c.date) < maxAge
                let online = await hasNetwork()
                if fresh || !online {
                    let r: Result = c.info.map { .found($0) } ?? .notFound
                    memory[item.id] = r
                    return r
                }
            }
        }
        if let task = running[item.id] { return await task.value }
        let task = Task { await Self.lookup(item, token: token) }
        running[item.id] = task
        let result = await task.value
        running[item.id] = nil
        memory[item.id] = result
        switch result {
        case .found(let info): write(item.id, Cached(info: info, date: Date()))
        case .notFound: write(item.id, Cached(info: nil, date: Date()))
        default: break
        }
        return result
    }

    func clearAll() {
        memory = [:]
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func hasNetwork() async -> Bool {
        await MainActor.run { AppModel.shared.network.hasNetwork }
    }

    private func read(_ id: String) -> Cached? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(id + ".json")) else { return nil }
        return try? JSONDecoder().decode(Cached.self, from: data)
    }

    private func write(_ id: String, _ value: Cached) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: dir.appendingPathComponent(id + ".json"), options: .atomic)
    }

    // MARK: - API

    private enum APIError: Error { case badToken }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private static func get<T: Decodable>(_ path: String, _ query: [String: String], token: String) async throws -> T {
        var comps = URLComponents(string: "https://api.genius.com/" + path)!
        comps.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("Lotta/\(JellyfinClient.clientVersion) ( https://github.com/joslottared/lottamusic )",
                     forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
        if code == 401 || code == 403 { throw APIError.badToken }
        guard (200..<300).contains(code) else { throw JellyfinError.badStatus(code) }
        return try decoder.decode(Envelope<T>.self, from: data).response
    }

    private struct Envelope<T: Decodable>: Decodable { let response: T }
    private struct Named: Decodable { let name: String? }
    private struct Plain: Decodable { let plain: String? }

    private struct SearchResponse: Decodable {
        struct Hit: Decodable {
            struct Song: Decodable {
                let id: Int
                let title: String?
                let primaryArtist: Named?
            }
            let type: String?
            let result: Song
        }
        let hits: [Hit]
    }

    private struct SongResponse: Decodable {
        struct Song: Decodable {
            struct Relationship: Decodable {
                struct Related: Decodable { let fullTitle: String? }
                let relationshipType: String?
                let songs: [Related]?
            }
            let id: Int
            let url: String
            let fullTitle: String?
            let description: Plain?
            let releaseDateForDisplay: String?
            let songRelationships: [Relationship]?
        }
        let song: Song
    }

    private struct ReferentsResponse: Decodable {
        struct Referent: Decodable {
            struct Annotation: Decodable {
                let body: Plain?
                let verified: Bool?
                let votesTotal: Int?
            }
            let id: Int
            let fragment: String?
            let annotations: [Annotation]?
        }
        let referents: [Referent]
    }

    private static func lookup(_ item: BaseItem, token: String) async -> Result {
        do {
            guard let songId = try await findSong(item, token: token) else { return .notFound }
            let song: SongResponse = try await get("songs/\(songId)", ["text_format": "plain"], token: token)
            var referents: [GeniusInfo.Referent] = []
            for page in 1...4 {
                let r: ReferentsResponse = try await get("referents", [
                    "song_id": "\(songId)", "text_format": "plain", "per_page": "50", "page": "\(page)",
                ], token: token)
                referents += r.referents.compactMap { ref in
                    let notes = (ref.annotations ?? []).compactMap { a -> GeniusInfo.Note? in
                        guard let text = a.body?.plain?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !text.isEmpty, text != "?" else { return nil }
                        return GeniusInfo.Note(text: text, verified: a.verified ?? false, votes: a.votesTotal ?? 0)
                    }
                    guard let frag = ref.fragment, !notes.isEmpty else { return nil }
                    return GeniusInfo.Referent(id: ref.id, fragment: frag, notes: notes)
                }
                if r.referents.count < 50 { break }
            }
            let s = song.song
            let about = s.description?.plain?.trimmingCharacters(in: .whitespacesAndNewlines)
            let relations = (s.songRelationships ?? []).compactMap { r -> GeniusInfo.Relation? in
                guard let label = relationLabels[r.relationshipType ?? ""] else { return nil }
                let songs = (r.songs ?? []).compactMap(\.fullTitle).prefix(8)
                return songs.isEmpty ? nil : GeniusInfo.Relation(label: label, songs: Array(songs))
            }
            return .found(GeniusInfo(
                songId: s.id, url: s.url, title: s.fullTitle ?? item.title,
                about: about == "?" || about?.isEmpty == true ? nil : about,
                releaseDate: s.releaseDateForDisplay,
                relations: relations, referents: referents))
        } catch APIError.badToken {
            return .badToken
        } catch {
            return .failed
        }
    }

    private static let relationLabels = [
        "samples": "Usa samples de", "sampled_in": "Sampleada en",
        "interpolates": "Interpola", "interpolated_by": "Interpolada en",
        "cover_of": "Cover de", "covered_by": "Versiones de otros",
        "remix_of": "Remix de", "remixed_by": "Remixes",
        "live_version_of": "Versión en vivo de", "performed_live_as": "En vivo como",
    ]

    /// The artist's description on Genius (exact name match).
    static func artistBio(name: String) async -> String? {
        guard let token = Genius.token else { return nil }
        struct Search: Decodable {
            struct Hit: Decodable { struct S: Decodable { let primaryArtist: A? }; let result: S }
            struct A: Decodable { let id: Int; let name: String? }
            let hits: [Hit]
        }
        struct ArtistResponse: Decodable {
            struct Artist: Decodable { let description: Plain? }
            let artist: Artist
        }
        let want = GeniusInfo.norm(name)
        guard let r: Search = try? await get("search", ["q": name], token: token),
              let artist = r.hits.compactMap(\.result.primaryArtist).first(where: { GeniusInfo.norm($0.name ?? "") == want }),
              let a: ArtistResponse = try? await get("artists/\(artist.id)", ["text_format": "plain"], token: token),
              let text = a.artist.description?.plain?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text != "?" else { return nil }
        return text
    }

    /// The Genius song for this track: same main artist, matching title.
    private static func findSong(_ item: BaseItem, token: String) async throws -> Int? {
        let title = LyricsQuery.withoutExtras(item.title)
        let artist = LyricsQuery.mainArtist(item.trackArtist)
        let r: SearchResponse = try await get("search", ["q": "\(title) \(artist)"], token: token)
        let wantTitle = GeniusInfo.norm(title), wantArtist = GeniusInfo.norm(artist)
        let songs = r.hits.filter { $0.type == nil || $0.type == "song" }.map(\.result)
        func artistOK(_ s: SearchResponse.Hit.Song) -> Bool {
            let a = GeniusInfo.norm(s.primaryArtist?.name ?? "")
            return !a.isEmpty && (a.contains(wantArtist) || wantArtist.contains(a))
        }
        func titleOK(_ s: SearchResponse.Hit.Song) -> Bool {
            let t = GeniusInfo.norm(LyricsQuery.withoutExtras(s.title ?? ""))
            return t == wantTitle || t.hasPrefix(wantTitle) || wantTitle.hasPrefix(t)
        }
        return (songs.first { artistOK($0) && titleOK($0) } ?? songs.first { artistOK($0) })?.id
    }
}

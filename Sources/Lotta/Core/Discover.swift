import Foundation

/// Extra artist details (biography, top songs, similar artists), cached on
/// disk so the artist page keeps them offline.
struct ArtistInfo: Codable, Sendable {
    var overview: String?
    /// Where the biography came from when it isn't Jellyfin ("Wikipedia", "Genius").
    var bioSource: String? = nil
    var top: [BaseItem]
    var similar: [BaseItem]
    var date: Date
}

@MainActor
enum ArtistInfoStore {
    private static let dir: URL = {
        let url = Storage.root.appendingPathComponent("Artists", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static func cached(_ artistId: String) -> ArtistInfo? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(artistId + ".json")) else { return nil }
        return try? JSONDecoder().decode(ArtistInfo.self, from: data)
    }

    /// Fresh from the server when online (each part optional), else the cache.
    static func load(_ artist: BaseItem) async -> ArtistInfo? {
        let old = cached(artist.id)
        guard AppModel.shared.network.isOnline, let client = ClientBox.shared.client else {
            return old ?? localOnly(artist)
        }
        async let overview = try? client.overview(itemId: artist.id)
        async let top = try? client.topTracks(artistId: artist.id, limit: 10)
        async let similar = try? client.similar(itemId: artist.id, limit: 12)
        let (o, t, s) = await (overview, top, similar)
        var bio = (o ?? nil).map(clean).flatMap { $0.isEmpty ? nil : $0 }
        var bioSource: String?
        if bio == nil {
            // Jellyfin has none: what we found elsewhere lasts a month.
            let age = Date().timeIntervalSince(old?.date ?? .distantPast)
            if let old, old.bioSource != nil, let text = old.overview, age < 30 * 86400 {
                bio = text
                bioSource = old.bioSource
            } else if let found = await ArtistBio.find(artist) {
                bio = found.text
                bioSource = found.source
            } else if let old, old.bioSource != nil {
                bio = old.overview
                bioSource = old.bioSource
            }
        }
        let info = ArtistInfo(
            overview: bio,
            bioSource: bioSource,
            top: t.map { $0.filter { $0.plays > 0 }.map(\.item) } ?? old?.top ?? [],
            similar: s.map { $0.filter { $0.isArtist && $0.id != artist.id } } ?? old?.similar ?? [],
            date: Date()
        )
        if let data = try? JSONEncoder().encode(info) {
            try? data.write(to: dir.appendingPathComponent(artist.id + ".json"), options: .atomic)
        }
        return info
    }

    /// Offline and never cached: top songs from your own history.
    private static func localOnly(_ artist: BaseItem) -> ArtistInfo? {
        let history = PlayHistory.shared
        var counts: [String: Int] = [:]
        for e in history.events { counts[e.id, default: 0] += 1 }
        let top = counts
            .compactMap { id, n -> (BaseItem, Int)? in
                guard let item = history.item(id),
                      item.albumArtist == artist.name || (item.artists ?? []).contains(artist.title) else { return nil }
                return (item, n)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(10)
            .map(\.0)
        return top.isEmpty ? nil : ArtistInfo(overview: nil, top: top, similar: [], date: .distantPast)
    }

    /// Jellyfin overviews can carry HTML tags and entities.
    private static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (a, b) in ["&amp;": "&", "&quot;": "\"", "&#39;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " "] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// What the Home tab shows, built from your history, favorites and library.
@MainActor
final class HomeStore: ObservableObject {
    @Published private(set) var recentlyAdded: [BaseItem] = []
    /// Server play counts (every app), for "Lo más escuchado".
    @Published private(set) var serverTop: [BaseItem] = []
    private var lastLoad: Date?

    private struct Saved: Codable {
        var recentlyAdded: [BaseItem]
        var serverTop: [BaseItem]
    }
    private static let fileName = "home.json"

    init() {
        if let s = Storage.readJSON(Saved.self, Self.fileName) {
            recentlyAdded = s.recentlyAdded
            serverTop = s.serverTop
        }
    }

    func reset() {
        recentlyAdded = []
        serverTop = []
        lastLoad = nil
        Storage.remove(Self.fileName)
    }

    /// `force`: pull to refresh. Otherwise at most every 10 minutes.
    func load(force: Bool = false) async {
        guard AppModel.shared.network.isOnline, let client = ClientBox.shared.client else { return }
        if !force, let lastLoad, Date().timeIntervalSince(lastLoad) < 600 { return }
        lastLoad = Date()
        async let added = try? client.recentlyAdded(limit: 24)
        async let top = try? client.mostPlayed(limit: 50)
        let (a, t) = await (added, top)
        if let a { recentlyAdded = a }
        if let t { serverTop = t.map(\.item) }
        Storage.writeJSON(Saved(recentlyAdded: recentlyAdded, serverTop: serverTop), Self.fileName)
    }

    // MARK: - From your history

    /// Albums you played lately, most recent first.
    func recentAlbums(library: LibraryStore, limit: Int = 15) -> [BaseItem] {
        let history = PlayHistory.shared
        var seen = Set<String>()
        var out: [BaseItem] = []
        for e in history.events.sorted(by: { $0.at > $1.at }) {
            guard let t = history.item(e.id), let albumId = t.albumId, seen.insert(albumId).inserted else { continue }
            out.append(album(albumId, from: t, library: library))
            if out.count >= limit { break }
        }
        return out
    }

    /// Albums you played a lot, but not in the last month.
    func forgottenAlbums(library: LibraryStore, limit: Int = 12) -> [BaseItem] {
        let history = PlayHistory.shared
        let monthAgo = Date().addingTimeInterval(-30 * 86400)
        var plays: [String: (n: Int, last: Date, track: BaseItem)] = [:]
        for e in history.events {
            guard let t = history.item(e.id), let albumId = t.albumId else { continue }
            let cur = plays[albumId]
            plays[albumId] = ((cur?.n ?? 0) + 1, max(cur?.last ?? .distantPast, e.at), t)
        }
        return plays
            .filter { $0.value.n >= 5 && $0.value.last < monthAgo }
            .sorted { $0.value.n > $1.value.n }
            .prefix(limit)
            .map { album($0.key, from: $0.value.track, library: library) }
    }

    /// Your most played songs: Lotta's history (last 90 days), then the server's counts.
    func topTracks(limit: Int = 50) -> [BaseItem] {
        let history = PlayHistory.shared
        let since = Date().addingTimeInterval(-90 * 86400)
        var counts: [String: Int] = [:]
        for e in history.events where e.at >= since { counts[e.id, default: 0] += 1 }
        var out = counts.filter { $0.value >= 2 }
            .sorted { $0.value > $1.value }
            .compactMap { history.item($0.key) }
        let have = Set(out.map(\.id))
        out += serverTop.filter { !have.contains($0.id) }
        return Array(out.prefix(limit))
    }

    /// Songs from albums you've never played (different every day).
    func discoverTracks(library: LibraryStore, downloads: DownloadManager, offline: Bool) -> [BaseItem] {
        let played = Set(PlayHistory.shared.events.compactMap { PlayHistory.shared.item($0.id)?.albumId })
        let pool = (offline ? downloads.downloadedAlbums : library.albums).filter { !played.contains($0.id) }
        var out: [BaseItem] = []
        for album in Self.daily(pool).prefix(25) {
            out += library.cachedTracks(albumId: album.id).shuffled().prefix(2)
        }
        return out.shuffled()
    }

    /// Albums picked for today: a stable shuffle that changes daily.
    static func daily(_ albums: [BaseItem]) -> [BaseItem] {
        let day = Int(Date().timeIntervalSince1970 / 86400)
        return albums.sorted { hash($0.id, day) < hash($1.id, day) }
    }

    private static func hash(_ s: String, _ seed: Int) -> UInt64 {
        var h: UInt64 = 14_695_981_039_346_656_037 &+ UInt64(truncatingIfNeeded: seed)
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1_099_511_628_211 }
        return h
    }

    private func album(_ id: String, from track: BaseItem, library: LibraryStore) -> BaseItem {
        library.album(id: id)
            ?? AppModel.shared.downloads.downloadedAlbums.first { $0.id == id }
            ?? BaseItem(id: id, name: track.album, type: "MusicAlbum", albumArtist: track.albumArtist)
    }
}

/// Artist biographies when Jellyfin has none: Wikipedia (Spanish first, via
/// the artist's MusicBrainz → Wikidata links), then Genius.
enum ArtistBio {
    private static let userAgent = "Lotta/\(JellyfinClient.clientVersion) ( https://github.com/joslottared/lottamusic )"

    static func find(_ artist: BaseItem) async -> (text: String, source: String)? {
        if MusicBrainz.enabled, let text = await wikipedia(artist) { return (text, "Wikipedia") }
        if let text = await GeniusStore.artistBio(name: artist.title) { return (text, "Genius") }
        return nil
    }

    private static func wikipedia(_ artist: BaseItem) async -> String? {
        var mbid: String?
        if let client = ClientBox.shared.client,
           let ids = try? await client.providerIds(itemIds: [artist.id]) {
            mbid = ids[artist.id]?["MusicBrainzArtist"]
        }
        if mbid == nil { mbid = try? await MBAPI.artistId(name: artist.title) }
        guard let mbid, let qid = try? await MBAPI.wikidataId(artistId: mbid), qid.hasPrefix("Q") else { return nil }

        // Wikidata → article titles.
        struct Entities: Decodable {
            struct Entity: Decodable { let sitelinks: [String: Link]? }
            struct Link: Decodable { let title: String }
            let entities: [String: Entity]
        }
        guard let url = URL(string: "https://www.wikidata.org/w/api.php?action=wbgetentities&ids=\(qid)&props=sitelinks&sitefilter=eswiki%7Cenwiki&format=json"),
              let e: Entities = await fetch(url) else { return nil }
        let links = e.entities[qid]?.sitelinks ?? [:]
        for (wiki, lang) in [("eswiki", "es"), ("enwiki", "en")] {
            guard let title = links[wiki]?.title, let text = await intro(title, lang: lang) else { continue }
            return text
        }
        return nil
    }

    /// The article's introduction, as plain text.
    private static func intro(_ title: String, lang: String) async -> String? {
        struct Response: Decodable {
            struct Query: Decodable { struct Page: Decodable { let extract: String? }; let pages: [String: Page] }
            let query: Query?
        }
        var comps = URLComponents(string: "https://\(lang).wikipedia.org/w/api.php")!
        comps.queryItems = [
            .init(name: "action", value: "query"), .init(name: "prop", value: "extracts"),
            .init(name: "exintro", value: "1"), .init(name: "explaintext", value: "1"),
            .init(name: "redirects", value: "1"), .init(name: "format", value: "json"),
            .init(name: "titles", value: title),
        ]
        guard let url = comps.url, let r: Response = await fetch(url),
              let text = r.query?.pages.values.first?.extract?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.count > 40 else { return nil }
        return text
    }

    private static func fetch<T: Decodable>(_ url: URL) async -> T? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

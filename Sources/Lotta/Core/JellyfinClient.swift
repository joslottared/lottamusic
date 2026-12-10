import Foundation

struct ServerCredentials: Codable, Equatable, Sendable {
    var serverURL: URL
    var userId: String
    var userName: String
    var token: String
}

enum JellyfinError: LocalizedError {
    case invalidURL
    case unauthorized
    case badStatus(Int)
    case offline

    var errorDescription: String? {
        switch self {
        case .invalidURL: "La dirección del servidor no es válida."
        case .unauthorized: "Usuario o contraseña incorrectos."
        case .badStatus(let code): "El servidor respondió con un error (\(code))."
        case .offline: "Necesitas conexión con tu servidor para esto."
        }
    }
}

/// Thread-safe holder for the active client, so actors and views can reach it.
final class ClientBox: @unchecked Sendable {
    static let shared = ClientBox()
    private let lock = NSLock()
    private var _client: JellyfinClient?

    var client: JellyfinClient? {
        get { lock.lock(); defer { lock.unlock() }; return _client }
        set { lock.lock(); _client = newValue; lock.unlock() }
    }
}

struct JellyfinClient: Sendable {
    let creds: ServerCredentials

    static let clientName = "Lotta"
    static let clientVersion = "0.1.0"

    static let deviceId: String = {
        let key = "lotta.deviceId"
        if let v = UserDefaults.standard.string(forKey: key) { return v }
        let v = UUID().uuidString
        UserDefaults.standard.set(v, forKey: key)
        return v
    }()

    static func authorizationHeader(token: String?) -> String {
        var s = "MediaBrowser Client=\"\(clientName)\", Device=\"iPhone\", DeviceId=\"\(deviceId)\", Version=\"\(clientVersion)\""
        if let token { s += ", Token=\"\(token)\"" }
        return s
    }

    /// Accepts "192.168.1.10:8096", "jellyfin.example.com/", etc.
    static func normalize(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        let lower = s.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") { s = "http://" + s }
        guard let url = URL(string: s), url.host != nil else { return nil }
        return url
    }

    static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 401 { throw JellyfinError.unauthorized }
        guard (200..<300).contains(http.statusCode) else { throw JellyfinError.badStatus(http.statusCode) }
    }

    static func login(server: URL, username: String, password: String) async throws -> ServerCredentials {
        struct AuthResult: Decodable {
            struct User: Decodable { let Id: String; let Name: String }
            let User: User
            let AccessToken: String
        }
        var req = URLRequest(url: server.appendingPathComponent("Users/AuthenticateByName"))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(authorizationHeader(token: nil), forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONEncoder().encode(["Username": username, "Pw": password])
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp)
        let r = try JSONDecoder().decode(AuthResult.self, from: data)
        return ServerCredentials(serverURL: server, userId: r.User.Id, userName: r.User.Name, token: r.AccessToken)
    }

    // MARK: - Requests

    func url(_ path: String, _ query: [String: String] = [:]) -> URL {
        var comps = URLComponents(url: creds.serverURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        // "+" and "|" must be escaped explicitly for ASP.NET query parsing.
        comps.percentEncodedQuery = comps.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: "|", with: "%7C")
        return comps.url!
    }

    func get<T: Decodable>(_ path: String, _ query: [String: String] = [:]) async throws -> T {
        var req = URLRequest(url: url(path, query))
        req.timeoutInterval = 20
        req.setValue(Self.authorizationHeader(token: creds.token), forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.check(resp)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func items(_ query: [String: String]) async throws -> [BaseItem] {
        var q = query
        q["userId"] = creds.userId
        let r: ItemsResponse = try await get("Items", q)
        return r.items
    }

    func albums() async throws -> [BaseItem] {
        try await items([
            "IncludeItemTypes": "MusicAlbum", "Recursive": "true",
            "SortBy": "SortName", "SortOrder": "Ascending", "Fields": "ChildCount,Genres",
        ])
    }

    func albums(artistId: String) async throws -> [BaseItem] {
        try await items([
            "IncludeItemTypes": "MusicAlbum", "Recursive": "true", "AlbumArtistIds": artistId,
            "SortBy": "ProductionYear,SortName", "SortOrder": "Descending", "Fields": "ChildCount",
        ])
    }

    func artists() async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("Artists/AlbumArtists", [
            "userId": creds.userId, "SortBy": "SortName", "SortOrder": "Ascending",
        ])
        return r.items
    }

    func tracks(albumId: String) async throws -> [BaseItem] {
        try await items([
            "ParentId": albumId, "IncludeItemTypes": "Audio", "Recursive": "true",
            "SortBy": "ParentIndexNumber,IndexNumber,SortName",
        ])
    }

    /// Every track in the library, fetched in pages. `onPage` reports (loaded, total).
    func allTracks(pageSize: Int = 1500, onPage: @Sendable (Int, Int) async -> Void = { _, _ in }) async throws -> [BaseItem] {
        var all: [BaseItem] = []
        while true {
            try Task.checkCancellation()
            let r: ItemsResponse = try await get("Items", [
                "userId": creds.userId, "IncludeItemTypes": "Audio", "Recursive": "true",
                "SortBy": "Album,ParentIndexNumber,IndexNumber,SortName", "Fields": "Genres",
                "StartIndex": "\(all.count)", "Limit": "\(pageSize)",
            ])
            all += r.items
            let total = r.totalRecordCount ?? all.count
            await onPage(all.count, total)
            if r.items.count < pageSize || all.count >= total { return all }
        }
    }

    func search(_ term: String) async throws -> [BaseItem] {
        try await items([
            "searchTerm": term, "IncludeItemTypes": "MusicArtist,MusicAlbum,Audio,Playlist",
            "Recursive": "true", "Limit": "60",
        ])
    }

    /// Every track of a genre (by name), album by album.
    func tracks(genre: String) async throws -> [BaseItem] {
        try await items([
            "Genres": genre, "IncludeItemTypes": "Audio", "Recursive": "true",
            "SortBy": "AlbumArtist,Album,ParentIndexNumber,IndexNumber,SortName", "Limit": "3000",
        ])
    }

    /// External ids (MusicBrainz…) the server knows for some items, by item id.
    func providerIds(itemIds: [String]) async throws -> [String: [String: String]] {
        struct Item: Decodable { let Id: String; let ProviderIds: [String: String]? }
        struct Response: Decodable { let Items: [Item] }
        let r: Response = try await get("Items", [
            "userId": creds.userId, "Ids": itemIds.joined(separator: ","), "Fields": "ProviderIds",
        ])
        return Dictionary(r.Items.map { ($0.Id, $0.ProviderIds ?? [:]) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: - Images

    /// The item's cover at full size, or nil when it has none.
    func primaryImage(itemId: String) async throws -> Data? {
        var req = authorizedRequest(url("Items/\(itemId)/Images/Primary"))
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        if (resp as? HTTPURLResponse)?.statusCode == 404 { return nil }
        try Self.check(resp)
        return data
    }

    /// Replaces the item's cover on the server (needs permission to edit).
    /// Jellyfin takes the image base64-encoded in the body.
    func uploadPrimaryImage(itemId: String, jpeg: Data) async throws {
        var req = authorizedRequest(url("Items/\(itemId)/Images/Primary"))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        req.httpBody = jpeg.base64EncodedData()
        let (_, resp) = try await URLSession.shared.data(for: req)
        try Self.check(resp)
    }

    func deletePrimaryImage(itemId: String) async throws {
        _ = try await send("DELETE", "Items/\(itemId)/Images/Primary")
    }

    /// Songs that go well with an item (song, album, artist or playlist),
    /// picked by the server from genres and artists.
    func instantMix(itemId: String, limit: Int = 100) async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("Items/\(itemId)/InstantMix", [
            "userId": creds.userId, "Limit": "\(limit)",
        ])
        return r.items.filter(\.isTrack)
    }

    // MARK: - Favorites

    /// Your favorite songs, albums and artists.
    func favorites() async throws -> [BaseItem] {
        async let items = items([
            "Filters": "IsFavorite", "IncludeItemTypes": "Audio,MusicAlbum", "Recursive": "true",
            "SortBy": "SortName", "SortOrder": "Ascending", "Fields": "ChildCount,Genres",
        ])
        async let artists: ItemsResponse = get("Artists", [
            "userId": creds.userId, "IsFavorite": "true", "SortBy": "SortName", "SortOrder": "Ascending",
        ])
        let (a, b) = try await (items, artists)
        return a + b.items
    }

    func setFavorite(_ itemId: String, _ on: Bool) async throws {
        let method = on ? "POST" : "DELETE"
        do {
            // Jellyfin 10.9+.
            _ = try await send(method, "UserFavoriteItems/\(itemId)", ["userId": creds.userId])
        } catch JellyfinError.badStatus(404) {
            _ = try await send(method, "Users/\(creds.userId)/FavoriteItems/\(itemId)")
        }
    }

    // MARK: - Playlists

    func send(_ method: String, _ path: String, _ query: [String: String] = [:], json: Any? = nil) async throws -> Data {
        var req = authorizedRequest(url(path, query))
        req.httpMethod = method
        req.timeoutInterval = 20
        if let json {
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.check(resp)
        return data
    }

    func playlists() async throws -> [BaseItem] {
        try await items([
            "IncludeItemTypes": "Playlist", "Recursive": "true",
            "SortBy": "SortName", "SortOrder": "Ascending", "Fields": "ChildCount",
        ]).filter { $0.mediaType == nil || $0.mediaType == "Audio" }
    }

    func tracks(playlistId: String) async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("Playlists/\(playlistId)/Items", ["userId": creds.userId])
        return r.items.filter(\.isTrack)
    }

    func addToPlaylist(_ playlistId: String, itemIds: [String]) async throws {
        _ = try await send("POST", "Playlists/\(playlistId)/Items",
                           ["ids": itemIds.joined(separator: ","), "userId": creds.userId])
    }

    func createPlaylist(name: String, itemIds: [String]) async throws {
        _ = try await send("POST", "Playlists", json: [
            "Name": name, "Ids": itemIds, "UserId": creds.userId, "MediaType": "Audio",
        ])
    }

    func removeFromPlaylist(_ playlistId: String, entryIds: [String]) async throws {
        _ = try await send("DELETE", "Playlists/\(playlistId)/Items", ["entryIds": entryIds.joined(separator: ",")])
    }

    /// Updates a playlist's sort order (Jellyfin 10.9+).
    func updatePlaylistOrder(_ playlistId: String, index: Int) async throws {
        _ = try await send("POST", "Playlists/\(playlistId)/SortOrder", ["index": "\(index)"])
    }

    /// Splits a line into timed words using Jellyfin's cues (character
    /// positions into the line's text). Nil when they don't fit the text.
    private static func words(text: String, cues: [LyricCue]) -> [Lyrics.Word]? {
        let chars = Array(text)
        let timed = cues.compactMap { c -> (pos: Int, end: Int?, start: Double, stop: Double?)? in
            guard let p = c.Position, let s = c.Start, p >= 0, p < chars.count else { return nil }
            return (p, c.EndPosition, Double(s) / 10_000_000, c.End.map { Double($0) / 10_000_000 })
        }.sorted { $0.pos < $1.pos }
        guard timed.count > 1 else { return nil }
        var words: [Lyrics.Word] = []
        // Text before the first cue belongs to the first word.
        for (i, c) in timed.enumerated() {
            let from = i == 0 ? 0 : c.pos
            let to = i + 1 < timed.count ? timed[i + 1].pos : chars.count
            guard to > from else { continue }
            let stop = c.stop.flatMap { $0 > c.start ? $0 : nil }
                ?? (i + 1 < timed.count ? timed[i + 1].start : nil)
            words.append(Lyrics.Word(text: String(chars[from..<to]), start: c.start, end: stop))
        }
        return words.count > 1 ? words : nil
    }

    /// Jellyfin 10.9+: /Audio/{id}/Lyrics. Returns nil when the track has none.
    func lyrics(itemId: String) async throws -> Lyrics? {
        struct DTO: Decodable {
            struct Line: Decodable { let Text: String?; let Start: Int64?; let Cues: [LyricCue]? }
            let Lyrics: [Line]?
        }
        do {
            let dto: DTO = try await get("Audio/\(itemId)/Lyrics")
            let lines = (dto.Lyrics ?? []).enumerated().map { i, l in
                let text = l.Text?.trimmingCharacters(in: .whitespaces) ?? ""
                return Lyrics.Line(id: i, text: text,
                                   start: l.Start.map { Double($0) / 10_000_000 },
                                   words: Self.words(text: text, cues: l.Cues ?? []))
            }
            return lines.isEmpty ? nil : Lyrics(lines: lines)
        } catch JellyfinError.badStatus(404) {
            return nil
        }
    }

    var authHeaders: [String: String] {
        ["Authorization": Self.authorizationHeader(token: creds.token)]
    }

    func authorizedRequest(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        for (k, v) in authHeaders { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    func imageURL(itemId: String, maxWidth: Int) -> URL {
        url("Items/\(itemId)/Images/Primary", ["maxWidth": "\(maxWidth)", "quality": "90"])
    }

    /// Direct-plays formats iOS supports (FLAC, ALAC, AAC, MP3, WAV); anything
    /// else (Opus, Vorbis, …) or above the bitrate cap is transcoded.
    ///
    /// `hls` (streaming): transcodes come back as HLS (AAC segments), which
    /// AVPlayer can seek right away — the server restarts the transcode at
    /// the requested segment. Without it (downloads, or the fallback when a
    /// server's HLS fails) transcodes are one progressive MP3 that can't be
    /// seeked until it has fully buffered. Direct play is a plain file either way.
    func audioURL(itemId: String, quality: AudioQuality, hls: Bool = false) -> URL {
        var q = [
            "UserId": creds.userId,
            "DeviceId": Self.deviceId,
            // Jellyfin 10.11 rejects the legacy "api_key" by default; "ApiKey" is current.
            // Callers also send the Authorization header (see authorizedRequest).
            "ApiKey": creds.token,
            "MaxStreamingBitrate": "\(quality.maxBitrate)",
            "Container": "mp3,aac,m4a|aac,m4b|aac,m4a|alac,flac,alac,wav",
        ]
        if hls {
            q["TranscodingContainer"] = "ts"
            q["TranscodingProtocol"] = "hls"
            q["AudioCodec"] = "aac"
        } else {
            q["TranscodingContainer"] = "mp3"
            q["TranscodingProtocol"] = "http"
            q["AudioCodec"] = "mp3"
        }
        return url("Audio/\(itemId)/universal", q)
    }

    // MARK: - Play counts

    /// Counts a play on the server (play count +1, last played date), so
    /// Jellyfin and its other apps know what you listen to in Lotta.
    func markPlayed(itemId: String, at date: Date) async throws {
        let when = ISO8601DateFormatter().string(from: date)
        do {
            // Jellyfin 10.9+.
            _ = try await send("POST", "UserPlayedItems/\(itemId)", ["userId": creds.userId, "datePlayed": when])
        } catch JellyfinError.badStatus(404) {
            // Older servers.
            _ = try await send("POST", "Users/\(creds.userId)/PlayedItems/\(itemId)", ["datePlayed": when])
        }
    }

    // MARK: - Playback sessions

    enum PlaybackReport: String { case start = "", progress = "/Progress", stopped = "/Stopped" }

    /// Tells the server what's playing (Sessions/Playing…). Shows Lotta in
    /// the dashboard, and lets plugins like Playback Reporting log the play.
    func report(_ kind: PlaybackReport, itemId: String, position: TimeInterval, isPaused: Bool = false,
                playSessionId: String, transcoding: Bool) async throws {
        _ = try await send("POST", "Sessions/Playing" + kind.rawValue, json: [
            "ItemId": itemId,
            "MediaSourceId": itemId,
            "PlaySessionId": playSessionId,
            "PositionTicks": Int64(max(0, position) * 10_000_000),
            "IsPaused": isPaused,
            "CanSeek": true,
            "PlayMethod": transcoding ? "Transcode" : "DirectPlay",
        ] as [String: Any])
    }

    // MARK: - Playback Reporting plugin

    struct ReportedPlay: Sendable {
        var itemId: String
        /// As the plugin stores it (server local time, "yyyy-MM-dd HH:mm:ss…").
        var rawDate: String
        var seconds: Double
    }

    enum PluginError: Error { case notAdmin, missing }

    /// Music plays the Playback Reporting plugin logged for you in other
    /// apps, after `since` (one of its raw dates). Needs an admin account.
    func pluginPlays(since: String, limit: Int = 5000) async throws -> [ReportedPlay] {
        struct Response: Decodable { let results: [[String]]? }
        let uid = creds.userId.replacingOccurrences(of: "-", with: "").lowercased()
        let safeSince = since.filter { $0.isNumber || " -:.".contains($0) }
        let sql = """
        SELECT DateCreated, ItemId, PlayDuration FROM PlaybackActivity \
        WHERE lower(replace(UserId, '-', '')) = '\(uid.filter(\.isHexDigit))' AND ItemType = 'Audio' \
        AND ClientName <> '\(Self.clientName)' AND DateCreated > '\(safeSince)' \
        ORDER BY DateCreated LIMIT \(limit)
        """
        let data: Data
        do {
            data = try await send("POST", "user_usage_stats/submit_custom_query",
                                  json: ["CustomQueryString": sql, "ReplaceUserId": false])
        } catch JellyfinError.badStatus(let code) where code == 403 {
            throw PluginError.notAdmin
        } catch JellyfinError.unauthorized {
            throw PluginError.notAdmin
        } catch JellyfinError.badStatus(404) {
            throw PluginError.missing
        }
        let rows = try JSONDecoder().decode(Response.self, from: data).results ?? []
        return rows.compactMap { r in
            guard r.count >= 3, !r[1].isEmpty else { return nil }
            return ReportedPlay(itemId: r[1].replacingOccurrences(of: "-", with: "").lowercased(),
                                rawDate: r[0], seconds: Double(r[2]) ?? 0)
        }
    }

    /// Metadata for a list of track ids (missing ones are skipped).
    func tracks(ids: [String]) async throws -> [BaseItem] {
        var out: [BaseItem] = []
        for start in stride(from: 0, to: ids.count, by: 100) {
            let chunk = ids[start..<min(start + 100, ids.count)]
            out += try await items(["Ids": chunk.joined(separator: ",")])
        }
        return out
    }

    struct AudioFileInfo: Sendable {
        var container: String?
        var codec: String?
        var bitrate: Int?
        var sampleRate: Int?
        var bitDepth: Int?
        var channels: Int?
        var size: Int64?
    }

    /// The song's file on the server: format, quality, size.
    func fileInfo(itemId: String) async throws -> AudioFileInfo? {
        struct Response: Decodable {
            struct Item: Decodable {
                struct Source: Decodable {
                    struct Stream: Decodable {
                        let `Type`: String?
                        let Codec: String?
                        let BitRate: Int?
                        let SampleRate: Int?
                        let BitDepth: Int?
                        let Channels: Int?
                    }
                    let Container: String?
                    let Size: Int64?
                    let Bitrate: Int?
                    let MediaStreams: [Stream]?
                }
                let MediaSources: [Source]?
            }
            let Items: [Item]
        }
        let r: Response = try await get("Items", ["userId": creds.userId, "Ids": itemId, "Fields": "MediaSources"])
        guard let src = r.Items.first?.MediaSources?.first else { return nil }
        let audio = src.MediaStreams?.first { $0.Type == "Audio" }
        return AudioFileInfo(container: src.Container, codec: audio?.Codec, bitrate: audio?.BitRate ?? src.Bitrate,
                             sampleRate: audio?.SampleRate, bitDepth: audio?.BitDepth, channels: audio?.Channels,
                             size: src.Size)
    }

    /// Albums added to the server most recently.
    func recentlyAdded(limit: Int = 24) async throws -> [BaseItem] {
        try await items([
            "IncludeItemTypes": "MusicAlbum", "Recursive": "true",
            "SortBy": "DateCreated,SortName", "SortOrder": "Descending",
            "Limit": "\(limit)", "Fields": "ChildCount,Genres",
        ])
    }

    /// An artist's songs you've played most (play counts from every app).
    func topTracks(artistId: String, limit: Int = 10) async throws -> [(item: BaseItem, plays: Int)] {
        try await playCounts([
            "ArtistIds": artistId, "Filters": "IsPlayed",
            "SortBy": "PlayCount,DatePlayed", "SortOrder": "Descending", "Limit": "\(limit)",
        ])
    }

    /// The artist's biography (Jellyfin gets it from its metadata providers).
    func overview(itemId: String) async throws -> String? {
        struct Item: Decodable { let Overview: String? }
        do {
            let i: Item = try await get("Items/\(itemId)", ["userId": creds.userId, "Fields": "Overview"])
            return i.Overview
        } catch JellyfinError.badStatus(404) {
            // Older servers.
            let i: Item = try await get("Users/\(creds.userId)/Items/\(itemId)", ["Fields": "Overview"])
            return i.Overview
        }
    }

    /// Items like this one in your library (for an artist: similar artists).
    func similar(itemId: String, limit: Int = 12) async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("Items/\(itemId)/Similar", ["userId": creds.userId, "Limit": "\(limit)"])
        return r.items
    }

    /// Your most played tracks according to the server (every app counts).
    func mostPlayed(limit: Int) async throws -> [(item: BaseItem, plays: Int)] {
        try await playCounts([
            "Filters": "IsPlayed", "SortBy": "PlayCount,DatePlayed", "SortOrder": "Descending", "Limit": "\(limit)",
        ])
    }

    /// Tracks with your play count (UserData.PlayCount).
    private func playCounts(_ query: [String: String]) async throws -> [(item: BaseItem, plays: Int)] {
        struct Entry: Decodable {
            let item: BaseItem
            let plays: Int
            private struct UserData: Decodable { let PlayCount: Int? }
            private enum Keys: String, CodingKey { case UserData }
            init(from decoder: Decoder) throws {
                item = try BaseItem(from: decoder)
                let c = try decoder.container(keyedBy: Keys.self)
                plays = (try? c.decode(UserData.self, forKey: .UserData))?.PlayCount ?? 0
            }
        }
        struct Response: Decodable { let Items: [Entry] }
        var q = query
        q["userId"] = creds.userId
        q["IncludeItemTypes"] = "Audio"
        q["Recursive"] = "true"
        q["Fields"] = "UserData"
        let r: Response = try await get("Items", q)
        return r.Items.map { ($0.item, $0.plays) }
    }
}

/// A word timing in Jellyfin's lyrics (10.11+): character range of the line
/// and when it's sung, in ticks.
struct LyricCue: Decodable {
    let Position: Int?
    let EndPosition: Int?
    let Start: Int64?
    let End: Int64?
}

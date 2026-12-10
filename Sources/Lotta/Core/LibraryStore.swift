import Combine
import Foundation
import Network
import UIKit

/// Library metadata, cached on disk so the app can be browsed offline.
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var albums: [BaseItem] = []
    @Published private(set) var artists: [BaseItem] = []
    @Published private(set) var playlists: [BaseItem] = []
    @Published private(set) var isRefreshing = false
    @Published var lastError: String?
    @Published private(set) var sync: SyncProgress?
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastSyncSummary: String?
    private var syncTask: Task<Void, Never>?
    private var searchIndex: [SearchEntry]?

    struct SyncProgress: Equatable {
        var phase: String
        /// 0…1, or nil while the amount of work isn't known yet.
        var fraction: Double?
    }

    private var tracksByAlbum: [String: [BaseItem]] = [:]
    weak var downloads: DownloadManager?

    private struct Snapshot: Codable {
        var albums: [BaseItem]
        var artists: [BaseItem]
        var tracksByAlbum: [String: [BaseItem]]
        var playlists: [BaseItem]?
    }

    private static let fileName = "library.json"

    init() {
        if let s = Storage.readJSON(Snapshot.self, Self.fileName) {
            albums = s.albums
            artists = s.artists
            tracksByAlbum = s.tracksByAlbum
            playlists = s.playlists ?? []
        }
        lastSync = UserDefaults.standard.object(forKey: AppSettings.lastSyncKey) as? Date
    }

    private func save() {
        searchIndex = nil
        Storage.writeJSON(Snapshot(albums: albums, artists: artists, tracksByAlbum: tracksByAlbum, playlists: playlists), Self.fileName)
    }

    func reset() {
        searchIndex = nil
        albums = []
        artists = []
        playlists = []
        tracksByAlbum = [:]
        Storage.remove(Self.fileName)
        cancelSync()
        lastSync = nil
        lastSyncSummary = nil
        UserDefaults.standard.removeObject(forKey: AppSettings.lastSyncKey)
    }

    /// A server whose music drive is unplugged or still scanning can answer
    /// with an empty or partial library. That must never replace what we know
    /// (or touch downloads).
    private func looksIncomplete(_ newAlbums: [BaseItem]) -> Bool {
        if albums.count < 10 { return newAlbums.isEmpty && !albums.isEmpty }
        return newAlbums.count < albums.count / 2
    }

    static let incompleteMessage = "El servidor respondió con una biblioteca vacía o incompleta (¿disco desconectado o escaneando?). No se cambió nada."

    func refresh() async {
        guard let client = ClientBox.shared.client, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            async let a = client.albums()
            async let r = client.artists()
            let (newAlbums, newArtists) = try await (a, r)
            if looksIncomplete(newAlbums) {
                lastError = Self.incompleteMessage
                return
            }
            albums = newAlbums
            artists = newArtists
            playlists = (try? await client.playlists()) ?? playlists
            lastError = nil
            save()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Full sync

    var isSyncing: Bool { sync != nil }

    /// Starts a full sync unless one is running. Survives the calling view
    /// going away.
    func startSync() {
        guard syncTask == nil, ClientBox.shared.client != nil else { return }
        syncTask = Task { [weak self] in
            await self?.runSync()
            self?.syncTask = nil
        }
    }

    func cancelSync() {
        syncTask?.cancel()
        syncTask = nil
        sync = nil
    }

    /// Auto sync on launch, at most once a day.
    func autoSyncIfNeeded() {
        let d = UserDefaults.standard
        guard d.object(forKey: AppSettings.autoSyncKey) as? Bool ?? false else { return }
        if let last = lastSync, Date().timeIntervalSince(last) < 24 * 3600 { return }
        startSync()
    }

    /// Downloads the whole library's metadata (albums, artists, playlists and
    /// every tracklist) so it can be browsed offline, updates downloaded
    /// albums/playlists with server changes, and caches cover art.
    private func runSync() async {
        guard let client = ClientBox.shared.client else { return }
        sync = SyncProgress(phase: "Álbumes y artistas", fraction: nil)
        defer { sync = nil }
        do {
            // 1. Collections.
            async let a = client.albums()
            async let r = client.artists()
            async let p = client.playlists()
            let (newAlbums, newArtists, newPlaylists) = try await (a, r, p)
            try Task.checkCancellation()
            if looksIncomplete(newAlbums) {
                lastError = Self.incompleteMessage
                return
            }
            albums = newAlbums
            artists = newArtists
            playlists = newPlaylists
            save()

            // 2. Every track, grouped into album tracklists.
            sync = SyncProgress(phase: "Canciones", fraction: 0)
            let all = try await client.allTracks { @MainActor [weak self] loaded, total in
                self?.sync = SyncProgress(phase: "Canciones (\(loaded) de \(total))",
                                          fraction: total > 0 ? Double(loaded) / Double(total) : nil)
            }
            var byAlbum: [String: [BaseItem]] = [:]
            for t in all {
                if let id = t.albumId { byAlbum[id, default: []].append(t) }
            }
            for k in byAlbum.keys { byAlbum[k]?.sort(by: BaseItem.trackOrder) }

            // 3. Playlist tracklists.
            var byPlaylist: [String: [BaseItem]] = [:]
            for (i, pl) in newPlaylists.enumerated() {
                try Task.checkCancellation()
                sync = SyncProgress(phase: "Playlists (\(i + 1) de \(newPlaylists.count))",
                                    fraction: Double(i) / Double(max(newPlaylists.count, 1)))
                if let t = try? await client.tracks(playlistId: pl.id) { byPlaylist[pl.id] = t }
            }
            try Task.checkCancellation()
            tracksByAlbum = byAlbum.merging(byPlaylist) { a, _ in a }
            save()

            // 4. Downloads follow the server.
            var added = 0, removed = 0
            if let downloads {
                sync = SyncProgress(phase: "Descargas", fraction: nil)
                for id in downloads.syncedAlbumIds {
                    if let album = self.album(id: id), let t = byAlbum[id] {
                        added += downloads.syncAlbum(album, tracks: t)
                    }
                }
                for id in downloads.syncedPlaylistIds {
                    if let pl = newPlaylists.first(where: { $0.id == id }), let t = byPlaylist[id] {
                        let r = downloads.syncPlaylist(pl, tracks: t)
                        added += r.added
                        removed += r.removed
                    }
                }
            }

            // 5. Cover art for offline browsing.
            if UserDefaults.standard.object(forKey: AppSettings.syncArtworkKey) as? Bool ?? true {
                let ids = (newAlbums + newPlaylists + newArtists)
                    .filter { $0.imageTags?["Primary"] != nil }
                    .map(\.id)
                try await prefetchArtwork(ids)
            }

            let now = Date()
            lastSync = now
            UserDefaults.standard.set(now, forKey: AppSettings.lastSyncKey)
            var summary = "\(newAlbums.count) álbumes · \(all.count) canciones · \(newPlaylists.count) playlists"
            if added > 0 { summary += " · \(added) descargas nuevas" }
            if removed > 0 { summary += " · \(removed) quitadas" }
            lastSyncSummary = summary
            lastError = nil
        } catch is CancellationError {
            // User cancelled.
        } catch {
            if !Task.isCancelled { lastError = error.localizedDescription }
        }
    }

    private func prefetchArtwork(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let total = ids.count
        var done = 0
        sync = SyncProgress(phase: "Portadas (0 de \(total))", fraction: 0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            while next < min(6, total) {
                let id = ids[next]; next += 1
                group.addTask { await ArtworkCache.shared.prefetch(id, size: ArtworkSize.small) }
            }
            while try await group.next() != nil {
                try Task.checkCancellation()
                done += 1
                if done % 10 == 0 || done == total {
                    sync = SyncProgress(phase: "Portadas (\(done) de \(total))",
                                        fraction: Double(done) / Double(total))
                }
                if next < total {
                    let id = ids[next]; next += 1
                    group.addTask { await ArtworkCache.shared.prefetch(id, size: ArtworkSize.small) }
                }
            }
        }
    }

    func album(id: String) -> BaseItem? { albums.first { $0.id == id } }

    // MARK: - Genres

    struct Genre: Identifiable, Hashable {
        var name: String
        var albums: [BaseItem]
        var id: String { name }
    }

    /// Genres of the given albums (from their tags), most albums first.
    func genres(of albums: [BaseItem]) -> [Genre] {
        var byName: [String: (name: String, albums: [BaseItem])] = [:]
        for album in albums {
            var seen = Set<String>()
            for raw in album.genres ?? self.album(id: album.id)?.genres ?? [] {
                let name = raw.trimmingCharacters(in: .whitespaces)
                let key = Self.fold(name)
                guard !name.isEmpty, seen.insert(key).inserted else { continue }
                byName[key, default: (name, [])].albums.append(album)
            }
        }
        return byName.values
            .map { Genre(name: $0.name, albums: $0.albums) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Every song of a genre: from the server when online, else the synced
    /// tracklists of its albums.
    func tracks(for genre: Genre) async -> [BaseItem] {
        if AppModel.shared.network.isOnline, let client = ClientBox.shared.client,
           let fetched = try? await client.tracks(genre: genre.name),
           !fetched.isEmpty {
            return fetched
        }
        return genre.albums.flatMap { cachedTracks(albumId: $0.id) }
    }

    /// Cached tracklist (full album if we've seen it online, else downloaded tracks).
    func cachedTracks(albumId: String) -> [BaseItem] {
        if let t = tracksByAlbum[albumId], !t.isEmpty { return t }
        return downloads?.tracks(inAlbum: albumId) ?? []
    }

    func tracks(for album: BaseItem) async -> [BaseItem] {
        if let client = ClientBox.shared.client, let fetched = try? await client.tracks(albumId: album.id) {
            tracksByAlbum[album.id] = fetched
            save()
            return fetched
        }
        return cachedTracks(albumId: album.id)
    }

    // MARK: - Playlists
    // Playlist tracklists share the tracksByAlbum cache (keyed by playlist id).

    func cachedTracks(playlistId: String) -> [BaseItem] {
        if let t = tracksByAlbum[playlistId], !t.isEmpty { return t }
        return downloads?.tracks(inPlaylist: playlistId) ?? []
    }

    func tracks(forPlaylist playlist: BaseItem) async -> [BaseItem] {
        if let client = ClientBox.shared.client, let fetched = try? await client.tracks(playlistId: playlist.id) {
            tracksByAlbum[playlist.id] = fetched
            save()
            return fetched
        }
        return cachedTracks(playlistId: playlist.id)
    }

    private func requireClient() throws -> JellyfinClient {
        guard let client = ClientBox.shared.client else { throw JellyfinError.offline }
        return client
    }

    private func reloadPlaylists(_ client: JellyfinClient) async {
        if let p = try? await client.playlists() {
            playlists = p
            save()
        }
    }

    func add(_ tracks: [BaseItem], to playlist: BaseItem) async throws {
        let client = try requireClient()
        try await client.addToPlaylist(playlist.id, itemIds: tracks.map(\.id))
        _ = await self.tracks(forPlaylist: playlist)
        await reloadPlaylists(client)
    }

    func createPlaylist(name: String, with tracks: [BaseItem]) async throws {
        let client = try requireClient()
        try await client.createPlaylist(name: name, itemIds: tracks.map(\.id))
        await reloadPlaylists(client)
    }

    func remove(_ track: BaseItem, from playlist: BaseItem) async throws {
        let client = try requireClient()
        guard let entry = track.playlistItemId else { return }
        try await client.removeFromPlaylist(playlist.id, entryIds: [entry])
        tracksByAlbum[playlist.id]?.removeAll { $0.playlistItemId == entry }
        save()
        await reloadPlaylists(client)
    }

    /// Reorders the user's playlists on the server. `from` and `to` are indices
    /// in the current `playlists` array (which only contains the user's own playlists).
    func reorderPlaylists(from source: IndexSet, to destination: Int) async {
        let client = ClientBox.shared.client
        guard let client else { return }

        // Build the new order
        var reordered = playlists
        reordered.move(fromOffsets: source, toOffset: destination)

        // Send the new order to the server by updating each playlist's sort order
        // Jellyfin supports setting playlist order via the playlist update endpoint
        do {
            for (index, playlist) in reordered.enumerated() {
                try await client.updatePlaylistOrder(playlist.id, index: index)
            }
            playlists = reordered
            save()
        } catch {
            // If it fails, reload from server to get back in sync
            await reloadPlaylists(client)
        }
    }

    func albums(for artist: BaseItem) async -> [BaseItem] {
        if let client = ClientBox.shared.client, let fetched = try? await client.albums(artistId: artist.id) {
            return fetched
        }
        let local = albums.isEmpty ? (downloads?.downloadedAlbums ?? []) : albums
        return local.filter { $0.albumArtist == artist.name }
    }

    // MARK: - Search
    // Searches the synced library locally (instant, works offline, ignores
    // accents and case, every word must match somewhere). Falls back to the
    // server when nothing has been synced yet.

    private struct SearchEntry: Sendable {
        let item: BaseItem
        let text: String
    }

    nonisolated static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private func buildSearchIndex() async -> [SearchEntry] {
        if let searchIndex { return searchIndex }
        let artists = artists, albums = albums, playlists = playlists
        var tracks: [String: BaseItem] = [:]
        for list in tracksByAlbum.values {
            for var t in list where tracks[t.id] == nil {
                t.playlistItemId = nil
                tracks[t.id] = t
            }
        }
        for t in downloads?.allTracks ?? [] where tracks[t.id] == nil { tracks[t.id] = t }
        let trackList = Array(tracks.values)
        let index = await Task.detached(priority: .userInitiated) { () -> [SearchEntry] in
            let fold = LibraryStore.fold
            var out: [SearchEntry] = []
            out.reserveCapacity(artists.count + albums.count + playlists.count + trackList.count)
            for a in artists { out.append(SearchEntry(item: a, text: fold(a.title))) }
            for a in albums { out.append(SearchEntry(item: a, text: fold(a.title + " " + (a.albumArtist ?? "")))) }
            for p in playlists { out.append(SearchEntry(item: p, text: fold(p.title))) }
            for t in trackList {
                out.append(SearchEntry(item: t, text: fold(t.title + " " + t.trackArtist + " " + (t.album ?? ""))))
            }
            return out
        }.value
        searchIndex = index
        return index
    }

    func search(_ term: String) async -> [BaseItem] {
        let tokens = Self.fold(term).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let index = await buildSearchIndex()

        let results = await Task.detached(priority: .userInitiated) { () -> [BaseItem] in
            let first = tokens[0]
            // 0: starts with the query, 1: a word starts with it, 2: contains it.
            func rank(_ e: SearchEntry) -> Int {
                if e.text.hasPrefix(first) { return 0 }
                if e.text.contains(" " + first) { return 1 }
                return 2
            }
            let matches = index.enumerated()
                .filter { _, e in tokens.allSatisfy { e.text.contains($0) } }
                .map { (offset: $0.offset, rank: rank($0.element), item: $0.element.item) }
                .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
                .map(\.item)
            let artists = matches.filter(\.isArtist).prefix(15)
            let albums = matches.filter(\.isAlbum).prefix(30)
            let playlists = matches.filter(\.isPlaylist).prefix(15)
            let tracks = matches.filter(\.isTrack).prefix(100)
            return Array(artists) + Array(albums) + Array(playlists) + Array(tracks)
        }.value

        let haveTracks = !tracksByAlbum.isEmpty
        if (results.isEmpty || !haveTracks), let client = ClientBox.shared.client,
           let remote = try? await client.search(term), !remote.isEmpty {
            return remote
        }
        return results
    }
}

/// "Online" means the Jellyfin server answers, not just that there's a
/// network: with the server off (or away from home) the app behaves offline
/// and lives on downloads. If the server's LAN address changed (new IP from
/// the router), it's found again on the same subnet.
@MainActor
final class NetworkMonitor: ObservableObject {
    @Published private(set) var hasNetwork = true
    @Published private(set) var serverReachable = true
    @Published private(set) var checking = false
    /// Mobile data, a hotspot or Low Data Mode: no big automatic downloads,
    /// and streaming uses the mobile-data quality.
    @Published private(set) var isExpensive = false

    var isOnline: Bool { hasNetwork && serverReachable }

    /// Called when the server was found at a new address.
    var onServerMoved: ((URL) -> Void)?

    private let monitor = NWPathMonitor()
    private var onWifi = false
    private var searchedThisNetwork = false
    private var checkTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let expensive = path.isExpensive || path.isConstrained
            Task { @MainActor in
                guard let self else { return }
                self.hasNetwork = ok
                if self.isExpensive != expensive { self.isExpensive = expensive }
                self.onWifi = wifi
                self.searchedThisNetwork = false
                self.check()
            }
        }
        monitor.start(queue: DispatchQueue(label: "lotta.network"))
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    /// Re-checks the server now (network change, app foregrounded, after login…).
    func check() {
        checkTask?.cancel()
        checkTask = Task { await runCheck() }
    }

    private func runCheck() async {
        guard hasNetwork, let base = ClientBox.shared.client?.creds.serverURL else {
            return setReachable(false)
        }
        checking = true
        defer { checking = false }
        // Over a Tailscale relay a single probe can take seconds or drop: one
        // failure must not flip the whole app to offline. Try up to 3 times
        // with a generous timeout before giving up.
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(3)) }
            guard !Task.isCancelled else { return }
            if await ServerProbe.matches(base, timeout: 10) { return setReachable(true) }
        }
        guard !Task.isCancelled else { return }
        // Only look around once per network, and only on Wi-Fi/LAN.
        if onWifi && !searchedThisNetwork {
            searchedThisNetwork = true
            if let found = await ServerProbe.find(movedFrom: base), !Task.isCancelled {
                onServerMoved?(found)
                return setReachable(true)
            }
        }
        guard !Task.isCancelled else { return }
        setReachable(false)
    }

    private func setReachable(_ ok: Bool) {
        if serverReachable != ok { serverReachable = ok }
        retryTask?.cancel()
        guard !ok, hasNetwork else { return }
        // Server off: look again every 30 s (cheap: one request).
        retryTask = Task {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            check()
        }
    }
}

/// Talks to /System/Info/Public (no login needed) to tell whether an address
/// is *our* server — matched by its server id, so another Jellyfin on some
/// other network is never mistaken for it.
enum ServerProbe {
    private struct Info: Decodable {
        let Id: String
        let LocalAddress: String?
    }

    private static let idKey = "lotta.server.id"
    private static let addressesKey = "lotta.server.addresses"

    static var serverId: String? {
        get { UserDefaults.standard.string(forKey: idKey) }
        set { UserDefaults.standard.set(newValue, forKey: idKey) }
    }

    /// Addresses where the server has answered before (plus the one it reports).
    static var knownAddresses: [URL] {
        get { (UserDefaults.standard.stringArray(forKey: addressesKey) ?? []).compactMap(URL.init(string:)) }
        set { UserDefaults.standard.set(Array(newValue.map(\.absoluteString).prefix(8)), forKey: addressesKey) }
    }

    static func forget() {
        UserDefaults.standard.removeObject(forKey: idKey)
        UserDefaults.standard.removeObject(forKey: addressesKey)
    }

    private static func session(timeout: TimeInterval) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 1
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }

    private static func info(_ base: URL, session: URLSession) async -> Info? {
        guard let (data, resp) = try? await session.data(from: base.appendingPathComponent("System/Info/Public")),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Info.self, from: data)
    }

    /// Whether `base` answers as our server. Remembers the server id the first
    /// time and every address that worked.
    static func matches(_ base: URL, timeout: TimeInterval = 4) async -> Bool {
        let s = session(timeout: timeout)
        defer { s.finishTasksAndInvalidate() }
        guard let i = await info(base, session: s) else { return false }
        if let id = serverId, id != i.Id { return false }
        serverId = i.Id
        var known = knownAddresses.filter { $0 != base }
        known.insert(base, at: 0)
        if let local = i.LocalAddress.flatMap(URL.init(string:)), !known.contains(local) { known.append(local) }
        knownAddresses = known
        return true
    }

    /// Looks for the server after its address stopped answering: first the
    /// addresses it used before, then — if it was on this same home subnet —
    /// every host of that subnet on the same port (the router gave it a new IP).
    static func find(movedFrom old: URL) async -> URL? {
        guard serverId != nil else { return nil } // can't verify without the id
        for url in knownAddresses where url != old {
            if await matches(url, timeout: 2) { return url }
        }
        guard let host = old.host, let oldIP = IPv4(host), oldIP.isPrivate,
              let mine = IPv4.wifiAddress(), mine.subnet24 == oldIP.subnet24 else { return nil }

        let scheme = old.scheme ?? "http"
        let port = old.port.map { ":\($0)" } ?? ""
        let path = old.path == "/" ? "" : old.path
        let candidates = (1...254).filter { $0 != mine.last && $0 != oldIP.last }.compactMap {
            URL(string: "\(scheme)://\(mine.subnet24).\($0)\(port)\(path)")
        }
        let s = session(timeout: 1.2)
        defer { s.invalidateAndCancel() }
        let id = serverId
        return await withTaskGroup(of: URL?.self) { group in
            var next = 0
            func add() {
                guard next < candidates.count else { return }
                let url = candidates[next]; next += 1
                group.addTask { await info(url, session: s)?.Id == id ? url : nil }
            }
            for _ in 0..<32 { add() }
            while let result = await group.next() {
                if let url = result {
                    group.cancelAll()
                    _ = await matches(url) // remember it
                    return url
                }
                add()
            }
            return nil
        }
    }
}

/// Minimal IPv4 helper for the subnet search.
struct IPv4 {
    let octets: [UInt8]

    init?(_ s: String) {
        let parts = s.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return nil }
        octets = parts
    }

    var subnet24: String { octets.prefix(3).map(String.init).joined(separator: ".") }
    var last: Int { Int(octets[3]) }
    var isPrivate: Bool {
        octets[0] == 10 || (octets[0] == 192 && octets[1] == 168) || (octets[0] == 172 && (16...31).contains(octets[1]))
    }

    /// The phone's Wi-Fi IPv4 address (interface en0).
    static func wifiAddress() -> IPv4? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return IPv4(String(cString: host))
        }
        return nil
    }
}

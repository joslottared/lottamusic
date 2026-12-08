import Combine
import Foundation

enum AutoDownloadSettings {
    static let enabledKey = "lotta.auto.enabled"
    static let wifiOnlyKey = "lotta.auto.wifiOnly"
    static let limitKey = "lotta.auto.limitGB"
    static let playlistsKey = "lotta.auto.playlists"
    static let favoritesKey = "lotta.auto.favorites"

    private static func bool(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }

    /// Download what you listen to most.
    static var enabled: Bool { bool(enabledKey, true) }
    static var wifiOnly: Bool { bool(wifiOnlyKey, true) }
    /// Keep downloaded playlists in step with the server through the day.
    static var keepPlaylistsFresh: Bool { bool(playlistsKey, true) }
    /// Favorite songs always go first.
    static var favorites: Bool { bool(favoritesKey, true) }
    /// Space for automatic downloads, in GB.
    static var limitGB: Int {
        let v = UserDefaults.standard.integer(forKey: limitKey)
        return v > 0 ? v : 5
    }
    static let limits = [1, 2, 5, 10, 20, 50]
    static let dismissedKey = "lotta.auto.dismissed"
}

/// Keeps the songs you listen to most on the phone, within a space limit,
/// without you having to download them; and keeps downloaded playlists up
/// to date. Runs when the app opens, after plays, and when the connection
/// comes back.
@MainActor
final class AutoDownloader: ObservableObject {
    @Published private(set) var lastSummary: String?
    @Published private(set) var running = false

    weak var downloads: DownloadManager?
    weak var network: NetworkMonitor?
    private var lastRun: Date?
    private var lastPlaylistSync: Date?
    private var scheduled: Task<Void, Never>?
    /// The server's play counts, fetched at most every few hours.
    private var serverTop: (date: Date, entries: [(item: BaseItem, plays: Int)])?

    /// You deleted an automatic download: don't bring it back.
    func dismiss(_ id: String) {
        var ids = UserDefaults.standard.stringArray(forKey: AutoDownloadSettings.dismissedKey) ?? []
        ids.append(id)
        UserDefaults.standard.set(Array(ids.suffix(500)), forKey: AutoDownloadSettings.dismissedKey)
        downloads?.delete([id])
    }

    /// Runs soon (debounced): after a play, a settings change…
    func schedule(after seconds: Double = 8) {
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.run(force: true)
        }
    }

    /// `force`: skip the 20-minute throttle (settings changed, "Actualizar ahora").
    func run(force: Bool = false) async {
        guard !running, let downloads, let network, ClientBox.shared.client != nil else { return }
        if !force, let lastRun, Date().timeIntervalSince(lastRun) < 20 * 60 { return }
        running = true
        defer { running = false }
        lastRun = Date()

        let canDownload = network.isOnline && (!AutoDownloadSettings.wifiOnly || !network.isExpensive)

        if AutoDownloadSettings.keepPlaylistsFresh, network.isOnline {
            await syncPlaylists(downloads)
        }

        guard AutoDownloadSettings.enabled else {
            // Turned off: give the space back.
            let ids = Array(downloads.autoIds)
            if !ids.isEmpty {
                downloads.delete(ids)
                lastSummary = "Se quitaron \(ids.count) descargas automáticas"
            }
            return
        }

        if network.isOnline { await refreshServerTop() }
        let wanted = rankedCandidates(downloads)
        let budget = Int64(AutoDownloadSettings.limitGB) * 1_000_000_000

        var keep: [BaseItem] = []
        var used: Int64 = 0
        for t in wanted.prefix(400) {
            let size = downloads.bytes(of: t.id) ?? Self.estimatedBytes(t)
            if used + size > budget { continue }
            used += size
            keep.append(t)
        }
        let keepIds = Set(keep.map(\.id))
        let playing = AppModel.shared.player.current?.id
        let drop = downloads.autoIds.filter { !keepIds.contains($0) && $0 != playing }
        if !drop.isEmpty { downloads.delete(Array(drop)) }

        let missing = keep.filter { !downloads.isDownloaded($0.id) && downloads.pending[$0.id] == nil }
        if canDownload, !missing.isEmpty { downloads.autoDownload(missing) }

        var parts: [String] = []
        let have = keep.count - missing.count
        parts.append("\(have) canciones listas sin conexión")
        if !missing.isEmpty {
            parts.append(canDownload ? "\(missing.count) descargando" : "\(missing.count) esperan Wi‑Fi")
        }
        if !drop.isEmpty { parts.append("\(drop.count) quitadas") }
        lastSummary = parts.joined(separator: " · ")
    }

    /// Songs worth having offline, best first: your recent plays in Lotta
    /// (recent ones weigh more) plus the server's all-time play counts.
    private func rankedCandidates(_ downloads: DownloadManager) -> [BaseItem] {
        let history = PlayHistory.shared
        let now = Date()
        var score: [String: Double] = [:]
        var plays: [String: Int] = [:]
        var items: [String: BaseItem] = [:]
        let since = now.addingTimeInterval(-90 * 86400)
        for e in history.events(in: DateInterval(start: since, end: now.addingTimeInterval(60))) {
            let ageDays = now.timeIntervalSince(e.at) / 86400
            score[e.id, default: 0] += exp(-ageDays / 30)
            plays[e.id, default: 0] += 1
            if items[e.id] == nil { items[e.id] = history.item(e.id) }
        }
        // One listen isn't a favorite yet.
        for (id, n) in plays where n < 2 { score[id] = nil }

        for (item, n) in serverTop?.entries ?? [] where n >= 3 {
            score[item.id, default: 0] += Double(n) * 0.15
            if items[item.id] == nil { items[item.id] = item }
        }

        // Favorite songs come before anything else.
        if AutoDownloadSettings.favorites {
            for t in AppModel.shared.favorites.tracks {
                score[t.id, default: 0] += 1000
                items[t.id] = items[t.id] ?? t
            }
        }

        // Tracks you downloaded yourself are already on the phone.
        let explicit = Set(downloads.downloaded.keys).subtracting(downloads.autoIds)
        let dismissed = Set(UserDefaults.standard.stringArray(forKey: AutoDownloadSettings.dismissedKey) ?? [])
        return score
            .filter { !explicit.contains($0.key) && !dismissed.contains($0.key) && items[$0.key] != nil }
            .sorted { $0.value > $1.value }
            .compactMap { items[$0.key] }
    }

    private func refreshServerTop() async {
        if let serverTop, Date().timeIntervalSince(serverTop.date) < 6 * 3600 { return }
        guard let client = ClientBox.shared.client,
              let top = try? await client.mostPlayed(limit: 200) else { return }
        serverTop = (Date(), top)
    }

    /// Downloaded playlists pick up songs added on the server (every 3 h at most).
    private func syncPlaylists(_ downloads: DownloadManager) async {
        if let lastPlaylistSync, Date().timeIntervalSince(lastPlaylistSync) < 3 * 3600 { return }
        guard let client = ClientBox.shared.client else { return }
        lastPlaylistSync = Date()
        for p in downloads.downloadedPlaylists {
            guard let tracks = try? await client.tracks(playlistId: p.id) else { continue }
            downloads.syncPlaylist(p, tracks: tracks)
        }
    }

    /// Rough file size before downloading, from the duration and quality.
    static func estimatedBytes(_ t: BaseItem) -> Int64 {
        let seconds = t.duration ?? 240
        let bitsPerSecond: Double = switch AppSettings.downloadQuality {
        case .original: 900_000 // Typical FLAC; MP3/AAC files are smaller.
        case .high: 320_000
        case .saver: 192_000
        }
        return Int64(seconds * bitsPerSecond / 8)
    }
}

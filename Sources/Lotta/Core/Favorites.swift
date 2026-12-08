import Combine
import Foundation

/// Your favorites (♥) — the same ones Jellyfin and its other apps show.
/// Saved on the phone so they work offline; changes made without
/// connection are sent when the server is back.
@MainActor
final class FavoritesStore: ObservableObject {
    @Published private(set) var ids: Set<String> = []
    /// Metadata of each favorite, to list them offline.
    @Published private(set) var items: [String: BaseItem] = [:]
    @Published private(set) var syncing = false
    /// Changes not on the server yet (id → favorite or not).
    private var pending: [String: Bool] = [:]
    private var lastSync: Date?

    /// A favorite was added or removed (automatic downloads follow).
    var onChange: () -> Void = {}

    private struct Saved: Codable {
        var items: [BaseItem]
        var pending: [String: Bool]
    }
    private static let fileName = "favorites.json"

    init() {
        if let s = Storage.readJSON(Saved.self, Self.fileName) {
            items = Dictionary(s.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            ids = Set(items.keys)
            pending = s.pending
        }
    }

    private func save() {
        Storage.writeJSON(Saved(items: Array(items.values), pending: pending), Self.fileName)
    }

    func reset() {
        ids = []
        items = [:]
        pending = [:]
        lastSync = nil
        Storage.remove(Self.fileName)
    }

    func isFavorite(_ id: String) -> Bool { ids.contains(id) }

    var tracks: [BaseItem] { sorted(items.values.filter(\.isTrack)) }
    var albums: [BaseItem] { sorted(items.values.filter(\.isAlbum)) }
    var artists: [BaseItem] { sorted(items.values.filter(\.isArtist)) }

    private func sorted(_ list: [BaseItem]) -> [BaseItem] {
        list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func toggle(_ item: BaseItem) {
        set(item, !isFavorite(item.id))
    }

    func set(_ item: BaseItem, _ on: Bool) {
        var item = item
        item.playlistItemId = nil
        if on {
            ids.insert(item.id)
            items[item.id] = item
        } else {
            ids.remove(item.id)
            items[item.id] = nil
        }
        pending[item.id] = on
        save()
        onChange()
        Task { await pushPending() }
    }

    /// Sends changes made offline.
    func pushPending() async {
        guard let client = ClientBox.shared.client, !pending.isEmpty else { return }
        for (id, on) in pending {
            do {
                try await client.setFavorite(id, on)
                // Only clear it if it wasn't changed again meanwhile.
                if pending[id] == on { pending[id] = nil }
            } catch JellyfinError.badStatus(404) {
                pending[id] = nil // The item is gone from the server.
            } catch {
                break // Offline: try again later.
            }
        }
        save()
    }

    /// Brings the server's favorites (set in other apps too). `force` skips
    /// the 10-minute throttle.
    func sync(force: Bool = false) async {
        guard let client = ClientBox.shared.client, !syncing else { return }
        if !force, let lastSync, Date().timeIntervalSince(lastSync) < 600 { return }
        syncing = true
        defer { syncing = false }
        await pushPending()
        guard let remote = try? await client.favorites() else { return }
        lastSync = Date()
        var next = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Changes still waiting to be sent win over the server.
        for (id, on) in pending {
            if on { next[id] = next[id] ?? items[id] } else { next[id] = nil }
        }
        let changed = Set(next.keys) != ids
        items = next
        ids = Set(next.keys)
        save()
        if changed { onChange() }
    }
}

/// Mixes: songs that go with a song, album, artist or playlist.
@MainActor
enum Mixes {
    /// Plays a mix made from `seed`. Online the server picks the songs;
    /// offline, from your downloads (same artist first).
    static func play(from seed: BaseItem) async {
        let player = AppModel.shared.player
        let downloads = AppModel.shared.downloads
        var list: [BaseItem] = []
        if AppModel.shared.network.isOnline, let client = ClientBox.shared.client {
            list = (try? await client.instantMix(itemId: seed.id)) ?? []
        }
        if list.isEmpty {
            let all = downloads.allTracks
            let artists = Set(seed.isArtist ? [seed.title] : (seed.artists ?? []) + [seed.albumArtist].compactMap { $0 })
            let genres = Set(seed.genres ?? [])
            let close = all.filter { t in
                t.id != seed.id && (!artists.isDisjoint(with: (t.artists ?? []) + [t.albumArtist].compactMap { $0 })
                    || !genres.isDisjoint(with: t.genres ?? []))
            }
            let closeIds = Set(close.map(\.id))
            list = close.shuffled() + all.filter { !closeIds.contains($0.id) && $0.id != seed.id }.shuffled()
            list = Array(list.prefix(100))
        }
        // A song's mix starts with that song.
        if seed.isTrack {
            list.removeAll { $0.id == seed.id }
            list.insert(seed, at: 0)
        }
        guard list.count > (seed.isTrack ? 1 : 0) else {
            player.errorMessage = "No se pudo crear el mix."
            return
        }
        player.play(list)
    }
}

import CoreImage
import Foundation
import UIKit

enum ArtworkSize {
    static let small = 300
    static let large = 900
}

/// Disk-backed artwork cache. Images are stored permanently so the library
/// keeps its covers offline.
actor ArtworkCache {
    static let shared = ArtworkCache()

    private let memory = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    init() { memory.countLimit = 300 }

    func image(for itemId: String, size: Int) async -> UIImage? {
        if let custom = customImage(itemId, size: size) { return custom }
        let key = "\(itemId)_\(size)"
        if let img = memory.object(forKey: key as NSString) { return img }

        let file = Storage.artwork.appendingPathComponent(key + ".jpg")
        if let data = try? Data(contentsOf: file), let img = UIImage(data: data) {
            memory.setObject(img, forKey: key as NSString)
            return img
        }

        if let task = inFlight[key] { return await task.value }

        guard let client = ClientBox.shared.client else { return anyCached(itemId) }
        let request = client.authorizedRequest(client.imageURL(itemId: itemId, maxWidth: size))
        let task = Task<UIImage?, Never> {
            guard let (data, resp) = try? await URLSession.shared.data(for: request),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let img = UIImage(data: data) else { return nil }
            try? data.write(to: file, options: .atomic)
            return img
        }
        inFlight[key] = task
        let img = await task.value
        inFlight[key] = nil

        if let img {
            memory.setObject(img, forKey: key as NSString)
            return img
        }
        return anyCached(itemId)
    }

    /// Downloads the image to disk if it isn't there yet (no decoding when cached).
    func prefetch(_ itemId: String, size: Int) async {
        let file = Storage.artwork.appendingPathComponent("\(itemId)_\(size).jpg")
        if FileManager.default.fileExists(atPath: file.path) { return }
        _ = await image(for: itemId, size: size)
    }

    /// Offline fallback: any size we have on disk for this item.
    private func anyCached(_ itemId: String) -> UIImage? {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: Storage.artwork.path) else { return nil }
        for f in files where f.hasPrefix(itemId + "_") {
            if let img = UIImage(contentsOfFile: Storage.artwork.appendingPathComponent(f).path) { return img }
        }
        return nil
    }

    // MARK: - Covers you picked

    static let customDir: URL = {
        let url = Storage.root.appendingPathComponent("CustomArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private func customImage(_ itemId: String, size: Int) -> UIImage? {
        let key = "custom_\(itemId)_\(size)" as NSString
        if let img = memory.object(forKey: key) { return img }
        let file = Self.customDir.appendingPathComponent(itemId + ".jpg")
        guard let full = UIImage(contentsOfFile: file.path) else { return nil }
        let side = CGFloat(size)
        let img = full.size.width > side * 1.2
            ? full.preparingThumbnail(of: CGSize(width: side, height: side * full.size.height / full.size.width)) ?? full
            : full
        memory.setObject(img, forKey: key)
        return img
    }

    /// Uses `data` as the cover of these items (on this phone only).
    func setCustom(_ data: Data, for ids: [String]) {
        for id in ids {
            try? data.write(to: Self.customDir.appendingPathComponent(id + ".jpg"), options: .atomic)
        }
        forgetCustom(ids)
    }

    func removeCustom(_ ids: [String]) {
        for id in ids { try? FileManager.default.removeItem(at: Self.customDir.appendingPathComponent(id + ".jpg")) }
        forgetCustom(ids)
    }

    /// Drops the downloaded server copies of an item's cover (it changed there).
    func removeCached(_ itemId: String) {
        for size in [ArtworkSize.small, ArtworkSize.large] {
            memory.removeObject(forKey: "\(itemId)_\(size)" as NSString)
            try? FileManager.default.removeItem(at: Storage.artwork.appendingPathComponent("\(itemId)_\(size).jpg"))
        }
    }

    private func forgetCustom(_ ids: [String]) {
        for id in ids {
            for size in [ArtworkSize.small, ArtworkSize.large] {
                memory.removeObject(forKey: "custom_\(id)_\(size)" as NSString)
            }
        }
    }

    func clearAll() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: Storage.artwork)
        try? FileManager.default.createDirectory(at: Storage.artwork, withIntermediateDirectories: true)
    }
}

actor LyricsStore {
    static let shared = LyricsStore()

    private struct Cached: Codable {
        var lyrics: Lyrics?
        var fetched: Date
        /// 3 = server + LRCLIB (with cleaned-up names) + NetEase.
        /// 4 = word-by-word timings kept. Older answers are re-checked (found
        /// lyrics too, once, to pick up word timings; kept if that finds nothing).
        /// 5 = (was: word-by-word version from NetEase; NetEase since removed).
        var v: Int? = nil
    }

    private static let version = 5
    private var memory: [String: Cached] = [:]

    /// Server first, then LRCLIB (if enabled). Cached on disk for offline use.
    func lyrics(for item: BaseItem) async -> Lyrics? {
        let itemId = item.id
        if let c = memory[itemId], isFresh(c) { return c.lyrics }

        let file = Storage.lyrics.appendingPathComponent(itemId + ".json")
        let onDisk = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Cached.self, from: $0) }
        if let onDisk, isFresh(onDisk) {
            memory[itemId] = onDisk
            return onDisk.lyrics
        }

        var found: Lyrics?
        var answered = false // someone gave a definite answer (lyrics or "none")
        if let client = ClientBox.shared.client {
            do {
                found = try await client.lyrics(itemId: itemId)
                answered = true
            } catch {}
        }
        if found == nil, AppSettings.lrclibEnabled {
            do {
                found = try await LRCLib.lyrics(for: item)
                answered = true
            } catch {}
        }
        guard answered else { return onDisk?.lyrics } // offline / unreachable
        // Re-check found nothing new: keep the old lyrics (unless from NetEase, no longer used).
        if found == nil, let old = onDisk?.lyrics, old.source != "NetEase" { found = old }

        let c = Cached(lyrics: found, fetched: Date(), v: Self.version)
        memory[itemId] = c
        if let data = try? JSONEncoder().encode(c) { try? data.write(to: file, options: .atomic) }
        return found
    }

    /// "No lyrics" answers are re-checked after a week; found lyrics are kept.
    private func isFresh(_ c: Cached) -> Bool {
        guard (c.v ?? 1) >= Self.version else { return false }
        // NetEase was removed: look those up again on the server/LRCLIB.
        if let l = c.lyrics { return l.source != "NetEase" }
        return Date().timeIntervalSince(c.fetched) < 7 * 24 * 3600
    }

    /// Drops cached "no lyrics" answers so they're looked up again
    /// (e.g. after turning LRCLIB on).
    func forgetMissing() {
        memory = memory.filter { $0.value.lyrics != nil }
        let dir = Storage.lyrics
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for f in files {
            guard let data = try? Data(contentsOf: f),
                  let c = try? JSONDecoder().decode(Cached.self, from: data), c.lyrics == nil else { continue }
            try? FileManager.default.removeItem(at: f)
        }
    }

    func clearAll() {
        memory = [:]
        try? FileManager.default.removeItem(at: Storage.lyrics)
        try? FileManager.default.createDirectory(at: Storage.lyrics, withIntermediateDirectories: true)
    }
}

// MARK: - Color helpers

extension UIImage {
    var averageColor: UIColor? {
        guard let input = CIImage(image: self) else { return nil }
        let extent = CIVector(cgRect: input.extent)
        guard let filter = CIFilter(name: "CIAreaAverage",
                                    parameters: [kCIInputImageKey: input, kCIInputExtentKey: extent]),
              let output = filter.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = CIContext(options: [.workingColorSpace: NSNull()])
        ctx.render(output, toBitmap: &px, rowBytes: 4,
                   bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        return UIColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255,
                       blue: CGFloat(px[2]) / 255, alpha: 1)
    }
}

extension UIColor {
    func adjusted(brightness range: ClosedRange<CGFloat>, minSaturation: CGFloat = 0) -> UIColor {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let sat = s > 0.08 ? max(s, minSaturation) : s // keep greys grey
        return UIColor(hue: h, saturation: sat,
                       brightness: min(max(b, range.lowerBound), range.upperBound), alpha: 1)
    }

    var luminance: CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}

/// Album covers you picked: shown at once on this phone and uploaded to
/// Jellyfin. Before the first upload the server's own cover is saved, so
/// "Original" can put it back there too.
@MainActor
final class CustomArtwork: ObservableObject {
    static let shared = CustomArtwork()

    enum Status: Equatable { case uploading, uploaded, restored, waiting, notAllowed }

    /// id → where the picture came from (an image URL, or "photos").
    @Published private(set) var sources: [String: String] = [:]
    /// Bumped per item on every change (part of ArtworkView's task id).
    @Published private(set) var stamps: [String: Int] = [:]
    @Published private(set) var status: [String: Status] = [:]
    /// Server work still to do: album id → "upload" / "restore".
    private var pending: [String: String] = [:]
    private var working = Set<String>()

    private static let fileName = "custom-artwork.json"
    private static let pendingFile = "custom-artwork-pending.json"
    private static let backups: URL = {
        let url = Storage.root.appendingPathComponent("OriginalArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private init() {
        sources = Storage.readJSON([String: String].self, Self.fileName) ?? [:]
        pending = Storage.readJSON([String: String].self, Self.pendingFile) ?? [:]
        for id in pending.keys { status[id] = .waiting }
    }

    func stamp(_ id: String?) -> Int { id.flatMap { stamps[$0] } ?? 0 }
    func source(_ id: String?) -> String? { id.flatMap { sources[$0] } }

    /// The album, plus songs that carry their own embedded picture.
    private static func ids(album: BaseItem, tracks: [BaseItem]) -> [String] {
        var ids = [album.id]
        for t in tracks where !ids.contains(t.artworkItemId) { ids.append(t.artworkItemId) }
        return ids
    }

    /// Saves `image` (at most 1200 px) as the album's cover and uploads it.
    func set(_ image: UIImage, source: String, album: BaseItem, tracks: [BaseItem]) async {
        let side: CGFloat = 1200
        let img = max(image.size.width, image.size.height) > side
            ? image.preparingThumbnail(of: CGSize(width: side, height: side * image.size.height / image.size.width)) ?? image
            : image
        guard let data = img.jpegData(compressionQuality: 0.9) else { return }
        let ids = Self.ids(album: album, tracks: tracks)
        await ArtworkCache.shared.setCustom(data, for: ids)
        for id in ids { sources[id] = source }
        changed(ids)
        pending[album.id] = "upload"
        savePending()
        await process(album.id)
    }

    func reset(album: BaseItem, tracks: [BaseItem]) async {
        let ids = Self.ids(album: album, tracks: tracks)
        await ArtworkCache.shared.removeCustom(ids)
        for id in ids { sources[id] = nil }
        changed(ids)
        if hasBackup(album.id) {
            pending[album.id] = "restore"
        } else {
            pending[album.id] = nil // Never uploaded: nothing to undo on the server.
            status[album.id] = nil
        }
        savePending()
        await process(album.id)
    }

    /// Retries server work left from before (offline, app closed…).
    func processPending() async {
        for id in pending.keys { await process(id) }
    }

    private func process(_ id: String) async {
        guard let action = pending[id], !working.contains(id) else { return }
        guard AppModel.shared.network.isOnline, let client = ClientBox.shared.client else {
            status[id] = .waiting
            return
        }
        working.insert(id)
        status[id] = .uploading
        defer { working.remove(id) }
        do {
            if action == "upload" {
                try await backupOriginal(id, client)
                let data = try Data(contentsOf: ArtworkCache.customDir.appendingPathComponent(id + ".jpg"))
                try await client.uploadPrimaryImage(itemId: id, jpeg: data)
                status[id] = .uploaded
            } else {
                let jpg = Self.backups.appendingPathComponent(id + ".jpg")
                if let data = try? Data(contentsOf: jpg) {
                    try await client.uploadPrimaryImage(itemId: id, jpeg: data)
                } else {
                    try? await client.deletePrimaryImage(itemId: id) // It had no cover.
                }
                removeBackup(id)
                status[id] = .restored
            }
            // Something else may have been picked meanwhile.
            if pending[id] == action { pending[id] = nil }
            await ArtworkCache.shared.removeCached(id)
            changed([id], refreshPlayer: false)
        } catch JellyfinError.badStatus(403), JellyfinError.unauthorized {
            pending[id] = nil
            if action == "restore" { removeBackup(id) }
            status[id] = .notAllowed
        } catch {
            status[id] = .waiting
        }
        savePending()
        // Picked again while this one was uploading.
        if let next = pending[id], next != action { await process(id) }
    }

    private func hasBackup(_ id: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: Self.backups.appendingPathComponent(id + ".jpg").path)
            || fm.fileExists(atPath: Self.backups.appendingPathComponent(id + ".none").path)
    }

    /// Keeps the server's own cover the first time we replace it.
    private func backupOriginal(_ id: String, _ client: JellyfinClient) async throws {
        guard !hasBackup(id) else { return }
        if let data = try await client.primaryImage(itemId: id) {
            try data.write(to: Self.backups.appendingPathComponent(id + ".jpg"), options: .atomic)
        } else {
            try Data().write(to: Self.backups.appendingPathComponent(id + ".none"))
        }
    }

    private func removeBackup(_ id: String) {
        try? FileManager.default.removeItem(at: Self.backups.appendingPathComponent(id + ".jpg"))
        try? FileManager.default.removeItem(at: Self.backups.appendingPathComponent(id + ".none"))
    }

    private func savePending() {
        Storage.writeJSON(pending, Self.pendingFile)
    }

    private func changed(_ ids: [String], refreshPlayer: Bool = true) {
        for id in ids { stamps[id, default: 0] += 1 }
        Storage.writeJSON(sources, Self.fileName)
        if refreshPlayer { AppModel.shared.player.refreshArtwork() }
    }
}

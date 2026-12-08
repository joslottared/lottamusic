import Combine
import Foundation

/// One time a song was listened to (30 s or more, or half of a short song).
struct PlayEvent: Codable, Sendable, Hashable {
    var id: String
    var at: Date
    /// Seconds actually listened (skips and seeks not counted).
    var seconds: Double
}

/// Everything you listen to in Lotta, stored on the phone, one file per
/// month (Storage/History/2026-12.json). Feeds Wrapped and automatic
/// downloads, and counts the plays on the Jellyfin server too (queued
/// while offline).
@MainActor
final class PlayHistory: ObservableObject {
    static let shared = PlayHistory()

    /// Everything: Lotta's own plays plus other apps' (from the server's
    /// Playback Reporting plugin), sorted by date.
    @Published private(set) var events: [PlayEvent] = []
    /// Plays in Lotta.
    private var localEvents: [PlayEvent] = []
    /// Plays in other apps, from the Playback Reporting plugin.
    private var serverEvents: [PlayEvent] = []

    enum ServerStatus: Equatable {
        case unknown, off, syncing, ok(Int), notAdmin, missing, failed
    }
    @Published private(set) var serverStatus: ServerStatus = .unknown
    private var lastServerSync: Date?

    private struct ServerHistory: Codable {
        var events: [PlayEvent]
        /// Last plugin row read (its own date format), to continue from there.
        var cursor: String
    }
    private var serverCursor = ""

    /// Last known metadata of every track in the history.
    private(set) var items: [String: BaseItem] = [:]
    /// Called after a play is recorded (automatic downloads re-check).
    var onRecord: () -> Void = {}

    private static let dir: URL = {
        let url = Storage.root.appendingPathComponent("History", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private static let itemsFile = "items.json"
    private static let inProgressFile = "listening.json"
    private static let reportFile = "report-queue.json"
    private static let serverFile = "other-apps.json"
    static let otherAppsKey = "lotta.history.otherApps"

    static var includeOtherApps: Bool {
        UserDefaults.standard.object(forKey: otherAppsKey) as? Bool ?? true
    }

    /// The song being listened to right now, saved every few seconds so a
    /// play isn't lost if iOS closes the app.
    private struct InProgress: Codable {
        var item: BaseItem
        var startedAt: Date
        var seconds: Double
    }

    private var reportQueue: [PlayEvent] = []
    private var reporting = false

    private init() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: nil)) ?? []
        var all: [PlayEvent] = []
        for f in files where f.lastPathComponent.range(of: #"^\d{4}-\d{2}\.json$"#, options: .regularExpression) != nil {
            if let data = try? Data(contentsOf: f), let e = try? JSONDecoder.history.decode([PlayEvent].self, from: data) {
                all += e
            }
        }
        localEvents = all.sorted { $0.at < $1.at }
        if let server = read(ServerHistory.self, Self.serverFile) {
            serverEvents = server.events
            serverCursor = server.cursor
        }
        items = read([String: BaseItem].self, Self.itemsFile) ?? [:]
        merge()
        reportQueue = read([PlayEvent].self, Self.reportFile) ?? []
        // A song that was playing when the app was closed.
        if let p = read(InProgress.self, Self.inProgressFile) {
            remove(Self.inProgressFile)
            commit(p.item, seconds: p.seconds, startedAt: p.startedAt)
        }
    }

    // MARK: - Recording (called by the Player)

    static func counts(seconds: Double, duration: Double?) -> Bool {
        if seconds >= 30 { return true }
        if let d = duration, d > 0, d < 60 { return seconds >= d * 0.5 }
        return false
    }

    func saveInProgress(_ item: BaseItem, seconds: Double, startedAt: Date) {
        write(InProgress(item: item, startedAt: startedAt, seconds: seconds), Self.inProgressFile)
    }

    /// The listening session of a song ended (next song, stop, repeat…).
    /// `reportedLive`: the server already heard about this play through
    /// Sessions/Playing, so it isn't counted again.
    func commit(_ item: BaseItem, seconds: Double, startedAt: Date, reportedLive: Bool = false) {
        remove(Self.inProgressFile)
        guard Self.counts(seconds: seconds, duration: item.duration) else { return }
        let event = PlayEvent(id: item.id, at: startedAt, seconds: seconds.rounded())
        // Keep events sorted by date (queries rely on it).
        let at = localEvents.lastIndex { $0.at <= startedAt }.map { $0 + 1 } ?? 0
        localEvents.insert(event, at: at)
        merge()
        var snapshot = item
        snapshot.playlistItemId = nil
        if items[item.id] != snapshot {
            items[item.id] = snapshot
            write(items, Self.itemsFile)
        }
        saveMonth(of: startedAt)
        if AppSettings.reportPlays && !reportedLive {
            reportQueue.append(event)
            write(reportQueue, Self.reportFile)
            reportPending()
        }
        onRecord()
    }

    func clearAll() {
        localEvents = []
        serverEvents = []
        events = []
        items = [:]
        reportQueue = []
        try? FileManager.default.removeItem(at: Self.dir)
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        // Other apps' older plays stay out too.
        serverCursor = Self.pluginDateFormatter.string(from: Date())
        write(ServerHistory(events: [], cursor: serverCursor), Self.serverFile)
    }

    private func merge() {
        events = serverEvents.isEmpty ? localEvents : (localEvents + serverEvents).sorted { $0.at < $1.at }
    }

    // MARK: - Other apps (Playback Reporting plugin)

    /// The plugin stores server-local times; the server is at home, in the
    /// phone's time zone.
    private static let pluginDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// "2026-12-04 21:15:03.1234567" (server local time), or with a time
    /// zone suffix ("Z", "+01:00", "-0600") when the plugin wrote one.
    static func pluginDate(_ raw: String) -> Date? {
        let text = raw.replacingOccurrences(of: "T", with: " ")
        guard text.count >= 19, let base = pluginDateFormatter.date(from: String(text.prefix(19))) else { return nil }
        let tail = text.dropFirst(19).drop { $0 == "." || $0.isNumber }
        guard let sign = tail.first else { return base }
        if sign == "Z" || sign == "z" {
            // Written in UTC: undo the local reading.
            return base.addingTimeInterval(TimeInterval(TimeZone.current.secondsFromGMT(for: base)))
        }
        guard sign == "+" || sign == "-" else { return base }
        let digits = tail.dropFirst().filter(\.isNumber)
        guard digits.count >= 2 else { return base }
        let h = Int(digits.prefix(2)) ?? 0, m = Int(digits.dropFirst(2).prefix(2)) ?? 0
        let offset = TimeInterval((h * 60 + m) * 60) * (sign == "-" ? -1 : 1)
        return base.addingTimeInterval(TimeInterval(TimeZone.current.secondsFromGMT(for: base)) - offset)
    }

    /// Brings in plays from other apps (Finamp, Jellyfin web…) that the
    /// server's Playback Reporting plugin logged. At most once an hour.
    func syncOtherApps(force: Bool = false) async {
        guard Self.includeOtherApps else {
            if !serverEvents.isEmpty {
                serverEvents = []
                merge()
            }
            serverStatus = .off
            return
        }
        guard serverStatus != .syncing, let client = ClientBox.shared.client else { return }
        if !force, let lastServerSync, Date().timeIntervalSince(lastServerSync) < 3600 { return }
        lastServerSync = Date()
        serverStatus = .syncing
        do {
            var added: [PlayEvent] = []
            var cursor = serverCursor
            var rows: [JellyfinClient.ReportedPlay]
            repeat {
                rows = try await client.pluginPlays(since: cursor)
                guard let last = rows.last else { break }
                cursor = last.rawDate
                // Metadata for tracks we haven't seen.
                let unknown = Array(Set(rows.map(\.itemId)).filter { items[$0] == nil })
                if !unknown.isEmpty, let found = try? await client.tracks(ids: unknown) {
                    for t in found { items[t.id] = t }
                }
                for r in rows {
                    guard let item = items[r.itemId],
                          Self.counts(seconds: r.seconds, duration: item.duration),
                          let date = Self.pluginDate(r.rawDate)
                    else { continue }
                    added.append(PlayEvent(id: r.itemId, at: date, seconds: r.seconds))
                }
            } while rows.count >= 5000
            serverCursor = cursor
            if !added.isEmpty {
                serverEvents += added
                serverEvents.sort { $0.at < $1.at }
                write(items, Self.itemsFile)
                merge()
                onRecord()
            }
            write(ServerHistory(events: serverEvents, cursor: serverCursor), Self.serverFile)
            serverStatus = .ok(serverEvents.count)
        } catch JellyfinClient.PluginError.notAdmin {
            serverStatus = .notAdmin
        } catch JellyfinClient.PluginError.missing {
            serverStatus = .missing
        } catch {
            serverStatus = .failed
            lastServerSync = nil // Try again next time.
        }
    }

    // MARK: - Server play counts

    /// Sends queued plays to Jellyfin; whatever fails stays for next time.
    func reportPending() {
        guard !reporting, !reportQueue.isEmpty, let client = ClientBox.shared.client else { return }
        guard AppSettings.reportPlays else {
            reportQueue = []
            remove(Self.reportFile)
            return
        }
        reporting = true
        let batch = reportQueue
        Task {
            var sent = Set<PlayEvent>()
            for e in batch {
                do {
                    try await client.markPlayed(itemId: e.id, at: e.at)
                    sent.insert(e)
                } catch JellyfinError.badStatus(let code) where code == 404 || code == 400 {
                    sent.insert(e) // Track gone from the server: drop it.
                } catch {
                    break // Offline / server down: retry later.
                }
            }
            reportQueue.removeAll { sent.contains($0) }
            write(reportQueue, Self.reportFile)
            reporting = false
        }
    }

    // MARK: - Queries

    func events(in range: DateInterval) -> [PlayEvent] {
        // Events are sorted by date: binary search the start.
        var lo = 0, hi = events.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if events[mid].at < range.start { lo = mid + 1 } else { hi = mid }
        }
        var out: [PlayEvent] = []
        var i = lo
        while i < events.count, events[i].at < range.end {
            out.append(events[i])
            i += 1
        }
        return out
    }

    func item(_ id: String) -> BaseItem? { items[id] }

    // MARK: - Files

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM"
        return f
    }()

    private func saveMonth(of date: Date) {
        let cal = Calendar.current
        guard let month = cal.dateInterval(of: .month, for: date) else { return }
        let monthEvents = localEvents.filter { month.contains($0.at) && $0.at < month.end }
        write(monthEvents, Self.monthFormatter.string(from: date) + ".json")
    }

    private func write<T: Encodable>(_ value: T, _ name: String) {
        guard let data = try? JSONEncoder.history.encode(value) else { return }
        try? data.write(to: Self.dir.appendingPathComponent(name), options: .atomic)
    }

    private func read<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let data = try? Data(contentsOf: Self.dir.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder.history.decode(T.self, from: data)
    }

    private func remove(_ name: String) {
        try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(name))
    }
}

private extension JSONEncoder {
    static let history: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()
}

private extension JSONDecoder {
    static let history: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()
}

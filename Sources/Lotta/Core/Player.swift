import AVFoundation
import Combine
import MediaPlayer
import UIKit

enum RepeatMode: String, Codable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }
}

/// Data written to the shared App Group for the Lock Screen widget.
struct WidgetTrackData: Codable {
    var id: String
    var title: String
    var artist: String
    var artworkItemId: String
    var isPlaying: Bool
    var progress: Double
    var currentTime: TimeInterval
    var duration: TimeInterval
}

struct WidgetData: Codable {
    var currentTrack: WidgetTrackData?
    var lastUpdate: Date
}

@MainActor
final class Player: ObservableObject {
    @Published private(set) var queue: [BaseItem] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var repeatMode: RepeatMode = .off {
        didSet { disarmGapless() }
    }
    @Published var errorMessage: String?
    @Published private(set) var isShuffled = false
    /// Queue order before shuffling, to restore it when shuffle is turned off.
    private var unshuffledQueue: [BaseItem]?
    private var itemStatusObservation: NSKeyValueObservation?

    var current: BaseItem? { queue.indices.contains(index) ? queue[index] : nil }
    var upNext: ArraySlice<BaseItem> { queue.indices.contains(index) ? queue[(index + 1)...] : [] }

    weak var downloads: DownloadManager?
    var isOnline: () -> Bool = { true }
    /// Mobile data / Low Data Mode: stream at the mobile-data quality.
    var isExpensiveNetwork: () -> Bool = { false }
    /// A stream failed: the server may have gone away.
    var onStreamFailure: () -> Void = {}

    /// The player of the current track.
    private var player = AVPlayer()
    /// Automix: the incoming track before the swap, the outgoing one after.
    private var spare = AVPlayer()
    private var timeObserver: Any?
    private weak var observedPlayer: AVPlayer?
    private var statusObservation: NSKeyValueObservation?

    // MARK: Automix
    private enum MixStage { case loading, running, settling(since: Date) }
    private struct MixState {
        var plan: MixPlan
        var item: AVPlayerItem
        var stage: MixStage = .loading
        var swapped = false
        /// Normalization volume of the outgoing / incoming track.
        var gainA: Float = 1
        var gainB: Float = 1
    }
    /// Plan for the current → next transition, keyed by "fromId>toId".
    private var mixPlan: (key: String, plan: MixPlan?)?
    private var mix: MixState?
    private var mixItemObservation: NSKeyValueObservation?
    private var mixDriver: Task<Void, Never>?
    private var nowArtwork: (id: String, artwork: MPMediaItemArtwork)?

    // MARK: Streaming
    /// The next track, already loading on `spare` (paused), so it starts
    /// right away instead of buffering after the current one ends.
    private var preloaded: (id: String, item: AVPlayerItem)?
    /// The preloaded next track is scheduled to start on `spare` at the exact
    /// moment the current one ends (no gap between songs).
    private var gaplessArmed = false
    /// The server's HLS failed once: stream transcodes as progressive MP3.
    private var hlsFailed = false
    /// Track that already got its automatic retry after a stream error.
    private var retriedId: String?
    /// A stream failed while playing: retry when the connection is back.
    private var failedWhilePlaying = false

    // MARK: Listening history
    private struct Listening {
        var item: BaseItem
        var startedAt: Date
        var seconds: Double = 0
        var lastTime: TimeInterval
        var lastSaved: Double = 0
        // Server session (Sessions/Playing).
        var sessionId = UUID().uuidString
        var transcoding = false
        var started = false
        var paused = false
        var lastProgress: Double = 0
    }
    private var listening: Listening?
    /// Play sessions the server accepted (so the play isn't counted twice).
    private var acceptedSessions = Set<String>()

    // MARK: Resume where we left off
    private struct SavedState: Codable {
        var queue: [BaseItem]
        var index: Int
        var time: TimeInterval
        var repeatMode: RepeatMode
    }
    private static let stateFile = "player.json"
    /// Position to restore when the restored track is first loaded.
    private var pendingResume: (id: String, time: TimeInterval)?
    private var lastSavedTime: TimeInterval = 0

    init() {
        if let saved = Storage.readJSON(SavedState.self, Self.stateFile),
           saved.queue.indices.contains(saved.index) {
            queue = saved.queue
            index = saved.index
            repeatMode = saved.repeatMode
            currentTime = saved.time
            lastSavedTime = saved.time
            duration = saved.queue[saved.index].duration ?? 0
            pendingResume = (saved.queue[saved.index].id, saved.time)
        }

        attachObservers()

        let nc = NotificationCenter.default
        nc.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let ended = note.object as? AVPlayerItem else { return }
                if let m = self.mix {
                    // The outgoing track of a running mix ended: finish the mix.
                    let outgoing = m.swapped ? self.spare.currentItem : self.player.currentItem
                    if case .running = m.stage, ended === outgoing {
                        self.stepMix(forceEnd: true)
                        return
                    }
                    guard ended === self.player.currentItem else { return }
                    self.abortMix()
                }
                guard ended === self.player.currentItem else { return }
                self.advance(auto: true)
            }
        }
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended,
                  let opts = info[AVAudioSessionInterruptionOptionKey] as? UInt,
                  AVAudioSession.InterruptionOptions(rawValue: opts).contains(.shouldResume) else { return }
            MainActor.assumeIsolated { self?.resume() }
        }

        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.saveState()
                    self?.saveListening()
                }
            }
        }

        setupRemoteCommands()
    }

    /// Time and play/pause observers follow whichever AVPlayer is current.
    private func attachObservers() {
        if let timeObserver, let observedPlayer { observedPlayer.removeTimeObserver(timeObserver) }
        let p = player
        observedPlayer = p
        timeObserver = p.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player === p, p.currentItem != nil else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                // The whole queue goes to disk: not too often (pause/background also save).
                if abs(self.currentTime - self.lastSavedTime) >= 15 { self.saveState() }
                if let d = p.currentItem?.duration.seconds, d.isFinite, d > 0, abs(d - self.duration) > 0.5 {
                    self.duration = d
                    self.updateNowPlaying()
                }
                self.trackListening()
                self.automixTick()
                self.preloadTick()
            }
        }

        statusObservation = p.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            Task { @MainActor in
                guard let self, self.player === p else { return }
                // Paused from outside (call, headphones out…) mid-mix: settle on one track.
                if !playing, self.mix != nil, !self.isNearEnd(p) { self.abortMix() }
                if !playing, !self.isNearEnd(p) { self.disarmGapless() }
                guard self.isPlaying != playing else { return }
                self.isPlaying = playing
                self.updateNowPlaying()
                self.updateWidget()
            }
        }
    }

    private func saveState() {
        lastSavedTime = currentTime
        guard current != nil else { return Storage.remove(Self.stateFile) }
        Storage.writeJSON(SavedState(queue: queue, index: index, time: currentTime, repeatMode: repeatMode),
                          Self.stateFile)
    }

    /// Updates the Lock Screen widget via the shared App Group.
    private func updateWidget() {
        guard let item = current else {
            clearWidget()
            return
        }
        let progress = duration > 0 ? currentTime / duration : 0
        let data = WidgetTrackData(
            id: item.id,
            title: item.title,
            artist: item.trackArtist,
            artworkItemId: item.artworkItemId,
            isPlaying: isPlaying,
            progress: progress,
            currentTime: currentTime,
            duration: duration
        )
        let widgetData = WidgetData(currentTrack: data, lastUpdate: Date())
        if let encoded = try? JSONEncoder().encode(widgetData) {
            UserDefaults(suiteName: "group.com.lottamusic.lotta")?.set(encoded, forKey: "widgetData")
        }
    }

    private func clearWidget() {
        let widgetData = WidgetData(currentTrack: nil, lastUpdate: Date())
        if let encoded = try? JSONEncoder().encode(widgetData) {
            UserDefaults(suiteName: "group.com.lottamusic.lotta")?.set(encoded, forKey: "widgetData")
        }
    }

    // MARK: - Queue

    func isPlayable(_ item: BaseItem) -> Bool {
        downloads?.isDownloaded(item.id) == true || (ClientBox.shared.client != nil && isOnline())
    }

    func play(_ tracks: [BaseItem], startAt: Int = 0, shuffle: Bool = false) {
        var list = tracks.filter(isPlayable)
        guard !list.isEmpty else { return }
        var start = 0
        if shuffle {
            list.shuffle()
        } else if tracks.indices.contains(startAt) {
            let target = tracks[startAt]
            guard isPlayable(target) else { return }
            start = list.firstIndex { $0.id == target.id } ?? 0
        }
        queue = list
        index = start
        isShuffled = shuffle
        unshuffledQueue = shuffle ? tracks.filter(isPlayable) : nil
        load(autoplay: true)
    }

    /// On: shuffles what's left after the current track. Off: puts the
    /// queue back in its original order (keeping tracks added meanwhile).
    func toggleShuffle() {
        guard let item = current else { return }
        cancelPendingMix()
        if isShuffled {
            let original = unshuffledQueue ?? queue
            let inQueue = Set(queue.map(\.id))
            let inOriginal = Set(original.map(\.id))
            let restored = original.filter { inQueue.contains($0.id) } + queue.filter { !inOriginal.contains($0.id) }
            queue = restored
            index = restored.firstIndex { $0.id == item.id } ?? 0
            unshuffledQueue = nil
            isShuffled = false
        } else {
            unshuffledQueue = queue
            queue = Array(queue[...index]) + queue[(index + 1)...].shuffled()
            isShuffled = true
        }
        saveState()
    }

    func jump(to newIndex: Int) {
        guard queue.indices.contains(newIndex) else { return }
        index = newIndex
        load(autoplay: true)
    }

    func playNext(_ item: BaseItem) {
        guard current != nil else { return play([item]) }
        cancelPendingMix()
        queue.insert(item, at: index + 1)
        saveState()
    }

    func addToQueue(_ item: BaseItem) {
        guard current != nil else { return play([item]) }
        if index == queue.count - 1 { disarmGapless() } // Repeat-all was about to wrap around.
        queue.append(item)
        saveState()
    }

    /// Reorders "A continuación" (offsets count from the song after the current one).
    func moveUpNext(from source: IndexSet, to destination: Int) {
        let start = index + 1
        guard start < queue.count else { return }
        cancelPendingMix()
        let rest = Array(queue[start...])
        let moving = source.filter { rest.indices.contains($0) }.map { rest[$0] }
        var remaining = rest.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let insertAt = min(remaining.count, max(0, destination - source.filter { $0 < destination }.count))
        remaining.insert(contentsOf: moving, at: insertAt)
        queue = Array(queue[..<start]) + remaining
        saveState()
    }

    func removeFromQueue(at offset: Int) {
        guard offset != index, queue.indices.contains(offset) else { return }
        cancelPendingMix()
        queue.remove(at: offset)
        if offset < index { index -= 1 }
        saveState()
    }

    func stop() {
        abortMix()
        finishListening()
        dropPreload()
        player.pause()
        player.replaceCurrentItem(with: nil)
        queue = []
        index = 0
        isShuffled = false
        unshuffledQueue = nil
        currentTime = 0
        duration = 0
        pendingResume = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        Storage.remove(Self.stateFile)
        clearWidget()
    }

    // MARK: - Transport

    func togglePlayPause() { isPlaying ? pause() : resume() }

    func resume() {
        guard current != nil else { return }
        if player.currentItem == nil { return load(autoplay: true) }
        activateSession()
        player.play()
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        abortMix()
        disarmGapless()
        player.pause()
        isPlaying = false
        updateNowPlaying()
        saveState()
    }

    func next() { advance(auto: false) }

    func previous() {
        if currentTime > 3 || index == 0 {
            seek(to: 0)
        } else {
            index -= 1
            load(autoplay: true)
        }
    }

    /// Always goes to the previous track (swipe), unlike `previous()` which
    /// first restarts the current one.
    func previousTrack() {
        guard index > 0 else { return seek(to: 0) }
        index -= 1
        load(autoplay: true)
    }

    func seek(to seconds: TimeInterval) {
        let t = max(0, seconds)
        abortMix()
        disarmGapless()
        currentTime = t
        if player.currentItem == nil, let id = current?.id {
            // Restored but not loaded yet: remember where to start.
            pendingResume = (id, t)
        }
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlaying()
    }

    private func advance(auto: Bool) {
        abortMix()
        if auto && repeatMode == .one {
            finishListening()
            seek(to: 0)
            player.play()
            return
        }
        var i = index + 1
        while i < queue.count && !isPlayable(queue[i]) { i += 1 }
        if i < queue.count {
            index = i
            load(autoplay: true)
        } else if repeatMode == .all,
                  let firstPlayable = queue.indices.first(where: { isPlayable(queue[$0]) }) {
            // The network can disappear after the queue was created. Don't
            // wrap to an unavailable first item: load() would fail and call
            // advance() again forever when every item is unavailable.
            index = firstPlayable
            load(autoplay: true)
        } else {
            player.pause()
            seek(to: 0)
            isPlaying = false
        }
    }

    private func makePlayerItem(for item: BaseItem) -> AVPlayerItem? {
        let asset: AVURLAsset
        if let local = downloads?.localURL(for: item.id) {
            asset = AVURLAsset(url: local)
        } else if isOnline(), let client = ClientBox.shared.client {
            let quality = AppSettings.streamQuality(expensiveNetwork: isExpensiveNetwork())
            let url = client.audioURL(itemId: item.id, quality: quality, hls: !hlsFailed)
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": client.authHeaders])
        } else {
            return nil
        }
        let playerItem = AVPlayerItem(asset: asset)
        // Automix stretches tempo; keep the pitch with the best-quality algorithm.
        playerItem.audioTimePitchAlgorithm = .spectral
        return playerItem
    }

    private func load(autoplay: Bool) {
        guard let item = current else { return }
        abortMix()
        if retriedId != item.id { retriedId = nil }
        failedWhilePlaying = false
        // Only the restored track resumes mid-song; anything else starts at 0.
        let resumeAt = pendingResume?.id == item.id ? pendingResume?.time ?? 0 : 0
        // Same song picked up where it was (stream retry): one listening session.
        if listening?.item.id != item.id || resumeAt <= 1 { finishListening() }

        let playerItem: AVPlayerItem
        if let pre = preloaded, pre.id == item.id, pre.item.status != .failed, resumeAt == 0,
           spare.currentItem === pre.item {
            // Already buffered on the spare player: make it the main one.
            preloaded = nil
            gaplessArmed = false
            playerItem = pre.item
            let old = player
            player = spare
            spare = old
            old.pause()
            old.replaceCurrentItem(with: nil)
            old.volume = 1
            player.volume = gain(for: item)
            player.automaticallyWaitsToMinimizeStalling = true
            attachObservers()
        } else {
            dropPreload()
            guard let made = makePlayerItem(for: item) else { return advance(auto: false) }
            playerItem = made
            player.volume = gain(for: item)
            player.replaceCurrentItem(with: playerItem)
        }

        errorMessage = nil
        pendingResume = nil
        itemStatusObservation = observeStatus(of: playerItem, resumeAt: resumeAt, autoplay: autoplay)
        currentTime = resumeAt
        duration = item.duration ?? 0
        if autoplay {
            activateSession()
            // When resuming mid-song, playback starts after the seek lands.
            if resumeAt <= 1 { player.play() }
            isPlaying = true
        }
        updateNowPlaying()
        loadNowPlayingArtwork(for: item)
        saveState()
        updateWidget()
    }

    private func observeStatus(of playerItem: AVPlayerItem, resumeAt: TimeInterval,
                               autoplay: Bool) -> NSKeyValueObservation {
        playerItem.observe(\.status, options: [.new]) { [weak self] it, _ in
            switch it.status {
            case .failed:
                let message = Self.describe(it.error)
                Task { @MainActor in
                    guard let self, self.player.currentItem === it else { return }
                    if self.retryStream() { return }
                    self.failedWhilePlaying = self.isPlaying && self.isStreaming
                    self.errorMessage = message
                    self.isPlaying = false
                    self.onStreamFailure()
                }
            case .readyToPlay where resumeAt > 1:
                Task { @MainActor in
                    guard let self, self.player.currentItem === it else { return }
                    self.player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600),
                                     toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                        Task { @MainActor in
                            if autoplay, self.player.currentItem === it { self.player.play() }
                        }
                    }
                }
            default:
                break
            }
        }
    }

    private nonisolated static func describe(_ error: Error?) -> String {
        let ns = error as NSError?
        let underlying = ns?.userInfo[NSUnderlyingErrorKey] as? NSError
        if ns?.code == -16840 || underlying?.code == -16840 || underlying?.code == -12937 {
            return "El servidor rechazó la reproducción (sin autorización)."
        }
        return "No se pudo reproducir: \(ns?.localizedDescription ?? "error desconocido")"
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        try? session.setActive(true)
    }

    // MARK: - Streaming

    private var isStreaming: Bool {
        guard let id = current?.id else { return false }
        return downloads?.localURL(for: id) == nil
    }

    /// A stream failed: try once more from the same point (as progressive
    /// MP3 if it was HLS, in case the server's HLS is the problem).
    private func retryStream() -> Bool {
        guard let item = current, isStreaming, isOnline(), retriedId != item.id else { return false }
        retriedId = item.id
        hlsFailed = true
        let wasPlaying = isPlaying
        pendingResume = (item.id, currentTime)
        load(autoplay: wasPlaying || currentTime < 1)
        return true
    }

    /// The server is reachable again: a stream that died mid-song carries on.
    func connectionRestored() {
        guard failedWhilePlaying, let item = current, errorMessage != nil else { return }
        failedWhilePlaying = false
        retriedId = nil
        pendingResume = (item.id, currentTime)
        load(autoplay: true)
    }

    /// Near the end of a track, loads the next one on the spare player.
    private func preloadTick() {
        guard mix == nil, isPlaying, duration > 0, let ni = nextIndexForMix() else { return }
        let next = queue[ni]
        guard preloaded?.id != next.id else { return armGapless() }
        let local = downloads?.localURL(for: next.id) != nil
        guard duration - currentTime < (local ? 10 : 40), duration - currentTime > 0.5,
              let item = makePlayerItem(for: next) else { return }
        spare.pause()
        spare.volume = gain(for: next)
        spare.automaticallyWaitsToMinimizeStalling = true
        spare.replaceCurrentItem(with: item)
        preloaded = (next.id, item)
    }

    /// In the last 2 s of a song: schedule the preloaded next one to start
    /// exactly when this one ends, on the same clock, so there's no gap
    /// (live albums, DJ mixes, songs that flow into each other).
    private func armGapless() {
        if gaplessArmed {
            // The current song stalled (buffering): the end time moved.
            if player.timeControlStatus == .waitingToPlayAtSpecifiedRate { disarmGapless() }
            return
        }
        guard let pre = preloaded, spare.currentItem === pre.item, pre.item.status == .readyToPlay,
              pre.item.isPlaybackLikelyToKeepUp,
              // Automix will mix these two instead.
              !(AppSettings.automixEnabled && mixPlan?.plan != nil),
              player.rate > 0, player.timeControlStatus == .playing,
              let item = player.currentItem, let timebase = item.timebase else { return }
        let end = item.duration.seconds
        let now = player.currentTime().seconds
        guard end.isFinite, end > 0, end - now < 2, end - now > 0.25 else { return }
        spare.automaticallyWaitsToMinimizeStalling = false
        let host = CMSyncConvertTime(CMTime(seconds: end, preferredTimescale: 44100),
                                     from: timebase, to: CMClockGetHostTimeClock())
        spare.setRate(1, time: .zero, atHostTime: host)
        gaplessArmed = true
    }

    /// Paused, seeked or the queue changed: the next song must not start on its own.
    private func disarmGapless() {
        guard gaplessArmed else { return }
        gaplessArmed = false
        spare.pause()
        spare.seek(to: .zero)
        spare.automaticallyWaitsToMinimizeStalling = true
    }

    private func dropPreload() {
        gaplessArmed = false
        guard preloaded != nil else { return }
        preloaded = nil
        if mix == nil { spare.replaceCurrentItem(with: nil) }
    }

    // MARK: - Listening history

    /// Every 0.25 s: adds the time actually played to the current song.
    private func trackListening() {
        guard let item = current else { return }
        if listening?.item.id != item.id {
            finishListening()
            listening = Listening(item: item, startedAt: Date(), lastTime: currentTime)
            return
        }
        guard isPlaying, var l = listening else {
            listening?.lastTime = currentTime
            if var l = listening, l.started, !l.paused {
                l.paused = true
                listening = l
                report(.progress, l, paused: true)
            }
            return
        }
        if !l.started {
            l.started = true
            l.transcoding = isStreaming && AppSettings.streamQuality(expensiveNetwork: isExpensiveNetwork()) != .original
            report(.start, l)
        } else if l.paused || l.seconds - l.lastProgress >= 30 {
            l.paused = false
            l.lastProgress = l.seconds
            report(.progress, l)
        }
        let delta = currentTime - l.lastTime
        // Seeks jump; only count normal progress.
        if delta > 0, delta < 1.5 { l.seconds += delta }
        l.lastTime = currentTime
        if l.seconds - l.lastSaved >= 10 {
            l.lastSaved = l.seconds
            PlayHistory.shared.saveInProgress(l.item, seconds: l.seconds, startedAt: l.startedAt)
        }
        listening = l

        // Update widget every ~2 seconds while playing (throttled to avoid excessive writes)
        if Int(currentTime) % 2 == 0 { updateWidget() }
    }

    private func saveListening() {
        guard let l = listening, l.seconds > 0 else { return }
        PlayHistory.shared.saveInProgress(l.item, seconds: l.seconds, startedAt: l.startedAt)
    }

    private func finishListening() {
        guard let l = listening else { return }
        listening = nil
        if l.started { report(.stopped, l) }
        let live = acceptedSessions.remove(l.sessionId) != nil
        PlayHistory.shared.commit(l.item, seconds: l.seconds, startedAt: l.startedAt, reportedLive: live)
    }

    /// Keeps the server's session in step (fire and forget).
    private func report(_ kind: JellyfinClient.PlaybackReport, _ l: Listening, paused: Bool = false) {
        guard AppSettings.reportPlays, isOnline(), let client = ClientBox.shared.client else { return }
        let id = l.item.id, session = l.sessionId, position = l.lastTime, transcoding = l.transcoding
        Task { [weak self] in
            do {
                try await client.report(kind, itemId: id, position: position, isPaused: paused,
                                        playSessionId: session, transcoding: transcoding)
                if kind == .start { self?.acceptedSessions.insert(session) }
            } catch {}
        }
    }

    // MARK: - Automix

    /// Index Automix would play after the current track, or nil for no mix.
    private func nextIndexForMix() -> Int? {
        guard repeatMode != .one, current != nil else { return nil }
        var i = index + 1
        while i < queue.count && !isPlayable(queue[i]) { i += 1 }
        if i < queue.count { return i }
        if repeatMode == .all, index != 0, queue.indices.contains(0), isPlayable(queue[0]) { return 0 }
        return nil
    }

    /// Called every 0.25 s by the time observer.
    private func automixTick() {
        guard AppSettings.automixEnabled, let a = current, let ni = nextIndexForMix() else {
            mixPlan = nil
            return
        }
        let b = queue[ni]
        let key = "\(a.id)>\(b.id)"
        if mixPlan?.key != key {
            mixPlan = (key, nil)
            let durationA = duration > 0 ? duration : a.duration ?? 0
            let urlA = downloads?.localURL(for: a.id), urlB = downloads?.localURL(for: b.id)
            Task { [weak self] in
                let plan = await Self.makePlan(a, urlA, durationA, b, urlB)
                guard let self, self.mixPlan?.key == key else { return }
                self.mixPlan = (key, plan)
            }
            return
        }
        guard mix == nil, !gaplessArmed, isPlaying, let plan = mixPlan?.plan else { return }
        let local = downloads?.localURL(for: b.id) != nil
        let lead = local ? 4.0 : 12.0
        if currentTime >= plan.startA - lead, currentTime < plan.startA - 0.3 {
            prepareMix(plan, nextIndex: ni)
        }
    }

    private nonisolated static func makePlan(_ a: BaseItem, _ urlA: URL?, _ durationA: TimeInterval,
                                             _ b: BaseItem, _ urlB: URL?) async -> MixPlan? {
        // Consecutive tracks of the same album keep the album's own flow.
        if let album = a.albumId, album == b.albumId,
           let ia = a.indexNumber, let ib = b.indexNumber, ib == ia + 1,
           (a.parentIndexNumber ?? 1) == (b.parentIndexNumber ?? 1) {
            return nil
        }
        var aa: TrackAnalysis?, ba: TrackAnalysis?
        if let urlA { aa = await AutomixAnalyzer.shared.analysis(id: a.id, url: urlA) }
        if let urlB { ba = await AutomixAnalyzer.shared.analysis(id: b.id, url: urlB) }
        return Automix.plan(from: a, aa, durationA: durationA, to: b, ba)
    }

    private func prepareMix(_ plan: MixPlan, nextIndex: Int) {
        guard queue.indices.contains(nextIndex), queue[nextIndex].id == plan.toId else { return }
        let item: AVPlayerItem
        if let pre = preloaded, pre.id == plan.toId, pre.item.status != .failed, spare.currentItem === pre.item {
            // Already loading for a plain start: the mix takes it over.
            item = pre.item
            spare.pause()
            spare.volume = 0
            spare.automaticallyWaitsToMinimizeStalling = !plan.beatSync
        } else {
            guard let made = makePlayerItem(for: queue[nextIndex]) else { return }
            item = made
            spare.pause()
            spare.volume = 0
            spare.automaticallyWaitsToMinimizeStalling = !plan.beatSync
            spare.replaceCurrentItem(with: item)
        }
        preloaded = nil
        mix = MixState(plan: plan, item: item, gainA: gain(for: current), gainB: gain(for: queue[nextIndex]))
        mixItemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] it, _ in
            let status = it.status
            Task { @MainActor in
                guard let self, self.mix?.item === it else { return }
                switch status {
                case .readyToPlay: self.incomingReady(it)
                case .failed: self.abortMix()
                default: break
                }
            }
        }
        mixDriver?.cancel()
        mixDriver = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000)
                guard let self, self.mix != nil else { return }
                self.stepMix()
            }
        }
    }

    private func incomingReady(_ item: AVPlayerItem) {
        guard let m = mix, m.item === item, case .loading = m.stage else { return }
        let plan = m.plan
        spare.seek(to: CMTime(seconds: plan.inB, preferredTimescale: 44100),
                   toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, finished, self.mix?.item === item else { return }
                guard plan.beatSync else { return self.startIncoming(item) }
                if self.spare.status == .readyToPlay {
                    self.spare.preroll(atRate: Float(plan.rate)) { _ in
                        Task { @MainActor in self.startIncoming(item) }
                    }
                } else {
                    self.startIncoming(item)
                }
            }
        }
    }

    /// Starts the incoming track so its first beat lands on the outgoing
    /// track's beat at `startA` (or right away for a plain crossfade).
    private func startIncoming(_ item: AVPlayerItem) {
        guard var m = mix, m.item === item, case .loading = m.stage, !m.swapped else { return }
        let plan = m.plan
        let nowA = player.currentTime().seconds
        guard isPlaying, nowA < plan.startA + 1.5 else { return abortMix() }

        if plan.beatSync, let timebase = player.currentItem?.timebase {
            let atA = max(plan.startA, nowA + 0.15)
            let atB = plan.inB + (atA - plan.startA) * plan.rate
            let host = CMSyncConvertTime(CMTime(seconds: atA, preferredTimescale: 44100),
                                         from: timebase, to: CMClockGetHostTimeClock())
            spare.setRate(Float(plan.rate), time: CMTime(seconds: atB, preferredTimescale: 44100),
                          atHostTime: host)
            m.stage = .running
        } else if nowA >= plan.startA - 0.05 {
            spare.rate = Float(plan.rate)
            m.stage = .running
        }
        // Otherwise a plain crossfade waits for its start point (see stepMix).
        mix = m
    }

    /// Runs every 30 ms during a mix: volumes, swap, cleanup, tempo settle.
    private func stepMix(forceEnd: Bool = false) {
        guard var m = mix else { return }
        let outgoing = m.swapped ? spare : player
        let incoming = m.swapped ? player : spare
        let tA = outgoing.currentTime().seconds

        switch m.stage {
        case .loading:
            if forceEnd || tA > m.plan.startA + 1.5 { return abortMix() }
            // Plain crossfade whose item is ready and seeked: start on time.
            if incoming.currentItem?.status == .readyToPlay, !m.plan.beatSync,
               incoming.rate == 0, tA >= m.plan.startA,
               abs(incoming.currentTime().seconds - m.plan.inB) < 0.5 {
                incoming.rate = Float(m.plan.rate)
                m.stage = .running
            }
            mix = m

        case .running:
            var p = (tA - m.plan.startA) / m.plan.length
            if let d = outgoing.currentItem?.duration.seconds, d.isFinite, tA >= d - 0.15 { p = 1 }
            if forceEnd { p = 1 }
            p = max(0, min(1, p))
            // Equal-power crossfade.
            incoming.volume = Float(sin(p * .pi / 2)) * m.gainB
            outgoing.volume = Float(cos(p * .pi / 2)) * m.gainA
            if p >= 0.5, !m.swapped {
                guard swapToIncoming(m) else { return abortMix() }
                m.swapped = true
            }
            if p >= 1 {
                spare.pause()
                spare.replaceCurrentItem(with: nil)
                spare.volume = 1
                spare.automaticallyWaitsToMinimizeStalling = true
                player.volume = m.gainB
                m.stage = .settling(since: Date())
            }
            mix = m

        case .settling(let since):
            // Ease the stretched tempo back to normal over 8 s.
            let k = min(1, Date().timeIntervalSince(since) / 8)
            let rate = m.plan.rate + (1 - m.plan.rate) * k
            if player.rate > 0, abs(Double(player.rate) - rate) > 0.0005 { player.rate = Float(rate) }
            if k >= 1 || abs(m.plan.rate - 1) < 0.0005 { endMix() }
        }
    }

    /// The incoming track becomes the current one (mid-mix).
    private func swapToIncoming(_ m: MixState) -> Bool {
        let after = queue.indices.first { $0 > index && queue[$0].id == m.plan.toId }
        guard let newIndex = after ?? (repeatMode == .all ? queue.firstIndex { $0.id == m.plan.toId } : nil)
        else { return false }
        let outgoing = player
        player = spare
        spare = outgoing
        index = newIndex
        attachObservers()
        mixItemObservation = nil
        itemStatusObservation = observeStatus(of: m.item, resumeAt: 0, autoplay: false)
        errorMessage = nil
        currentTime = max(0, player.currentTime().seconds)
        let d = player.currentItem?.duration.seconds ?? 0
        duration = d.isFinite && d > 0 ? d : current?.duration ?? 0
        isPlaying = true
        updateNowPlaying()
        if let item = current { loadNowPlayingArtwork(for: item) }
        saveState()
        return true
    }

    private func endMix() {
        mixDriver?.cancel()
        mixDriver = nil
        mixItemObservation = nil
        mix = nil
        player.automaticallyWaitsToMinimizeStalling = true
        if player.rate > 0, player.rate != 1 { player.rate = 1 }
        updateNowPlaying()
    }

    /// Stops any mix at once, keeping only the current track.
    private func abortMix() {
        guard mix != nil else { return }
        spare.pause()
        spare.replaceCurrentItem(with: nil)
        spare.volume = 1
        spare.automaticallyWaitsToMinimizeStalling = true
        player.volume = gain(for: current)
        endMix()
    }

    // MARK: - Loudness

    /// Player volume that brings the track to about -14 LUFS (like
    /// Spotify's normal level). AVPlayer can only turn down, so quieter
    /// songs play at full volume.
    private func gain(for item: BaseItem?) -> Float {
        guard AppSettings.normalizeVolume, let g = item?.normalizationGain, g.isFinite else { return 1 }
        return Float(min(1, max(0.05, pow(10, (g + 4) / 20))))
    }

    /// The setting changed: apply it to the song playing now.
    func applyNormalization() {
        guard mix == nil else { return }
        player.volume = gain(for: current)
    }

    /// The queue changed: drop a mix that hasn't handed over yet.
    private func cancelPendingMix() {
        disarmGapless()
        if let m = mix, !m.swapped { abortMix() }
    }

    private func isNearEnd(_ p: AVPlayer) -> Bool {
        guard let d = p.currentItem?.duration.seconds, d.isFinite else { return false }
        return p.currentTime().seconds >= d - 0.5
    }

    // MARK: - Lock screen / Control Center

    private func updateNowPlaying() {
        guard let item = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: item.trackArtist,
            MPMediaItemPropertyAlbumTitle: item.album ?? "",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(player.rate > 0 ? player.rate : 1) : 0.0,
        ]
        if let nowArtwork, nowArtwork.id == item.artworkItemId {
            info[MPMediaItemPropertyArtwork] = nowArtwork.artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// A cover was replaced: show the new one on the lock screen.
    func refreshArtwork() {
        nowArtwork = nil
        if let item = current { loadNowPlayingArtwork(for: item) }
    }

    private func loadNowPlayingArtwork(for item: BaseItem) {
        let artId = item.artworkItemId
        guard nowArtwork?.id != artId else { return }
        Task {
            guard let img = await ArtworkCache.shared.image(for: artId, size: ArtworkSize.large) else { return }
            nowArtwork = (artId, Self.makeArtwork(img))
            updateNowPlaying()
        }
    }

    /// Built outside the main actor: MediaPlayer calls the handler on a background queue.
    private nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            Task { @MainActor in self?.seek(to: t) }
            return .success
        }
    }
}

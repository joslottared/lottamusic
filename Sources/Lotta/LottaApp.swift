import Combine
import SwiftUI

extension Color {
    static let lotta = Color(red: 0.98, green: 0.30, blue: 0.36)
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var creds: ServerCredentials?

    let library = LibraryStore()
    let downloads = DownloadManager()
    let player = Player()
    let network = NetworkMonitor()
    let autoDownloads = AutoDownloader()
    let favorites = FavoritesStore()
    let home = HomeStore()
    private var bag = Set<AnyCancellable>()

    private init() {
        creds = CredentialStore.load()
        ClientBox.shared.client = creds.map(JellyfinClient.init(creds:))
        library.downloads = downloads
        player.downloads = downloads
        player.isOnline = { [weak self] in self?.network.isOnline ?? true }
        player.isExpensiveNetwork = { [weak self] in self?.network.isExpensive ?? false }
        autoDownloads.downloads = downloads
        autoDownloads.network = network
        PlayHistory.shared.onRecord = { [weak self] in self?.autoDownloads.schedule() }
        favorites.onChange = { [weak self] in
            if AutoDownloadSettings.favorites { self?.autoDownloads.schedule(after: 3) }
        }
        network.onServerMoved = { [weak self] url in self?.serverMoved(to: url) }
        player.onStreamFailure = { [weak self] in self?.network.check() }
        downloads.start()

        // Connection back (or Wi-Fi again): resume a dead stream, send queued
        // play counts, catch up on automatic downloads.
        network.$serverReachable.combineLatest(network.$hasNetwork, network.$isExpensive)
            .map { reachable, net, expensive in reachable && net ? (expensive ? 1 : 2) : 0 }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] state in
                guard let self, state > 0 else { return }
                self.player.connectionRestored()
                PlayHistory.shared.reportPending()
                Task {
                    await self.favorites.sync(force: true)
                    await CustomArtwork.shared.processPending()
                }
                self.autoDownloads.schedule(after: 3)
            }
            .store(in: &bag)
    }

    /// App opened or back in the foreground.
    func becameActive() {
        guard creds != nil else { return }
        PlayHistory.shared.reportPending()
        Task {
            if network.isOnline {
                await favorites.sync()
                await CustomArtwork.shared.processPending()
            }
            await PlayHistory.shared.syncOtherApps()
            await autoDownloads.run()
        }
    }

    // MARK: - Shortcuts (lotta://…)

    /// Links for the Shortcuts app / Siri: "Oye Siri, <nombre del atajo>".
    static let shortcuts: [(title: String, url: String)] = [
        ("Tus favoritos en aleatorio", "lotta://favoritos"),
        ("Mix de lo que suena (o de tus favoritos)", "lotta://mix"),
        ("Todo lo descargado en aleatorio", "lotta://descargas"),
        ("Toda la biblioteca en aleatorio", "lotta://aleatorio"),
        ("Una playlist (cambia el nombre)", "lotta://playlist?nombre=Mi%20playlist"),
        ("Pausa / continuar", "lotta://pausa"),
    ]

    func open(_ url: URL) async {
        guard url.scheme == "lotta", creds != nil else { return }
        let what = (url.host ?? url.path).lowercased()
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func param(_ name: String) -> String? { query.first { $0.name == name }?.value }

        switch what {
        case "favoritos", "favorites":
            player.play(favorites.tracks, shuffle: true)
        case "mix":
            if let seed = player.current ?? favorites.tracks.randomElement() {
                await Mixes.play(from: seed)
            }
        case "descargas", "downloads":
            player.play(downloads.allTracks, shuffle: true)
        case "aleatorio", "shuffle":
            var tracks: [BaseItem] = []
            for album in library.albums.shuffled().prefix(60) { tracks += library.cachedTracks(albumId: album.id) }
            if tracks.isEmpty { tracks = downloads.allTracks }
            player.play(tracks, shuffle: true)
        case "playlist":
            guard let name = param("nombre") ?? param("name") else { return }
            let all = library.playlists + downloads.downloadedPlaylists
            let target = LibraryStore.fold(name)
            guard let pl = all.first(where: { LibraryStore.fold($0.title) == target })
                    ?? all.first(where: { LibraryStore.fold($0.title).contains(target) }) else {
                player.errorMessage = "No encontré la playlist “\(name)”."
                return
            }
            let tracks = await library.tracks(forPlaylist: pl)
            player.play(tracks, shuffle: param("aleatorio") == "1")
        case "pausa", "pause":
            player.togglePlayPause()
        default:
            break
        }
    }

    /// The server answered at a new LAN address: keep the same session there.
    private func serverMoved(to url: URL) {
        guard var c = creds, c.serverURL != url else { return }
        c.serverURL = url
        CredentialStore.save(c)
        ClientBox.shared.client = JellyfinClient(creds: c)
        creds = c
        downloads.start()
    }

    func login(server: String, username: String, password: String) async throws {
        guard let url = JellyfinClient.normalize(server) else { throw JellyfinError.invalidURL }
        let c = try await JellyfinClient.login(server: url, username: username, password: password)
        CredentialStore.save(c)
        ClientBox.shared.client = JellyfinClient(creds: c)
        creds = c
        network.check()
        downloads.start()
        await library.refresh()
        await favorites.sync(force: true)
    }

    /// `keepDownloads`: songs, covers and lyrics stay on the phone and are
    /// there again after logging back in to the same server.
    func logout(keepDownloads: Bool) {
        player.stop()
        library.reset()
        favorites.reset()
        home.reset()
        ServerProbe.forget()
        if !keepDownloads {
            downloads.deleteAll()
            Task {
                await ArtworkCache.shared.clearAll()
                await LyricsStore.shared.clearAll()
            }
        }
        CredentialStore.clear()
        ClientBox.shared.client = nil
        creds = nil
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        AppModel.shared.downloads.backgroundCompletion = completionHandler
    }

    /// A TV/monitor connected by AirPlay screen mirroring or cable gets its
    /// own scene with the lyrics; everything else stays with SwiftUI.
    func application(_ application: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowExternalDisplayNonInteractive {
            config.delegateClass = ExternalDisplaySceneDelegate.self
        }
        return config
    }
}

@main
struct LottaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.library)
                .environmentObject(model.downloads)
                .environmentObject(model.player)
                .environmentObject(model.network)
                .environmentObject(model.autoDownloads)
                .environmentObject(model.favorites)
                .environmentObject(model.home)
                .environmentObject(PlayHistory.shared)
                .tint(.lotta)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if model.creds == nil {
                LoginView()
            } else {
                MainView()
            }
        }
        .animation(.default, value: model.creds == nil)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { model.becameActive() }
        }
        .onOpenURL { url in Task { await model.open(url) } }
    }
}

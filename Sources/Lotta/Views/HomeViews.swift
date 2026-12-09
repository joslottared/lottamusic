import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var home: HomeStore
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var network: NetworkMonitor
    @EnvironmentObject private var favorites: FavoritesStore
    @EnvironmentObject private var history: PlayHistory
    /// Used only for actions: not observed, so playback progress doesn't redraw this view.
    private var player: Player { AppModel.shared.player }

    private var offline: Bool { !network.isOnline }

    /// Offline, only albums with something downloaded can play.
    private func playable(_ albums: [BaseItem]) -> [BaseItem] {
        guard offline else { return albums }
        let ids = downloads.downloadedAlbumIds
        return albums.filter { ids.contains($0.id) }
    }

    var body: some View {
        let recent = playable(home.recentAlbums(library: library))
        let forgotten = playable(home.forgottenAlbums(library: library))
        let added = playable(home.recentlyAdded)
        let favAlbums = playable(favorites.albums)
        let today = Array(HomeStore.daily(offline ? downloads.downloadedAlbums : library.albums).prefix(12))

        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                WrappedBanner()

                if offline {
                    Label(network.hasNetwork ? "Servidor no disponible · mostrando tus descargas"
                                             : "Sin conexión · mostrando tus descargas",
                          systemImage: network.hasNetwork ? "server.rack" : "wifi.slash")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }

                mixes
                if !recent.isEmpty { albumRow("Escuchado recientemente", recent) }
                if !added.isEmpty { albumRow("Agregados recientemente", added) }
                if !favAlbums.isEmpty { albumRow("Tus álbumes favoritos", favAlbums) }
                if !forgotten.isEmpty { albumRow("Vuelve a escuchar", forgotten) }
                if !today.isEmpty { albumRow("De tu biblioteca para hoy", today) }

                if recent.isEmpty && added.isEmpty && today.isEmpty {
                    ContentUnavailableView("Nada por aquí todavía", systemImage: "house",
                                           description: Text("Sincroniza tu biblioteca o escucha algo y aquí aparecerán tus álbumes y mixes."))
                        .padding(.top, 20)
                }
            }
            .padding(.vertical)
        }
        .navigationTitle(greeting)
        .refreshable { await home.load(force: true) }
        .task { await home.load() }
    }

    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: "Buenos días"
        case 12..<19: "Buenas tardes"
        default: "Buenas noches"
        }
    }

    // MARK: - Mixes

    private var mixes: some View {
        let favs = favorites.tracks.filter(player.isPlayable)
        let top = home.topTracks().filter(player.isPlayable)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                if !favs.isEmpty {
                    MixCard(title: "Tus favoritos", subtitle: "\(favs.count) canciones",
                            icon: "heart.fill", colors: [.lotta, .pink]) {
                        player.play(favs, shuffle: true)
                    }
                }
                MixCard(title: "Tu mix del día", subtitle: "Parecido a lo que escuchas",
                        icon: "dot.radiowaves.left.and.right", colors: [.indigo, .purple]) {
                    Task { await dailyMix(top: top, favorites: favs) }
                }
                if top.count >= 5 {
                    MixCard(title: "Lo más escuchado", subtitle: "Tus \(top.count) canciones top",
                            icon: "flame.fill", colors: [.orange, .red]) {
                        player.play(top)
                    }
                }
                MixCard(title: "Descubre", subtitle: "Álbumes que no has escuchado",
                        icon: "sparkle.magnifyingglass", colors: [.teal, .blue]) {
                    let tracks = home.discoverTracks(library: library, downloads: downloads, offline: offline)
                    if !tracks.isEmpty { player.play(tracks) }
                }
            }
            .padding(.horizontal)
        }
    }

    /// A mix seeded with one of your top songs (a different one each day).
    private func dailyMix(top: [BaseItem], favorites favs: [BaseItem]) async {
        let pool = Array(top.prefix(10)) + Array(favs.prefix(10))
        let day = Int(Date().timeIntervalSince1970 / 86400)
        var seed = pool.isEmpty ? nil : pool[day % pool.count]
        if seed == nil, let album = HomeStore.daily(library.albums).first {
            seed = album
        }
        guard let seed else {
            player.play(downloads.allTracks, shuffle: true)
            return
        }
        await Mixes.play(from: seed)
    }

    // MARK: - Album rows

    private func albumRow(_ title: String, _ albums: [BaseItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.bold()).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(albums) { album in
                        NavigationLink(value: album) {
                            VStack(alignment: .leading, spacing: 5) {
                                ArtworkView(itemId: album.id)
                                    .frame(width: 140, height: 140)
                                Text(album.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text(album.artistLine)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 140, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

private struct MixCard: View {
    let title: String
    let subtitle: String
    let icon: String
    let colors: [Color]
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: icon).font(.title2)
                Spacer()
                Text(title).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                Text(subtitle).font(.caption).opacity(0.85).lineLimit(2).multilineTextAlignment(.leading)
            }
            .foregroundStyle(.white)
            .padding(14)
            .frame(width: 150, height: 150, alignment: .leading)
            .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

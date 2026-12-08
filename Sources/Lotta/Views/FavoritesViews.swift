import SwiftUI

/// The "Favoritos" row at the top of Playlists.
struct FavoritesRow: View {
    @EnvironmentObject private var favorites: FavoritesStore

    var body: some View {
        NavigationLink {
            FavoritesView()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "heart.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(LinearGradient(colors: [.lotta, .pink], startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Favoritos").lineLimit(1)
                    Text("\(favorites.tracks.count) canciones")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct FavoritesView: View {
    @EnvironmentObject private var favorites: FavoritesStore
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var network: NetworkMonitor
    /// Used only for actions: not observed, so playback progress doesn't redraw this view.
    private var player: Player { AppModel.shared.player }

    var body: some View {
        let tracks = favorites.tracks
        let albums = favorites.albums
        let artists = favorites.artists
        List {
            if !tracks.isEmpty {
                HStack(spacing: 12) {
                    Button { player.play(tracks) } label: {
                        Label("Reproducir", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    Button { player.play(tracks, shuffle: true) } label: {
                        Label("Aleatorio", systemImage: "shuffle").frame(maxWidth: .infinity)
                    }
                }
                .font(.body.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.large)
                .listRowSeparator(.hidden)
            }

            if !artists.isEmpty {
                Section("Artistas") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16) {
                            ForEach(artists) { a in
                                NavigationLink(value: a) {
                                    VStack(spacing: 6) {
                                        ArtworkView(itemId: a.id)
                                            .frame(width: 84, height: 84)
                                            .clipShape(Circle())
                                        Text(a.title).font(.caption).lineLimit(1)
                                    }
                                    .frame(width: 90)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listRowSeparator(.hidden)
                }
            }

            if !albums.isEmpty {
                Section("Álbumes") {
                    ForEach(albums) { album in
                        NavigationLink(value: album) { AlbumRow(album: album) }
                            .swipeActions {
                                Button(role: .destructive) { favorites.set(album, false) } label: {
                                    Label("Quitar", systemImage: "heart.slash")
                                }
                            }
                    }
                }
            }

            if !tracks.isEmpty {
                Section("Canciones") {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { i, track in
                        TrackRow(track: track, showArtwork: true)
                            .onTapGesture { player.play(tracks, startAt: i) }
                            .trackContextMenu(track)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { favorites.set(track, false) } label: {
                                    Label("Quitar", systemImage: "heart.slash")
                                }
                            }
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if tracks.isEmpty && albums.isEmpty && artists.isEmpty {
                if favorites.syncing {
                    ProgressView()
                } else {
                    ContentUnavailableView("Aún no tienes favoritos", systemImage: "heart",
                                           description: Text("Toca ♥ en el reproductor, o mantén presionada una canción y elige “Me gusta”."))
                }
            }
        }
        .navigationTitle("Favoritos")
        .toolbar {
            if !tracks.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { downloads.download(tracks.filter { !downloads.isDownloaded($0.id) }) } label: {
                            Label("Descargar canciones", systemImage: "arrow.down.circle")
                        }
                        .disabled(!network.isOnline)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .refreshable { await favorites.sync(force: true) }
        .task { if network.isOnline { await favorites.sync() } }
    }
}

// MARK: - Genres

struct GenreList: View {
    let genres: [LibraryStore.Genre]

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(genres) { g in
                NavigationLink {
                    GenreView(genre: g)
                } label: {
                    HStack(spacing: 12) {
                        // Mosaic of up to four covers.
                        let covers = Array(g.albums.prefix(4))
                        LazyVGrid(columns: [GridItem(.fixed(27), spacing: 2), GridItem(.fixed(27), spacing: 2)], spacing: 2) {
                            ForEach(0..<4, id: \.self) { i in
                                if covers.indices.contains(i) {
                                    ArtworkView(itemId: covers[i].id, cornerRadius: 2)
                                } else {
                                    Color(.secondarySystemFill).aspectRatio(1, contentMode: .fit)
                                }
                            }
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(g.name).lineLimit(1)
                            Text(g.albums.count == 1 ? "1 álbum" : "\(g.albums.count) álbumes")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 68)
            }
        }
        .padding(.horizontal)
    }
}

struct GenreView: View {
    let genre: LibraryStore.Genre
    @EnvironmentObject private var library: LibraryStore
    /// Used only for actions: not observed, so playback progress doesn't redraw this view.
    private var player: Player { AppModel.shared.player }
    @State private var tracks: [BaseItem] = []
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 6) {
                    Text(genre.name).font(.largeTitle.bold()).multilineTextAlignment(.center)
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    Button { player.play(tracks) } label: {
                        Label("Reproducir", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    Button { player.play(tracks, shuffle: true) } label: {
                        Label("Aleatorio", systemImage: "shuffle").frame(maxWidth: .infinity)
                    }
                }
                .font(.body.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(tracks.isEmpty)
                .padding(.horizontal)
                AlbumGrid(albums: genre.albums)
            }
            .padding(.vertical)
        }
        .navigationBarTitleDisplayMode(.inline)
        .task {
            tracks = genre.albums.flatMap { library.cachedTracks(albumId: $0.id) }
            let fresh = await library.tracks(for: genre)
            if !fresh.isEmpty { tracks = fresh }
            loading = false
        }
    }

    private var subtitle: String {
        let albums = genre.albums.count == 1 ? "1 álbum" : "\(genre.albums.count) álbumes"
        if tracks.isEmpty { return albums }
        return "\(albums) · \(tracks.count) canciones"
    }
}

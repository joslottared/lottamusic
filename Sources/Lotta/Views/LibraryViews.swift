import SwiftUI

enum LibraryTab: String, CaseIterable {
    case albums, artists, playlists, genres
}

struct LibraryView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var network: NetworkMonitor
    @AppStorage("lotta.library.tab") private var tab: LibraryTab = .albums
    @AppStorage("lotta.library.downloadedOnly") private var downloadedOnly = false
    @State private var showSettings = false
    @State private var showWrapped = false

    private var onlyDownloaded: Bool { downloadedOnly || !network.isOnline }

    private var albums: [BaseItem] {
        onlyDownloaded ? downloads.downloadedAlbums : library.albums
    }

    private var artists: [BaseItem] {
        guard onlyDownloaded else { return library.artists }
        let names = Set(downloads.downloadedAlbums.compactMap(\.albumArtist))
        return library.artists.filter { names.contains($0.title) }
    }

    private var playlists: [BaseItem] {
        onlyDownloaded ? downloads.downloadedPlaylists : library.playlists
    }

    private var genres: [LibraryStore.Genre] { library.genres(of: albums) }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Picker("Sección", selection: $tab) {
                    Text("Álbumes").tag(LibraryTab.albums)
                    Text("Artistas").tag(LibraryTab.artists)
                    Text("Playlists").tag(LibraryTab.playlists)
                    Text("Géneros").tag(LibraryTab.genres)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if let sync = library.sync {
                    SyncProgressRow(sync: sync)
                        .padding(12)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.horizontal)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if !network.isOnline {
                    Label(network.hasNetwork ? "Servidor no disponible · mostrando tus descargas"
                                             : "Sin conexión · mostrando tus descargas",
                          systemImage: network.hasNetwork ? "server.rack" : "wifi.slash")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                } else if downloadedOnly {
                    // Make the filter obvious (and easy to turn off).
                    Button { downloadedOnly = false } label: {
                        Label("Mostrando solo lo descargado · Ver todo", systemImage: "arrow.down.circle.fill")
                            .font(.footnote.weight(.medium))
                    }
                } else if let err = library.lastError, library.albums.isEmpty {
                    Text(err).font(.footnote).foregroundStyle(.red).padding(.horizontal)
                }

                switch tab {
                case .albums:
                    if albums.isEmpty { emptyState } else { AlbumGrid(albums: albums) }
                case .playlists:
                    FavoritesRow()
                        .padding(.horizontal)
                    Divider().padding(.leading, 84)
                    if !playlists.isEmpty { PlaylistList(playlists: playlists) }
                case .genres:
                    if genres.isEmpty {
                        if albums.isEmpty {
                            emptyState
                        } else {
                            ContentUnavailableView("Sin géneros todavía", systemImage: "guitars",
                                                   description: Text("Desliza hacia abajo para actualizar la biblioteca y traer los géneros de tus álbumes."))
                                .padding(.top, 40)
                        }
                    } else {
                        GenreList(genres: genres)
                    }
                case .artists:
                    if artists.isEmpty {
                        emptyState
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(artists) { artist in
                                NavigationLink(value: artist) {
                                    ArtistRow(artist: artist).padding(.vertical, 6)
                                }
                                .buttonStyle(.plain)
                                Divider().padding(.leading, 60)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
            .padding(.bottom, 20)
            .animation(.spring(response: 0.35), value: library.isSyncing)
        }
        .navigationTitle("Biblioteca")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { downloadedOnly.toggle() } label: {
                    Image(systemName: downloadedOnly ? "arrow.down.circle.fill" : "arrow.down.circle")
                }
                .accessibilityLabel("Solo descargado")
            }
            ToolbarItem(placement: .topBarLeading) {
                Button { showWrapped = true } label: { Image(systemName: "sparkles") }
                    .accessibilityLabel("Wrapped")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if library.isSyncing {
                    ProgressView()
                } else {
                    Button { library.startSync() } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    .disabled(!network.isOnline)
                    .accessibilityLabel("Sincronizar biblioteca")
                }
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
        }
        .refreshable { await library.refresh() }
        .task { if library.albums.isEmpty { await library.refresh() } }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(isPresented: $showWrapped) { WrappedListView() }
    }

    @ViewBuilder private var emptyState: some View {
        if library.isRefreshing {
            ProgressView().padding(.top, 60)
        } else if onlyDownloaded {
            ContentUnavailableView("Nada descargado aún", systemImage: "arrow.down.circle",
                                   description: Text("Abre un álbum y toca ↓ para escucharlo sin conexión."))
                .padding(.top, 40)
        } else {
            ContentUnavailableView("Biblioteca vacía", systemImage: "music.note.list",
                                   description: Text("Desliza hacia abajo para actualizar."))
                .padding(.top, 40)
        }
    }
}

struct AlbumGrid: View {
    let albums: [BaseItem]
    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        let downloadedIds = downloads.downloadedAlbumIds
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 22) {
            ForEach(albums) { album in
                NavigationLink(value: album) {
                    VStack(alignment: .leading, spacing: 6) {
                        ArtworkView(itemId: album.id)
                        Text(album.title)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            if downloadedIds.contains(album.id) {
                                Image(systemName: "arrow.down.circle.fill").font(.caption2)
                            }
                            Text(album.artistLine).lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal)
    }
}

struct AlbumView: View {
    let album: BaseItem

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var downloads: DownloadManager
    /// Used only for actions: not observed, so playback progress doesn't redraw this view.
    private var player: Player { AppModel.shared.player }
    @State private var tracks: [BaseItem] = []
    @State private var loading = true
    @State private var addToPlaylist = false
    @State private var showInfo = false
    @State private var showCover = false
    @AppStorage(MusicBrainz.settingKey) private var musicInfo = true

    var body: some View {
        List {
            header
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 12, trailing: 20))

            if loading && tracks.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden)
            }

            ForEach(Array(tracks.enumerated()), id: \.element.id) { i, track in
                TrackRow(track: track)
                    .onTapGesture { player.play(tracks, startAt: i) }
                    .trackContextMenu(track)
                    .swipeActions(edge: .trailing) {
                        if downloads.isDownloaded(track.id) {
                            Button(role: .destructive) { downloads.delete([track.id]) } label: {
                                Label("Eliminar", systemImage: "trash")
                            }
                        } else {
                            Button { downloads.download([track], album: album) } label: {
                                Label("Descargar", systemImage: "arrow.down")
                            }
                            .tint(.lotta)
                        }
                    }
            }

            if !tracks.isEmpty {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
                    .padding(.top, 8)
            }
        }
        .listStyle(.plain)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { FavoriteToolbarButton(item: album) }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { Task { await Mixes.play(from: album) } } label: {
                        Label("Mix a partir de este álbum", systemImage: "dot.radiowaves.left.and.right")
                    }
                    Button { addToPlaylist = true } label: {
                        Label("Añadir a playlist…", systemImage: "text.badge.plus")
                    }
                    .disabled(tracks.isEmpty)
                    Button { showCover = true } label: {
                        Label("Cambiar portada…", systemImage: "photo")
                    }
                    if musicInfo {
                        Button { showInfo = true } label: {
                            Label("Créditos", systemImage: "info.circle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .topBarTrailing) { downloadButton }
        }
        .sheet(isPresented: $addToPlaylist) { AddToPlaylistView(tracks: tracks) }
        .sheet(isPresented: $showInfo) { MusicInfoSheet(item: album) }
        .sheet(isPresented: $showCover) { CoverPickerView(album: album, tracks: tracks) }
        .task {
            tracks = library.cachedTracks(albumId: album.id)
            loading = true
            let fresh = await library.tracks(for: album)
            if !fresh.isEmpty { tracks = fresh }
            loading = false
        }
    }

    private var header: some View {
        VStack(spacing: 14) {
            ArtworkView(itemId: album.id, size: ArtworkSize.large, cornerRadius: 10)
                .frame(maxWidth: 250)
                .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
                // Tap the cover to change it.
                .onTapGesture { showCover = true }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Cambiar portada")
            VStack(spacing: 4) {
                Text(album.title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                Text(album.artistLine)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .multilineTextAlignment(.center)
                if let y = album.productionYear {
                    Text(String(y)).font(.footnote).foregroundStyle(.secondary)
                }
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
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    private var footer: String {
        let minutes = Int(tracks.compactMap(\.duration).reduce(0, +) / 60)
        return "\(tracks.count) canciones · \(minutes) min"
    }

    @ViewBuilder private var downloadButton: some View {
        switch downloads.state(of: tracks) {
        case .done:
            Menu {
                Button(role: .destructive) { downloads.delete(albumId: album.id) } label: {
                    Label("Eliminar descarga", systemImage: "trash")
                }
            } label: {
                Image(systemName: "arrow.down.circle.fill")
            }
        case .downloading(let p):
            Button { downloads.cancel(tracks.map(\.id)) } label: {
                ProgressRing(progress: p, lineWidth: 2.5)
                    .frame(width: 22, height: 22)
                    .overlay { Image(systemName: "stop.fill").font(.system(size: 7)) }
            }
        default:
            Button { downloads.download(tracks, album: album) } label: {
                Image(systemName: "arrow.down.circle")
            }
            .disabled(tracks.isEmpty)
        }
    }
}

struct ArtistView: View {
    let artist: BaseItem
    @EnvironmentObject private var library: LibraryStore
    /// Used only for actions: not observed, so playback progress doesn't redraw this view.
    private var player: Player { AppModel.shared.player }
    @State private var albums: [BaseItem] = []
    @State private var tracks: [BaseItem] = []
    @State private var info: ArtistInfo?
    @State private var bioExpanded = false
    @State private var showAllTop = false
    @AppStorage(TextTranslation.settingKey) private var translateBio = true
    @State private var bioTranslation = TextTranslation()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(spacing: 12) {
                    ArtworkView(itemId: artist.id, size: ArtworkSize.large)
                        .frame(width: 170, height: 170)
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.15), radius: 12, y: 6)
                    Text(artist.title).font(.title.bold()).multilineTextAlignment(.center)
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
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)

                if let bio = info?.overview, !bio.isEmpty { about(bio, source: info?.bioSource) }

                if let top = info?.top, !top.isEmpty { popular(top) }

                if !albums.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Álbumes").font(.title3.bold()).padding(.horizontal)
                        AlbumGrid(albums: albums)
                    }
                }

                if let similar = info?.similar, !similar.isEmpty { similarRow(similar) }
            }
            .padding(.vertical)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { FavoriteToolbarButton(item: artist) }
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await Mixes.play(from: artist) } } label: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                }
                .accessibilityLabel("Mix del artista")
            }
        }
        .task {
            info = ArtistInfoStore.cached(artist.id)
            async let loaded = ArtistInfoStore.load(artist)
            albums = await library.albums(for: artist)
            info = await loaded ?? info
            tracks = await artistTracks()
        }
    }

    private func popular(_ top: [BaseItem]) -> some View {
        let shown = Array(top.prefix(showAllTop ? 10 : 5))
        return VStack(alignment: .leading, spacing: 6) {
            Text("Las que más escuchas").font(.title3.bold())
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, track in
                TrackRow(track: track, showArtwork: true)
                    .padding(.vertical, 4)
                    .onTapGesture { player.play(top, startAt: i) }
                    .trackContextMenu(track)
                if i < shown.count - 1 { Divider().padding(.leading, 56) }
            }
            if top.count > 5 {
                Button(showAllTop ? "Ver menos" : "Ver más") {
                    withAnimation { showAllTop.toggle() }
                }
                .font(.subheadline.weight(.medium))
                .padding(.top, 4)
            }
        }
        .padding(.horizontal)
    }

    private func similarRow(_ artists: [BaseItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Artistas parecidos").font(.title3.bold()).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(artists) { a in
                        NavigationLink(value: a) {
                            VStack(spacing: 6) {
                                ArtworkView(itemId: a.id)
                                    .frame(width: 100, height: 100)
                                    .clipShape(Circle())
                                Text(a.title).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                            }
                            .frame(width: 104)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func about(_ bio: String, source: String?) -> some View {
        let translated = translateBio && bioTranslation.key == TextTranslation.key(for: [bio])
            ? bioTranslation.texts.first ?? nil : nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Biografía").font(.title3.bold())
                Spacer()
                if LyricsTranslation.isAvailable, bioTranslation.note != nil || bioTranslation.busy || !translateBio {
                    TranslateToggle(on: $translateBio, busy: bioTranslation.busy)
                }
            }
            Text(translated ?? bio)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(bioExpanded ? nil : 4)
                .textSelection(.enabled)
            HStack {
                Button(bioExpanded ? "Menos" : "Más") { withAnimation { bioExpanded.toggle() } }
                    .font(.subheadline.weight(.medium))
                Spacer()
                let parts = [source.map { "Fuente: \($0)" }, translated != nil ? bioTranslation.note : nil].compactMap { $0 }
                if !parts.isEmpty {
                    Text(parts.joined(separator: " · ")).font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal)
        .translatingTexts([bio], enabled: translateBio, into: $bioTranslation)
    }

    /// All of the artist's tracks, album by album (oldest first): cached
    /// tracklists, fetching (and caching) the ones not seen yet.
    private func artistTracks() async -> [BaseItem] {
        let ordered = albums.sorted { ($0.productionYear ?? 0) < ($1.productionYear ?? 0) }
        var out: [BaseItem] = []
        for album in ordered {
            let cached = library.cachedTracks(albumId: album.id)
            out += cached.isEmpty ? await library.tracks(for: album) : cached
        }
        return out
    }
}

struct DownloadsView: View {
    @EnvironmentObject private var downloads: DownloadManager
    /// Used only for actions: not observed, so playback progress doesn't redraw this view.
    private var player: Player { AppModel.shared.player }

    var body: some View {
        let albums = downloads.downloadedAlbums
        let playlists = downloads.downloadedPlaylists
        let pending = downloads.pending.values.sorted { $0.title < $1.title }
        List {
            if !pending.isEmpty {
                Section("Descargando") {
                    ForEach(pending) { item in
                        HStack(spacing: 12) {
                            ArtworkView(itemId: item.artworkItemId, cornerRadius: 4).frame(width: 40, height: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).lineLimit(1)
                                Text(item.trackArtist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            DownloadIndicator(state: downloads.state(for: item.id))
                        }
                        .swipeActions {
                            Button("Cancelar", role: .destructive) { downloads.cancel([item.id]) }
                        }
                    }
                }
            }

            if !downloads.autoIds.isEmpty {
                Section {
                    NavigationLink {
                        AutoDownloadsView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .frame(width: 50, height: 50)
                                .background(LinearGradient(colors: [.lotta, .purple], startPoint: .topLeading, endPoint: .bottomTrailing),
                                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Lo que más escuchas")
                                Text("\(downloads.autoTracks.count) canciones · \(ByteCountFormatter.string(fromByteCount: downloads.autoBytes, countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Automáticas")
                }
            }

            if !playlists.isEmpty {
                Section("Playlists") {
                    ForEach(playlists) { p in
                        NavigationLink(value: p) {
                            AlbumRow(album: p, subtitle: "\(downloads.tracks(inPlaylist: p.id).count) canciones")
                        }
                        .swipeActions {
                            Button(role: .destructive) { downloads.delete(playlistId: p.id) } label: {
                                Label("Eliminar", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            if !albums.isEmpty {
                Section {
                    ForEach(albums) { album in
                        NavigationLink(value: album) {
                            AlbumRow(album: album, subtitle: "\(downloads.tracks(inAlbum: album.id).count) canciones · \(album.artistLine)")
                        }
                        .swipeActions {
                            Button(role: .destructive) { downloads.delete(albumId: album.id) } label: {
                                Label("Eliminar", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("\(downloads.downloaded.count) canciones · \(ByteCountFormatter.string(fromByteCount: downloads.totalBytes, countStyle: .file))")
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if albums.isEmpty && playlists.isEmpty && pending.isEmpty && downloads.autoIds.isEmpty {
                ContentUnavailableView("Sin descargas", systemImage: "arrow.down.circle",
                                       description: Text("Toca ↓ en un álbum para tenerlo sin conexión."))
            }
        }
        .navigationTitle("Descargas")
        .toolbar {
            if !downloads.downloaded.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { player.play(downloads.allTracks, shuffle: true) } label: {
                        Image(systemName: "shuffle")
                    }
                    .accessibilityLabel("Aleatorio de todo lo descargado")
                }
            }
        }
    }
}

struct SearchView: View {
    @EnvironmentObject private var library: LibraryStore
    /// Used only for actions: not observed, so playback progress doesn't redraw this view.
    private var player: Player { AppModel.shared.player }
    @State private var query = ""
    @State private var results: [BaseItem] = []
    @State private var searching = false

    var body: some View {
        let artists = results.filter(\.isArtist)
        let albums = results.filter(\.isAlbum)
        let songs = results.filter(\.isTrack)
        let playlists = results.filter(\.isPlaylist)
        List {
            if !artists.isEmpty {
                Section("Artistas") {
                    ForEach(artists) { a in NavigationLink(value: a) { ArtistRow(artist: a) } }
                }
            }
            if !albums.isEmpty {
                Section("Álbumes") {
                    ForEach(albums) { a in NavigationLink(value: a) { AlbumRow(album: a) } }
                }
            }
            if !playlists.isEmpty {
                Section("Playlists") {
                    ForEach(playlists) { p in NavigationLink(value: p) { AlbumRow(album: p, subtitle: "Playlist") } }
                }
            }
            if !songs.isEmpty {
                Section("Canciones") {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { i, s in
                        TrackRow(track: s, showArtwork: true)
                            .onTapGesture { player.play(songs, startAt: i) }
                            .trackContextMenu(s)
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if query.isEmpty {
                ContentUnavailableView("Busca en tu biblioteca", systemImage: "magnifyingglass",
                                       description: Text("Artistas, álbumes o canciones."))
            } else if results.isEmpty && !searching && query.count >= 2 {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, prompt: "Artistas, álbumes o canciones")
        .navigationTitle("Buscar")
        .task(id: query) {
            guard query.count >= 2 else { results = []; return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            searching = true
            defer { searching = false }
            let r = await library.search(query)
            guard !Task.isCancelled else { return }
            results = r
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var network: NetworkMonitor
    @AppStorage(AppSettings.autoSyncKey) private var autoSync = false
    @AppStorage(AppSettings.syncArtworkKey) private var syncArtwork = true
    @AppStorage(AppSettings.lrclibKey) private var lrclib = true
    @AppStorage(AppSettings.automixKey) private var automix = true
    @AppStorage(AppSettings.normalizeKey) private var normalize = true
    @AppStorage(MusicBrainz.settingKey) private var musicInfo = true
    @AppStorage(Genius.tokenKey) private var geniusToken = ""
    @AppStorage(MusicAnalysisSettings.enabledKey) private var analysisOn = false
    @AppStorage(MusicAnalysisSettings.notationKey) private var notation = "letters"
    @AppStorage(AutoDownloadSettings.favoritesKey) private var autoFavorites = true
    @AppStorage(EstimatedWords.settingKey) private var estimateWords = true
    @AppStorage(LyricsTranslation.targetKey) private var translateTarget = "es"
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppSettings.streamQualityKey) private var streamQuality: AudioQuality = .original
    @AppStorage(AppSettings.downloadQualityKey) private var downloadQuality: AudioQuality = .original
    @AppStorage(AppSettings.cellularQualityKey) private var cellularQuality: AudioQuality = .high
    @AppStorage(AppSettings.reportPlaysKey) private var reportPlays = true
    @AppStorage(PlayHistory.otherAppsKey) private var otherApps = true
    @EnvironmentObject private var history: PlayHistory
    @AppStorage(AutoDownloadSettings.enabledKey) private var autoEnabled = true
    @AppStorage(AutoDownloadSettings.wifiOnlyKey) private var autoWifiOnly = true
    @AppStorage(AutoDownloadSettings.limitKey) private var autoLimit = 5
    @AppStorage(AutoDownloadSettings.playlistsKey) private var autoPlaylists = true
    @EnvironmentObject private var autoDownloads: AutoDownloader
    @State private var confirmDelete = false
    @State private var confirmClearHistory = false
    @State private var confirmLogout = false

    var body: some View {
        NavigationStack {
            Form {
                if let c = model.creds {
                    Section("Cuenta") {
                        LabeledContent("Servidor", value: c.serverURL.host ?? c.serverURL.absoluteString)
                        LabeledContent("Usuario", value: c.userName)
                    }
                }

                Section {
                    Picker("Streaming en Wi‑Fi", selection: $streamQuality) {
                        ForEach(AudioQuality.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Streaming con datos", selection: $cellularQuality) {
                        ForEach(AudioQuality.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Descargas", selection: $downloadQuality) {
                        ForEach(AudioQuality.allCases) { Text($0.label).tag($0) }
                    }
                } header: {
                    Text("Calidad de audio")
                } footer: {
                    Text("“Original” usa el archivo tal cual (FLAC, ALAC, AAC, MP3). Si iOS no soporta el formato, o en Alta y Ahorro, el servidor lo convierte: en streaming a AAC por segmentos, que puedes adelantar al instante; en descargas, a MP3. “Con datos” aplica en datos móviles, hotspot o Modo de datos reducidos.")
                }

                Section {
                    Toggle("Automix", isOn: $automix)
                    Toggle("Normalizar volumen", isOn: $normalize)
                        .onChange(of: normalize) { AppModel.shared.player.applyNormalization() }
                } header: {
                    Text("Reproducción")
                } footer: {
                    Text("Automix mezcla cada canción con la siguiente como un DJ. En las canciones descargadas, Lotta analiza el ritmo para empatar los beats y ajusta un poco el tempo sin cambiar el tono. En streaming, o si el ritmo no es claro, hace un fundido suave. Las pistas seguidas del mismo álbum no se mezclan. Normalizar baja las canciones muy fuertes para que todas suenen parecido; usa el análisis de tu servidor (Jellyfin 10.9+, tarea “Normalización de audio”) y funciona después de sincronizar la biblioteca.")
                }

                Section {
                    if let sync = library.sync {
                        SyncProgressRow(sync: sync)
                        Button("Cancelar", role: .destructive) { library.cancelSync() }
                    } else {
                        Button {
                            library.startSync()
                        } label: {
                            Label("Sincronizar biblioteca", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(!network.isOnline)
                    }
                    LabeledContent("Última sincronización") {
                        if let last = library.lastSync {
                            Text(last, format: .relative(presentation: .named))
                        } else {
                            Text("Nunca")
                        }
                    }
                    Toggle("Sincronizar al abrir la app", isOn: $autoSync)
                    Toggle("Guardar portadas", isOn: $syncArtwork)
                } header: {
                    Text("Biblioteca")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let summary = library.lastSyncSummary { Text(summary) }
                        if let err = library.lastError, !library.isSyncing {
                            Text(err).foregroundStyle(.red)
                        }
                        Text("Guarda álbumes, artistas, playlists y sus canciones para navegar sin conexión, y actualiza tus playlists y álbumes descargados con los cambios del servidor. Al abrir la app se sincroniza como máximo una vez al día.")
                    }
                }

                Section {
                    Toggle("Buscar letras en LRCLIB", isOn: $lrclib)
                        .onChange(of: lrclib) { _, on in
                            if on { Task { await LyricsStore.shared.forgetMissing() } }
                        }
                    Toggle("Palabra por palabra estimado", isOn: $estimateWords)
                    if LyricsTranslation.isAvailable {
                        Picker("Traducir al", selection: $translateTarget) {
                            ForEach(LyricsTranslation.targets, id: \.id) { Text($0.name).tag($0.id) }
                        }
                    }
                } header: {
                    Text("Letras")
                } footer: {
                    Text("Si tu servidor no tiene la letra, Lotta la busca en lrclib.net (base de letras gratuita). Se envían el título, artista, álbum y duración de la canción. Cuando la letra solo está sincronizada por línea, Lotta reparte el tiempo de cada línea entre sus palabras para iluminarlas una por una (aproximado). La traducción la hace el traductor de Apple en el iPhone, sin enviar la letra a ningún servidor.")
                }

                Section {
                    Toggle("Créditos y portadas de MusicBrainz", isOn: $musicInfo)
                    if musicInfo {
                        Button("Borrar datos guardados") { Task { await MusicInfoStore.shared.clearAll() } }
                    }
                } header: {
                    Text("Información")
                } footer: {
                    Text("Toca la portada en el reproductor para ver quién compuso, produjo y tocó en la canción, cuándo salió y el sello. En un álbum, toca su portada para cambiarla por la de otra edición o una de tus fotos: se sube también a Jellyfin (si tu usuario puede editar) y “Original” la regresa. Los datos vienen de musicbrainz.org y coverartarchive.org (bases abiertas y gratuitas): se envían el título, artista y álbum, o los identificadores de MusicBrainz de tus archivos si los tienen. Se guardan en el teléfono para verlos sin conexión.")
                }

                Section {
                    Toggle("Tonalidad y acordes", isOn: $analysisOn)
                    if analysisOn {
                        Picker("Notación", selection: $notation) {
                            Text("C, Am").tag("letters")
                            Text("Do, Lam").tag("solfege")
                        }
                        Button("Borrar análisis guardados") { Task { await MusicAnalyzer.shared.clearAll() } }
                    }
                } header: {
                    Text("Análisis musical")
                } footer: {
                    Text("Muestra el tempo, la tonalidad y los acordes de tus canciones descargadas en “Info de la canción” (mantén presionada una canción) y sobre la letra (🎸). Lotta los calcula escuchando el audio en tu iPhone, sin internet: tarda unos segundos la primera vez que abres cada canción y luego queda guardado, así que casi no gasta batería. Son aproximados.")
                }

                Section {
                    TextField("Token de acceso", text: $geniusToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                        .onChange(of: geniusToken) { Task { await GeniusStore.shared.clearAll() } }
                    if geniusToken.isEmpty {
                        Link(destination: URL(string: "https://genius.com/api-clients")!) {
                            Label("Crear token en genius.com", systemImage: "arrow.up.right")
                        }
                    }
                } header: {
                    Text("Genius")
                } footer: {
                    Text("Muestra en la letra las explicaciones de Genius (toca 💬 en la letra y luego un verso resaltado) y, en los créditos, la historia de la canción y sus samples. Para el token: entra a genius.com/api-clients con tu cuenta de Genius, toca “New API Client”, ponle de nombre Lotta y como “App Website URL” https://github.com/joslottared/lottamusic (con https://), guarda y toca “Generate Access Token”. Copia ese token y pégalo aquí. Se envían a Genius el título y el artista de la canción.")
                }

                Section {
                    Toggle("Descargar lo que más escuchas", isOn: $autoEnabled)
                    if autoEnabled {
                        Picker("Espacio máximo", selection: $autoLimit) {
                            ForEach(AutoDownloadSettings.limits, id: \.self) { Text("\($0) GB").tag($0) }
                        }
                        Toggle("Solo con Wi‑Fi", isOn: $autoWifiOnly)
                    }
                    if autoEnabled {
                        Toggle("Incluir siempre tus favoritos", isOn: $autoFavorites)
                    }
                    Toggle("Mantener al día las playlists descargadas", isOn: $autoPlaylists)
                    Button {
                        Task { await autoDownloads.run(force: true) }
                    } label: {
                        HStack {
                            Text("Actualizar ahora")
                            Spacer()
                            if autoDownloads.running { ProgressView() }
                        }
                    }
                    .disabled(!network.isOnline || autoDownloads.running)
                } header: {
                    Text("Descargas automáticas")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let summary = autoDownloads.lastSummary { Text(summary) }
                        Text("Lotta guarda en el teléfono las canciones que más repites (las de los últimos meses pesan más, junto con los conteos de tu servidor) hasta el espacio que elijas, y cambia las que ya no escuchas. Lo que descargas tú nunca se borra solo. Las playlists descargadas reciben las canciones nuevas del servidor varias veces al día.")
                    }
                }
                .onChange(of: autoEnabled) { autoDownloads.schedule(after: 1) }
                .onChange(of: autoLimit) { autoDownloads.schedule(after: 1) }
                .onChange(of: autoWifiOnly) { autoDownloads.schedule(after: 1) }
                .onChange(of: autoFavorites) { autoDownloads.schedule(after: 1) }

                Section {
                    ForEach(AppModel.shortcuts, id: \.url) { s in
                        Button {
                            UIPasteboard.general.string = s.url
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.title).foregroundStyle(.primary)
                                Text(s.url).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Atajos de Siri")
                } footer: {
                    Text("Toca uno para copiarlo. En la app Atajos crea un atajo nuevo con la acción “Abrir URL”, pega el enlace y ponle un nombre, por ejemplo “Pon mis favoritos”. Luego di “Oye Siri, pon mis favoritos”. También puedes ponerlo en la pantalla de inicio o en el botón de Acción.")
                }

                Section {
                    Toggle("Avisar al servidor lo que escuchas", isOn: $reportPlays)
                    Toggle("Sumar lo que escuchas en otras apps", isOn: $otherApps)
                        .onChange(of: otherApps) { Task { await history.syncOtherApps(force: true) } }
                    if otherApps {
                        LabeledContent("Otras apps") {
                            switch history.serverStatus {
                            case .syncing: ProgressView()
                            case .ok(let n): Text("\(n) reproducciones")
                            case .notAdmin: Text("Requiere administrador").foregroundStyle(.orange)
                            case .missing: Text("Sin plugin").foregroundStyle(.orange)
                            case .failed: Text("Sin conexión")
                            case .unknown, .off: Text("—")
                            }
                        }
                    }
                    Button("Borrar historial", role: .destructive) { confirmClearHistory = true }
                } header: {
                    Text("Historial y Wrapped")
                } footer: {
                    Text("Lotta anota cada canción que escuchas 30 segundos o más para tus recaps de la semana, del mes y del año, y para las descargas automáticas. El historial se guarda en este iPhone. Si avisas al servidor, Jellyfin ve lo que suena en Lotta (panel, conteo de reproducciones y el plugin Playback Reporting). “Otras apps” suma lo que el plugin Playback Reporting registró en Finamp, la web, etc.; necesita que tu usuario sea administrador.")
                }

                Section("Almacenamiento") {
                    LabeledContent("Descargas",
                                   value: ByteCountFormatter.string(fromByteCount: downloads.totalBytes, countStyle: .file))
                    Button("Eliminar todas las descargas", role: .destructive) { confirmDelete = true }
                        .disabled(downloads.downloaded.isEmpty)
                }

                Section {
                    Button("Cerrar sesión", role: .destructive) { confirmLogout = true }
                } footer: {
                    Text("Lotta \(JellyfinClient.clientVersion)")
                }
            }
            .navigationTitle("Ajustes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
            .confirmationDialog("¿Borrar todo tu historial?", isPresented: $confirmClearHistory, titleVisibility: .visible) {
                Button("Borrar historial", role: .destructive) { PlayHistory.shared.clearAll() }
            } message: {
                Text("Se pierden tus Wrapped y las descargas automáticas dejan de saber qué te gusta.")
            }
            .confirmationDialog("¿Eliminar todas las descargas?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Eliminar", role: .destructive) { downloads.deleteAll() }
            }
            .confirmationDialog("¿Qué hacemos con tus descargas?", isPresented: $confirmLogout, titleVisibility: .visible) {
                Button("Cerrar sesión y conservarlas") {
                    dismiss()
                    model.logout(keepDownloads: true)
                }
                Button("Cerrar sesión y borrarlas", role: .destructive) {
                    dismiss()
                    model.logout(keepDownloads: false)
                }
            } message: {
                Text("Si las conservas, siguen en el teléfono cuando vuelvas a entrar a tu servidor.")
            }
        }
    }
}

struct SyncProgressRow: View {
    let sync: LibraryStore.SyncProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Sincronizando · \(sync.phase)")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.numericText())
            }
            if let f = sync.fraction {
                ProgressView(value: f).animation(.default, value: f)
            }
        }
    }
}

/// Songs Lotta downloaded on its own, from what you play most.
struct AutoDownloadsView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var autoDownloads: AutoDownloader
    private var player: Player { AppModel.shared.player }

    var body: some View {
        let tracks = downloads.autoTracks
        List {
            Section {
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
                .listRowSeparator(.hidden)
            } footer: {
                Text(autoDownloads.lastSummary ?? "Se actualiza sola según lo que escuchas. Desliza a la izquierda para conservar una canción para siempre.")
            }

            Section {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { i, t in
                    TrackRow(track: t, showArtwork: true)
                        .onTapGesture { player.play(tracks, startAt: i) }
                        .trackContextMenu(t)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { autoDownloads.dismiss(t.id) } label: {
                                Label("Eliminar", systemImage: "trash")
                            }
                            Button { downloads.keep([t.id]) } label: {
                                Label("Conservar", systemImage: "pin.fill")
                            }
                            .tint(.indigo)
                        }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Lo que más escuchas")
        .navigationBarTitleDisplayMode(.inline)
    }
}

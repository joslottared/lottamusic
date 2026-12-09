import PhotosUI
import SwiftUI

/// Credits and release details of a song or album (MusicBrainz).
/// Used inside the player (dark) and as a sheet from an album.
struct MusicInfoView: View {
    let item: BaseItem
    @AppStorage(MusicBrainz.settingKey) private var enabled = true
    @AppStorage(Genius.tokenKey) private var geniusToken = ""
    @State private var result: MusicInfoStore.Result?

    private var geniusOn: Bool { !geniusToken.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if item.isTrack && geniusOn { GeniusSection(item: item) }
                if !enabled {
                    message("Créditos desactivados", "info.circle", "Actívalos en Ajustes › Información.")
                } else {
                    switch result {
                    case nil:
                        HStack { Spacer(); ProgressView(); Spacer() }.padding(.top, 60)
                    case .notFound:
                        message("No está en MusicBrainz", "magnifyingglass",
                                "No encontramos \(item.isAlbum ? "este álbum" : "esta canción") en la base de datos.")
                    case .busy:
                        retry("MusicBrainz está ocupado", "hourglass",
                              "Sus servidores están saturados en este momento. Intenta de nuevo en un rato.")
                    case .failed:
                        retry("No se pudo conectar", "wifi.slash",
                              "No hubo respuesta de MusicBrainz. Revisa tu conexión a internet.")
                    case .found(let info):
                        content(info)
                    }
                }
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
        .task(id: "\(item.id)-\(enabled)-\(attempt)") {
            guard enabled else { return }
            result = nil
            result = await MusicInfoStore.shared.info(for: item)
        }
    }

    @State private var attempt = 0

    private func retry(_ title: String, _ icon: String, _ text: String) -> some View {
        VStack(spacing: 12) {
            message(title, icon, text)
            Button("Reintentar") { attempt += 1 }
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
    }

    private func message(_ title: String, _ icon: String, _ text: String) -> some View {
        ContentUnavailableView(title, systemImage: icon, description: Text(text))
            .padding(.top, 30)
    }

    @ViewBuilder private func content(_ info: MusicInfo) -> some View {
        if !info.credits.isEmpty {
            section("Créditos") { creditList(info.credits) }
        }
        if !info.albumCredits.isEmpty {
            section(item.isAlbum ? "Créditos" : "Créditos del álbum") { creditList(info.albumCredits) }
        }
        if info.credits.isEmpty && info.albumCredits.isEmpty {
            Text("MusicBrainz aún no tiene créditos para \(item.isAlbum ? "esta edición" : "esta canción").")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }

        section("Lanzamiento") {
            VStack(alignment: .leading, spacing: 10) {
                if !item.isAlbum, let a = info.albumTitle { row("Álbum", a) }
                if let d = info.firstReleased { row("Primera vez", d) }
                if let d = info.releaseDetail { row("Edición", d) }
                if let l = info.label { row("Sello", l) }
                if let i = info.isrc { row("ISRC", i) }
                if !info.genres.isEmpty { row("Géneros", info.genres.joined(separator: ", ")) }
            }
        }

        HStack {
            Text("Datos de MusicBrainz")
            Spacer()
            if let url = info.pageURL {
                Link(destination: url) { Label("Ver", systemImage: "arrow.up.right") }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            c()
        }
    }

    private func creditList(_ credits: [MusicInfo.Credit]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(credits, id: \.role) { c in row(c.role, c.names.joined(separator: ", ")) }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline).textSelection(.enabled)
        }
    }
}

/// An album's credits, as a sheet.
struct MusicInfoSheet: View {
    let item: BaseItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MusicInfoView(item: item)
                .padding(.horizontal, 20)
                .navigationTitle("Créditos")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
                }
        }
    }
}

/// Change an album's cover: from Photos, or any cover of its editions
/// (Cover Art Archive). Saved on the phone and uploaded to Jellyfin.
struct CoverPickerView: View {
    let album: BaseItem
    let tracks: [BaseItem]
    @AppStorage(MusicBrainz.settingKey) private var musicBrainz = true
    @ObservedObject private var custom = CustomArtwork.shared
    @State private var result: MusicInfoStore.Result?
    @State private var viewing: MusicInfo.Picture?
    @State private var photo: PhotosPickerItem?
    @Environment(\.dismiss) private var dismiss

    private var source: String? { custom.source(album.id) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    current
                    if musicBrainz { pictures }
                }
                .padding(20)
            }
            .navigationTitle("Portada")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
        }
        .task(id: musicBrainz) {
            guard musicBrainz else { return }
            result = await MusicInfoStore.shared.info(for: album)
        }
        .fullScreenCover(item: $viewing) { PictureViewer(picture: $0, album: album, tracks: tracks) }
        .onChange(of: photo) { _, picked in
            guard let picked else { return }
            Task {
                if let data = try? await picked.loadTransferable(type: Data.self), let img = UIImage(data: data) {
                    await custom.set(img, source: "photos", album: album, tracks: tracks)
                }
                photo = nil
            }
        }
    }

    private var current: some View {
        VStack(spacing: 14) {
            ArtworkView(itemId: album.id, size: ArtworkSize.large, cornerRadius: 10)
                .frame(maxWidth: 220)
                .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
            uploadStatus
            HStack(spacing: 12) {
                PhotosPicker(selection: $photo, matching: .images) {
                    Label("Elegir de Fotos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
                }
                if source != nil {
                    Button { Task { await custom.reset(album: album, tracks: tracks) } } label: {
                        Label("Original", systemImage: "arrow.uturn.backward").frame(maxWidth: .infinity)
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var uploadStatus: some View {
        let status = custom.status[album.id]
        Group {
            switch status {
            case .uploading: Label("Subiendo a Jellyfin…", systemImage: "arrow.up.circle")
            case .uploaded: Label("También en Jellyfin", systemImage: "checkmark.circle")
            case .restored: Label("Jellyfin volvió a la original", systemImage: "checkmark.circle")
            case .waiting: Label("Se subirá a Jellyfin cuando haya conexión", systemImage: "clock")
            case .notAllowed: Label("Tu usuario no puede cambiar imágenes en Jellyfin; solo cambió en este iPhone",
                                    systemImage: "lock")
            case nil: Text(source == nil ? "Portada del servidor" : "Portada elegida por ti")
            }
        }
        .font(.footnote)
        .foregroundStyle(status == .notAllowed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        .multilineTextAlignment(.center)
    }

    @ViewBuilder private var pictures: some View {
        switch result {
        case nil:
            HStack { Spacer(); ProgressView(); Spacer() }
        case .notFound, .failed, .busy:
            VStack(alignment: .leading, spacing: 8) {
                Text(result == .busy ? "MusicBrainz está ocupado; no se pudieron cargar otras portadas."
                     : result == .failed ? "No hubo respuesta de MusicBrainz; no se pudieron cargar otras portadas."
                     : "Este álbum no está en MusicBrainz; puedes elegir una imagen de Fotos.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if result != .notFound {
                    Button("Reintentar") {
                        result = nil
                        Task { result = await MusicInfoStore.shared.info(for: album) }
                    }
                    .font(.footnote)
                }
            }
        case .found(let info):
            let all = info.artwork.filter { $0.label.hasPrefix("Portada") } + info.editions
                + info.artwork.filter { !$0.label.hasPrefix("Portada") }
            if all.isEmpty {
                Text("MusicBrainz no tiene portadas de este álbum.").font(.footnote).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Portadas y ediciones").font(.headline)
                        Text("Toca una para verla en grande y usarla.").font(.caption).foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)], alignment: .leading, spacing: 14) {
                        ForEach(all) { p in
                            Button { viewing = p } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    RemoteImage(url: p.thumb)
                                        .aspectRatio(1, contentMode: .fit)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .overlay(alignment: .topTrailing) {
                                            if source == p.url {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.title3)
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.white, Color.lotta)
                                                    .padding(5)
                                            }
                                        }
                                    Text(p.label)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Text("Portadas de Cover Art Archive").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Image from the internet, kept in memory by URLCache.
struct RemoteImage: View {
    let url: String
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Color(.secondarySystemFill)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if failed {
                    Image(systemName: "photo").foregroundStyle(.tertiary)
                } else {
                    ProgressView()
                }
            }
            .clipped()
            .task(id: url) {
                image = await Self.load(url)
                failed = image == nil
            }
    }

    static func load(_ s: String) async -> UIImage? {
        guard let url = URL(string: s) else { return nil }
        var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        req.timeoutInterval = 30
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return UIImage(data: data)
    }
}

/// Full-size cover, with save and share.
struct PictureViewer: View {
    let picture: MusicInfo.Picture
    /// Album whose cover this can become.
    var album: BaseItem? = nil
    var tracks: [BaseItem] = []
    @ObservedObject private var custom = CustomArtwork.shared
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var toast: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    // The thumbnail while the big one arrives.
                    RemoteImage(url: picture.thumb).aspectRatio(1, contentMode: .fit)
                }
                if let album, let image {
                    let inUse = custom.source(album.id) == picture.url
                    Button {
                        Task {
                            await custom.set(image, source: picture.url, album: album, tracks: tracks)
                            toast = "Portada cambiada"
                            try? await Task.sleep(for: .seconds(1.2))
                            dismiss()
                        }
                    } label: {
                        Label(inUse ? "Es tu portada" : "Usar como portada",
                              systemImage: inUse ? "checkmark" : "photo.badge.checkmark")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(inUse)
                    .padding(.horizontal, 24)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 24)
                }
                if let toast {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 90)
                }
            }
            .navigationTitle(picture.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    if let image {
                        ShareLink(item: Image(uiImage: image), preview: SharePreview(picture.label, image: Image(uiImage: image)))
                        Button {
                            Task {
                                let ok = await PhotoSaver.save(image)
                                toast = ok ? "Guardada en Fotos" : "Permite el acceso a Fotos en Ajustes"
                                try? await Task.sleep(for: .seconds(2))
                                toast = nil
                            }
                        } label: { Image(systemName: "square.and.arrow.down") }
                    }
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .task { image = await RemoteImage.load(picture.url) }
    }
}

// MARK: - Genius

/// One Genius annotation: the lines and what they mean.
struct AnnotationSheet: View {
    let referent: GeniusInfo.Referent
    let songURL: String?
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TextTranslation.settingKey) private var translate = true
    @State private var translation = TextTranslation()

    /// Fragment first, then each note.
    private var texts: [String] { [referent.fragment] + referent.notes.map(\.text) }

    private func translated(_ i: Int) -> String? {
        guard translate, translation.key == TextTranslation.key(for: texts),
              translation.texts.indices.contains(i) else { return nil }
        return translation.texts[i]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(referent.fragment)
                            .font(.title3.weight(.bold))
                        if let t = translated(0) {
                            Text(t).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.yellow).frame(width: 3)
                    }
                    ForEach(Array(referent.notes.enumerated()), id: \.offset) { i, note in
                        if i > 0 { Divider() }
                        VStack(alignment: .leading, spacing: 8) {
                            if note.verified {
                                Label("Verificada por el artista", systemImage: "checkmark.seal.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                            Text(translated(i + 1) ?? note.text).font(.body).textSelection(.enabled)
                            if note.votes != 0 {
                                Label("\(note.votes)", systemImage: note.votes > 0 ? "hand.thumbsup" : "hand.thumbsdown")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if translate, let note = translation.note, translation.key == TextTranslation.key(for: texts) {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                    if let url = songURL.flatMap(URL.init(string:)) {
                        Link(destination: url) { Label("Ver en Genius", systemImage: "arrow.up.right") }
                            .font(.footnote)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Genius")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if LyricsTranslation.isAvailable {
                    ToolbarItem(placement: .cancellationAction) { TranslateToggle(on: $translate, busy: translation.busy) }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
        }
        .translatingTexts(texts, enabled: translate, into: $translation)
        .presentationDetents([.medium, .large])
    }
}

/// "Acerca de la canción", samples and covers, from Genius (in the credits panel).
struct GeniusSection: View {
    let item: BaseItem
    @AppStorage(Genius.tokenKey) private var token = ""
    @State private var result: GeniusStore.Result?
    @State private var expanded = false
    @State private var attempt = 0
    @AppStorage(TextTranslation.settingKey) private var translate = true
    @State private var translation = TextTranslation()

    var body: some View {
        Group {
            switch result {
            case .found(let info):
                content(info)
            case .badToken:
                note("Genius rechazó tu token. Revísalo en Ajustes › Genius.")
            case .failed:
                HStack {
                    note("No se pudo conectar con Genius.")
                    Button("Reintentar") { attempt += 1 }.font(.caption)
                }
            case nil:
                ProgressView().frame(maxWidth: .infinity)
            case .notFound, .noToken:
                EmptyView()
            }
        }
        .task(id: "\(item.id)|\(token)|\(attempt)") {
            result = nil
            result = await GeniusStore.shared.info(for: item, refresh: attempt > 0)
        }
        .translatingTexts(aboutTexts, enabled: translate, into: $translation)
    }

    private var aboutTexts: [String] {
        if case .found(let info) = result, let about = info.about { return [about] }
        return []
    }

    private var translatedAbout: String? {
        guard translate, translation.key == TextTranslation.key(for: aboutTexts) else { return nil }
        return translation.texts.first ?? nil
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private func content(_ info: GeniusInfo) -> some View {
        if info.about != nil || !info.relations.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Acerca de la canción").font(.headline)
                    Spacer()
                    if info.about != nil, LyricsTranslation.isAvailable {
                        TranslateToggle(on: $translate, busy: translation.busy)
                    }
                }
                if let about = info.about {
                    Text(translatedAbout ?? about)
                        .font(.subheadline)
                        .lineLimit(expanded ? nil : 6)
                        .textSelection(.enabled)
                    Button(expanded ? "Menos" : "Más") { withAnimation { expanded.toggle() } }
                        .font(.subheadline.weight(.medium))
                }
                ForEach(info.relations, id: \.label) { r in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.label).font(.caption).foregroundStyle(.secondary)
                        Text(r.songs.joined(separator: "\n")).font(.subheadline)
                    }
                }
                HStack {
                    Text(info.referents.isEmpty ? "Datos de Genius"
                         : "Datos de Genius · \(info.referents.count) anotaciones en la letra")
                    Spacer()
                    if let url = URL(string: info.url) {
                        Link(destination: url) { Label("Ver", systemImage: "arrow.up.right") }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

/// Translate on/off (Genius texts), with a spinner while translating.
struct TranslateToggle: View {
    @Binding var on: Bool
    var busy = false

    var body: some View {
        Button { withAnimation { on.toggle() } } label: {
            Group {
                if on && busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "translate")
                }
            }
            .font(.subheadline.weight(.semibold))
            .frame(width: 32, height: 32)
            .background(Color.primary.opacity(on ? 0.2 : 0.08), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "Ver original" : "Traducir")
    }
}

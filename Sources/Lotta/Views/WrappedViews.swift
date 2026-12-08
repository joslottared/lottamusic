import SwiftUI

// MARK: - List of months and years

struct WrappedListView: View {
    @EnvironmentObject private var history: PlayHistory
    @Environment(\.dismiss) private var dismiss
    @State private var open: WrappedPeriod?

    var body: some View {
        let available = WrappedStats.available(history: history)
        NavigationStack {
            List {
                if !available.years.isEmpty {
                    Section("Tu año") {
                        ForEach(available.years) { WrappedRow(period: $0) { open = $0 } }
                    }
                }
                if !available.weeks.isEmpty {
                    Section("Cada semana") {
                        ForEach(available.weeks) { WrappedRow(period: $0) { open = $0 } }
                    }
                }
                if !available.months.isEmpty {
                    Section("Cada mes") {
                        ForEach(available.months) { WrappedRow(period: $0) { open = $0 } }
                    }
                }
            }
            .overlay {
                if available.months.isEmpty && available.weeks.isEmpty {
                    ContentUnavailableView(
                        "Tu Wrapped se está armando", systemImage: "sparkles",
                        description: Text("Lotta cuenta cada canción que escuchas 30 segundos o más. Con unas cuantas, aquí aparece tu recap de la semana y del mes, y en diciembre, el de todo el año."))
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text("Tu historial se guarda solo en este iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
            }
            .navigationTitle("Wrapped")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
            .fullScreenCover(item: $open) { WrappedStoryView(period: $0) }
        }
    }
}

private struct WrappedRow: View {
    let period: WrappedPeriod
    var onOpen: (WrappedPeriod) -> Void
    @EnvironmentObject private var history: PlayHistory

    var body: some View {
        let stats = WrappedStats.compute(period, history: history)
        Button { onOpen(period) } label: {
            HStack(spacing: 14) {
                ArtworkView(itemId: stats?.topTrack?.item.artworkItemId, cornerRadius: period.kind == .year ? 12 : 8)
                    .frame(width: period.kind == .year ? 64 : 48, height: period.kind == .year ? 64 : 48)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(period.kind == .year ? "Tu \(period.title)" : period.kind == .week ? "Semana · \(period.title)" : period.title)
                            .font(period.kind == .year ? .title3.bold() : .body.weight(.semibold))
                        if !period.isComplete {
                            Text("En curso")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.tint.opacity(0.15), in: Capsule())
                                .foregroundStyle(.tint)
                        }
                    }
                    if let stats {
                        Text("\(stats.minutes.formatted()) min · \(stats.topArtist?.name ?? "")")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - "Ready" banner in the library

/// Shows up in the first days of a month (last month's Wrapped) and from
/// December to mid-January (the year's), until opened or dismissed.
struct WrappedBanner: View {
    @EnvironmentObject private var history: PlayHistory
    @AppStorage("lotta.wrapped.seen") private var seen = ""
    @State private var open: WrappedPeriod?

    private var fresh: WrappedPeriod? {
        let now = Date()
        let cal = Calendar.current
        let day = cal.component(.day, from: now)
        let month = cal.component(.month, from: now)
        let seenIds = Set(seen.split(separator: ",").map(String.init))
        var candidates: [WrappedPeriod] = []
        if month == 12 { candidates.append(.year(of: now)) }
        if month == 1 && day <= 15 { candidates.append(WrappedPeriod.year(of: now).previous) }
        if day <= 10 { candidates.append(WrappedPeriod.month(of: now).previous) }
        // Monday to Wednesday: last week's recap.
        if (2...4).contains(cal.component(.weekday, from: now)) {
            candidates.append(WrappedPeriod.week(of: now).previous)
        }
        return candidates.first { p in
            !seenIds.contains(p.id) && history.events(in: p.interval).count >= WrappedStats.minimumPlays
        }
    }

    var body: some View {
        if let p = fresh {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(LinearGradient(colors: [.lotta, .purple], startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(p.heading) en Lotta")
                        .font(.subheadline.weight(.semibold))
                    Text(p.kind == .year && !p.isComplete ? "Lo que más escuchaste este año"
                         : p.kind == .week ? "Del \(p.rangeText()) · ya está tu recap" : "Ya está listo tu resumen")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { markSeen(p) } label: {
                    Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Ocultar")
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { open = p }
            .padding(.horizontal)
            .fullScreenCover(item: $open, onDismiss: { if let p = fresh { markSeen(p) } }) {
                WrappedStoryView(period: $0)
            }
        }
    }

    private func markSeen(_ p: WrappedPeriod) {
        var ids = seen.split(separator: ",").map(String.init)
        ids.append(p.id)
        seen = ids.suffix(40).joined(separator: ",")
    }
}

// MARK: - The story

private enum Slide: Hashable {
    case intro, minutes, topArtist, artists, topSong, songs, album, obsession, habits, months, summary
}

struct WrappedStoryView: View {
    let period: WrappedPeriod

    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    private var player: Player { AppModel.shared.player }

    @State private var stats: WrappedStats?
    @State private var slide: Slide = .intro
    @State private var tint = UIColor(white: 0.25, alpha: 1)
    private var color: Color { Color(uiColor: tint) }
    @State private var shareImage: UIImage?
    @State private var toast: String?

    private var slides: [Slide] {
        guard let s = stats else { return [] }
        var out: [Slide] = [.intro, .minutes, .topArtist]
        if s.topArtists.count >= 3 { out.append(.artists) }
        out.append(.topSong)
        if s.topTracks.count >= 3 { out.append(.songs) }
        if s.topAlbum != nil, period.kind != .week { out.append(.album) }
        if s.obsession != nil { out.append(.obsession) }
        out.append(.habits)
        if period.kind == .year { out.append(.months) }
        out.append(.summary)
        return out
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [color, Color(uiColor: tint.darker(0.25))], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.6), value: tint)

            if let stats {
                TabView(selection: $slide) {
                    ForEach(slides, id: \.self) { s in
                        page(s, stats)
                            .tag(s)
                            .padding(.horizontal, 28)
                            .padding(.top, 70)
                            .padding(.bottom, 40)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea(edges: .bottom)
            } else {
                ContentUnavailableView("Sin datos suficientes", systemImage: "sparkles",
                                       description: Text("Escucha un poco más y vuelve."))
                    .foregroundStyle(.white)
            }

            VStack(spacing: 12) {
                progressBar
                HStack {
                    Text(period.kind == .year ? "Lotta Wrapped \(period.year)"
                         : period.kind == .week ? "Tu semana · \(period.title)" : "Lotta Wrapped · \(period.title)")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.white.opacity(0.15), in: Circle())
                    }
                    .accessibilityLabel("Cerrar")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .frame(maxHeight: .infinity, alignment: .top)

            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 30)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .environment(\.colorScheme, .dark)
        .task {
            stats = WrappedStats.compute(period, history: .shared)
            if let id = stats?.topTrack?.item.artworkItemId,
               let img = await ArtworkCache.shared.image(for: id, size: ArtworkSize.small),
               let avg = img.averageColor {
                tint = avg.adjusted(brightness: 0.35...0.6, minSaturation: 0.35)
            } else {
                tint = UIColor(Color.lotta).darker(0.7)
            }
            if let stats { shareImage = await WrappedCard.render(stats, artistId: artistId(stats.topArtist), tint: tint) }
        }
    }

    private var progressBar: some View {
        let all = slides
        let current = all.firstIndex(of: slide) ?? 0
        return HStack(spacing: 4) {
            ForEach(all.indices, id: \.self) { i in
                Capsule()
                    .fill(.white.opacity(i <= current ? 0.95 : 0.3))
                    .frame(height: 3)
            }
        }
        .animation(.easeOut(duration: 0.2), value: current)
    }

    private func next() {
        let all = slides
        guard let i = all.firstIndex(of: slide), i + 1 < all.count else { return }
        withAnimation { slide = all[i + 1] }
    }

    /// Artist photo from the library, when the server has one.
    private func artistId(_ a: WrappedStats.ArtistStat?) -> String? {
        guard let a else { return nil }
        if let artist = library.artists.first(where: { $0.title.localizedCaseInsensitiveCompare(a.name) == .orderedSame }),
           artist.imageTags?["Primary"] != nil {
            return artist.id
        }
        return a.artworkItemId
    }

    // MARK: Pages

    @ViewBuilder
    private func page(_ s: Slide, _ st: WrappedStats) -> some View {
        let active = slide == s
        switch s {
        case .intro:
            VStack(alignment: .leading, spacing: 18) {
                Spacer()
                Image(systemName: "sparkles").font(.system(size: 54)).reveal(active)
                Text("\(period.heading)\nen Lotta")
                    .font(.system(size: 52, weight: .heavy, design: .rounded))
                    .reveal(active, delay: 0.15)
                Text(period.kind == .week
                     ? "Del \(period.rangeText()). \(period.isComplete ? "Esto fue lo que sonó." : "Va en curso.") Desliza."
                     : period.isComplete ? "Esto fue lo que sonó. Desliza para verlo."
                                         : "Va en curso, pero ya hay mucho que contar. Desliza.")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.8))
                    .reveal(active, delay: 0.3)
                Spacer()
                Button(action: next) {
                    Label("Empezar", systemImage: "arrow.right")
                        .font(.headline)
                        .padding(.horizontal, 22).padding(.vertical, 12)
                        .background(.white, in: Capsule())
                        .foregroundStyle(.black)
                }
                .reveal(active, delay: 0.45)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .minutes:
            VStack(alignment: .leading, spacing: 14) {
                Spacer()
                Text("Escuchaste").font(.title2.weight(.semibold)).reveal(active)
                Text(st.minutes.formatted())
                    .font(.system(size: 88, weight: .heavy, design: .rounded))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .contentTransition(.numericText())
                    .reveal(active, delay: 0.15)
                Text("minutos de música").font(.title2.weight(.semibold)).reveal(active, delay: 0.2)
                if let c = st.comparison {
                    Text(c)
                        .font(.headline)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.white.opacity(0.15), in: Capsule())
                        .reveal(active, delay: 0.35)
                }
                Spacer()
                statLine("\(st.plays.formatted()) reproducciones", "play.fill").reveal(active, delay: 0.45)
                statLine("\(st.distinctTracks.formatted()) canciones distintas", "music.note").reveal(active, delay: 0.5)
                statLine("\(st.distinctArtists.formatted()) artistas", "music.mic").reveal(active, delay: 0.55)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .topArtist:
            if let a = st.topArtist {
                VStack(spacing: 22) {
                    Spacer()
                    Text("Tu artista #1").font(.title2.weight(.semibold)).reveal(active)
                    ArtworkView(itemId: artistId(a), size: ArtworkSize.large)
                        .frame(width: 240, height: 240)
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
                        .reveal(active, delay: 0.15)
                    Text(a.name)
                        .font(.system(size: 40, weight: .heavy, design: .rounded))
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.6)
                        .reveal(active, delay: 0.3)
                    Text("\(Int(a.seconds / 60).formatted()) minutos · \(a.plays) reproducciones")
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.8))
                        .reveal(active, delay: 0.4)
                    if st.minutes > 0 {
                        Text("El \(Int(a.seconds / 60 / Double(st.minutes) * 100)) % de todo lo que escuchaste")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                            .reveal(active, delay: 0.5)
                    }
                    Spacer()
                }
            }

        case .artists:
            ranking("Tus artistas", st.topArtists.prefix(5).map {
                RankRow(id: $0.id, title: $0.name, subtitle: "\(Int($0.seconds / 60).formatted()) min",
                        artworkId: artistId($0), round: true)
            }, active: active)

        case .topSong:
            if let t = st.topTrack {
                VStack(spacing: 20) {
                    Spacer()
                    Text("Tu canción #1").font(.title2.weight(.semibold)).reveal(active)
                    ArtworkView(itemId: t.item.artworkItemId, size: ArtworkSize.large, cornerRadius: 14)
                        .frame(width: 250, height: 250)
                        .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
                        .reveal(active, delay: 0.15)
                    VStack(spacing: 6) {
                        Text(t.item.title)
                            .font(.system(size: 32, weight: .heavy, design: .rounded))
                            .multilineTextAlignment(.center)
                            .minimumScaleFactor(0.6)
                        Text(t.item.trackArtist).font(.title3).foregroundStyle(.white.opacity(0.8))
                    }
                    .reveal(active, delay: 0.3)
                    Text("La pusiste \(t.plays) \(t.plays == 1 ? "vez" : "veces")")
                        .font(.headline)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.white.opacity(0.15), in: Capsule())
                        .reveal(active, delay: 0.4)
                    Button { player.play([t.item]) } label: {
                        Label("Escuchar", systemImage: "play.fill")
                            .font(.headline)
                            .padding(.horizontal, 22).padding(.vertical, 12)
                            .background(.white, in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .reveal(active, delay: 0.5)
                    Spacer()
                }
            }

        case .songs:
            ranking("Tus canciones", st.topTracks.prefix(5).map {
                RankRow(id: $0.id, title: $0.item.title, subtitle: "\($0.item.trackArtist) · \($0.plays) veces",
                        artworkId: $0.item.artworkItemId, round: false)
            }, active: active)

        case .album:
            if let a = st.topAlbum {
                VStack(spacing: 20) {
                    Spacer()
                    Text("El álbum que más sonó").font(.title2.weight(.semibold)).reveal(active)
                    ArtworkView(itemId: a.id, size: ArtworkSize.large, cornerRadius: 14)
                        .frame(width: 250, height: 250)
                        .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
                        .reveal(active, delay: 0.15)
                    VStack(spacing: 6) {
                        Text(a.name)
                            .font(.system(size: 30, weight: .heavy, design: .rounded))
                            .multilineTextAlignment(.center)
                            .minimumScaleFactor(0.6)
                        Text(a.artist).font(.title3).foregroundStyle(.white.opacity(0.8))
                    }
                    .reveal(active, delay: 0.3)
                    Text("\(a.plays) canciones reproducidas · \(Int(a.seconds / 60)) min")
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.8))
                        .reveal(active, delay: 0.4)
                    Spacer()
                }
            }

        case .obsession:
            if let o = st.obsession {
                VStack(alignment: .leading, spacing: 18) {
                    Spacer()
                    Text("Tu obsesión").font(.title2.weight(.semibold)).reveal(active)
                    Text(o.date.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "es_MX"))))
                        .font(.system(size: 44, weight: .heavy, design: .rounded))
                        .reveal(active, delay: 0.15)
                    HStack(spacing: 14) {
                        ArtworkView(itemId: o.item.artworkItemId, cornerRadius: 8).frame(width: 70, height: 70)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(o.item.title).font(.headline).lineLimit(2)
                            Text(o.item.trackArtist).font(.subheadline).foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .reveal(active, delay: 0.3)
                    Text("Ese día la pusiste \(o.plays) veces. Sin juzgar.")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.85))
                        .reveal(active, delay: 0.4)
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

        case .habits:
            let p = st.personality
            VStack(alignment: .leading, spacing: 16) {
                Spacer()
                Text("Tu forma de escuchar").font(.title2.weight(.semibold)).reveal(active)
                Text(p.title)
                    .font(.system(size: 48, weight: .heavy, design: .rounded))
                    .reveal(active, delay: 0.15)
                Text(p.detail).font(.title3).foregroundStyle(.white.opacity(0.85)).reveal(active, delay: 0.25)
                Spacer()
                VStack(alignment: .leading, spacing: 12) {
                    statLine("Tu día: los \(WrappedStats.weekdayName(st.peakWeekday))", "calendar")
                    if let d = st.topDay {
                        statLine("Récord: \(d.minutes) min el \(d.date.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "es_MX"))))", "flame.fill")
                    }
                    if st.longestStreak > 1 {
                        statLine("\(st.longestStreak) días seguidos con música", "bolt.fill")
                    }
                    if !st.newArtists.isEmpty, st.newArtists.count < st.distinctArtists {
                        statLine("\(st.newArtists.count) artistas nuevos para ti, como \(st.newArtists[0])", "star.fill")
                    }
                }
                .reveal(active, delay: 0.4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .months:
            let maxM = max(1, st.minutesByMonth.max() ?? 1)
            let best = st.minutesByMonth.indices.max { st.minutesByMonth[$0] < st.minutesByMonth[$1] } ?? 0
            VStack(alignment: .leading, spacing: 16) {
                Spacer()
                Text("Mes a mes").font(.title2.weight(.semibold)).reveal(active)
                Text("\(WrappedPeriod.monthName(best + 1).capitalized) fue tu mes")
                    .font(.system(size: 40, weight: .heavy, design: .rounded))
                    .reveal(active, delay: 0.15)
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(0..<12, id: \.self) { m in
                        VStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(.white.opacity(m == best ? 1 : 0.45))
                                .frame(height: active ? max(4, 220 * CGFloat(st.minutesByMonth[m]) / CGFloat(maxM)) : 4)
                                .animation(.spring(response: 0.6).delay(0.2 + Double(m) * 0.04), value: active)
                            Text(String(WrappedPeriod.monthName(m + 1).prefix(1)).uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 250, alignment: .bottom)
                Text("\(st.minutesByMonth[best].formatted()) minutos en \(WrappedPeriod.monthName(best + 1))")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.8))
                    .reveal(active, delay: 0.5)
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .summary:
            summaryPage(st, active: active)
        }
    }

    private func summaryPage(_ st: WrappedStats, active: Bool) -> some View {
        VStack(spacing: 16) {
            if let shareImage {
                Image(uiImage: shareImage)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
                    .frame(maxHeight: .infinity)
                    .reveal(active)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
            HStack(spacing: 10) {
                if let shareImage {
                    ShareLink(item: Image(uiImage: shareImage),
                              preview: SharePreview("Mi Wrapped en Lotta", image: Image(uiImage: shareImage))) {
                        actionLabel("Compartir", "square.and.arrow.up")
                    }
                    Button {
                        Task {
                            let ok = await PhotoSaver.save(shareImage)
                            await showToast(ok ? "Guardada en Fotos" : "Permite el acceso a Fotos en Ajustes")
                        }
                    } label: { actionLabel("Guardar", "arrow.down.to.line") }
                }
            }
            HStack(spacing: 10) {
                Button {
                    player.play(st.topTracks.map(\.item))
                    dismiss()
                } label: { actionLabel("Reproducir", "play.fill") }
                Button {
                    Task { await createPlaylist(st) }
                } label: { actionLabel("Crear playlist", "text.badge.plus") }
            }
        }
        .buttonStyle(.plain)
    }

    private func createPlaylist(_ st: WrappedStats) async {
        let name = switch period.kind {
        case .year: "Lo más escuchado \(period.year)"
        case .month: "Lo más escuchado · \(period.title)"
        case .week: "Tu semana · \(period.title)"
        }
        do {
            try await library.createPlaylist(name: name, with: Array(st.topTracks.prefix(50).map(\.item)))
            await showToast("Playlist “\(name)” creada")
        } catch {
            await showToast("Necesitas conexión con tu servidor")
        }
    }

    private func showToast(_ message: String) async {
        withAnimation { toast = message }
        try? await Task.sleep(for: .seconds(2.5))
        withAnimation { if toast == message { toast = nil } }
    }

    // MARK: Pieces

    private struct RankRow: Identifiable {
        var id: String
        var title: String
        var subtitle: String
        var artworkId: String?
        var round: Bool
    }

    private func ranking(_ title: String, _ rows: [RankRow], active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text(title)
                .font(.system(size: 40, weight: .heavy, design: .rounded))
                .reveal(active)
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                HStack(spacing: 14) {
                    Text("\(i + 1)")
                        .font(.title2.weight(.heavy).monospacedDigit())
                        .frame(width: 28)
                    ArtworkView(itemId: r.artworkId, cornerRadius: r.round ? 30 : 6)
                        .frame(width: 58, height: 58)
                        .clipShape(r.round ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 6, style: .continuous)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.title).font(.headline).lineLimit(1)
                        Text(r.subtitle).font(.subheadline).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .reveal(active, delay: 0.12 + Double(i) * 0.08)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statLine(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.headline)
            .foregroundStyle(.white.opacity(0.9))
    }

    private func actionLabel(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(.white)
    }
}

private struct Reveal: ViewModifier {
    let active: Bool
    let delay: Double
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 18)
            .onChange(of: active, initial: true) { _, on in
                if on {
                    withAnimation(.spring(response: 0.55, dampingFraction: 0.85).delay(delay)) { shown = true }
                } else {
                    shown = false
                }
            }
    }
}

private extension View {
    func reveal(_ active: Bool, delay: Double = 0) -> some View {
        modifier(Reveal(active: active, delay: delay))
    }
}

// MARK: - Shareable card (9:16, 1080 × 1920)

private struct WrappedCard: View {
    let stats: WrappedStats
    let artistImage: UIImage?
    let covers: [String: UIImage]
    let tint: UIColor

    @MainActor
    static func render(_ stats: WrappedStats, artistId: String?, tint: UIColor) async -> UIImage? {
        var artist: UIImage?
        if let artistId { artist = await ArtworkCache.shared.image(for: artistId, size: ArtworkSize.large) }
        var covers: [String: UIImage] = [:]
        for t in stats.topTracks.prefix(5) {
            if let img = await ArtworkCache.shared.image(for: t.item.artworkItemId, size: ArtworkSize.small) {
                covers[t.item.artworkItemId] = img
            }
        }
        let renderer = ImageRenderer(content: WrappedCard(stats: stats, artistImage: artist, covers: covers, tint: tint))
        renderer.scale = 3
        return renderer.uiImage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 0) {
                    Text(stats.period.kind == .year ? "Mi \(stats.period.year)"
                         : stats.period.kind == .week ? "Mi semana" : "Mi \(stats.period.name) \(stats.period.year)")
                        .font(.system(size: 26, weight: .heavy, design: .rounded))
                    if stats.period.kind == .week {
                        Text(stats.period.rangeText(short: true)).font(.system(size: 13, weight: .semibold)).opacity(0.8)
                    }
                }
                Spacer()
                Label("Lotta", systemImage: "music.note")
                    .font(.system(size: 13, weight: .bold))
                    .opacity(0.8)
            }

            Color.clear
                .aspectRatio(1.25, contentMode: .fit)
                .overlay {
                    if let artistImage {
                        Image(uiImage: artistImage).resizable().scaledToFill()
                    } else {
                        Image(systemName: "music.mic").font(.system(size: 60)).opacity(0.5)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(alignment: .bottomLeading) {
                    if let a = stats.topArtist {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("ARTISTA #1").font(.system(size: 10, weight: .heavy)).opacity(0.85)
                            Text(a.name).font(.system(size: 22, weight: .heavy, design: .rounded)).lineLimit(1)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }

            HStack(alignment: .top, spacing: 14) {
                column("Top artistas", stats.topArtists.prefix(5).map(\.name))
                column("Top canciones", stats.topTracks.prefix(5).map(\.item.title))
            }

            HStack(spacing: 6) {
                ForEach(stats.topTracks.prefix(5)) { t in
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .overlay {
                            if let img = covers[t.item.artworkItemId] {
                                Image(uiImage: img).resizable().scaledToFill()
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
            }

            Spacer(minLength: 0)

            HStack(alignment: .lastTextBaseline) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("MINUTOS").font(.system(size: 10, weight: .heavy)).opacity(0.8)
                    Text(stats.minutes.formatted()).font(.system(size: 34, weight: .heavy, design: .rounded))
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 0) {
                    Text("CANCIONES").font(.system(size: 10, weight: .heavy)).opacity(0.8)
                    Text(stats.distinctTracks.formatted()).font(.system(size: 34, weight: .heavy, design: .rounded))
                }
            }
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(width: 360, height: 640)
        .background(LinearGradient(colors: [Color(uiColor: tint), Color(uiColor: tint.darker(0.3))],
                                   startPoint: .top, endPoint: .bottom))
    }

    private func column(_ title: String, _ rows: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.uppercased()).font(.system(size: 10, weight: .heavy)).opacity(0.8)
            ForEach(Array(rows.enumerated()), id: \.offset) { i, name in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(i + 1)").font(.system(size: 13, weight: .heavy)).opacity(0.7)
                    Text(name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension UIColor {
    /// Same hue, brightness scaled by `factor`.
    func darker(_ factor: CGFloat) -> UIColor {
        var h: CGFloat = 0, sat: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getHue(&h, saturation: &sat, brightness: &b, alpha: &a)
        return UIColor(hue: h, saturation: sat, brightness: b * factor, alpha: 1)
    }
}

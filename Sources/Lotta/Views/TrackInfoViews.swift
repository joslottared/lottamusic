import AVFoundation
import SwiftUI

/// "Info de la canción": tempo, key, chords (estimated on the phone) and
/// the file's format and quality.
struct TrackInfoSheet: View {
    let track: BaseItem
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var network: NetworkMonitor
    @AppStorage(MusicAnalysisSettings.enabledKey) private var analysisOn = false
    @AppStorage(MusicAnalysisSettings.notationKey) private var notation = "letters"
    @Environment(\.dismiss) private var dismiss
    @State private var analysis: SongAnalysis?
    @State private var analyzing = false
    @State private var failed = false
    @State private var file: JellyfinClient.AudioFileInfo?
    @State private var localInfo: (format: String, sampleRate: Double?, channels: Int?)?

    private var localURL: URL? { downloads.localURL(for: track.id) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        ArtworkView(itemId: track.artworkItemId, cornerRadius: 6).frame(width: 60, height: 60)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title).font(.headline).lineLimit(2)
                            Text([track.trackArtist, track.album].compactMap { $0 }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                musicSection
                if let analysis, !analysis.mainChords.isEmpty { chordsSection(analysis) }
                fileSection
            }
            .navigationTitle("Info de la canción")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
            .task(id: analysisOn) { await loadAnalysis() }
            .task { await loadFile() }
        }
    }

    // MARK: Music

    @ViewBuilder private var musicSection: some View {
        Section {
            if !analysisOn {
                Text("Activa “Tonalidad y acordes” en Ajustes › Análisis musical para ver el tempo, la tonalidad y los acordes.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if localURL == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Lotta analiza el audio en tu iPhone: descarga la canción para ver su tempo, tonalidad y acordes.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if downloads.pending[track.id] != nil {
                        Label("Descargando…", systemImage: "arrow.down.circle").font(.footnote)
                    } else if network.isOnline {
                        Button { downloads.download([track]) } label: {
                            Label("Descargar", systemImage: "arrow.down.circle")
                        }
                    }
                }
            } else if let a = analysis {
                LabeledContent("Tempo", value: a.tempo > 0 ? "≈ \(Int(a.tempo.rounded())) BPM" : "Libre")
                LabeledContent("Pulso", value: a.steadyBeat ? "Marcado" : "Suave o variable")
                LabeledContent("Tonalidad") {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(ChordNames.key(root: a.keyRoot, minor: a.keyMinor))
                        if a.keyConfidence < 0.35 {
                            Text("poco clara").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                LabeledContent("Energía", value: a.energy > 0.66 ? "Alta" : a.energy > 0.33 ? "Media" : "Baja")
            } else if analyzing {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Escuchando la canción…").foregroundStyle(.secondary)
                }
            } else if failed {
                Text("No se pudo analizar este archivo.").font(.footnote).foregroundStyle(.secondary)
            } else {
                Button { Task { await loadAnalysis() } } label: {
                    Label("Analizar tempo, tonalidad y acordes", systemImage: "waveform")
                }
            }
        } header: {
            Text("Música")
        } footer: {
            if analysisOn, analysis != nil {
                Text("Estimado escuchando el audio en tu iPhone; puede fallar, sobre todo en tonalidad (a veces da la relativa) y acordes complejos.")
            }
        }
    }

    private func chordsSection(_ a: SongAnalysis) -> some View {
        let solfege = notation == "solfege"
        return Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 58), spacing: 8)], spacing: 8) {
                ForEach(a.mainChords, id: \.self) { c in
                    Text(ChordNames.name(c, solfege: solfege))
                        .font(.headline.monospaced())
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Color.lotta.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(.vertical, 4)
            NavigationLink {
                ChordTimelineView(track: track, analysis: a)
            } label: {
                Label("Acordes con la canción", systemImage: "guitars")
            }
        } header: {
            Text("Acordes (aproximados)")
        } footer: {
            Text("También puedes verlos sobre la letra: en el reproductor abre la letra y toca 🎸.")
        }
    }

    /// Starts on its own when the info opens (the setting is the consent).
    private func loadAnalysis() async {
        guard analysisOn, let url = localURL else { return }
        if let cached = await MusicAnalyzer.shared.cached(track.id) {
            analysis = cached
            return
        }
        analyzing = true
        analysis = await MusicAnalyzer.shared.analysis(id: track.id, url: url)
        analyzing = false
        failed = analysis == nil
    }

    // MARK: File

    @ViewBuilder private var fileSection: some View {
        Section("Archivo") {
            if let f = file {
                if let c = f.codec ?? f.container { LabeledContent("Formato", value: Self.format(c)) }
                if let b = f.bitrate, b > 0 { LabeledContent("Calidad", value: "\(b / 1000) kbps") }
                if let sr = f.sampleRate {
                    LabeledContent("Muestreo", value: [String(format: "%.1f kHz", Double(sr) / 1000),
                                                       f.bitDepth.map { "\($0) bits" }].compactMap { $0 }.joined(separator: " · "))
                }
                if let ch = f.channels { LabeledContent("Canales", value: ch == 1 ? "Mono" : ch == 2 ? "Estéreo" : "\(ch)") }
                if let size = f.size, size > 0 {
                    LabeledContent("Tamaño en el servidor", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
            } else if let l = localInfo {
                LabeledContent("Formato", value: l.format)
                if let sr = l.sampleRate { LabeledContent("Muestreo", value: String(format: "%.1f kHz", sr / 1000)) }
                if let ch = l.channels { LabeledContent("Canales", value: ch == 1 ? "Mono" : "Estéreo") }
            }
            if let d = track.duration { LabeledContent("Duración", value: formatTime(d)) }
            if let bytes = downloads.bytes(of: track.id) {
                LabeledContent("Descargada", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
            } else {
                LabeledContent("Descargada", value: "No")
            }
            if let g = track.normalizationGain {
                LabeledContent("Ajuste de volumen", value: String(format: "%+.1f dB", g))
            }
        }
    }

    private func loadFile() async {
        if network.isOnline, let client = ClientBox.shared.client,
           let info = try? await client.fileInfo(itemId: track.id) {
            file = info
            return
        }
        // Offline: what the downloaded file says.
        guard let url = localURL else { return }
        let asset = AVURLAsset(url: url)
        var sr: Double?, ch: Int?
        if let t = try? await asset.loadTracks(withMediaType: .audio).first,
           let desc = try? await t.load(.formatDescriptions).first,
           let basic = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
            sr = basic.mSampleRate
            ch = Int(basic.mChannelsPerFrame)
        }
        localInfo = (Self.format(url.pathExtension), sr, ch)
    }

    private static func format(_ s: String) -> String {
        switch s.lowercased() {
        case "flac": "FLAC (sin pérdida)"
        case "alac": "ALAC (sin pérdida)"
        case "wav", "pcm_s16le", "pcm_s24le": "WAV (sin pérdida)"
        case "aac", "m4a": "AAC"
        case "mp3": "MP3"
        case "opus": "Opus"
        case "vorbis", "ogg": "Ogg Vorbis"
        default: s.uppercased()
        }
    }
}

/// The chords as a grid that moves with the song, like a chord chart: one
/// cell per beat, four per row (a bar). The chord shows where it changes;
/// the cell playing now lights up. Tap a cell to jump there.
struct ChordTimelineView: View {
    let track: BaseItem
    let analysis: SongAnalysis
    @EnvironmentObject private var player: Player
    @AppStorage(MusicAnalysisSettings.notationKey) private var notation = "letters"
    @State private var cells: [Cell] = []
    /// Last time reported by the player and when, to move smoothly between updates.
    @State private var anchor: (time: TimeInterval, date: Date) = (0, .distantPast)

    struct Cell: Identifiable {
        var id: Int
        var start: Double
        var end: Double
        var chord: SongAnalysis.Chord?
        /// The chord changes here (or it's the first cell of a row).
        var label: Bool
    }

    private static let perRow = 4
    private var isCurrent: Bool { player.current?.id == track.id }

    var body: some View {
        let solfege = notation == "solfege"
        VStack(spacing: 0) {
            if isCurrent {
                TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !player.isPlaying)) { ctx in
                    let t = now(ctx.date)
                    VStack(spacing: 0) {
                        header(at: t, solfege: solfege)
                        grid(at: t, solfege: solfege)
                    }
                }
            } else {
                Button { player.play([track]) } label: {
                    Label("Reproducir para seguir los acordes", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding()
                grid(at: -1, solfege: solfege)
            }
        }
        .navigationTitle("Acordes")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { cells = Self.makeCells(analysis, duration: track.duration ?? player.duration) }
        .onChange(of: player.currentTime, initial: true) { _, t in anchor = (t, Date()) }
    }

    private func now(_ date: Date) -> TimeInterval {
        guard player.isPlaying else { return player.currentTime }
        return anchor.time + min(max(date.timeIntervalSince(anchor.date), 0), 0.5)
    }

    /// Current chord in big and the next one.
    private func header(at t: Double, solfege: Bool) -> some View {
        let current = analysis.chord(at: t)
        let next = analysis.chords.first { $0.root >= 0 && $0.start >= (current?.end ?? t) - 0.01 }
        return HStack(alignment: .lastTextBaseline) {
            Text(current.flatMap { $0.root >= 0 ? ChordNames.name($0, solfege: solfege) : nil } ?? "–")
                .font(.system(size: 56, weight: .bold, design: .rounded))
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.2), value: current)
            Spacer()
            if let next {
                VStack(alignment: .trailing, spacing: 0) {
                    Text("Sigue").font(.caption).foregroundStyle(.secondary)
                    Text(ChordNames.name(next, solfege: solfege)).font(.title.bold()).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func grid(at t: Double, solfege: Bool) -> some View {
        let currentId = t >= 0 ? cells.last { $0.start <= t }?.id : nil
        let rows = stride(from: 0, to: cells.count, by: Self.perRow).map { Array(cells[$0..<min($0 + Self.perRow, cells.count)]) }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                        HStack(spacing: 6) {
                            ForEach(row) { cell in
                                cellView(cell, solfege: solfege, isNow: cell.id == currentId,
                                         isPast: currentId.map { cell.id < $0 } ?? false)
                            }
                            // Keep the last row aligned.
                            ForEach(0..<(Self.perRow - row.count), id: \.self) { _ in
                                Color.clear.frame(maxWidth: .infinity, minHeight: 54)
                            }
                        }
                        .id(r)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .onChange(of: currentId.map { $0 / Self.perRow }) { _, row in
                guard let row else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(row, anchor: UnitPoint(x: 0.5, y: 0.3))
                }
            }
        }
    }

    private func cellView(_ cell: Cell, solfege: Bool, isNow: Bool, isPast: Bool) -> some View {
        let first = cell.id % Self.perRow == 0
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isNow ? AnyShapeStyle(Color.lotta) : AnyShapeStyle(Color(.secondarySystemFill)))
            if let c = cell.chord, c.root >= 0, cell.label {
                Text(ChordNames.name(c, solfege: solfege))
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(isNow ? .white : .primary)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .padding(8)
            } else {
                // Same chord continues.
                Circle().fill(isNow ? Color.white : Color.secondary.opacity(0.5))
                    .frame(width: 5, height: 5)
                    .padding(12)
            }
            if first {
                Text(formatTime(cell.start))
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(isNow ? .white.opacity(0.8) : .secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(5)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 54)
        .opacity(isPast && !isNow ? 0.45 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            if !isCurrent { player.play([track]) }
            player.seek(to: cell.start)
        }
    }

    /// One cell per beat (or per second when the pulse isn't steady), from
    /// the first chord to the end of the song.
    static func makeCells(_ a: SongAnalysis, duration: Double) -> [Cell] {
        let end = max(duration, a.chords.last?.end ?? 0)
        var starts: [Double] = []
        if let beats = a.beats, beats.count >= 16 {
            var t = beats[0] - 1
            var lead: [Double] = []
            while t > 0 { lead.append(t); t -= 1 }
            starts = lead.reversed() + beats
            if var last = beats.last {
                let step = beats.count > 1 ? (beats[beats.count - 1] - beats[0]) / Double(beats.count - 1) : 0.5
                while last + step < end { last += step; starts.append(last) }
            }
        } else {
            starts = Array(stride(from: 0, to: end, by: 1.0))
        }
        // Skip the silent intro: start at the first real chord's bar.
        if let firstChord = a.chords.first(where: { $0.root >= 0 })?.start,
           let i = starts.lastIndex(where: { $0 <= firstChord + 0.05 }) {
            let barStart = i - i % perRow
            starts = Array(starts[barStart...])
        }
        var cells: [Cell] = []
        var previous: SongAnalysis.Chord?
        for (i, s) in starts.enumerated() {
            let e = i + 1 < starts.count ? starts[i + 1] : end
            // The chord heard most in this cell.
            let c = a.chords.max { overlap($0, s, e) < overlap($1, s, e) }
            let changed = c.map { p in previous.map { $0.root != p.root || $0.minor != p.minor } ?? true } ?? false
            cells.append(Cell(id: i, start: s, end: e, chord: c, label: changed || i % perRow == 0))
            previous = c
        }
        return cells
    }

    private static func overlap(_ c: SongAnalysis.Chord, _ s: Double, _ e: Double) -> Double {
        max(0, min(c.end, e) - max(c.start, s))
    }
}

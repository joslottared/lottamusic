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

/// Chord changes over time: the current and next chord in big while the song
/// plays, and the whole list (tap one to jump there).
struct ChordTimelineView: View {
    let track: BaseItem
    let analysis: SongAnalysis
    @EnvironmentObject private var player: Player
    @AppStorage(MusicAnalysisSettings.notationKey) private var notation = "letters"

    private var isCurrent: Bool { player.current?.id == track.id }

    var body: some View {
        let solfege = notation == "solfege"
        let chords = analysis.chords.filter { $0.root >= 0 }
        let now = isCurrent ? analysis.chord(at: player.currentTime) : nil
        let next = now.flatMap { n in chords.first { $0.start >= n.end - 0.01 } }
        List {
            Section {
                if isCurrent {
                    HStack(alignment: .lastTextBaseline) {
                        Text(now.map { ChordNames.name($0, solfege: solfege) } ?? "–")
                            .font(.system(size: 64, weight: .bold, design: .rounded))
                            .contentTransition(.numericText())
                            .animation(.snappy, value: now)
                        Spacer()
                        if let next {
                            VStack(alignment: .trailing) {
                                Text("Sigue").font(.caption).foregroundStyle(.secondary)
                                Text(ChordNames.name(next, solfege: solfege)).font(.title.bold()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                } else {
                    Button {
                        player.play([track])
                    } label: {
                        Label("Reproducir para seguir los acordes", systemImage: "play.fill")
                    }
                }
            }
            Section("Cambios") {
                ForEach(chords, id: \.start) { c in
                    HStack {
                        Text(formatTime(c.start)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .leading)
                        Text(ChordNames.name(c, solfege: solfege)).font(.headline.monospaced())
                        Spacer()
                        if now == c { Image(systemName: "waveform").foregroundStyle(.tint) }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !isCurrent { player.play([track]) }
                        player.seek(to: c.start)
                    }
                }
            }
        }
        .navigationTitle("Acordes")
        .navigationBarTitleDisplayMode(.inline)
    }
}

import AVFoundation
import SwiftUI

/// Información técnica del archivo de audio, sin análisis de tempo ni acordes.
struct TrackInfoSheet: View {
    let track: BaseItem
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var network: NetworkMonitor
    @Environment(\.dismiss) private var dismiss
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
                fileSection
            }
            .navigationTitle("Info de la canción")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } } }
            .task { await loadFile() }
        }
    }

    @ViewBuilder private var fileSection: some View {
        Section("Archivo") {
            if let f = file {
                if let c = f.codec ?? f.container { LabeledContent("Formato", value: Self.format(c)) }
                if let b = f.bitrate, b > 0 { LabeledContent("Calidad", value: "\(b / 1000) kbps") }
                if let sr = f.sampleRate {
                    LabeledContent("Muestreo", value: [String(format: "%.1f kHz", Double(sr) / 1000), f.bitDepth.map { "\($0) bits" }].compactMap { $0 }.joined(separator: " · "))
                }
                if let ch = f.channels { LabeledContent("Canales", value: ch == 1 ? "Mono" : ch == 2 ? "Estéreo" : "\(ch)") }
                if let size = f.size, size > 0 { LabeledContent("Tamaño en el servidor", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
            } else if let l = localInfo {
                LabeledContent("Formato", value: l.format)
                if let sr = l.sampleRate { LabeledContent("Muestreo", value: String(format: "%.1f kHz", sr / 1000)) }
                if let ch = l.channels { LabeledContent("Canales", value: ch == 1 ? "Mono" : "Estéreo") }
            }
            if let d = track.duration { LabeledContent("Duración", value: formatTime(d)) }
            if let bytes = downloads.bytes(of: track.id) {
                LabeledContent("Descargada", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
            } else { LabeledContent("Descargada", value: "No") }
            if let g = track.normalizationGain { LabeledContent("Ajuste de volumen", value: String(format: "%+.1f dB", g)) }
        }
    }

    private func loadFile() async {
        if network.isOnline, let client = ClientBox.shared.client,
           let info = try? await client.fileInfo(itemId: track.id) {
            file = info
            return
        }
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

import Photos
import PhotosUI
import SwiftUI

/// Lines picked for a lyric card, with their timing when the lyrics are synced.
struct LyricsSelection {
    var lines: [String]
    /// Song time where the first selected line starts (synced lyrics only).
    var start: Double?
    /// Seconds from the first selected line to each line (synced lyrics only).
    var offsets: [Double]?
    /// Fragment length in seconds: until the next line starts (last line held ≤ 5 s).
    var duration: Double?
    /// Translation of each line (same order as `lines`), when translating is on.
    var translations: [String?]?

    static let maxVideoDuration: Double = 35
    var canAnimate: Bool { offsets != nil && (duration ?? .infinity) <= Self.maxVideoDuration }
}

/// Synced lyrics with Spotify/Apple Music-style line selection for sharing.
struct LyricsView: View {
    let lyrics: Lyrics?
    let loaded: Bool
    /// The song, to look up its Genius annotations.
    var item: BaseItem? = nil
    var onShare: (LyricsSelection) -> Void
    @AppStorage(Genius.tokenKey) private var geniusToken = ""
    @AppStorage("lotta.genius.marks") private var showAnnotations = false
    /// Line id → Genius annotation.
    @State private var annotated: [Int: GeniusInfo.Referent] = [:]
    @State private var geniusURL: String?
    @State private var openAnnotation: GeniusInfo.Referent?
    @AppStorage(MusicAnalysisSettings.enabledKey) private var analysisOn = false
    @AppStorage(MusicAnalysisSettings.notationKey) private var notation = "letters"
    @AppStorage("lotta.lyrics.chords") private var showChords = false
    @State private var songAnalysis: SongAnalysis?
    @State private var analyzingChords = false
    /// Line id → chords played during it ("Am  F  C").
    @State private var chordLine: [Int: String] = [:]

    private var canShowChords: Bool {
        analysisOn && lyrics?.isSynced == true && item.flatMap { AppModel.shared.downloads.localURL(for: $0.id) } != nil
    }

    @EnvironmentObject private var player: Player
    @State private var selecting = false
    /// Selected lines are always one contiguous block (line ids are indices).
    @State private var selected: ClosedRange<Int>?
    @State private var rejectTick = 0
    @AppStorage(EstimatedWords.settingKey) private var estimateWords = true
    @AppStorage(LyricsTranslation.settingKey) private var translate = false
    @State private var translation = LyricsTranslation()

    static let maxSelection = 6

    var body: some View {
        if !loaded {
            ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let lyrics, !lyrics.lines.isEmpty {
            content(lyrics)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "quote.bubble").font(.largeTitle)
                Text("Esta canción no tiene letra").font(.headline)
                Text(AppSettings.lrclibEnabled
                     ? "No se encontró en tu servidor ni en las bases de letras. Puedes agregar un archivo .lrc con el mismo nombre que la canción en Jellyfin."
                     : "Agrega un archivo .lrc con el mismo nombre que la canción en tu servidor Jellyfin, o activa LRCLIB en Ajustes.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .opacity(0.6)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func content(_ lyrics: Lyrics) -> some View {
        let current = selecting ? nil : lyrics.currentIndex(at: player.currentTime)
        let translated = translate && !selecting && translation.key == LyricsTranslation.key(for: lyrics)
            ? translation.lines : [:]
        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: selecting ? 8 : 22) {
                    ForEach(lyrics.lines) { line in
                        lineView(line, isCurrent: line.id == current, synced: lyrics.isSynced,
                                 nextStart: lyrics.lines.indices.contains(line.id + 1)
                                     ? lyrics.lines[line.id + 1].start : nil,
                                 translation: translated[line.id])
                            .id(line.id)
                    }
                    if let source = lyrics.source, !selecting {
                        Text("Letra: \(source)")
                            .font(.caption.weight(.medium))
                            .opacity(0.5)
                            .padding(.top, 8)
                    }
                    if translate, !selecting, let note = translation.note {
                        Text(note)
                            .font(.caption.weight(.medium))
                            .opacity(0.5)
                    }
                }
                .padding(.vertical, 40)
            }
            .mask(
                LinearGradient(stops: [.init(color: .clear, location: 0),
                                       .init(color: .black, location: 0.07),
                                       .init(color: .black, location: 0.9),
                                       .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            )
            .onChange(of: current) { _, new in
                guard let new else { return }
                withAnimation(.easeInOut(duration: 0.5)) {
                    proxy.scrollTo(new, anchor: UnitPoint(x: 0.5, y: 0.3))
                }
            }
            .onAppear {
                if let current { proxy.scrollTo(current, anchor: UnitPoint(x: 0.5, y: 0.3)) }
            }
            .translatingLyrics(lyrics, enabled: translate, into: $translation)
            .task(id: "\(item?.id ?? "")|\(lyrics.lines.count)|\(geniusToken.isEmpty)") {
                annotated = [:]
                guard let item, !geniusToken.isEmpty,
                      case .found(let info) = await GeniusStore.shared.info(for: item) else { return }
                geniusURL = info.url
                let map = info.referents(for: lyrics)
                withAnimation { annotated = map }
            }
            .task(id: "\(item?.id ?? "")|\(analysisOn)|\(showChords)|\(notation)") {
                chordLine = [:]
                songAnalysis = nil
                guard canShowChords, let item else { return }
                songAnalysis = await MusicAnalyzer.shared.cached(item.id)
                if songAnalysis == nil, showChords, let url = AppModel.shared.downloads.localURL(for: item.id) {
                    analyzingChords = true
                    songAnalysis = await MusicAnalyzer.shared.analysis(id: item.id, url: url)
                    analyzingChords = false
                }
                if let a = songAnalysis { chordLine = Self.chordsByLine(lyrics, a, duration: player.duration) }
            }
            .sheet(item: $openAnnotation) { ref in
                AnnotationSheet(referent: ref, songURL: geniusURL)
            }
            .overlay(alignment: .topTrailing) {
              HStack(spacing: 8) {
                // Chords over the lyrics (estimated from the audio).
                if canShowChords && !selecting {
                    Button {
                        withAnimation { showChords.toggle() }
                    } label: {
                        Group {
                            if showChords && analyzingChords {
                                ProgressView().tint(.white).controlSize(.small)
                            } else {
                                Image(systemName: "guitars")
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(showChords ? 0.35 : 0.15), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showChords ? "Ocultar acordes" : "Ver acordes")
                }
                // Genius: highlight lines that have an explanation.
                if !annotated.isEmpty && !selecting {
                    Button {
                        withAnimation { showAnnotations.toggle() }
                    } label: {
                        Image(systemName: "text.bubble")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(.white.opacity(showAnnotations ? 0.35 : 0.15), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showAnnotations ? "Ocultar anotaciones de Genius" : "Ver anotaciones de Genius")
                }
                if LyricsTranslation.isAvailable && !selecting {
                    Button {
                        withAnimation { translate.toggle() }
                    } label: {
                        Group {
                            if translate && translation.busy {
                                ProgressView().tint(.white).controlSize(.small)
                            } else {
                                Image(systemName: "translate")
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(translate ? 0.35 : 0.15), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(translate ? "Ocultar traducción" : "Traducir letra")
                }
                // Enters selection mode; tapping again leaves it.
                Button {
                    withAnimation {
                        selecting.toggle()
                        selected = nil
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(selecting ? 0.35 : 0.15), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(selecting ? "Salir de la selección" : "Seleccionar letra para compartir")
              }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting && selected != nil {
                    shareButton(lyrics)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            // Small tap on long-press and each line picked/unpicked.
            .sensoryFeedback(.impact(weight: .light, intensity: 0.7), trigger: selected) { _, new in
                new != nil
            }
            .sensoryFeedback(.warning, trigger: rejectTick)
        }
    }

    private func lineView(_ line: Lyrics.Line, isCurrent: Bool, synced: Bool, nextStart: TimeInterval?,
                          translation: String?) -> some View {
        let isSelected = selected?.contains(line.id) ?? false
        let annotation = showAnnotations && !selecting ? annotated[line.id] : nil
        let opacity: Double = selecting
            ? (isSelected ? 1 : (canReach(line) ? 0.4 : 0.2))
            : (synced ? (isCurrent ? 1 : 0.35) : 0.9)
        return VStack(alignment: .leading, spacing: 4) {
            if showChords, !selecting, let chords = chordLine[line.id] {
                Text(chords)
                    .font(.system(size: 17, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.yellow.opacity(0.95))
            }
            Group {
                if isCurrent, !selecting,
                   let words = line.words ?? (estimateWords ? EstimatedWords.make(for: line, nextStart: nextStart) : nil) {
                    KaraokeLine(words: words, lineEnd: nextStart)
                } else {
                    Text(line.text.isEmpty ? "♪" : line.text)
                }
            }
            .font(.system(size: 28, weight: .bold))
            if let translation {
                Text(translation)
                    .font(.system(size: 19, weight: .semibold))
                    .opacity(0.65)
                    .transition(.opacity)
            }
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, selecting ? 8 : 0)
            .padding(.horizontal, selecting ? 12 : 0)
            .background {
                if selecting && isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.18))
                } else if annotation != nil {
                    // Like Genius: annotated lines are highlighted.
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.white.opacity(0.16))
                        .padding(.horizontal, -8)
                        .padding(.vertical, -4)
                }
            }
            .opacity(annotation != nil ? max(opacity, 0.75) : opacity)
            .scaleEffect(isCurrent ? 1.0 : 0.97, anchor: .leading)
            .animation(.easeOut(duration: 0.3), value: isCurrent)
            .contentShape(Rectangle())
            .onTapGesture {
                if selecting {
                    toggle(line)
                } else if let annotation {
                    openAnnotation = annotation
                } else if let start = line.start {
                    player.seek(to: start)
                }
            }
            .onLongPressGesture(minimumDuration: 0.25) {
                guard !line.text.isEmpty else { return }
                withAnimation {
                    selecting = true
                    selected = line.id...line.id
                }
            }
    }

    /// The chords played while each line is sung.
    static func chordsByLine(_ lyrics: Lyrics, _ a: SongAnalysis, duration: TimeInterval) -> [Int: String] {
        let solfege = ChordNames.useSolfege
        let timed = lyrics.lines.filter { $0.start != nil }
        var out: [Int: String] = [:]
        for (i, line) in timed.enumerated() {
            let s = line.start!
            let e = i + 1 < timed.count ? timed[i + 1].start! : (duration > 0 ? duration : s + 8)
            var names: [String] = []
            for c in a.chords where c.root >= 0 && c.end > s + 0.1 && c.start < e - 0.1 {
                let n = ChordNames.name(c, solfege: solfege)
                if names.last != n { names.append(n) }
            }
            if !names.isEmpty { out[line.id] = names.joined(separator: "   ") }
        }
        return out
    }

    /// Whether tapping this line can grow the block to include it.
    private func canReach(_ line: Lyrics.Line) -> Bool {
        guard let r = selected else { return true }
        let span = max(r.upperBound, line.id) - min(r.lowerBound, line.id) + 1
        return span <= Self.maxSelection
    }

    /// Tapping outside the block grows it up to that line (filling any gap);
    /// tapping its first/last line removes it; tapping a middle line trims the
    /// block so it ends there.
    private func toggle(_ line: Lyrics.Line) {
        withAnimation(.easeOut(duration: 0.2)) {
            guard let r = selected else {
                if !line.text.isEmpty { selected = line.id...line.id }
                return
            }
            let i = line.id
            if r.contains(i) {
                if r.count == 1 {
                    selected = nil
                    selecting = false // last line removed → leave
                } else if i == r.lowerBound {
                    selected = (i + 1)...r.upperBound
                } else if i == r.upperBound {
                    selected = r.lowerBound...(i - 1)
                } else {
                    selected = r.lowerBound...i
                }
            } else if canReach(line) {
                selected = min(r.lowerBound, i)...max(r.upperBound, i)
            } else {
                rejectTick += 1
            }
        }
    }

    private func shareButton(_ lyrics: Lyrics) -> some View {
        Button {
            guard let r = selected else { return }
            // Song order; instrumental "♪" gaps inside the block are skipped.
            let picked = lyrics.lines.filter { r.contains($0.id) && !$0.text.isEmpty }
            guard !picked.isEmpty else { return }
            var selection = LyricsSelection(lines: picked.map(\.text))
            if translate, translation.key == LyricsTranslation.key(for: lyrics) {
                let t = picked.map { translation.lines[$0.id] }
                if t.contains(where: { $0 != nil }) { selection.translations = t }
            }
            let starts = picked.compactMap(\.start)
            if lyrics.isSynced, starts.count == picked.count, let t0 = starts.first, let last = starts.last {
                let next = lyrics.lines.dropFirst(r.upperBound + 1).first { $0.start != nil }?.start
                let songEnd = player.duration > 0 ? player.duration : last + 5
                let end = min(next ?? songEnd, last + 5)
                selection.start = t0
                selection.offsets = starts.map { $0 - t0 }
                selection.duration = max(end - t0, last - t0 + 1.5)
            }
            onShare(selection)
            withAnimation { selecting = false; selected = nil }
        } label: {
            Label("Compartir", systemImage: "square.and.arrow.up")
                .font(.headline)
                .padding(.horizontal, 26)
                .padding(.vertical, 13)
                .background(.white, in: Capsule())
                .foregroundStyle(.black)
                .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }
}

/// Approximate word timings for lyrics synced only by line: the line's
/// time is split among its words by their syllables (vowel groups), at a
/// natural singing pace so a long instrumental gap after the line doesn't
/// stretch it out.
enum EstimatedWords {
    static let settingKey = "lotta.lyrics.estimateWords"

    static func make(for line: Lyrics.Line, nextStart: TimeInterval?) -> [Lyrics.Word]? {
        guard let start = line.start else { return nil }
        // Words keep their trailing space so they join back into the text.
        var tokens: [String] = []
        var cur = ""
        for ch in line.text {
            if ch == " ", !cur.isEmpty, cur.last != " " { cur.append(ch); continue }
            if cur.last == " " { tokens.append(cur); cur = "" }
            cur.append(ch)
        }
        if !cur.isEmpty { tokens.append(cur) }
        guard tokens.count > 1 || (tokens.first?.count ?? 0) > 1 else { return nil }

        let weights = tokens.map { weight(of: $0) }
        let total = weights.reduce(0, +)
        guard total > 0 else { return nil }
        // ~4 syllables per second, a bit slower for short lines.
        let natural = total * 0.25 + 0.3
        let sung: TimeInterval
        if let next = nextStart, next > start {
            sung = min((next - start) * 0.92, natural * 1.5)
        } else {
            sung = natural
        }

        var words: [Lyrics.Word] = []
        var t = start
        for (tok, w) in zip(tokens, weights) {
            let d = sung * w / total
            words.append(Lyrics.Word(text: tok, start: t, end: t + d))
            t += d
        }
        return words
    }

    /// Syllables (vowel groups), plus a little for length so long consonant
    /// clusters count. Punctuation and spaces weigh nothing.
    private static func weight(of word: String) -> Double {
        let vowels = Set("aeiouyáéíóúüàèìòùâêîôûäëïöAEIOUYÁÉÍÓÚÜÀÈÌÒÙÂÊÎÔÛÄËÏÖ")
        var syllables = 0, letters = 0, inVowel = false
        for ch in word {
            guard ch.isLetter || ch.isNumber else { inVowel = false; continue }
            letters += 1
            if vowels.contains(ch) {
                if !inVowel { syllables += 1 }
                inVowel = true
            } else {
                inVowel = false
            }
        }
        guard letters > 0 else { return 0 }
        return Double(max(syllables, 1)) + Double(letters) * 0.1
    }
}

/// The line being sung, animated word by word following the song.
struct KaraokeLine: View {
    let words: [Lyrics.Word]
    /// When the next line starts: end of the last word if it has none.
    let lineEnd: TimeInterval?

    @EnvironmentObject private var player: Player
    /// Last time reported by the player and when, to move smoothly between
    /// its updates (every 0.25 s).
    @State private var anchor: (time: TimeInterval, date: Date) = (0, .distantPast)

    private static let dim = 0.35

    var body: some View {
        // 30 fps looks as smooth for a word fill and costs half the battery.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !player.isPlaying)) { ctx in
            let t = player.isPlaying
                ? anchor.time + min(max(ctx.date.timeIntervalSince(anchor.date), 0), 0.5)
                : player.currentTime
            text(at: t)
        }
        .onChange(of: player.currentTime, initial: true) { _, new in
            anchor = (new, Date())
        }
    }

    private func text(at t: TimeInterval) -> some View {
        WordFlow {
            ForEach(Array(words.enumerated()), id: \.offset) { i, w in
                let end = w.end ?? (i + 1 < words.count ? words[i + 1].start : lineEnd) ?? w.start + 0.6
                KaraokeWord(text: w.text, progress: min(max((t - w.start) / max(end - w.start, 0.05), 0), 1),
                            duration: end - w.start, dim: Self.dim)
            }
        }
    }
}

/// One word of the karaoke line: fills left to right with a soft edge while
/// it's sung, rises a little as it starts, and long held words glow.
private struct KaraokeWord: View {
    let text: String
    let progress: Double
    let duration: TimeInterval
    let dim: Double

    private static let feather = 0.25

    var body: some View {
        // Ease-out lift during the first part of the word, then it stays up.
        let rise = 1 - pow(1 - min(progress * 2.5, 1), 3)
        // Glow only while a long word is being held.
        let glow = duration > 1 && progress > 0 && progress < 1 ? sin(progress * .pi) : 0
        // Gradient edge moves from just before the word to just after it.
        let edge = -Self.feather + progress * (1 + 2 * Self.feather)
        Text(text)
            .foregroundStyle(.white.opacity(dim))
            .overlay {
                Text(text)
                    .foregroundStyle(.white)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .white, location: min(max(edge, 0), 1)),
                            .init(color: .clear, location: min(max(edge + Self.feather, 0), 1)),
                        ], startPoint: .leading, endPoint: .trailing)
                    }
            }
            .shadow(color: .white.opacity(0.6 * glow), radius: 8 * glow)
            .scaleEffect(1 + 0.04 * glow, anchor: .bottom)
            .offset(y: -3 * rise)
    }
}

/// Lays words out left to right, wrapping to a new row when one doesn't fit
/// (each word carries its own trailing space, like `Text` would wrap).
private struct WordFlow: Layout {
    var lineSpacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].items.isEmpty, rows[rows.count - 1].width + size.width > width {
                rows.append(Row())
            }
            rows[rows.count - 1].items.append(i)
            rows[rows.count - 1].width += size.width
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
        }
        return rows
    }
}

// MARK: - Share card

enum CardStyle: String, CaseIterable, Identifiable {
    case color, artwork, cover, light, photo, video
    var id: String { rawValue }
    var label: String {
        switch self {
        case .color: "Color"
        case .artwork: "Portada"
        case .cover: "Álbum"
        case .light: "Claro"
        case .photo: "Foto"
        case .video: "Video"
        }
    }
    /// Styles over the user's own media, where the card can be moved/resized.
    var isMedia: Bool { self == .photo || self == .video }
    /// Styles where the card can be pinched to resize and dragged.
    var isAdjustable: Bool { isMedia || self == .cover }
}

/// Which text a lyric card shows when the lyrics were translated.
enum CardTranslation: String, CaseIterable, Identifiable {
    case original, both, translated
    var id: String { rawValue }
    var label: String {
        switch self {
        case .original: "Original"
        case .both: "Ambas"
        case .translated: "Solo traducción"
        }
    }
}

/// What to draw: everything, or (for video export) only the card on a
/// transparent canvas / only the card's shape as a mask / only what's behind
/// the card (canvas plus the frosted-photo region) for still backgrounds.
enum CardLayer { case full, overlay, mask, background }

/// 9:16 image, story-ready. Rendered with ImageRenderer, so it takes images
/// as UIImage (async views would render empty) and avoids system materials
/// (they don't render there): the frosted glass is a masked, blurred copy.
struct LyricsCard: View {
    let title: String
    let artist: String
    let lines: [String]
    /// Optional translation shown under each line (same order as `lines`).
    var translations: [String?]? = nil
    let artwork: UIImage?
    let baseColor: UIColor
    let style: CardStyle
    var photo: UIImage? = nil
    /// Card size relative to the default (fonts, padding and width scale together,
    /// so lines wrap the same way at every size).
    var cardScale: CGFloat = 1
    /// Card position as a fraction of the canvas width (so preview → export match).
    var cardOffset: CGSize = .zero
    var width: CGFloat = 360
    var layer: CardLayer = .full
    /// Per-line opacity for animated lyrics (nil = all lines fully visible).
    /// Hidden lines keep their space so the card never changes size.
    var lineOpacities: [Double]? = nil
    /// Animated mode: the card is one line tall (the tallest line) and lines
    /// replace each other in place.
    var singleLine = false
    /// Live preview over video: frosted glass with a real material.
    var liveGlass = false

    static let scaleRange: ClosedRange<CGFloat> = 0.5...1.15

    private var offsetPoints: CGSize { CGSize(width: cardOffset.width * width, height: cardOffset.height * width) }

    private var s: CGFloat { width / 360 }
    /// Metric unit for everything inside the card.
    private var k: CGFloat { s * cardScale }
    private var sidePadding: CGFloat { max(8 * s, (width - (width - 52 * s) * cardScale) / 2) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 18 * k, style: .continuous) }
    private var isGlass: Bool { (style == .photo && photo != nil) || style == .video }

    private var cardColor: UIColor {
        switch style {
        case .color: baseColor.adjusted(brightness: 0.45...0.7, minSaturation: 0.4)
        case .artwork, .cover, .photo, .video: .black
        case .light: UIColor(white: 0.97, alpha: 1)
        }
    }

    private var foreground: Color {
        switch style {
        case .light: .black
        case .artwork, .cover, .photo, .video: .white
        case .color: cardColor.luminance > 0.62 ? .black : .white
        }
    }

    var body: some View {
        ZStack {
            switch layer {
            case .full:
                canvas
                if isGlass, let photo {
                    // Same photo, blurred, visible only where the card is.
                    FillImage(image: photo, blur: 15 * s).mask { cardShapeMask }
                }
                card.padding(.horizontal, sidePadding).offset(offsetPoints)
            case .overlay:
                Color.clear
                card.padding(.horizontal, sidePadding).offset(offsetPoints)
            case .mask:
                Color.clear
                cardShapeMask
            case .background:
                canvas
                if isGlass, let photo {
                    FillImage(image: photo, blur: 15 * s).mask { cardShapeMask }
                }
            }
        }
        .frame(width: width, height: width * 16 / 9)
        .clipped()
    }

    private var cardShapeMask: some View {
        content.background(Color.black).clipShape(shape)
            .padding(.horizontal, sidePadding)
            .offset(offsetPoints)
    }

    @ViewBuilder private var canvas: some View {
        switch style {
        case .artwork, .cover:
            ZStack {
                if let artwork { FillImage(image: artwork, blur: 40 * s) }
                Color.black.opacity(0.35)
            }
        case .photo:
            if let photo {
                FillImage(image: photo)
            } else {
                Color(uiColor: baseColor.adjusted(brightness: 0.18...0.32, minSaturation: 0.3))
            }
        case .color, .video:
            Color(uiColor: baseColor.adjusted(brightness: 0.18...0.32, minSaturation: 0.3))
        case .light:
            Color(uiColor: baseColor.adjusted(brightness: 0.55...0.8, minSaturation: 0.3))
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 20 * k) {
            HStack(spacing: 12 * k) {
                Group {
                    if let artwork {
                        Image(uiImage: artwork).resizable().scaledToFill()
                    } else {
                        Color.gray
                    }
                }
                .frame(width: 46 * k, height: 46 * k)
                .clipShape(RoundedRectangle(cornerRadius: 6 * k, style: .continuous))

                VStack(alignment: .leading, spacing: 2 * k) {
                    Text(title).font(.system(size: 15 * k, weight: .bold)).lineLimit(1)
                    Text(artist).font(.system(size: 14 * k, weight: .semibold)).opacity(0.75).lineLimit(1)
                }
            }

            lyricLines
            .font(.system(size: (singleLine || lines.count <= 4 ? 26 : 22) * k, weight: .heavy))
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22 * k)
    }

    @ViewBuilder private var lyricLines: some View {
        if singleLine {
            ZStack(alignment: .leading) {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in lyricLine(line, i) }
            }
        } else {
            VStack(alignment: .leading, spacing: 4 * k) {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in lyricLine(line, i) }
            }
        }
    }

    private var hasTranslations: Bool { translations?.contains { $0 != nil } ?? false }

    private func lyricLine(_ line: String, _ i: Int) -> some View {
        let translation = translations.flatMap { $0.indices.contains(i) ? $0[i] : nil }
        return VStack(alignment: .leading, spacing: 2 * k) {
            Text(line)
                .lineSpacing(4 * k)
            if let translation {
                Text(translation)
                    .font(.system(size: (singleLine || lines.count <= 4 ? 17 : 15) * k, weight: .semibold))
                    .lineSpacing(2 * k)
                    .opacity(0.7)
            }
        }
            .padding(.bottom, hasTranslations && !singleLine && i < lines.count - 1 ? 6 * k : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .opacity(lineOpacities.map { $0.indices.contains(i) ? $0[i] : 1 } ?? 1)
    }

    @ViewBuilder private var card: some View {
        if style == .cover { coverCard } else { boxCard }
    }

    /// "Álbum": the cover itself is the card; lyrics sit inside it, bottom-left,
    /// over a dark gradient. Grows taller than square only if the text needs it.
    private var coverCard: some View {
        let side = width - 2 * sidePadding
        return VStack(alignment: .leading, spacing: 14 * k) {
            lyricLines
                .font(.system(size: (singleLine || lines.count <= 4 ? 24 : 20) * k, weight: .heavy))
            VStack(alignment: .leading, spacing: 1 * k) {
                Text(title).font(.system(size: 13 * k, weight: .bold)).lineLimit(1)
                Text(artist).font(.system(size: 12 * k, weight: .semibold)).opacity(0.75).lineLimit(1)
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.35), radius: 4 * k, y: 1 * k)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20 * k)
        .frame(minHeight: side, alignment: .bottomLeading)
        .background {
            ZStack {
                if let artwork { FillImage(image: artwork) } else { Color(uiColor: baseColor) }
                LinearGradient(stops: [.init(color: .clear, location: 0.25),
                                       .init(color: .black.opacity(0.75), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .clipShape(shape)
        .shadow(color: .black.opacity(0.3), radius: 20 * k, y: 10 * k)
    }

    private var boxCard: some View {
        content
            .shadow(color: isGlass ? .black.opacity(0.35) : .clear, radius: 6 * k, y: 1 * k)
            .background {
                if isGlass {
                    ZStack {
                        if liveGlass { Rectangle().fill(.ultraThinMaterial).environment(\.colorScheme, .dark).opacity(0.75) }
                        Color.black.opacity(0.08)
                        LinearGradient(colors: [.white.opacity(0.12), .white.opacity(0.02)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                } else {
                    ZStack {
                        Color(uiColor: cardColor)
                        if style == .artwork, let artwork {
                            FillImage(image: artwork, blur: 18 * k)
                            Color.black.opacity(0.4)
                        }
                    }
                }
            }
            .clipShape(shape)
            .overlay { if isGlass { shape.stroke(.white.opacity(0.35), lineWidth: 1 * k) } }
            .shadow(color: .black.opacity(isGlass ? 0.15 : 0.25), radius: 20 * k, y: 10 * k)
    }
}

/// Aspect-fill image that never affects layout size (an overflowing
/// scaledToFill image shifts ImageRenderer output and crops the card).
private struct FillImage: View {
    let image: UIImage
    var blur: CGFloat = 0

    var body: some View {
        Color.clear
            .overlay {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: blur, opaque: true)
            }
            .clipped()
    }
}

struct LyricsShareView: View {
    @EnvironmentObject private var downloads: DownloadManager
    let item: BaseItem
    let selection: LyricsSelection
    private var lines: [String] { selection.lines }
    /// Lines drawn on the card: original, or the translation (falling back
    /// to the original for lines that didn't change).
    private var cardLines: [String] {
        guard translationMode == .translated, let t = selection.translations else { return lines }
        return lines.indices.map { (t.indices.contains($0) ? t[$0] : nil) ?? lines[$0] }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var style: CardStyle = .color
    @State private var artwork: UIImage?
    @State private var baseColor: UIColor = .darkGray
    @State private var photo: UIImage?
    @State private var photoItem: PhotosPickerItem?
    @State private var showPicker = false
    @State private var cardScale: CGFloat = 1
    @State private var cardOffset: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    @State private var drag: CGSize = .zero
    @State private var isDragging = false
    @State private var snapX = false
    @State private var snapY = false
    @State private var snapCount = 0
    @State private var rendered: UIImage?
    @State private var toast: String?
    // Video style
    @State private var videoURL: URL?
    @State private var videoLength: Double = 0
    /// Where the used part of the gallery video starts (seconds).
    @State private var videoStart: Double = 0
    /// Same as videoStart, but only updated when a drag ends (drives the preview).
    @State private var committedStart: Double = 0
    @State private var pickingVideo = false
    @State private var loadingMedia = false
    @State private var exporting = false
    @State private var exported: ExportedVideo?
    @State private var shareFile: ShareableFile?
    // Animated lyrics (lines appear at their synced time)
    @State private var animated = false
    @State private var animationStart = Date()
    @State private var withSong = true
    @State private var translationMode: CardTranslation = .both
    @State private var song: (url: URL, temporary: Bool)?
    @State private var exportPhase = "Creando video…"
    @State private var exportTask: Task<Void, Never>?

    private var timeline: LyricTimeline? {
        guard let offsets = selection.offsets, let duration = selection.duration else { return nil }
        return LyricTimeline(offsets: offsets, duration: duration)
    }

    /// How much of the gallery video is used: the lyric fragment when
    /// animated, otherwise up to 15 s.
    private var clipLength: Double {
        let wanted = animated ? (timeline?.duration ?? VideoCardExporter.maxDuration) : VideoCardExporter.maxDuration
        return videoLength > 0 ? min(wanted, videoLength) : wanted
    }

    /// Keeps the chosen part inside the video when the clip length changes.
    private func clampVideoStart() {
        let maxStart = max(0, videoLength - clipLength)
        if videoStart > maxStart { videoStart = maxStart }
        committedStart = videoStart
    }

    /// Result is a video: video background and/or animated lyrics.
    private var makesVideo: Bool { style == .video || animated }

    private struct ExportedVideo {
        struct Key: Equatable {
            let style: CardStyle; let video: URL?; let videoStart: Double; let photo: Int?
            let scale: CGFloat; let offset: CGSize; let animated: Bool; let withSong: Bool
            let translation: CardTranslation
        }
        let key: Key
        let url: URL
    }

    private var isMovable: Bool {
        (style == .photo && photo != nil) || (style == .video && videoURL != nil) || style == .cover
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                preview
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
                    .contentShape(Rectangle())
                    .overlay { guides }
                    .gesture(cardGesture, including: isMovable ? .all : .subviews)
                    .sensoryFeedback(.impact(weight: .light, intensity: 0.8), trigger: snapCount)
                    .onTapGesture(count: 2) {
                        guard style.isAdjustable else { return }
                        cardScale = 1
                        cardOffset = .zero
                        render()
                    }

                Picker("Estilo", selection: $style) {
                    ForEach(CardStyle.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)

                if style == .video {
                    VStack(spacing: 6) {
                        if let videoURL, videoLength > clipLength + 0.5 {
                            VideoTrimmer(url: videoURL, videoLength: videoLength, clipLength: clipLength,
                                         start: $videoStart) { committedStart = videoStart }
                        } else {
                            Text(videoURL == nil ? "Video o Live Photo · si el video es largo, eliges qué parte usar"
                                                 : "Pellizca para cambiar el tamaño · arrastra para moverla")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button { openPicker(video: true) } label: {
                            if loadingMedia {
                                ProgressView()
                            } else {
                                Label(videoURL == nil ? "Elegir video o Live Photo" : "Cambiar video",
                                      systemImage: "video")
                                    .font(.subheadline.weight(.medium))
                            }
                        }
                        .disabled(loadingMedia)
                    }
                } else if style == .cover {
                    Text("Pellizca para cambiar el tamaño · arrastra para moverla")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if style == .photo {
                    VStack(spacing: 6) {
                        if photo != nil {
                            Text("Pellizca para cambiar el tamaño · arrastra para moverla")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button { openPicker(video: false) } label: {
                            Label(photo == nil ? "Elegir foto de la galería" : "Cambiar foto",
                                  systemImage: "photo.on.rectangle")
                                .font(.subheadline.weight(.medium))
                        }
                    }
                }

                if selection.translations != nil {
                    Picker("Traducción", selection: $translationMode) {
                        ForEach(CardTranslation.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: translationMode) { _, _ in render() }
                }

                if selection.offsets != nil { animationToggle }

                if makesVideo {
                    videoButtons
                } else {
                HStack(spacing: 12) {
                    if let rendered {
                        ShareLink(item: Image(uiImage: rendered),
                                  preview: SharePreview(item.title, image: Image(uiImage: rendered))) {
                            Label("Compartir", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button {
                        Task { await save() }
                    } label: {
                        Label("Guardar en Fotos", systemImage: "photo.badge.arrow.down").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(rendered == nil)
                }
                .controlSize(.large)
                }
            }
            .padding(20)
            .frame(maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .bottom) {
                if let toast {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("Compartir letra")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } }
            }
            .task {
                artwork = await ArtworkCache.shared.image(for: item.artworkItemId, size: ArtworkSize.large)
                baseColor = artwork?.averageColor ?? .darkGray
                render()
            }
            .onChange(of: style) { _, new in
                if new == .photo && photo == nil { openPicker(video: false) }
                if new == .video && videoURL == nil { openPicker(video: true) }
                render()
            }
            .photosPicker(isPresented: $showPicker, selection: $photoItem,
                          matching: pickingVideo ? .any(of: [.videos, .livePhotos]) : .images)
            .onChange(of: showPicker) { _, open in
                guard !open else { return }
                // Closed the picker without choosing anything → back to the previous look.
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard photoItem == nil, !loadingMedia else { return }
                    if (style == .photo && photo == nil) || (style == .video && videoURL == nil) { style = .color }
                }
            }
            .onChange(of: photoItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    if pickingVideo { await loadVideo(newItem) } else { await loadPhoto(newItem) }
                    photoItem = nil
                }
            }
            .sheet(item: $shareFile) { file in
                ShareSheet(items: [file.url]).presentationDetents([.medium, .large])
            }
            .onDisappear {
                exportTask?.cancel() // stop a render nobody will see
                let tempSong = song?.temporary == true ? song?.url : nil
                for url in [videoURL, exported?.url, tempSong].compactMap({ $0 }) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        .environment(\.colorScheme, .light)
    }

    static let previewWidth: CGFloat = 250

    @ViewBuilder private var preview: some View {
        if animated, let timeline {
            // Plays the fragment on a loop (with a short pause at the end).
            TimelineView(.animation) { ctx in
                let t = ctx.date.timeIntervalSince(animationStart)
                    .truncatingRemainder(dividingBy: timeline.duration + 0.8)
                previewCard(opacities: timeline.opacities(at: min(t, timeline.duration)))
            }
        } else {
            previewCard(opacities: nil)
        }
    }

    @ViewBuilder private func previewCard(opacities: [Double]?) -> some View {
        if style == .video, let videoURL {
            ZStack {
                LoopingVideoView(url: videoURL, range: committedStart...(committedStart + clipLength))
                card(width: Self.previewWidth, live: true, layer: .overlay, liveGlass: true,
                     opacities: opacities)
            }
            .frame(width: Self.previewWidth, height: Self.previewWidth * 16 / 9)
        } else {
            card(width: Self.previewWidth, live: true, opacities: opacities)
        }
    }

    private var animationToggle: some View {
        VStack(spacing: 4) {
            Toggle(isOn: $animated) {
                Label("Letra animada", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(!selection.canAnimate)
            .onChange(of: animated) { _, on in
                if on { animationStart = Date() }
                clampVideoStart()
            }
            if animated {
                Toggle(isOn: $withSong) {
                    Label("Con el audio de la canción", systemImage: "music.note")
                        .font(.subheadline.weight(.medium))
                }
            }
            let seconds = Int((selection.duration ?? 0).rounded(.up))
            Text(selection.canAnimate
                 ? "Una línea a la vez, al ritmo de la canción · video de \(seconds) s"
                 : "El fragmento dura \(seconds) s. Selecciona menos líneas (máximo \(Int(LyricsSelection.maxVideoDuration)) s).")
                .font(.caption)
                .foregroundStyle(selection.canAnimate ? Color.secondary : Color.red)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Size/position only apply to photo/video styles; `live` adds the in-flight gesture.
    private func card(width: CGFloat, live: Bool = false, layer: CardLayer = .full,
                      liveGlass: Bool = false, opacities: [Double]? = nil) -> LyricsCard {
        let movable = style.isAdjustable
        return LyricsCard(title: item.title, artist: item.trackArtist, lines: cardLines,
                          translations: translationMode == .both ? selection.translations : nil,
                          artwork: artwork, baseColor: baseColor, style: style, photo: photo,
                          cardScale: movable ? (live ? liveScale : cardScale) : 1,
                          cardOffset: movable ? (live ? liveOffset : cardOffset) : .zero,
                          width: width, layer: layer, lineOpacities: opacities, singleLine: animated,
                          liveGlass: liveGlass)
    }

    private var videoButtons: some View {
        HStack(spacing: 12) {
            Button {
                exportTask = Task { if let url = await exportVideo() { shareFile = ShareableFile(url: url) } }
            } label: {
                Label("Compartir", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Button {
                exportTask = Task {
                    guard let url = await exportVideo() else { return }
                    let ok = await PhotoSaver.saveVideo(url)
                    await showToast(ok ? "Video guardado en Fotos" : "Permite el acceso a Fotos en Ajustes")
                }
            } label: {
                Label("Guardar en Fotos", systemImage: "photo.badge.arrow.down").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .controlSize(.large)
        .disabled((style == .video && videoURL == nil) || exporting)
        .overlay {
            if exporting {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(exportPhase).font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
            }
        }
    }

    private func openPicker(video: Bool) {
        pickingVideo = video
        showPicker = true
    }

    private func clampScale(_ v: CGFloat) -> CGFloat {
        min(max(v, LyricsCard.scaleRange.lowerBound), LyricsCard.scaleRange.upperBound)
    }

    private func clampOffset(_ o: CGSize) -> CGSize {
        CGSize(width: min(max(o.width, -0.42), 0.42), height: min(max(o.height, -0.75), 0.75))
    }

    private var liveScale: CGFloat { clampScale(cardScale * pinch) }

    // Magnetic center guides, with hysteresis: the card grabs the guide when
    // within `snapIn` and only lets go past `snapOut` (you have to mean it).
    static let snapIn: CGFloat = 0.03   // ≈ 7 pt on the preview
    static let snapOut: CGFloat = 0.11  // ≈ 27 pt on the preview

    private var rawOffset: CGSize {
        clampOffset(CGSize(width: cardOffset.width + drag.width / Self.previewWidth,
                           height: cardOffset.height + drag.height / Self.previewWidth))
    }

    private var liveOffset: CGSize {
        var o = rawOffset
        if snapX { o.width = 0 }
        if snapY { o.height = 0 }
        return o
    }

    private func updateSnaps() {
        let r = rawOffset
        let newX = abs(r.width) < (snapX ? Self.snapOut : Self.snapIn)
        let newY = abs(r.height) < (snapY ? Self.snapOut : Self.snapIn)
        if (newX && !snapX) || (newY && !snapY) { snapCount += 1 }
        snapX = newX
        snapY = newY
    }

    @ViewBuilder private var guides: some View {
        if isDragging && style.isAdjustable {
            ZStack {
                if snapX {
                    Rectangle().fill(.yellow).frame(width: 1).frame(maxHeight: .infinity)
                }
                if snapY {
                    Rectangle().fill(.yellow).frame(height: 1).frame(maxWidth: .infinity)
                }
            }
            .shadow(color: .black.opacity(0.4), radius: 1)
            .allowsHitTesting(false)
        }
    }

    private var cardGesture: some Gesture {
        MagnifyGesture()
            .updating($pinch) { value, state, _ in state = value.magnification }
            .onEnded { value in
                cardScale = clampScale(cardScale * value.magnification)
                render()
            }
            .simultaneously(with:
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        if !isDragging {
                            // Starting on a guide counts as attached to it.
                            isDragging = true
                            snapX = cardOffset.width == 0
                            snapY = cardOffset.height == 0
                        }
                        drag = value.translation
                        updateSnaps()
                    }
                    .onEnded { _ in
                        cardOffset = liveOffset
                        drag = .zero
                        isDragging = false
                        render()
                    }
            )
    }

    private func loadPhoto(_ pick: PhotosPickerItem?) async {
        guard let pick,
              let data = try? await pick.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else { return }
        // Big camera photos make rendering slow; 1920px covers the 1080×1920 output.
        let maxSide: CGFloat = 1920
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let target = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        photo = await image.byPreparingThumbnail(ofSize: target) ?? image
        render()
    }

    private func loadVideo(_ pick: PhotosPickerItem) async {
        loadingMedia = true
        defer { loadingMedia = false }
        // A video, or else the moving part of a Live Photo.
        var picked = (try? await pick.loadTransferable(type: PickedMovie.self))??.url
        if picked == nil { picked = await LivePhotoVideo.extract(from: pick) }
        guard let movieURL = picked else {
            if videoURL == nil { style = .color }
            await showToast("No se pudo abrir el video")
            return
        }
        let movie = PickedMovie(url: movieURL)
        let seconds = await VideoCardExporter.duration(of: movie.url) ?? .infinity
        guard seconds <= VideoCardExporter.maxSourceDuration else {
            try? FileManager.default.removeItem(at: movie.url)
            if videoURL == nil { style = .color }
            await showToast(seconds.isFinite ? "Ese video es muy largo. Elige uno de máximo 5 min"
                                             : "No se pudo leer el video")
            return
        }
        if let old = videoURL { try? FileManager.default.removeItem(at: old) }
        videoLength = seconds
        videoStart = 0
        committedStart = 0
        videoURL = movie.url
    }

    /// Videos shorter than this (Live Photos are ~3 s) are looped in the export.
    static let shortClip: Double = 6
    static let loopTarget: Double = 9

    /// Renders the MP4 for the current look (reused if nothing changed).
    private func exportVideo() async -> URL? {
        if style == .video && videoURL == nil { return nil }
        let key = ExportedVideo.Key(style: style, video: style == .video ? videoURL : nil, videoStart: videoStart,
                                    photo: photo.map { ObjectIdentifier($0).hashValue },
                                    scale: cardScale, offset: cardOffset, animated: animated,
                                    withSong: animated && withSong,
                                    translation: selection.translations == nil ? .original : translationMode)
        if let exported, exported.key == key { return exported.url }
        exporting = true
        defer { exporting = false }
        do {
            let url: URL
            if animated, let timeline {
                // One overlay per step: nothing, line 1, lines 1-2 (1 dimmed)…
                let states = (0...lines.count).compactMap { renderLayer(.overlay, opacities: timeline.state($0)) }
                let background: CardVideoWriter.Background
                if style == .video, let videoURL, let mask = renderLayer(.mask) {
                    background = .video(videoURL, start: videoStart, mask: mask, blur: 34)
                } else if let still = renderLayer(.background) {
                    background = .still(still)
                } else { return nil }
                var audio: (url: URL, start: Double)?
                if withSong, let start = selection.start {
                    if song == nil {
                        exportPhase = "Obteniendo la canción…"
                        song = try? await SongAudio.file(for: item, downloads: downloads)
                    }
                    if let song { audio = (song.url, start) }
                    else { await showToast("No se pudo obtener la canción; el video va sin audio") }
                }
                exportPhase = "Creando video…"
                url = try await CardVideoWriter.write(background: background, states: states,
                                                      timeline: timeline, audio: audio) { p in
                    exportPhase = "Creando video… \(Int(p * 100))%"
                }
            } else if let videoURL, videoLength < Self.shortClip,
                      let overlay = renderLayer(.overlay), let mask = renderLayer(.mask) {
                // Short clips (Live Photos): repeated so the story lasts ~9 s.
                let loops = max(2, Int((Self.loopTarget / videoLength).rounded()))
                url = try await CardVideoWriter.write(
                    background: .video(videoURL, start: 0, mask: mask, blur: 34), states: [overlay],
                    timeline: LyricTimeline(offsets: [], duration: videoLength * Double(loops))) { p in
                    exportPhase = "Creando video… \(Int(p * 100))%"
                }
            } else if let videoURL, let overlay = renderLayer(.overlay), let mask = renderLayer(.mask) {
                url = try await VideoCardExporter.export(video: videoURL, start: videoStart, length: clipLength,
                                                         overlay: overlay, mask: mask, blur: 34)
            } else {
                return nil
            }
            if let old = exported?.url { try? FileManager.default.removeItem(at: old) }
            exported = ExportedVideo(key: key, url: url)
            return url
        } catch {
            await showToast(error.localizedDescription)
            return nil
        }
    }

    private func renderLayer(_ layer: CardLayer, opacities: [Double]? = nil) -> UIImage? {
        let renderer = ImageRenderer(content: card(width: 360, layer: layer, opacities: opacities))
        renderer.scale = 3 // 1080 × 1920
        renderer.isOpaque = false
        return renderer.uiImage
    }

    private func showToast(_ message: String) async {
        withAnimation { toast = message }
        try? await Task.sleep(for: .seconds(2.5))
        withAnimation { if toast == message { toast = nil } }
    }

    private func render() {
        guard style != .video else { return }
        let renderer = ImageRenderer(content: card(width: 360))
        renderer.scale = 3 // 1080 × 1920
        rendered = renderer.uiImage
    }

    private func save() async {
        guard let rendered else { return }
        let ok = await PhotoSaver.save(rendered)
        await showToast(ok ? "Guardada en Fotos" : "Permite el acceso a Fotos en Ajustes")
    }
}

enum PhotoSaver {
    static func save(_ image: UIImage) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            return true
        } catch {
            return false
        }
    }
}

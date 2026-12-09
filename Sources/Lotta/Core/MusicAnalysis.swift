import Accelerate
import AVFoundation

/// Tempo, key, energy and chords of a downloaded song, estimated on the
/// phone by listening to the audio. Approximate: good enough to play along
/// with, not a transcription.
struct SongAnalysis: Codable, Sendable, Equatable {
    /// 2: beat times stored (chord grid).
    static let currentVersion = 2

    struct Chord: Codable, Sendable, Equatable, Hashable {
        var start: Double
        var end: Double
        /// 0 = C … 11 = B; -1 = no chord (silence, drums only…).
        var root: Int
        var minor: Bool
    }

    var version: Int
    /// BPM; 0 when the song has no clear pulse.
    var tempo: Double
    var steadyBeat: Bool
    var keyRoot: Int
    var keyMinor: Bool
    /// 0…1: how clearly the music points to that key.
    var keyConfidence: Double
    /// 0…1, from average loudness.
    var energy: Double
    var chords: [Chord]
    /// Beat times, when the pulse is steady (cells of the chord grid).
    var beats: [Double]?

    /// Chords in order of first appearance, most used first among ties (up to 12).
    var mainChords: [Chord] {
        var time: [String: Double] = [:]
        var first: [String: (Int, Chord)] = [:]
        for (i, c) in chords.enumerated() where c.root >= 0 {
            let k = "\(c.root)\(c.minor)"
            time[k, default: 0] += c.end - c.start
            if first[k] == nil { first[k] = (i, c) }
        }
        let common = time.sorted { $0.value > $1.value }.prefix(12).map(\.key)
        return common.compactMap { first[$0] }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    func chord(at t: Double) -> Chord? {
        chords.first { t >= $0.start && t < $0.end }
    }
}

enum MusicAnalysisSettings {
    static let enabledKey = "lotta.analysis.enabled"
    static let notationKey = "lotta.analysis.notation"

    /// Off by default: analysis costs a few seconds of CPU per song.
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
}

/// Chord and key names, in letters (C, Am) or solfège (Do, Lam).
enum ChordNames {
    static let letters = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
    static let solfege = ["Do", "Do#", "Re", "Mib", "Mi", "Fa", "Fa#", "Sol", "Lab", "La", "Sib", "Si"]

    static var useSolfege: Bool {
        UserDefaults.standard.string(forKey: MusicAnalysisSettings.notationKey) == "solfege"
    }

    static func name(_ c: SongAnalysis.Chord, solfege: Bool = useSolfege) -> String {
        guard c.root >= 0 else { return "–" }
        return (solfege ? Self.solfege : letters)[c.root] + (c.minor ? "m" : "")
    }

    /// "La menor · Am"
    static func key(root: Int, minor: Bool) -> String {
        "\(solfege[root]) \(minor ? "menor" : "mayor") · \(letters[root])\(minor ? "m" : "")"
    }
}

actor MusicAnalyzer {
    static let shared = MusicAnalyzer()

    private let dir: URL = {
        let url = Storage.root.appendingPathComponent("Analysis", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private var memory: [String: SongAnalysis] = [:]
    private var running: [String: Task<SongAnalysis?, Never>] = [:]

    /// Only what's already been analyzed (never starts work).
    func cached(_ id: String) -> SongAnalysis? {
        if let a = memory[id] { return a }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(id + ".json")),
              let a = try? JSONDecoder().decode(SongAnalysis.self, from: data),
              a.version == SongAnalysis.currentVersion else { return nil }
        memory[id] = a
        return a
    }

    /// Cached, or analyzes the file now (once per song, a few seconds).
    func analysis(id: String, url: URL) async -> SongAnalysis? {
        if let a = cached(id) { return a }
        if let task = running[id] { return await task.value }
        let task = Task.detached(priority: .userInitiated) { await ChordDSP.analyze(url: url) }
        running[id] = task
        let result = await task.value
        running[id] = nil
        if let result {
            memory[id] = result
            if let data = try? JSONEncoder().encode(result) {
                try? data.write(to: dir.appendingPathComponent(id + ".json"), options: .atomic)
            }
        }
        return result
    }

    func clearAll() {
        memory = [:]
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}

// MARK: - DSP

enum ChordDSP {
    static let rate = 11025.0
    static let n = 4096
    static let hop = 1024
    static var frameTime: Double { Double(hop) / rate }

    static func analyze(url: URL) async -> SongAnalysis? {
        let asset = AVURLAsset(url: url)
        guard let d = try? await asset.load(.duration), d.seconds.isFinite, d.seconds > 20, d.seconds < 20 * 60,
              let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let samples = AutomixDSP.decode(asset: asset, track: track, rate: rate),
              samples.count > n * 4 else { return nil }
        // Beats and tempo: Automix's analysis works at this same rate.
        let beatsInfo = AutomixDSP.analyze(samples: samples, duration: d.seconds)
        let (chroma, bass, energy) = chromagram(samples)
        guard !chroma.isEmpty else { return nil }

        let key = detectKey(chroma, energy)
        let segments = segmentBounds(duration: d.seconds, beats: beatsInfo?.hasSteadyBeat == true ? beatsInfo?.beats ?? [] : [])
        let chords = detectChords(chroma, bass, energy, segments: segments, key: key)

        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        let db = 20 * log10(Double(max(rms, 1e-6)))
        let energyLevel = max(0, min(1, (db + 30) / 22))

        return SongAnalysis(
            version: SongAnalysis.currentVersion,
            tempo: beatsInfo?.hasSteadyBeat == true ? beatsInfo?.tempo ?? 0 : 0,
            steadyBeat: beatsInfo?.hasSteadyBeat ?? false,
            keyRoot: key.root, keyMinor: key.minor, keyConfidence: key.confidence,
            energy: energyLevel, chords: chords,
            beats: beatsInfo?.hasSteadyBeat == true ? beatsInfo?.beats : nil)
    }

    /// Per frame: 12 pitch-class energies (normalized), the same for the bass
    /// range only, and the frame's loudness.
    private static func chromagram(_ samples: [Float]) -> ([[Float]], [[Float]], [Float]) {
        let half = n / 2
        let log2n = vDSP_Length(12)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return ([], [], []) }
        defer { vDSP_destroy_fftsetup(setup) }
        let frames = (samples.count - n) / hop + 1

        // Bin → pitch class, for 60 Hz–2.1 kHz; bass is below 260 Hz.
        var pc = [Int](repeating: -1, count: half)
        var isBass = [Bool](repeating: false, count: half)
        for k in 1..<half {
            let f = Double(k) * rate / Double(n)
            guard f >= 60, f <= 2100 else { continue }
            let midi = Int((12 * log2(f / 440) + 69).rounded())
            pc[k] = ((midi % 12) + 12) % 12
            isBass[k] = f < 260
        }

        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var frame = [Float](repeating: 0, count: n)
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var mags = [Float](repeating: 0, count: half)
        var chroma: [[Float]] = []
        var bass: [[Float]] = []
        var energy: [Float] = []
        chroma.reserveCapacity(frames)

        samples.withUnsafeBufferPointer { sp in
            let base = sp.baseAddress!
            for f in 0..<frames {
                let src = base + f * hop
                var e: Float = 0
                vDSP_rmsqv(src, 1, &e, vDSP_Length(n))
                vDSP_vmul(src, 1, window, 1, &frame, 1, vDSP_Length(n))
                real.withUnsafeMutableBufferPointer { rp in
                    imag.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        frame.withUnsafeBytes { fb in
                            vDSP_ctoz(fb.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        ip[0] = 0
                        vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(half))
                    }
                }
                var c = [Float](repeating: 0, count: 12)
                var b = [Float](repeating: 0, count: 12)
                for k in 1..<half where pc[k] >= 0 {
                    // Square root: keeps loud partials from drowning the rest.
                    let m = mags[k].squareRoot()
                    c[pc[k]] += m
                    if isBass[k] { b[pc[k]] += m }
                }
                normalize(&c)
                normalize(&b)
                chroma.append(c)
                bass.append(b)
                energy.append(e)
            }
        }
        return (chroma, bass, energy)
    }

    private static func normalize(_ v: inout [Float]) {
        let m = v.max() ?? 0
        guard m > 0 else { return }
        for i in v.indices { v[i] /= m }
    }

    // MARK: Key (Krumhansl–Schmuckler)

    private static let majorProfile: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minorProfile: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    private static func detectKey(_ chroma: [[Float]], _ energy: [Float]) -> (root: Int, minor: Bool, confidence: Double) {
        var total = [Double](repeating: 0, count: 12)
        for (c, e) in zip(chroma, energy) {
            for i in 0..<12 { total[i] += Double(c[i]) * Double(e) }
        }
        var scores: [(Int, Bool, Double)] = []
        for root in 0..<12 {
            for minor in [false, true] {
                let profile = minor ? minorProfile : majorProfile
                let rotated = (0..<12).map { profile[(($0 - root) % 12 + 12) % 12] }
                scores.append((root, minor, pearson(total, rotated)))
            }
        }
        scores.sort { $0.2 > $1.2 }
        let best = scores[0], second = scores[1]
        return (best.0, best.1, max(0, min(1, (best.2 - second.2) * 5 + best.2 * 0.5)))
    }

    private static func pearson(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
        var num = 0.0, da = 0.0, db = 0.0
        for i in a.indices {
            num += (a[i] - ma) * (b[i] - mb)
            da += (a[i] - ma) * (a[i] - ma)
            db += (b[i] - mb) * (b[i] - mb)
        }
        return da > 0 && db > 0 ? num / (da * db).squareRoot() : 0
    }

    // MARK: Chords

    /// Every two beats when the beat is steady, else every 0.75 s.
    private static func segmentBounds(duration: Double, beats: [Double]) -> [Double] {
        var bounds: [Double] = []
        if beats.count >= 16, let firstBeat = beats.first, let lastBeat = beats.last {
            var t = 0.0
            while t < firstBeat { bounds.append(t); t += 0.75 }
            for i in stride(from: 0, to: beats.count, by: 2) { bounds.append(beats[i]) }
            t = lastBeat + 0.75
            while t < duration { bounds.append(t); t += 0.75 }
        } else {
            var t = 0.0
            while t < duration { bounds.append(t); t += 0.75 }
        }
        bounds.append(duration)
        var clean: [Double] = []
        for b in bounds.sorted() where clean.last.map({ b - $0 > 0.2 }) ?? true { clean.append(b) }
        return clean
    }

    private static func detectChords(_ chroma: [[Float]], _ bass: [[Float]], _ energy: [Float],
                                     segments: [Double], key: (root: Int, minor: Bool, confidence: Double)) -> [SongAnalysis.Chord] {
        let ft = frameTime
        let half = Double(n) / rate / 2
        let sortedEnergy = energy.sorted()
        let loud = sortedEnergy.isEmpty ? 0 : sortedEnergy[sortedEnergy.count * 3 / 4]
        let diatonic = diatonicChords(key)

        // 24 chords + "no chord" (state 24).
        var emissions: [[Double]] = []
        for i in 0..<(segments.count - 1) {
            let a = segments[i], b = segments[i + 1]
            var c = [Double](repeating: 0, count: 12), bs = [Double](repeating: 0, count: 12)
            var e = 0.0, count = 0
            let first = max(0, Int(((a - half) / ft).rounded(.up)))
            let last = min(chroma.count - 1, Int(((b - half) / ft).rounded(.down)))
            if first <= last {
                for f in first...last {
                    for p in 0..<12 { c[p] += Double(chroma[f][p]); bs[p] += Double(bass[f][p]) }
                    e += Double(energy[f])
                    count += 1
                }
            }
            if count > 0 { e /= Double(count) }
            let norm = (c.map { $0 * $0 }.reduce(0, +)).squareRoot()
            let bassMax = bs.max() ?? 0
            var row = [Double](repeating: 0, count: 25)
            for root in 0..<12 {
                for minor in [false, true] {
                    let third = (root + (minor ? 3 : 4)) % 12, fifth = (root + 7) % 12
                    // Cosine against a weighted triad (root, third, fifth).
                    var s = norm > 0 ? (c[root] * 1.0 + c[third] * 0.85 + c[fifth] * 0.9) / (norm * 1.576) : 0
                    if bassMax > 0 { s += 0.12 * bs[root] / bassMax }
                    if diatonic.contains(root * 2 + (minor ? 1 : 0)) { s += 0.05 * max(0.3, key.confidence) }
                    row[root * 2 + (minor ? 1 : 0)] = s
                }
            }
            row[24] = loud > 0 && e < Double(loud) * 0.08 ? 1.0 : 0.15
            emissions.append(row)
        }
        guard !emissions.isEmpty else { return [] }

        // Viterbi: changing chord costs a little, so it doesn't flicker.
        let penalty = 0.09
        var score = emissions[0]
        var back: [[Int]] = []
        for t in 1..<emissions.count {
            let bestPrev = score.indices.max { score[$0] < score[$1] }!
            var next = [Double](repeating: 0, count: 25)
            var from = [Int](repeating: 0, count: 25)
            for s in 0..<25 {
                let stay = score[s], jump = score[bestPrev] - penalty
                if stay >= jump { next[s] = stay + emissions[t][s]; from[s] = s }
                else { next[s] = jump + emissions[t][s]; from[s] = bestPrev }
            }
            score = next
            back.append(from)
        }
        var path = [Int](repeating: 0, count: emissions.count)
        path[path.count - 1] = score.indices.max { score[$0] < score[$1] }!
        for t in stride(from: path.count - 1, to: 0, by: -1) { path[t - 1] = back[t - 1][path[t]] }

        var chords: [SongAnalysis.Chord] = []
        for (i, s) in path.enumerated() {
            let a = segments[i], b = segments[i + 1]
            let root = s == 24 ? -1 : s / 2, minor = s != 24 && s % 2 == 1
            if let last = chords.last, last.root == root, last.minor == minor {
                chords[chords.count - 1].end = b
            } else {
                chords.append(SongAnalysis.Chord(start: a, end: b, root: root, minor: minor))
            }
        }
        return chords
    }

    /// State ids (root*2 + minor) of the chords that belong to the key.
    private static func diatonicChords(_ key: (root: Int, minor: Bool, confidence: Double)) -> Set<Int> {
        let r = key.root
        let list: [(Int, Bool)] = key.minor
            ? [(0, true), (3, false), (5, true), (7, true), (7, false), (8, false), (10, false)]
            : [(0, false), (2, true), (4, true), (5, false), (7, false), (9, true)]
        return Set(list.map { ((r + $0.0) % 12) * 2 + ($0.1 ? 1 : 0) })
    }
}

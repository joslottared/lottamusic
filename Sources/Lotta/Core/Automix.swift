import Accelerate
import AVFoundation

// MARK: - Analysis result

/// What Automix needs to know about a track: its beat grid and where the
/// music actually starts, settles, fades and ends.
struct TrackAnalysis: Codable, Sendable {
    static let currentVersion = 1

    var version: Int
    var duration: Double
    /// Beat times in seconds (only inside the audible part).
    var beats: [Double]
    /// Global tempo in BPM, folded into 78–160. 0 when unknown.
    var tempo: Double
    /// Normalized autocorrelation at the beat period: how clear the pulse is.
    var pulseClarity: Double
    var musicStart: Double
    var musicEnd: Double
    /// Loudness reaches the body of the song.
    var introEnd: Double
    /// Loudness leaves the body of the song (fade-out / outro starts).
    var outroStart: Double

    var hasSteadyBeat: Bool { tempo > 0 && pulseClarity >= 0.15 && beats.count >= 16 }

    /// Tempo from the beat intervals around `t` (handles slight drift).
    func localTempo(near t: Double, span: Double = 20) -> Double? {
        let near = beats.filter { abs($0 - t) <= span }
        guard near.count >= 8 else { return tempo > 0 ? tempo : nil }
        let gaps = zip(near.dropFirst(), near).map { $0 - $1 }.sorted()
        let median = gaps[gaps.count / 2]
        return median > 0 ? 60 / median : nil
    }
}

// MARK: - Transition plan

struct MixPlan: Sendable, Equatable {
    var fromId: String
    var toId: String
    /// Time in the outgoing track when the incoming one starts.
    var startA: Double
    /// Overlap length, in outgoing-track seconds.
    var length: Double
    /// Where the incoming track starts playing.
    var inB: Double
    /// Incoming playback rate during the mix (tempo match, pitch kept).
    var rate: Double
    /// Incoming beats are aligned with outgoing beats.
    var beatSync: Bool
}

enum Automix {
    /// Largest tempo change we allow to line up beats (pitch is preserved).
    static let maxStretch = 0.07

    static func plan(from a: BaseItem, _ aa: TrackAnalysis?, durationA: Double,
                     to b: BaseItem, _ ba: TrackAnalysis?) -> MixPlan? {
        let dur = aa?.duration ?? durationA
        guard dur > 30 else { return nil }

        if let aa, let ba, aa.hasSteadyBeat, ba.hasSteadyBeat,
           let p = beatMatched(aa, ba, fromId: a.id, toId: b.id) {
            return p
        }

        // Smart crossfade: use the real end/start of the music when known.
        let musicEnd = aa?.musicEnd ?? dur
        var length = 6.0
        var startA = musicEnd - length
        if let aa, aa.outroStart < startA, musicEnd - aa.outroStart <= 10 {
            startA = aa.outroStart
            length = musicEnd - aa.outroStart
        }
        length = max(3, length)
        startA = min(startA, dur - 3)
        guard startA > 15 else { return nil }
        return MixPlan(fromId: a.id, toId: b.id, startA: startA, length: length,
                       inB: ba?.musicStart ?? 0, rate: 1, beatSync: false)
    }

    private static func beatMatched(_ a: TrackAnalysis, _ b: TrackAnalysis,
                                    fromId: String, toId: String) -> MixPlan? {
        guard let tA = a.localTempo(near: a.outroStart),
              let tB = b.localTempo(near: max(b.musicStart + 10, b.introEnd)) else { return nil }

        // Line up beats 1:1, or 2:1 / 1:2 for half/double time.
        let factors: [Double] = [1, 2, 0.5]
        var rate = 1.0, bestError = Double.infinity
        for k in factors {
            let r: Double = tA * k / tB
            let error: Double = abs(r - 1)
            if error < bestError { bestError = error; rate = r }
        }
        guard abs(rate - 1) <= maxStretch else { return nil }

        let beat = 60 / tA
        var count = 16
        while Double(count) * beat > 16, count > 8 { count -= 4 }
        while Double(count) * beat < 6 { count += 4 }
        // Long, quiet outro: give the mix more room (up to 32 beats / 20 s).
        if a.musicEnd - a.outroStart >= Double(count * 2) * beat, Double(count * 2) * beat <= 20 { count *= 2 }
        let length = Double(count) * beat

        let target = min(a.outroStart, a.musicEnd - length)
        let latest = a.musicEnd - length + beat / 2
        guard var i = a.beats.lastIndex(where: { $0 <= min(target + beat / 2, latest) }) else { return nil }
        // Prefer a bar boundary (every 4 beats, counted from the first beat).
        let bar = i - i % 4
        if bar >= 0, a.beats[i] - a.beats[bar] <= 3.5 * beat { i = bar }
        let startA = a.beats[i]
        guard startA > 20, startA + length <= a.duration else { return nil }

        let inB = b.beats.first { $0 >= b.musicStart - 0.05 } ?? b.musicStart
        return MixPlan(fromId: fromId, toId: toId, startA: startA, length: length,
                       inB: inB, rate: rate, beatSync: true)
    }
}

// MARK: - Analyzer (cached)

actor AutomixAnalyzer {
    static let shared = AutomixAnalyzer()

    private let dir: URL = {
        let url = Storage.root.appendingPathComponent("Automix", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private var memory: [String: TrackAnalysis] = [:]
    private var failed: Set<String> = []
    private var running: [String: Task<TrackAnalysis?, Never>] = [:]

    func analysis(id: String, url: URL) async -> TrackAnalysis? {
        if let a = memory[id] { return a }
        if failed.contains(id) { return nil }
        let file = dir.appendingPathComponent("\(id).json")
        if let data = try? Data(contentsOf: file),
           let a = try? JSONDecoder().decode(TrackAnalysis.self, from: data),
           a.version == TrackAnalysis.currentVersion {
            memory[id] = a
            return a
        }
        if let task = running[id] { return await task.value }
        let task = Task.detached(priority: .utility) { await AutomixDSP.analyze(url: url) }
        running[id] = task
        let result = await task.value
        running[id] = nil
        if let result {
            memory[id] = result
            if let data = try? JSONEncoder().encode(result) { try? data.write(to: file, options: .atomic) }
        } else {
            failed.insert(id)
        }
        return result
    }
}

// MARK: - DSP

enum AutomixDSP {
    static let sampleRate = 11025.0
    static let fftSize = 1024
    static let hop = 128
    static var fps: Double { sampleRate / Double(hop) }

    static func analyze(url: URL) async -> TrackAnalysis? {
        let asset = AVURLAsset(url: url)
        guard let d = try? await asset.load(.duration), d.seconds.isFinite,
              d.seconds > 30, d.seconds < 15 * 60,
              let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let samples = decode(asset: asset, track: track) else { return nil }
        return analyze(samples: samples, duration: d.seconds)
    }

    /// Mono float PCM at `rate` (default: Automix's `sampleRate`).
    static func decode(asset: AVAsset, track: AVAssetTrack, rate: Double = sampleRate) -> [Float]? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: rate,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var samples: [Float] = []
        samples.reserveCapacity(Int(rate * 360))
        var more = true
        while more {
            autoreleasepool {
                guard let buffer = output.copyNextSampleBuffer() else { more = false; return }
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { return }
                let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
                guard count > 0 else { return }
                let old = samples.count
                samples.append(contentsOf: repeatElement(0, count: count))
                samples.withUnsafeMutableBytes { raw in
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4,
                                                   destination: raw.baseAddress! + old * 4)
                }
            }
        }
        guard reader.status == .completed else { return nil }
        return samples
    }

    static func analyze(samples: [Float], duration: Double) -> TrackAnalysis? {
        let n = fftSize
        guard samples.count > n * 8 else { return nil }
        let frames = (samples.count - n) / hop + 1
        guard frames > Int(fps * 20) else { return nil }

        let (flux, power) = spectralFlux(samples, frames: frames)
        let onset = onsetEnvelope(flux)

        // --- Tempo: weighted autocorrelation of the onset envelope.
        let minLag = Int(floor(fps * 60 / 200)), maxLag = Int(ceil(fps * 60 / 60))
        var acf = [Double](repeating: 0, count: 2 * maxLag + 3)
        onset.withUnsafeBufferPointer { op in
            let base = op.baseAddress!
            for lag in 0...(2 * maxLag + 2) {
                var r: Float = 0
                vDSP_dotpr(base, 1, base + lag, 1, &r, vDSP_Length(frames - lag))
                acf[lag] = Double(r) / Double(frames - lag)
            }
        }
        guard acf[0] > 0 else { return nil }
        var best = minLag, bestScore = -Double.infinity
        for lag in minLag...maxLag {
            let bpm = 60 * fps / Double(lag)
            let weight = exp(-0.5 * pow(log2(bpm / 120), 2))
            // Metrical check: the true beat also repeats at 2× and has a pulse at ½×.
            let halfLag = Double(lag) / 2
            let h0 = Int(halfLag), frac = halfLag - Double(h0)
            let atHalf = acf[h0] * (1 - frac) + acf[h0 + 1] * frac
            let score = (acf[lag] + 0.5 * acf[2 * lag] + 0.5 * atHalf) * weight
            if score > bestScore { bestScore = score; best = lag }
        }
        let (y0, y1, y2) = (acf[best - 1], acf[best], acf[best + 1])
        let denom = y0 - 2 * y1 + y2
        let delta = abs(denom) > 1e-12 ? 0.5 * (y0 - y2) / denom : 0
        var tempo = 60 * fps / (Double(best) + max(-0.5, min(0.5, delta)))
        // Peak above the typical correlation level, relative to zero lag:
        // ~0 for music without a pulse, close to 1 for a steady beat.
        let typical = acf[minLag...maxLag].sorted()[(maxLag - minLag) / 2]
        let clarity = acf[0] > typical ? max(0, (y1 - typical) / (acf[0] - typical)) : 0
        while tempo < 78 { tempo *= 2 }
        while tempo >= 160 { tempo /= 2 }
        let period = 60 * fps / tempo

        // --- Beats: dynamic-programming beat tracker (Ellis 2007).
        let beatFrames = trackBeats(onset, period: period)
        let frameOffset = Double(n / 2) / sampleRate
        let allBeats = beatFrames.map { Double($0 * hop) / sampleRate + frameOffset }

        // --- Loudness in 0.5 s blocks.
        let blockLen = max(1, Int(fps * 0.5))
        let blockSec = Double(blockLen * hop) / sampleRate
        let nb = frames / blockLen
        guard nb > 20 else { return nil }
        var ms = [Double](repeating: 0, count: nb)
        power.withUnsafeBufferPointer { pp in
            for b in 0..<nb {
                var m: Float = 0
                vDSP_meanv(pp.baseAddress! + b * blockLen, 1, &m, vDSP_Length(blockLen))
                ms[b] = Double(m)
            }
        }
        let db = ms.map { 10 * log10(max($0, 1e-12)) }
        let peak = db.max() ?? -60
        let gate = max(peak - 30, -60)
        let first = db.firstIndex { $0 > gate } ?? 0
        let last = db.lastIndex { $0 > gate } ?? nb - 1
        guard last > first + 20 else { return nil }
        let body = db[first...last].sorted()[(last - first) / 2]

        // 3 s centered moving average for intro/outro detection.
        let w = 3
        let smooth: [Double] = (0..<nb).map { i in
            let lo = max(0, i - w), hi = min(nb - 1, i + w)
            let mean = ms[lo...hi].reduce(0, +) / Double(hi - lo + 1)
            return 10 * log10(max(mean, 1e-12))
        }
        let musicStart = Double(first) * blockSec
        let musicEnd = min(duration, Double(last + 1) * blockSec)
        let bodyIn = (first...last).first { smooth[$0] >= body - 4 } ?? first
        let bodyOut = (first...last).last { smooth[$0] >= body - 4 } ?? last
        let introEnd = Double(bodyIn) * blockSec
        let outroStart = min(musicEnd, Double(bodyOut + 1) * blockSec)

        let beats = allBeats.filter { $0 >= musicStart - 0.1 && $0 <= musicEnd + 0.1 }
        return TrackAnalysis(version: TrackAnalysis.currentVersion, duration: duration,
                             beats: beats, tempo: tempo, pulseClarity: clarity,
                             musicStart: musicStart, musicEnd: musicEnd,
                             introEnd: introEnd, outroStart: outroStart)
    }

    /// Log-magnitude spectral flux per frame, plus mean-square power per hop.
    private static func spectralFlux(_ samples: [Float], frames: Int) -> ([Float], [Float]) {
        let n = fftSize, half = n / 2
        let log2n = vDSP_Length(10)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return ([Float](repeating: 0, count: frames), [Float](repeating: 0, count: frames))
        }
        defer { vDSP_destroy_fftsetup(setup) }

        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var frame = [Float](repeating: 0, count: n)
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var mags = [Float](repeating: 0, count: half)
        // ~24 log-spaced bands from ~30 Hz to ~5 kHz (mel-like), so kicks and
        // bass weigh as much as broadband hi-hats when finding the beat.
        var edges: [Int] = []
        for i in 0...24 {
            let e = Int((3 * pow(465.0 / 3, Double(i) / 24)).rounded())
            if edges.last != e { edges.append(e) }
        }
        let bandCount = edges.count - 1
        var bands = [Float](repeating: 0, count: bandCount)
        var logBands = [Float](repeating: 0, count: bandCount)
        var prev = [Float](repeating: 0, count: bandCount)
        var diff = [Float](repeating: 0, count: bandCount)
        var rising = [Float](repeating: 0, count: bandCount)
        var flux = [Float](repeating: 0, count: frames)
        var power = [Float](repeating: 0, count: frames)
        var count32 = Int32(bandCount)
        var zero: Float = 0
        var gain: Float = 10

        samples.withUnsafeBufferPointer { sp in
            let base = sp.baseAddress!
            for f in 0..<frames {
                let src = base + f * hop
                var m: Float = 0
                vDSP_measqv(src, 1, &m, vDSP_Length(hop))
                power[f] = m

                vDSP_vmul(src, 1, window, 1, &frame, 1, vDSP_Length(n))
                real.withUnsafeMutableBufferPointer { rp in
                    imag.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        frame.withUnsafeBytes { fb in
                            vDSP_ctoz(fb.bindMemory(to: DSPComplex.self).baseAddress!, 2,
                                      &split, 1, vDSP_Length(half))
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        ip[0] = 0 // packed Nyquist term
                        vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(half))
                    }
                }
                mags.withUnsafeBufferPointer { mp in
                    for b in 0..<bandCount {
                        var s: Float = 0
                        vDSP_sve(mp.baseAddress! + edges[b], 1, &s, vDSP_Length(edges[b + 1] - edges[b]))
                        bands[b] = s
                    }
                }
                vDSP_vsmul(bands, 1, &gain, &diff, 1, vDSP_Length(bandCount))
                vvlog1pf(&logBands, diff, &count32)
                if f > 0 {
                    vDSP_vsub(prev, 1, logBands, 1, &diff, 1, vDSP_Length(bandCount))
                    vDSP_vthres(diff, 1, &zero, &rising, 1, vDSP_Length(bandCount))
                    var s: Float = 0
                    vDSP_sve(rising, 1, &s, vDSP_Length(bandCount))
                    flux[f] = s
                }
                swap(&prev, &logBands)
            }
        }
        return (flux, power)
    }

    /// Flux minus its local mean, half-wave rectified, unit variance.
    private static func onsetEnvelope(_ flux: [Float]) -> [Float] {
        let count = flux.count
        let radius = Int(fps * 0.25)
        var prefix = [Double](repeating: 0, count: count + 1)
        for i in 0..<count { prefix[i + 1] = prefix[i] + Double(flux[i]) }
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let lo = max(0, i - radius), hi = min(count, i + radius + 1)
            let mean = (prefix[hi] - prefix[lo]) / Double(hi - lo)
            out[i] = max(0, flux[i] - Float(mean))
        }
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(out, 1, nil, 1, &mean, &sd, vDSP_Length(count))
        guard sd > 0 else { return out }
        let scale = 1 / sd
        return out.map { $0 * scale }
    }

    /// Beat frames that follow strong onsets while staying close to `period`.
    private static func trackBeats(_ onset: [Float], period p: Double) -> [Int] {
        let count = onset.count
        // Light Gaussian smoothing (sigma = period / 32).
        let radius = max(2, Int(p / 8))
        let kernel = (-radius...radius).map { exp(-0.5 * pow(Double($0) * 32 / p, 2)) }
        var local = [Double](repeating: 0, count: count)
        for i in 0..<count {
            var s = 0.0
            for k in -radius...radius where i + k >= 0 && i + k < count {
                s += Double(onset[i + k]) * kernel[k + radius]
            }
            local[i] = s
        }

        let lo = max(1, Int((p / 2).rounded())), hi = Int((2 * p).rounded())
        let penalty = (lo...hi).map { d -> Double in
            let x = log(Double(d) / p)
            return -100 * x * x
        }
        var cum = [Double](repeating: 0, count: count)
        var back = [Int](repeating: -1, count: count)
        for i in 0..<count {
            var bestV = -Double.infinity, bestJ = -1
            var d = lo
            while d <= hi, i - d >= 0 {
                let v = cum[i - d] + penalty[d - lo]
                if v > bestV { bestV = v; bestJ = i - d }
                d += 1
            }
            cum[i] = local[i] + (bestJ >= 0 ? bestV : 0)
            back[i] = bestJ
        }

        // Last beat: the last local maximum of the cumulative score that is
        // at least half the median local-maximum score.
        var peaks: [Int] = []
        if count > 2 {
            for i in 1..<(count - 1) where cum[i] > cum[i - 1] && cum[i] >= cum[i + 1] { peaks.append(i) }
        }
        guard !peaks.isEmpty else { return [] }
        let median = peaks.map { cum[$0] }.sorted()[peaks.count / 2]
        var i = peaks.last { cum[$0] >= 0.5 * median } ?? peaks[peaks.count - 1]
        var beats: [Int] = []
        while i >= 0 {
            beats.append(i)
            i = back[i]
        }
        return beats.reversed()
    }
}

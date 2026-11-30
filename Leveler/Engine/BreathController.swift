import Foundation
import Accelerate

/// Settings of the breath reducer.
nonisolated struct BreathControlParameters: Sendable, Equatable {
    enum Mode: String, Sendable, CaseIterable {
        /// Turn every breath down by a fixed amount.
        case gain
        /// Turn breaths down so they sit at a chosen level.
        case target
    }
    var mode: Mode = .target
    /// Reduction applied in `.gain` mode, in dB (negative).
    var gain: Double = -30
    /// Level breaths are brought down to in `.target` mode, in dBFS (10 ms RMS) of the leveled
    /// output.
    var targetLevel: Double = -65
    /// 0 (only the most obvious breaths) … 100 (anything breath-like between words).
    var sensitivity: Double = 60
    /// Output only the breaths, for auditioning.
    var outputBreathsOnly = false
}

/// Per-10 ms-frame features the breath detector works from.
nonisolated struct BreathFeatures: Sendable {
    let frameLength: Int
    /// Level of the analysis window around each frame, dBFS (mean square).
    var level: [Float] = []
    /// Spectral flatness over 200–6000 Hz, dB (0 = white noise, very negative = tonal).
    var flatness: [Float] = []
    /// Spectral centroid, Hz.
    var centroid: [Float] = []
    /// Peak of the normalised autocorrelation in the 70–400 Hz pitch range (1 = fully periodic).
    var voicing: [Float] = []
    /// Zero-crossing rate, crossings per sample.
    var zeroCrossings: [Float] = []
    /// 4–10 kHz energy over 100 Hz–1 kHz energy, dB.
    var tilt: [Float] = []
    var frameCount: Int { level.count }
}

/// Streams audio (mixed to mono) and measures the per-frame features of `BreathFeatures`, using a
/// ~43 ms Hann window centred on each 10 ms frame.
nonisolated struct BreathAnalyzer {
    let sampleRate: Double
    let channels: Int
    let frameLength: Int
    private let window: Int
    private let half: Int
    private let fft: vDSP.FFT<DSPSplitComplex>
    private let hann: [Float]
    private let binHz: Float
    private var mono: [Float] = []        // samples not yet fully analysed
    private var consumed: Int64 = 0       // absolute index of mono[0]
    private var nextFrame: Int64 = 0
    private var features: BreathFeatures
    // Scratch.
    private var frame: [Float], re: [Float], im: [Float], power: [Float], logp: [Float], acRe: [Float], acIm: [Float], ac: [Float]
    private let flatLo: Int, flatHi: Int, lfLo: Int, lfHi: Int, hfLo: Int, hfHi: Int, lagLo: Int, lagHi: Int

    init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        frameLength = Int((sampleRate / 100).rounded())
        window = sampleRate > 64000 ? 4096 : 2048
        half = window / 2
        fft = vDSP.FFT(log2n: vDSP_Length(log2(Double(window)).rounded()), radix: .radix2, ofType: DSPSplitComplex.self)!
        var h = [Float](repeating: 0, count: window)
        for i in 0..<window { h[i] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(window))) }
        hann = h
        binHz = Float(sampleRate / Double(window))
        features = BreathFeatures(frameLength: frameLength)
        frame = [Float](repeating: 0, count: window)
        re = [Float](repeating: 0, count: half); im = re; power = re; logp = re; acRe = re; acIm = re
        ac = [Float](repeating: 0, count: window)
        let h2 = half, hz0 = sampleRate / Double(window)
        let bin: (Double) -> Int = { hz in min(h2 - 1, max(1, Int((hz / hz0).rounded()))) }
        flatLo = bin(200); flatHi = bin(6000)
        lfLo = bin(100); lfHi = bin(1000)
        hfLo = bin(4000); hfHi = bin(10000)
        lagLo = Int(sampleRate / 400); lagHi = min(h2 - 1, Int(sampleRate / 70))
    }

    mutating func append(planar: [[Float]], count: Int) {
        guard count > 0 else { return }
        var mix = Array(planar[0][0..<count])
        if channels > 1 {
            for c in 1..<channels { vDSP_vadd(mix, 1, planar[c], 1, &mix, 1, vDSP_Length(count)) }
            var s = 1 / Float(channels)
            vDSP_vsmul(mix, 1, &s, &mix, 1, vDSP_Length(count))
        }
        mono.append(contentsOf: mix)
        analyzeAvailable()
    }

    /// Flushes the final frames (the window is zero-padded past the end) and returns the features.
    mutating func finish(totalFrames: Int64) -> BreathFeatures {
        let frames = Int((Double(totalFrames) / Double(frameLength)).rounded(.down))
        let pad = window
        mono.append(contentsOf: [Float](repeating: 0, count: pad))
        analyzeAvailable()
        var f = features
        // Match the frame count of the loudness analysis exactly.
        while f.frameCount > frames { f.level.removeLast(); f.flatness.removeLast(); f.centroid.removeLast(); f.voicing.removeLast(); f.zeroCrossings.removeLast(); f.tilt.removeLast() }
        while f.frameCount < frames { f.level.append(-120); f.flatness.append(-30); f.centroid.append(0); f.voicing.append(1); f.zeroCrossings.append(0); f.tilt.append(-40) }
        return f
    }

    private mutating func analyzeAvailable() {
        while true {
            // Window centred on the frame: starts at frameStart + frameLength/2 - window/2.
            let start = nextFrame * Int64(frameLength) + Int64(frameLength / 2) - Int64(half)
            let end = start + Int64(window)
            guard end <= consumed + Int64(mono.count) else { break }
            let offset = Int(start - consumed)
            if offset >= 0 {
                frame.withUnsafeMutableBufferPointer { fp in
                    mono.withUnsafeBufferPointer { mp in fp.baseAddress!.update(from: mp.baseAddress! + offset, count: window) }
                }
            } else {
                // Before the start of the file: zero-pad.
                for i in 0..<window {
                    let j = offset + i
                    frame[i] = j >= 0 ? mono[j] : 0
                }
            }
            analyze()
            nextFrame += 1
            // Keep only what later windows still need.
            let keepFrom = Int(max(0, start - consumed))
            if keepFrom > 1 << 16 {
                mono.removeFirst(keepFrom); consumed += Int64(keepFrom)
            }
        }
    }

    private mutating func analyze() {
        var ms: Float = 0
        vDSP_measqv(frame, 1, &ms, vDSP_Length(window))
        features.level.append(10 * log10f(ms + 1e-14))
        // Zero crossings on the raw window.
        var crossings: vDSP_Length = 0, lastIndex: vDSP_Length = 0
        vDSP_nzcros(frame, 1, vDSP_Length(window), &lastIndex, &crossings, vDSP_Length(window))
        features.zeroCrossings.append(Float(crossings) / Float(window))
        // Hann-windowed power spectrum.
        vDSP_vmul(frame, 1, hann, 1, &frame, 1, vDSP_Length(window))
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                acRe.withUnsafeMutableBufferPointer { orp in
                    acIm.withUnsafeMutableBufferPointer { oip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        frame.withUnsafeBufferPointer { fp in
                            fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(half))
                            }
                        }
                        var out = DSPSplitComplex(realp: orp.baseAddress!, imagp: oip.baseAddress!)   // reuse as FFT output
                        fft.forward(input: split, output: &out)
                    }
                }
            }
        }
        // acRe/acIm now hold the packed spectrum; power per bin (bin 0: DC in re, Nyquist in im).
        vDSP_vsq(acRe, 1, &power, 1, vDSP_Length(half))
        vDSP_vma(acIm, 1, acIm, 1, power, 1, &power, 1, vDSP_Length(half))
        let dc = acRe[0] * acRe[0], nyq = acIm[0] * acIm[0]
        power[0] = dc
        var eps: Float = 1e-20
        vDSP_vsadd(power, 1, &eps, &power, 1, vDSP_Length(half))
        // Flatness: geometric over arithmetic mean, 200–6000 Hz.
        var n = Int32(flatHi - flatLo)
        power.withUnsafeBufferPointer { pp in
            logp.withUnsafeMutableBufferPointer { lp in vvlogf(lp.baseAddress!, pp.baseAddress! + flatLo, &n) }
        }
        var meanLog: Float = 0, meanLin: Float = 0
        vDSP_meanv(logp, 1, &meanLog, vDSP_Length(flatHi - flatLo))
        power.withUnsafeBufferPointer { pp in vDSP_meanv(pp.baseAddress! + flatLo, 1, &meanLin, vDSP_Length(flatHi - flatLo)) }
        features.flatness.append(10 * log10f(expf(meanLog) / meanLin))
        // Centroid over bins 1..<half (plus Nyquist, negligible).
        var total: Float = 0, weighted: Float = 0
        power.withUnsafeBufferPointer { pp in
            vDSP_sve(pp.baseAddress! + 1, 1, &total, vDSP_Length(half - 1))
            var start: Float = 1, step: Float = 1
            vDSP_vramp(&start, &step, &logp, 1, vDSP_Length(half - 1))        // bin indices 1…
            vDSP_dotpr(pp.baseAddress! + 1, 1, logp, 1, &weighted, vDSP_Length(half - 1))
        }
        features.centroid.append(total > 0 ? weighted / total * binHz : 0)
        // Tilt: 4–10 kHz over 100 Hz–1 kHz.
        var lf: Float = 0, hf: Float = 0
        power.withUnsafeBufferPointer { pp in
            vDSP_sve(pp.baseAddress! + lfLo, 1, &lf, vDSP_Length(lfHi - lfLo))
            vDSP_sve(pp.baseAddress! + hfLo, 1, &hf, vDSP_Length(hfHi - hfLo))
        }
        features.tilt.append(10 * log10f((hf + 1e-20) / (lf + 1e-20)))
        // Voicing: normalised autocorrelation = inverse FFT of the power spectrum.
        acRe.withUnsafeMutableBufferPointer { rp in
            acIm.withUnsafeMutableBufferPointer { ip in
                rp.baseAddress!.update(from: power, count: half)
                vDSP_vclr(ip.baseAddress!, 1, vDSP_Length(half))
                rp[0] = dc; ip[0] = nyq
                let inp = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                re.withUnsafeMutableBufferPointer { orp in
                    im.withUnsafeMutableBufferPointer { oip in
                        var out = DSPSplitComplex(realp: orp.baseAddress!, imagp: oip.baseAddress!)
                        fft.inverse(input: inp, output: &out)
                        ac.withUnsafeMutableBufferPointer { ap in
                            ap.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                                vDSP_ztoc(&out, 1, cp, 2, vDSP_Length(half))
                            }
                        }
                    }
                }
            }
        }
        var peak: Float = 0
        ac.withUnsafeBufferPointer { ap in vDSP_maxv(ap.baseAddress! + lagLo, 1, &peak, vDSP_Length(lagHi - lagLo)) }
        features.voicing.append(ac[0] > 0 ? max(0, peak / ac[0]) : 0)
    }
}

/// A detected breath, in frames.
nonisolated struct BreathRegion: Sendable {
    var start: Int
    var end: Int          // exclusive
    var reductionDB: Double
}

/// Finds breaths and turns them into a per-frame gain curve (dB).
///
/// Breath control is the last gain stage of the chain, but it works in two steps around the
/// leveler. Breaths are *found* on the audio as recorded, where they sit well below speech; once
/// the leveler has evened things out (and lifted a quiet recording by 15–20 dB) that difference is
/// largely gone. The leveler is then told to ignore them, so it neither tracks a breath as quiet
/// speech nor lifts it. Finally the *reduction* is worked out against the leveled level, so the
/// target is the level a breath has in the finished file.
nonisolated enum BreathGainBuilder {
    struct Result: Sendable {
        var gainDB: [Double]
        var regions: [BreathRegion]
        /// 1 inside breaths (with fades), 0 elsewhere: the mask used by "output breaths only".
        var mask: [Double]
    }

    /// Where the breaths are, before any gain is decided.
    struct Detection: Sendable {
        var regions: [BreathRegion]
        /// Room tone around each frame, dBFS (a low percentile of the level over ±15 s).
        var floor: [Float]
        /// 1 inside breaths, 0 elsewhere (no fades).
        var mask: [Double]
    }

    /// Detector constants that do not depend on the sensitivity setting.
    struct Tuning: Sendable {
        var flatnessMin: Float = -12
        var centroidMin: Float = 500
        /// Ordinary breaths: spectral centroid up to here.
        var centroidMax: Float = 3000
        /// Bright, hissy breaths (teeth and lips nearly closed) reach well above that. They look
        /// like fricatives, so they must also sit further below speech and be less voiced.
        var brightCentroidMax: Float = 7500
        var brightExtraMargin: Float = 8
        var brightVoicingMax: Float = 0.4
        /// What separates a bright breath from an "s" or "sh": a breath is broadband noise, with
        /// about as much energy below 1 kHz as above 4 kHz, where a sibilant is nearly all highs.
        var brightTiltMax: Float = 6
        var brightFlatnessMin: Float = -7
        /// The speech level a breath is compared with is the local one (95th percentile over
        /// ±5 s) but never less than this far below the recording's 90th-percentile level, so a
        /// breath in a long pause is still measured against speech and not against itself.
        var globalSpeechOffset: Float = 3
        /// Room tone: this percentile of the level over ± this many frames.
        var floorHalfWindow = 1500
        var floorPercentile: Float = 0.05
        /// Runs shorter than this many frames with louder sound on both sides are consonants.
        var flankMaxFrames = 20
        var flankMargin: Float = 8
        /// A short candidate that is not far below speech is more likely a soft consonant or the
        /// tail of a word than a breath: runs shorter than `shortFrames` must be this much further
        /// below the speech level (`shortExtraMargin` at sensitivity 0, less as it rises).
        var shortFrames = 15
        var shortExtraMargin: Float = 12
        var shortExtraPerSensitivity: Float = 0.1
        var tiltMin: Float = -20
        var zcrMin: Float = 0.03
        var zcrMax: Float = 0.25
        var brightZcrMax: Float = 0.36
        /// Most a breath is turned down in target mode, dB.
        var maxReduction: Double = 24
        /// Fade at each end of a breath, in 10 ms frames, inside the detected region.
        var fadeFrames: Int = 3
        static let standard = Tuning()
    }

    static func detect(features f: BreathFeatures, parameters p: BreathControlParameters, tuning t: Tuning = .standard) -> Detection {
        let n = f.frameCount
        guard n > 0 else { return Detection(regions: [], floor: [], mask: []) }
        let s = min(100, max(0, p.sensitivity))
        // Thresholds: more sensitive = breaths may sit closer to speech, be less noise-like and
        // shorter. Tuned on close-miked speech.
        let speechMargin = Float(22 - 0.13 * s)        // dB below the local speech level
        let voicingMax = Float(0.5 + 0.0032 * s)
        let floorMargin = Float(7 - 0.03 * s)           // dB above the noise floor
        let minFrames = Int((11 - 0.05 * s).rounded())  // 110 ms at 0 … 60 ms at 100

        // Local statistics of the level: room tone over ±15 s, speech level over ±5 s. The room
        // tone uses the longer window because in dense speech the quietest frames of a 10 s
        // stretch are consonants and breaths, not the room.
        let half = 500
        let floor = slidingPercentile(f.level, half: t.floorHalfWindow, percentile: t.floorPercentile)
        var speech = slidingPercentile(f.level, half: half, percentile: 0.95)
        let global = percentile(f.level, 0.90) - t.globalSpeechOffset
        for i in 0..<n { speech[i] = max(speech[i], global) }

        var core = [Bool](repeating: false, count: n)
        for i in 0..<n {
            let l = f.level[i]
            guard l > floor[i] + floorMargin, f.flatness[i] > t.flatnessMin, f.tilt[i] > t.tiltMin,
                  f.centroid[i] > t.centroidMin, f.zeroCrossings[i] > t.zcrMin else { continue }
            if f.centroid[i] < t.centroidMax {
                core[i] = l < speech[i] - speechMargin && f.voicing[i] < voicingMax && f.zeroCrossings[i] < t.zcrMax
            } else if f.centroid[i] < t.brightCentroidMax {
                core[i] = l < speech[i] - speechMargin - t.brightExtraMargin
                    && f.voicing[i] < min(voicingMax, t.brightVoicingMax) && f.zeroCrossings[i] < t.brightZcrMax
                    && f.tilt[i] < t.brightTiltMax && f.flatness[i] > t.brightFlatnessMin
            }
        }
        // Bridge gaps of up to 5 frames, then keep runs of minFrames … 1.5 s. Short runs flanked
        // by much louder sound on both sides are weak consonants inside words, not breaths.
        var i = 0
        while i < n {
            if core[i] { i += 1; continue }
            var j = i
            while j < n && !core[j] { j += 1 }
            if i > 0 && j < n && j - i <= 5 { for k in i..<j { core[k] = true } }
            i = j
        }
        var regions: [BreathRegion] = []
        var mask = [Double](repeating: 0, count: n)
        i = 0
        while i < n {
            guard core[i] else { i += 1; continue }
            var j = i
            while j < n && core[j] { j += 1 }
            let length = j - i
            if length >= minFrames && length <= 150 {
                var keep = true
                if length < t.flankMaxFrames {
                    var peak: Float = -200
                    for k in i..<j { peak = max(peak, f.level[k]) }
                    var pre: Float = -200, post: Float = -200
                    for k in max(0, i - 10)..<i { pre = max(pre, f.level[k]) }
                    for k in j..<min(n, j + 10) { post = max(post, f.level[k]) }
                    if pre > peak + t.flankMargin && post > peak + t.flankMargin { keep = false }
                }
                if keep && length < t.shortFrames {
                    var peak: Float = -200
                    for k in i..<j { peak = max(peak, f.level[k]) }
                    let extra = max(0, t.shortExtraMargin - t.shortExtraPerSensitivity * Float(s))
                    if peak > speech[(i + j) / 2] - speechMargin - extra { keep = false }
                }
                if keep {
                    regions.append(BreathRegion(start: i, end: j, reductionDB: 0))
                    for k in i..<j { mask[k] = 1 }
                }
            }
            i = j
        }
        return Detection(regions: regions, floor: floor, mask: mask)
    }

    /// The gain inside each detected breath. `levelerGainDB` is the leveler's per-frame gain: levels
    /// are taken after it, so the target and the room tone are those of the leveled output.
    static func gain(for detection: Detection, features f: BreathFeatures, levelerGainDB: [Double],
                     parameters p: BreathControlParameters, tuning t: Tuning = .standard) -> Result {
        let n = f.frameCount
        guard n > 0 else { return Result(gainDB: [], regions: [], mask: []) }
        var regions = detection.regions
        // Never below the room tone, so pauses stay continuous, and at most `maxReduction` in
        // target mode.
        var gain = [Double](repeating: 0, count: n)
        var mask = [Double](repeating: 0, count: n)
        for r in regions.indices {
            let reg = regions[r]
            var deepest = 0.0
            for k in reg.start..<reg.end {
                let leveler = k < levelerGainDB.count ? levelerGainDB[k] : 0
                let level = Double(f.level[k]) + leveler
                let floorLevel = Double(detection.floor[k]) + leveler + 3
                let g: Double
                switch p.mode {
                case .target:
                    g = max(-t.maxReduction, min(0, max(p.targetLevel, floorLevel) - level))
                case .gain:
                    g = -min(-p.gain, max(0, level - floorLevel))
                }
                gain[k] = g
                mask[k] = 1
                deepest = min(deepest, g)
            }
            regions[r].reductionDB = deepest
        }
        // Smooth within breaths (30 ms), then fade in and out over the first and last 30 ms of
        // each breath so nothing outside the detected region is touched.
        gain = smooth(gain, mask: mask)
        for r in regions {
            let fade = min(t.fadeFrames, (r.end - r.start) / 2)
            for d in 0..<fade {
                let w = Double(d + 1) / Double(fade + 1)
                gain[r.start + d] *= w; mask[r.start + d] = w
                gain[r.end - 1 - d] *= w; mask[r.end - 1 - d] = w
            }
        }
        return Result(gainDB: gain, regions: regions, mask: mask)
    }

    /// 3-point moving average, applied only where the mask is set (edges keep their own value).
    private static func smooth(_ g: [Double], mask: [Double]) -> [Double] {
        let n = g.count
        var out = g
        for i in 1..<max(1, n - 1) where mask[i] > 0 {
            var sum = g[i], cnt = 1.0
            if mask[i - 1] > 0 { sum += g[i - 1]; cnt += 1 }
            if mask[i + 1] > 0 { sum += g[i + 1]; cnt += 1 }
            out[i] = sum / cnt
        }
        return out
    }

    /// Sliding-window percentile of a level track, via a 0.5 dB histogram.
    static func slidingPercentile(_ x: [Float], half: Int, percentile q: Float) -> [Float] {
        let n = x.count
        let lo: Float = -130, step: Float = 0.5
        let bins = Int((0 - lo) / step) + 1
        var hist = [Int](repeating: 0, count: bins)
        func bin(_ v: Float) -> Int { min(bins - 1, max(0, Int((v - lo) / step))) }
        var out = [Float](repeating: 0, count: n)
        var count = 0
        var hi = -1
        for i in 0..<n {
            // Window [i-half, i+half].
            while hi < min(n - 1, i + half) { hi += 1; hist[bin(x[hi])] += 1; count += 1 }
            let lowIndex = i - half - 1
            if lowIndex >= 0 { hist[bin(x[lowIndex])] -= 1; count -= 1 }
            let target = Int(Float(count - 1) * q)
            var acc = 0
            var b = 0
            while b < bins { acc += hist[b]; if acc > target { break }; b += 1 }
            out[i] = lo + Float(b) * step
        }
        return out
    }

    static func percentile(_ x: [Float], _ q: Float) -> Float {
        guard !x.isEmpty else { return -120 }
        let sorted = x.sorted()
        return sorted[min(sorted.count - 1, max(0, Int(Float(sorted.count - 1) * q)))]
    }
}

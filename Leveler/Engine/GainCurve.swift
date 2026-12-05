import Foundation
import Accelerate

/// Parameters of the slow leveler.
nonisolated struct LevelingParameters: Sendable {
    /// Integrated loudness the output should land on, in LUFS.
    var targetLoudness: Double = -16
    /// Standard deviation of the Gaussian level-tracking window, in seconds.
    var trackingSigma: Double = 0.9
    /// Frames more than this many dB below the local 3 s level are ignored as pauses/noise.
    var relativeGate: Double = -15
    /// Frames below this absolute level (dBFS, 10 ms RMS) are never counted as speech.
    var absoluteGate: Double = -50
    /// Hard limits on the gain the leveler may apply, in dB.
    var maxBoost: Double = 24
    var maxCut: Double = 30
    /// Extra smoothing applied to the final gain curve, in seconds (sigma).
    var gainSmoothingSigma: Double = 0.15
    /// Pauses. The relative gate compares a frame with the level of the 3 s around it, and in a
    /// pause longer than that the level around it is the pause's own: a breath, a laugh or a
    /// "yeah" while someone else is talking is then all there is, its quiet tail counts as speech,
    /// and the gain rides up to the maximum boost for the whole pause (and the "yeah" hits the
    /// limiter). So the level is also tracked from *dense* speech alone: frames where at least
    /// `pauseDensity` of the frames within `pauseWindow` seconds are active, read only where at
    /// least `pauseAnchorWeight` of the Gaussian-weighted neighbourhood is such speech, so it is
    /// taken inside a passage and not from the stray sounds at its fringe. That level is carried
    /// across pauses from the passages either side, and the tracked level may not fall more than
    /// `pauseLift` dB below it. Sparse sound therefore gets the gain of the speech around it,
    /// never more (it can still get less, if it is louder), while a quiet passage that is itself
    /// continuous speech is lifted as before. `pauseDensity` 0 turns this off.
    var pauseWindow: Double = 6
    var pauseDensity: Double = 0.2
    var pauseAnchorWeight: Double = 0.35
    var pauseLift: Double = 0
    /// Music protection. Passages flagged as music-only are not speech: they are kept out of the
    /// level tracking, and each gets one constant gain, so a music bed keeps its own dynamics and
    /// fades instead of being ridden. This is the standard deviation, in seconds, of the Gaussian
    /// that eases the speech gain into that constant at the edges of a passage (so the move spans
    /// roughly ±2 σ). Longer is gentler on entrances and exits but starts to affect the speech next
    /// to them. Only used when a music mask is supplied.
    var musicBlendSigma: Double = 1.0
}

/// A per-frame gain curve (dB) plus the loudness bookkeeping used to produce it.
nonisolated struct GainCurve: Sendable {
    let gainDB: [Double]
    let frameLength: Int
    let inputLoudness: Double
    let predictedOutputLoudness: Double
    let activeFraction: Double
    var minGain: Double { gainDB.min() ?? 0 }
    var maxGain: Double { gainDB.max() ?? 0 }

    /// Linear gain at frame i.
    func linear(at i: Int) -> Float {
        let idx = min(max(i, 0), gainDB.count - 1)
        return Float(pow(10, gainDB[idx] / 20))
    }
}

nonisolated enum GainCurveBuilder {
    static let fps = Double(Loudness.framesPerSecond)

    /// `musicMask[i]` is true where frame i is music and nothing else (see `MusicDetector`); nil, or
    /// a mask of the wrong length, leaves the leveler exactly as it was.
    static func build(from analysis: FrameAnalysis, parameters p: LevelingParameters,
                      limiterCeilingDB: Double, limiterReleaseSeconds: Double = 0.2,
                      musicMask: [Bool]? = nil) -> GainCurve {
        let n = analysis.frameCount
        let music: [Bool]? = (musicMask?.count == n && musicMask!.contains(true)) ? musicMask : nil
        guard n > 0 else {
            return GainCurve(gainDB: [], frameLength: analysis.frameLength, inputLoudness: -70,
                             predictedOutputLoudness: -70, activeFraction: 0)
        }
        let inputLoudness = Loudness.integrated(kPower: analysis.kPower)

        // Frame levels in dB.
        var level = [Double](repeating: 0, count: n)
        for i in 0..<n { level[i] = 10 * log10(analysis.power[i] + 1e-14) }

        // Coarse local level (3 s box) for the relative gate. Music is left out of it, or loud music
        // would push the gate above quiet speech next to it and that speech would stop counting.
        let coarsePower: [Double]
        if let music {
            let keep = music.map { $0 ? 0.0 : 1.0 }
            let num = boxMean(zip(analysis.power, keep).map { $0 * $1 }, width: Int(3 * fps))
            let den = boxMean(keep, width: Int(3 * fps))
            coarsePower = (0..<n).map { den[$0] > 1e-3 ? num[$0] / den[$0] : analysis.power[$0] }
        } else {
            coarsePower = boxMean(analysis.power, width: Int(3 * fps))
        }
        // Adaptive absolute gate: never above -50 dBFS, lower for very quiet recordings.
        let loudRef = percentile(level, 0.95)
        let absGate = min(p.absoluteGate, loudRef - 30)

        var active = [Bool](repeating: false, count: n)
        var activeCount = 0
        for i in 0..<n {
            if let music, music[i] { continue }
            let coarse = 10 * log10(coarsePower[i] + 1e-14)
            if level[i] > absGate && level[i] > coarse + p.relativeGate {
                active[i] = true; activeCount += 1
            }
        }
        let activeFraction = Double(activeCount) / Double(n)

        // Gaussian-weighted mean of the active frames' dB level.
        let sigma = p.trackingSigma * fps
        var weightedLevel = [Double](repeating: 0, count: n)
        var weights = [Double](repeating: 0, count: n)
        for i in 0..<n where active[i] { weightedLevel[i] = level[i]; weights[i] = 1 }
        let num = gaussianFilter(weightedLevel, sigma: sigma)
        let den = gaussianFilter(weights, sigma: sigma)

        // Where enough speech is nearby the estimate is valid; elsewhere glide between neighbours.
        var tracked = [Double](repeating: .nan, count: n)
        for i in 0..<n where den[i] >= 0.05 { tracked[i] = num[i] / den[i] }
        fillGaps(&tracked)

        // Pauses: hold the level of the dense speech either side (see `LevelingParameters.pauseDensity`).
        if p.pauseDensity > 0 {
            let density = boxMean(active.map { $0 ? 1.0 : 0.0 }, width: Int(p.pauseWindow * fps))
            var denseLevel = [Double](repeating: 0, count: n), denseWeight = [Double](repeating: 0, count: n)
            for i in 0..<n where active[i] && density[i] >= p.pauseDensity { denseLevel[i] = level[i]; denseWeight[i] = 1 }
            let denseNum = gaussianFilter(denseLevel, sigma: sigma), denseDen = gaussianFilter(denseWeight, sigma: sigma)
            var speechLevel = [Double](repeating: .nan, count: n)
            for i in 0..<n where denseDen[i] >= p.pauseAnchorWeight { speechLevel[i] = denseNum[i] / denseDen[i] }
            // With no dense speech anywhere there is nothing to hold to, and nothing changes.
            if speechLevel.contains(where: { !$0.isNaN }) {
                fillGaps(&speechLevel)
                for i in 0..<n { tracked[i] = max(tracked[i], speechLevel[i] - p.pauseLift) }
            }
        }

        // Provisional gain against an arbitrary frame-level target; calibrated to LUFS below.
        var gain = [Double](repeating: 0, count: n)
        for i in 0..<n {
            gain[i] = min(p.maxBoost, max(-p.maxCut, -16 - tracked[i]))
        }
        // Music: each music-only passage gets one constant gain, so its fades and swells keep their
        // shape instead of being ridden. That gain is the one that would bring the passage's loud
        // part (90th percentile) to the speech target, but never more than speech typically gets
        // (the median over the active frames): music is not boosted past speech, and music mixed
        // quieter than speech stays quieter. The speech gain is eased into it with a Gaussian-softened
        // mask, so no entrance or exit is stepped. Between passages the target glides (`fillGaps`).
        if let music {
            let speechGains = (0..<n).filter { active[$0] }.map { gain[$0] }
            if !speechGains.isEmpty {
                let anchor = percentile(speechGains, 0.5)
                var target = [Double](repeating: .nan, count: n)
                var start = 0
                while start < n {
                    if !music[start] { start += 1; continue }
                    var end = start
                    while end < n && music[end] { end += 1 }
                    let reference = percentile(Array(level[start..<end]), 0.9)
                    let g = min(anchor, max(-p.maxCut, min(p.maxBoost, -16 - reference)))
                    for k in start..<end { target[k] = g }
                    start = end
                }
                fillGaps(&target)
                let w = gaussianFilter(music.map { $0 ? 1.0 : 0.0 }, sigma: p.musicBlendSigma * fps)
                for i in 0..<n { gain[i] = gain[i] * (1 - w[i]) + target[i] * w[i] }
            }
        }
        gain = gaussianFilter(gain, sigma: p.gainSmoothingSigma * fps)

        // Calibrate so the integrated loudness of the leveled *and limited* result hits the target.
        // The limiter is simulated at frame resolution (peak hold with the same release), which is
        // accurate to a few tenths of a dB and avoids an extra decode pass.
        let ceiling = pow(10, limiterCeilingDB / 20)
        let releasePerFrame = exp(-1.0 / (fps * limiterReleaseSeconds))
        var predicted = -70.0
        for _ in 0..<4 {
            var outK = [Double](repeating: 0, count: n)
            var att = 1.0
            for i in 0..<n {
                let lin = pow(10, gain[i] / 20)
                let required = max(1.0, analysis.peak[i] * lin / ceiling)
                att = max(required, 1 + (att - 1) * releasePerFrame)
                outK[i] = analysis.kPower[i] * lin * lin / (att * att)
            }
            predicted = Loudness.integrated(kPower: outK)
            let shift = p.targetLoudness - predicted
            if abs(shift) < 0.02 { break }
            for i in 0..<n { gain[i] = min(p.maxBoost, max(-p.maxCut, gain[i] + shift)) }
        }

        return GainCurve(gainDB: gain, frameLength: analysis.frameLength, inputLoudness: inputLoudness,
                         predictedOutputLoudness: predicted, activeFraction: activeFraction)
    }

    // MARK: - Helpers

    static func boxMean(_ x: [Double], width: Int) -> [Double] {
        let n = x.count
        let w = max(1, min(width, n))
        var prefix = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + x[i] }
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let lo = max(0, i - w / 2), hi = min(n, i - w / 2 + w)
            out[i] = (prefix[hi] - prefix[lo]) / Double(hi - lo)
        }
        return out
    }

    /// Gaussian smoothing with edge clamping ("nearest" padding), via vDSP convolution.
    static func gaussianFilter(_ x: [Double], sigma: Double) -> [Double] {
        let n = x.count
        guard n > 1, sigma > 0.3 else { return x }
        let half = Int((sigma * 4).rounded(.up))
        var kernel = [Double](repeating: 0, count: 2 * half + 1)
        var sum = 0.0
        for k in -half...half {
            let v = exp(-0.5 * Double(k * k) / (sigma * sigma))
            kernel[k + half] = v; sum += v
        }
        for k in 0..<kernel.count { kernel[k] /= sum }
        var padded = [Double](repeating: 0, count: n + 2 * half)
        for i in 0..<half { padded[i] = x[0] }
        for i in 0..<n { padded[half + i] = x[i] }
        for i in 0..<half { padded[half + n + i] = x[n - 1] }
        var out = [Double](repeating: 0, count: n)
        // vDSP_convD correlates: out[i] = sum_k padded[i+k] * kernel[k]; the kernel is symmetric.
        vDSP_convD(padded, 1, kernel, 1, &out, 1, vDSP_Length(n), vDSP_Length(kernel.count))
        return out
    }

    /// Linearly interpolates NaN runs between defined neighbours; holds at the edges.
    static func fillGaps(_ x: inout [Double]) {
        let n = x.count
        guard let firstDefined = x.firstIndex(where: { !$0.isNaN }) else {
            for i in 0..<n { x[i] = -30 }     // no speech found at all: treat as a quiet, uniform input
            return
        }
        for i in 0..<firstDefined { x[i] = x[firstDefined] }
        var i = firstDefined
        while i < n {
            if !x[i].isNaN { i += 1; continue }
            let start = i
            var end = i
            while end < n && x[end].isNaN { end += 1 }
            let a = x[start - 1]
            if end >= n {
                for j in start..<n { x[j] = a }
            } else {
                let b = x[end]
                let span = Double(end - start + 1)
                for j in start..<end { x[j] = a + (b - a) * Double(j - start + 1) / span }
            }
            i = end
        }
    }

    static func percentile(_ x: [Double], _ q: Double) -> Double {
        guard !x.isEmpty else { return 0 }
        let sorted = x.sorted()
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * q)))
        return sorted[idx]
    }
}

import Foundation
import Accelerate

/// A look-ahead true-peak limiter with linked channels, safe for chunked streaming.
///
/// Detection runs on 4x oversampled audio; the gain path uses a sliding-window maximum over the
/// look-ahead, an exponential release, and a box-car attack ramp, which together guarantee the
/// delayed output never exceeds the ceiling in the oversampled domain.
nonisolated struct TruePeakLimiter {
    let channels: Int
    let sampleRate: Double
    let ceiling: Float
    let lookahead: Int            // samples
    private let releaseCoeff: Double
    private let oversample = 4
    private let tapsPerPhase = 12
    private let reversedPhases: [[Float]]
    private let firDelay: Int     // samples of detection-path latency

    // Streaming state
    private var history: [[Float]]        // last (taps-1) input samples per channel for the FIR
    private var delayLine: [[Float]]      // audio delay of `totalDelay` samples per channel
    private var attQueue: [(index: Int64, value: Double)] = []   // monotonic deque for sliding max
    private var attBuffer: [Double]       // last `lookahead` release-smoothed attenuations (ring)
    private var attBufferPos = 0
    private var attBufferSum: Double
    private var release: Double = 1
    private var sampleIndex: Int64 = 0
    private(set) var maxGainReduction: Double = 0   // dB, for reporting
    private(set) var inputTruePeak: Float = 0

    var totalDelay: Int { lookahead + firDelay }

    init(channels: Int, sampleRate: Double, ceilingDB: Double, lookaheadMs: Double = 5, releaseMs: Double = 200) {
        self.channels = channels
        self.sampleRate = sampleRate
        self.ceiling = Float(pow(10, ceilingDB / 20))
        self.lookahead = max(8, Int(sampleRate * lookaheadMs / 1000))
        self.releaseCoeff = exp(-1.0 / (sampleRate * releaseMs / 1000))

        // Windowed-sinc interpolation filter, split into 4 polyphase branches.
        let taps = tapsPerPhase * oversample
        var proto = [Float](repeating: 0, count: taps)
        let center = Double(taps - 1) / 2
        for i in 0..<taps {
            let t = (Double(i) - center) / Double(oversample)
            let sinc = t == 0 ? 1.0 : sin(Double.pi * t) / (Double.pi * t)
            let w = 0.42 - 0.5 * cos(2 * Double.pi * Double(i) / Double(taps - 1)) + 0.08 * cos(4 * Double.pi * Double(i) / Double(taps - 1))
            proto[i] = Float(sinc * w)
        }
        var branches: [[Float]] = []
        for ph in 0..<oversample {
            var b: [Float] = []
            for k in 0..<tapsPerPhase { b.append(proto[k * oversample + ph]) }
            // normalise each branch to unity DC gain
            let s = b.reduce(0, +)
            branches.append(b.map { $0 / s })
        }
        reversedPhases = branches.map { Array($0.reversed()) }
        firDelay = tapsPerPhase / 2

        history = Array(repeating: [Float](repeating: 0, count: tapsPerPhase - 1), count: channels)
        delayLine = Array(repeating: [Float](repeating: 0, count: lookahead + tapsPerPhase / 2), count: channels)
        attBuffer = [Double](repeating: 1, count: self.lookahead)
        attBufferSum = Double(self.lookahead)
    }

    /// Processes `count` samples per channel in place. Output is delayed by `totalDelay` samples.
    mutating func process(planar: inout [[Float]], count: Int) {
        guard count > 0 else { return }
        let taps = tapsPerPhase
        // 1. Required attenuation per sample from the true-peak estimate across channels.
        var peak = [Float](repeating: 0, count: count)
        var ext = [Float](repeating: 0, count: count + taps - 1)
        var branchOut = [Float](repeating: 0, count: count)
        for c in 0..<channels {
            for i in 0..<(taps - 1) { ext[i] = history[c][i] }
            for i in 0..<count { ext[taps - 1 + i] = planar[c][i] }
            // Sample-domain peaks, delayed by firDelay to line up with the FIR output.
            for i in 0..<count {
                let j = i + taps - 1 - firDelay
                let v = abs(ext[j])
                if v > peak[i] { peak[i] = v }
            }
            for ph in 0..<oversample {
                reversedPhases[ph].withUnsafeBufferPointer { kp in
                    ext.withUnsafeBufferPointer { ep in
                        // vDSP_conv computes correlation, so the kernel is stored reversed.
                        vDSP_conv(ep.baseAddress!, 1, kp.baseAddress!, 1, &branchOut, 1, vDSP_Length(count), vDSP_Length(taps))
                    }
                }
                vDSP_vabs(branchOut, 1, &branchOut, 1, vDSP_Length(count))
                vDSP_vmax(peak, 1, branchOut, 1, &peak, 1, vDSP_Length(count))
            }
            for i in 0..<(taps - 1) { history[c][i] = ext[count + i] }
        }
        var chunkPeak: Float = 0
        vDSP_maxv(peak, 1, &chunkPeak, vDSP_Length(count))
        if chunkPeak > inputTruePeak { inputTruePeak = chunkPeak }

        // 2. Gain path, scalar.
        var gains = [Float](repeating: 1, count: count)
        let L = lookahead
        for i in 0..<count {
            let required = max(1.0, Double(peak[i] / ceiling))
            // sliding-window maximum over the last L+1 attenuations
            while let last = attQueue.last, last.value <= required { attQueue.removeLast() }
            attQueue.append((sampleIndex, required))
            while let first = attQueue.first, first.index < sampleIndex - Int64(L) { attQueue.removeFirst() }
            let windowMax = attQueue.first!.value
            // exponential release toward 1
            release = max(windowMax, 1 + (release - 1) * releaseCoeff)
            // box-car attack ramp over L samples
            attBufferSum += release - attBuffer[attBufferPos]
            attBuffer[attBufferPos] = release
            attBufferPos += 1
            if attBufferPos == L { attBufferPos = 0 }
            let smoothed = max(1.0, attBufferSum / Double(L))
            gains[i] = Float(1 / smoothed)
            let gr = 20 * log10(smoothed)
            if gr > maxGainReduction { maxGainReduction = gr }
            sampleIndex += 1
        }

        // 3. Delay the audio by totalDelay and apply the gains.
        let d = delayLine[0].count
        for c in 0..<channels {
            var combined = delayLine[c]
            combined.append(contentsOf: planar[c][0..<count])
            // output = combined[0..<count] * gains ; new delay line = combined[count..<count+d]
            combined.withUnsafeBufferPointer { cp in
                planar[c].withUnsafeMutableBufferPointer { out in
                    vDSP_vmul(cp.baseAddress!, 1, gains, 1, out.baseAddress!, 1, vDSP_Length(count))
                }
            }
            delayLine[c] = Array(combined[count..<(count + d)])
        }
        // Protect against float rounding right at the ceiling.
        for c in 0..<channels {
            var lo = -ceiling, hi = ceiling
            planar[c].withUnsafeMutableBufferPointer { vDSP_vclip($0.baseAddress!, 1, &lo, &hi, $0.baseAddress!, 1, vDSP_Length(count)) }
        }
    }

    /// Flushes the delay line: returns the final `totalDelay` samples per channel.
    mutating func flush() -> [[Float]] {
        var tail = Array(repeating: [Float](repeating: 0, count: totalDelay), count: channels)
        process(planar: &tail, count: totalDelay)
        return tail
    }
}

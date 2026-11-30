import Foundation
import Accelerate

/// Settings of the mouth de-clicker.
nonisolated struct MouthDeclickParameters: Sendable, Equatable {
    /// 0 (almost nothing is touched) … 10 (very aggressive). 4 suits most close-miked speech.
    var sensitivity: Double = 4
    /// −10 biases detection and repair toward low frequencies, +10 toward high frequencies.
    var frequencySkew: Double = 0
    /// Extra milliseconds repaired on either side of each detected click.
    var clickWidening: Double = 0
    /// Output only what was removed, for auditioning.
    var outputClicksOnly = false
}

/// Removes short, low-level mouth clicks (lip smacks, saliva ticks) from speech.
///
/// The audio is viewed as a short-time spectrum (256-point frames, 75 % overlap, square-root
/// Hann windows). For every frame, each bin is compared with the mean log-magnitude of the same
/// bin over the surrounding ±20 ms, the frame's own neighbours excluded; that is the steady
/// spectrum a click sits on. A frame counts as a click when the *median* excess over that
/// background across the detection band is above the sensitivity threshold, so only broadband
/// transients qualify, not harmonics starting or ending. In click frames (and one frame to either
/// side) the bins above the repair band's lower edge are clamped down to the background, and the
/// frame is resynthesised by overlap-add. Only a click's excess over the steady spectrum is
/// removed, so speech underneath is left intact. The threshold rises with the frame level, which
/// keeps the de-clicker away from the natural transients of loud speech.
///
/// Output is delayed by `latency` samples; callers drop that many leading samples and append
/// `flush()` at the end, exactly like `VoiceIsolator`.
nonisolated final class MouthDeclicker {
    let sampleRate: Double
    let channels: Int
    let parameters: MouthDeclickParameters
    /// Samples of delay between input and output.
    let latency: Int

    private let n: Int                  // frame length
    private let hop: Int
    private let half: Int               // n / 2 complex bins in packed form
    private let window: [Float]         // sqrt-Hann, periodic
    private let synthesisScale: Float   // undoes FFT scaling and the overlap-add window sum
    private let fft: vDSP.FFT<DSPSplitComplex>

    private let radius: Int             // background half-width in frames (±20 ms)
    private let widen: Int              // extra frames repaired either side of a click
    private let lookahead: Int          // frames needed beyond t before t can be finalised
    private let ring: Int               // ring buffer length in frames
    private let detectBin: Int          // first bin of the detection band
    private let repairBin: Int          // first bin repaired
    private let thresholdBase: Float    // dB of median excess at level ≤ −60 dBFS
    private let levelSlope: Float = 0.3 // dB of threshold per dB of level above −60 dBFS
    private let repairMargin: Float = 3 // bins are clamped to background + this (dB)
    private let silenceLevel: Float = -110

    // Per-channel streams.
    private var input: [[Float]]        // FIFO of samples still to be framed
    private var inputRead: [Int]
    private var output: [[Float]]       // FIFO of finished samples
    private var outputRead: [Int]
    private var overlap: [[Float]]      // overlap-add accumulator, n samples from the current frame start
    private var pending: Int            // output samples that are padding and must be dropped

    // Per-channel rings indexed by frame.
    private var re: [[Float]]           // ring × half, packed real parts
    private var im: [[Float]]
    private var logm: [[Float]]         // ring × half, dB power per bin (index 0 = DC, unused)
    private var bg: [[Float]]           // background per bin, for frames already detected
    private var level: [[Float]]        // ring, frame level dBFS
    private var winSum: [[Float]]       // running sum of logm over the background window
    private var winCount: [Int]
    private var rawFlag: [Bool]         // ring, click detected (any channel)
    private var framesPushed = 0        // frames whose spectra exist
    private var framesDetected = 0      // frames with bg/rawFlag computed
    private var framesFinalized = 0

    // Scratch.
    private var frame: [Float]
    private var splitRe: [Float], splitIm: [Float]
    private var power: [Float], gains: [Float], scratch: [Float]
    private var clicksDetected = 0
    private var clickRegions = 0
    private var lastRawFlag = false

    /// Number of click frames flagged so far (diagnostics).
    var detectedFrameCount: Int { clicksDetected }
    /// Number of separate clicks (runs of flagged frames) found so far.
    var detectedClickCount: Int { clickRegions }

    init(sampleRate: Double, channels: Int, parameters: MouthDeclickParameters) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.parameters = parameters
        n = sampleRate > 64000 ? 512 : 256
        hop = n / 4
        half = n / 2
        var w = [Float](repeating: 0, count: n)
        for i in 0..<n { w[i] = Float(sqrt(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n)))) }
        window = w
        let log2n = vDSP_Length(log2(Double(n)).rounded())
        fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self)!

        let hopSeconds = Double(hop) / sampleRate
        radius = max(2, Int((0.020 / hopSeconds).rounded()))
        widen = Int((parameters.clickWidening / 1000 / hopSeconds).rounded(.up))
        lookahead = radius + 1 + widen
        ring = 2 * radius + 2 * widen + 8
        let skew = pow(2, parameters.frequencySkew / 10)
        let binHz = sampleRate / Double(n)
        detectBin = min(half - 2, max(1, Int((2000 * skew / binHz).rounded())))
        repairBin = min(half - 2, max(1, Int((800 * skew / binHz).rounded())))
        thresholdBase = Self.threshold(forSensitivity: parameters.sensitivity)
        // Lag between input and finished output: a frame is finalised once `lookahead` later
        // frames exist, and a frame's last samples are complete once the following three are added.
        latency = n + lookahead * hop

        input = Array(repeating: [Float](repeating: 0, count: n - hop), count: channels)   // leading padding
        inputRead = Array(repeating: 0, count: channels)
        output = Array(repeating: [], count: channels)
        outputRead = Array(repeating: 0, count: channels)
        overlap = Array(repeating: [Float](repeating: 0, count: n), count: channels)
        pending = n - hop
        re = Array(repeating: [Float](repeating: 0, count: ring * half), count: channels)
        im = re
        logm = re
        bg = re
        level = Array(repeating: [Float](repeating: 0, count: ring), count: channels)
        winSum = Array(repeating: [Float](repeating: 0, count: half), count: channels)
        winCount = Array(repeating: 0, count: channels)
        rawFlag = [Bool](repeating: false, count: ring)
        frame = [Float](repeating: 0, count: n)
        splitRe = [Float](repeating: 0, count: half)
        splitIm = splitRe
        power = splitRe
        gains = splitRe
        scratch = splitRe

        // Measure the forward+inverse scale on an impulse so the synthesis is exact.
        var impulse = [Float](repeating: 0, count: n)
        impulse[3] = 1
        var r = [Float](repeating: 0, count: half), i = r, back = [Float](repeating: 0, count: n)
        Self.forward(fft, impulse, &r, &i, half: half)
        Self.inverse(fft, r, i, &back, half: half)
        var windowSum: Float = 0
        for k in stride(from: 0, to: n, by: hop) { windowSum += w[k] * w[k] }
        synthesisScale = 1 / (back[3] * windowSum)
        // Seed the output with the latency so every call can return as many samples as it took.
        for c in 0..<channels { output[c] = [Float](repeating: 0, count: latency) }
    }

    /// Median-excess threshold in dB for a sensitivity of 0…10.
    static func threshold(forSensitivity s: Double) -> Float {
        let table: [(Double, Float)] = [(0, 20), (2, 10), (4, 6), (6, 4.5), (8, 3.5), (10, 2.5)]
        let x = min(10, max(0, s))
        for j in 1..<table.count where x <= table[j].0 {
            let (x0, y0) = table[j - 1], (x1, y1) = table[j]
            return y0 + (y1 - y0) * Float((x - x0) / (x1 - x0))
        }
        return table.last!.1
    }

    // MARK: - Streaming

    /// Processes `count` samples per channel in place. Output is delayed by `latency` samples.
    func process(planar: inout [[Float]], count: Int) {
        guard count > 0 else { return }
        for c in 0..<channels {
            input[c].append(contentsOf: planar[c][0..<count])
        }
        pushFrames()
        for c in 0..<channels {
            // Enough finished samples are always available (lag ≤ latency, seeded at init).
            let available = output[c].count - outputRead[c]
            let take = min(count, available)
            planar[c].withUnsafeMutableBufferPointer { dst in
                output[c].withUnsafeBufferPointer { src in
                    dst.baseAddress!.update(from: src.baseAddress! + outputRead[c], count: take)
                    if take < count { (dst.baseAddress! + take).update(repeating: 0, count: count - take) }
                }
            }
            outputRead[c] += take
            if outputRead[c] > 1 << 18 {
                output[c].removeFirst(outputRead[c]); outputRead[c] = 0
            }
        }
    }

    /// Pushes silence for the latency and returns the final `latency` samples per channel.
    func flush() -> [[Float]] {
        var tail = Array(repeating: [Float](repeating: 0, count: latency), count: channels)
        process(planar: &tail, count: latency)
        return tail
    }

    // MARK: - Frames

    private func pushFrames() {
        while input[0].count - inputRead[0] >= n {
            let f = framesPushed % ring
            var anyClick = false
            for c in 0..<channels {
                // Windowed frame → spectrum.
                input[c].withUnsafeBufferPointer { src in
                    vDSP_vmul(src.baseAddress! + inputRead[c], 1, window, 1, &frame, 1, vDSP_Length(n))
                }
                var ms: Float = 0
                vDSP_measqv(frame, 1, &ms, vDSP_Length(n))
                level[c][f] = 10 * log10f(2 * ms + 1e-14)
                re[c].withUnsafeMutableBufferPointer { rp in
                    im[c].withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress! + f * half, imagp: ip.baseAddress! + f * half)
                        frame.withUnsafeBufferPointer { fp in
                            fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(half))
                            }
                        }
                        splitRe.withUnsafeMutableBufferPointer { orp in
                            splitIm.withUnsafeMutableBufferPointer { oip in
                                var out = DSPSplitComplex(realp: orp.baseAddress!, imagp: oip.baseAddress!)
                                fft.forward(input: split, output: &out)
                            }
                        }
                        rp.baseAddress!.advanced(by: f * half).update(from: splitRe, count: half)
                        ip.baseAddress!.advanced(by: f * half).update(from: splitIm, count: half)
                    }
                }
                // Power per bin in dB. Bin 0 packs DC and Nyquist; it is never touched.
                vDSP_vsq(splitRe, 1, &power, 1, vDSP_Length(half))
                vDSP_vma(splitIm, 1, splitIm, 1, power, 1, &scratch, 1, vDSP_Length(half))
                var eps: Float = 1e-12
                vDSP_vsadd(scratch, 1, &eps, &power, 1, vDSP_Length(half))
                var one: Float = 1
                logm[c].withUnsafeMutableBufferPointer { lp in
                    vDSP_vdbcon(power, 1, &one, lp.baseAddress! + f * half, 1, vDSP_Length(half), 0)
                }
                inputRead[c] += hop
            }
            framesPushed += 1
            for c in 0..<channels { addToWindow(channel: c, frame: framesPushed - 1) }
            // Detect the frame whose background window is now complete.
            let u = framesPushed - 1 - radius
            if u >= 0 {
                for c in 0..<channels where u - radius - 1 >= 0 { removeFromWindow(channel: c, frame: u - radius - 1) }
                for c in 0..<channels where detect(channel: c, frame: u) { anyClick = true }
                rawFlag[u % ring] = anyClick
                if anyClick { clicksDetected += 1; if !lastRawFlag { clickRegions += 1 } }
                lastRawFlag = anyClick
                framesDetected = u + 1
            }
            // Finalise the frame that has all the flags it depends on.
            let t = framesPushed - 1 - lookahead
            if t >= 0 { finalize(frame: t) }
            if inputRead[0] > 1 << 18 {
                for c in 0..<channels { input[c].removeFirst(inputRead[c]); inputRead[c] = 0 }
            }
        }
    }

    private func addToWindow(channel c: Int, frame p: Int) {
        guard level[c][p % ring] > silenceLevel else { return }
        logm[c].withUnsafeBufferPointer { lp in
            vDSP_vadd(winSum[c], 1, lp.baseAddress! + (p % ring) * half, 1, &winSum[c], 1, vDSP_Length(half))
        }
        winCount[c] += 1
    }

    private func removeFromWindow(channel c: Int, frame p: Int) {
        guard level[c][p % ring] > silenceLevel else { return }
        logm[c].withUnsafeBufferPointer { lp in
            vDSP_vsub(lp.baseAddress! + (p % ring) * half, 1, winSum[c], 1, &winSum[c], 1, vDSP_Length(half))
        }
        winCount[c] -= 1
    }

    /// Computes the background for frame `u` from the window sum (frames u−radius…u+radius,
    /// minus u−1…u+1) and decides whether the frame is a click.
    private func detect(channel c: Int, frame u: Int) -> Bool {
        var count = winCount[c]
        scratch.withUnsafeMutableBufferPointer { sp in
            sp.baseAddress!.update(from: winSum[c], count: half)
        }
        for v in (u - 1)...(u + 1) where v >= 0 && v < framesPushed && level[c][v % ring] > silenceLevel {
            logm[c].withUnsafeBufferPointer { lp in
                vDSP_vsub(lp.baseAddress! + (v % ring) * half, 1, scratch, 1, &scratch, 1, vDSP_Length(half))
            }
            count -= 1
        }
        let slot = (u % ring) * half
        guard count > 0, level[c][u % ring] > silenceLevel else {
            bg[c].withUnsafeMutableBufferPointer { bp in
                logm[c].withUnsafeBufferPointer { lp in bp.baseAddress!.advanced(by: slot).update(from: lp.baseAddress! + slot, count: half) }
            }
            return false
        }
        var inv = 1 / Float(count)
        bg[c].withUnsafeMutableBufferPointer { bp in
            vDSP_vsmul(scratch, 1, &inv, bp.baseAddress! + slot, 1, vDSP_Length(half))
        }
        // Median excess over the detection band.
        let m = half - detectBin
        logm[c].withUnsafeBufferPointer { lp in
            bg[c].withUnsafeBufferPointer { bp in
                vDSP_vsub(bp.baseAddress! + slot + detectBin, 1, lp.baseAddress! + slot + detectBin, 1, &scratch, 1, vDSP_Length(m))
            }
        }
        scratch.withUnsafeMutableBufferPointer { sp in
            vDSP_vsort(sp.baseAddress!, vDSP_Length(m), 1)
        }
        let median = scratch[m / 2]
        let threshold = thresholdBase + levelSlope * max(0, level[c][u % ring] + 60)
        return median > threshold
    }

    /// Repairs (if flagged), resynthesises and overlap-adds frame `t`, then releases `hop` samples.
    private func finalize(frame t: Int) {
        var click = false
        for v in (t - 1 - widen)...(t + 1 + widen) where v >= 0 && v < framesDetected {
            if rawFlag[v % ring] { click = true; break }
        }
        let slot = (t % ring) * half
        let clicksOnly = parameters.outputClicksOnly
        for c in 0..<channels {
            re[c].withUnsafeBufferPointer { rp in
                im[c].withUnsafeBufferPointer { ip in
                    splitRe.withUnsafeMutableBufferPointer { sr in sr.baseAddress!.update(from: rp.baseAddress! + slot, count: half) }
                    splitIm.withUnsafeMutableBufferPointer { si in si.baseAddress!.update(from: ip.baseAddress! + slot, count: half) }
                }
            }
            if click {
                // gain = 10^((min(logm, bg + margin) − logm) / 20) for repaired bins, else 1.
                var margin = repairMargin
                logm[c].withUnsafeBufferPointer { lp in
                    bg[c].withUnsafeBufferPointer { bp in
                        vDSP_vsadd(bp.baseAddress! + slot, 1, &margin, &scratch, 1, vDSP_Length(half))
                        vDSP_vmin(scratch, 1, lp.baseAddress! + slot, 1, &gains, 1, vDSP_Length(half))
                        vDSP_vsub(lp.baseAddress! + slot, 1, gains, 1, &scratch, 1, vDSP_Length(half))
                    }
                }
                var k: Float = Float(M_LN10) / 20
                vDSP_vsmul(scratch, 1, &k, &scratch, 1, vDSP_Length(half))
                var cnt = Int32(half)
                vvexpf(&gains, scratch, &cnt)
                for b in 0..<repairBin { gains[b] = 1 }
                if clicksOnly {
                    // Removed component: X · (1 − gain).
                    var one: Float = 1, neg: Float = -1
                    vDSP_vsmsa(gains, 1, &neg, &one, &gains, 1, vDSP_Length(half))
                }
                vDSP_vmul(splitRe, 1, gains, 1, &splitRe, 1, vDSP_Length(half))
                vDSP_vmul(splitIm, 1, gains, 1, &splitIm, 1, vDSP_Length(half))
            } else if clicksOnly {
                vDSP_vclr(&splitRe, 1, vDSP_Length(half))
                vDSP_vclr(&splitIm, 1, vDSP_Length(half))
            }
            Self.inverse(fft, splitRe, splitIm, &frame, half: half)
            var scale = synthesisScale
            vDSP_vsmul(frame, 1, &scale, &frame, 1, vDSP_Length(n))
            vDSP_vmul(frame, 1, window, 1, &frame, 1, vDSP_Length(n))
            vDSP_vadd(overlap[c], 1, frame, 1, &overlap[c], 1, vDSP_Length(n))
            // The first `hop` samples of the accumulator are complete.
            let drop = min(hop, pending)
            if drop < hop { output[c].append(contentsOf: overlap[c][drop..<hop]) }
            overlap[c].replaceSubrange(0..<(n - hop), with: overlap[c][hop..<n])
            for i in (n - hop)..<n { overlap[c][i] = 0 }
        }
        pending = max(0, pending - hop)
        framesFinalized = t + 1
    }

    // MARK: - FFT helpers

    private static func forward(_ fft: vDSP.FFT<DSPSplitComplex>, _ x: [Float], _ re: inout [Float], _ im: inout [Float], half: Int) {
        var inRe = [Float](repeating: 0, count: half), inIm = inRe
        inRe.withUnsafeMutableBufferPointer { irp in
            inIm.withUnsafeMutableBufferPointer { iip in
                var split = DSPSplitComplex(realp: irp.baseAddress!, imagp: iip.baseAddress!)
                x.withUnsafeBufferPointer { xp in
                    xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                        vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(half))
                    }
                }
                re.withUnsafeMutableBufferPointer { rp in
                    im.withUnsafeMutableBufferPointer { ip in
                        var out = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        fft.forward(input: split, output: &out)
                    }
                }
            }
        }
    }

    private static func inverse(_ fft: vDSP.FFT<DSPSplitComplex>, _ re: [Float], _ im: [Float], _ x: inout [Float], half: Int) {
        var outRe = [Float](repeating: 0, count: half), outIm = outRe
        var reCopy = re, imCopy = im
        reCopy.withUnsafeMutableBufferPointer { rp in
            imCopy.withUnsafeMutableBufferPointer { ip in
                outRe.withUnsafeMutableBufferPointer { orp in
                    outIm.withUnsafeMutableBufferPointer { oip in
                        let input = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        var out = DSPSplitComplex(realp: orp.baseAddress!, imagp: oip.baseAddress!)
                        fft.inverse(input: input, output: &out)
                        x.withUnsafeMutableBufferPointer { xp in
                            xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                                vDSP_ztoc(&out, 1, cp, 2, vDSP_Length(half))
                            }
                        }
                    }
                }
            }
        }
    }
}

import Foundation
import Accelerate

/// Result of the analysis pass: per-10 ms-frame energy of the mixed audio.
nonisolated struct FrameAnalysis: Sendable {
    let sampleRate: Double
    let channels: Int
    let frameLength: Int           // samples per frame (sampleRate / 100)
    /// Mean square per frame, averaged across channels (plain, unweighted).
    let power: [Double]
    /// K-weighted mean square per frame, summed across channels (BS.1770).
    let kPower: [Double]
    /// Sample peak (absolute) per frame across channels.
    let peak: [Double]
    let totalFrames: Int64         // sample frames in the source

    var duration: Double { Double(totalFrames) / sampleRate }
    var frameCount: Int { power.count }
}

/// Accumulates frame energies from streamed, non-interleaved float chunks.
nonisolated struct FrameAnalyzer {
    let sampleRate: Double
    let channels: Int
    let frameLength: Int
    private var kFilter: KWeightingFilter
    private var power: [Double] = []
    private var kPower: [Double] = []
    private var peak: [Double] = []
    private var pending: [[Float]]      // partial frame carried between chunks, per channel
    private var kPending: [[Float]]
    private var totalFrames: Int64 = 0

    init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.frameLength = Int((sampleRate / Double(Loudness.framesPerSecond)).rounded())
        kFilter = KWeightingFilter(sampleRate: sampleRate, channels: channels)
        pending = Array(repeating: [], count: channels)
        kPending = Array(repeating: [], count: channels)
    }

    /// `planar[c]` holds `count` samples for channel c.
    mutating func append(planar: [[Float]], count: Int) {
        guard count > 0 else { return }
        totalFrames += Int64(count)
        var kChunks: [[Float]] = []
        kChunks.reserveCapacity(channels)
        for c in 0..<channels {
            var k = Array(planar[c][0..<count])
            k.withUnsafeMutableBufferPointer { kFilter.process(channel: c, $0) }
            kChunks.append(k)
            pending[c].append(contentsOf: planar[c][0..<count])
            kPending[c].append(contentsOf: k)
        }
        let full = pending[0].count / frameLength
        guard full > 0 else { return }
        let n = full * frameLength
        var sumsq = [Float](repeating: 0, count: full)
        var frameP = [Double](repeating: 0, count: full)
        var frameK = [Double](repeating: 0, count: full)
        var framePk = [Double](repeating: 0, count: full)
        var pk: Float = 0
        for c in 0..<channels {
            pending[c].withUnsafeBufferPointer { p in
                for f in 0..<full {
                    vDSP_svesq(p.baseAddress! + f * frameLength, 1, &sumsq[f], vDSP_Length(frameLength))
                    vDSP_maxmgv(p.baseAddress! + f * frameLength, 1, &pk, vDSP_Length(frameLength))
                    if Double(pk) > framePk[f] { framePk[f] = Double(pk) }
                }
            }
            for f in 0..<full { frameP[f] += Double(sumsq[f]) }
            kPending[c].withUnsafeBufferPointer { p in
                for f in 0..<full {
                    vDSP_svesq(p.baseAddress! + f * frameLength, 1, &sumsq[f], vDSP_Length(frameLength))
                }
            }
            for f in 0..<full { frameK[f] += Double(sumsq[f]) }
            pending[c].removeFirst(n)
            kPending[c].removeFirst(n)
        }
        let norm = 1.0 / Double(frameLength)
        for f in 0..<full {
            power.append(frameP[f] * norm / Double(channels))
            kPower.append(frameK[f] * norm)
            peak.append(framePk[f])
        }
    }

    func finish() -> FrameAnalysis {
        FrameAnalysis(sampleRate: sampleRate, channels: channels, frameLength: frameLength,
                      power: power, kPower: kPower, peak: peak, totalFrames: totalFrames)
    }
}

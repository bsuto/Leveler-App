import Foundation
import Accelerate

/// ITU-R BS.1770 K-weighting: a high shelf followed by a high-pass, designed for any sample rate.
nonisolated struct Biquad {
    var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    private var z1: Double = 0, z2: Double = 0

    init(b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double) {
        self.b0 = b0 / a0; self.b1 = b1 / a0; self.b2 = b2 / a0
        self.a1 = a1 / a0; self.a2 = a2 / a0
    }

    /// Transposed direct form II, in place.
    mutating func process(_ x: UnsafeMutableBufferPointer<Float>) {
        var s1 = z1, s2 = z2
        for i in 0..<x.count {
            let input = Double(x[i])
            let y = b0 * input + s1
            s1 = b1 * input - a1 * y + s2
            s2 = b2 * input - a2 * y
            x[i] = Float(y)
        }
        z1 = s1; z2 = s2
    }

    static func highShelf(sampleRate: Double, f0: Double, gainDB: Double, q: Double) -> Biquad {
        let a = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * f0 / sampleRate
        let alpha = sin(w0) / (2 * q)
        let c = cos(w0), sa = 2 * sqrt(a) * alpha
        return Biquad(b0: a * ((a + 1) + (a - 1) * c + sa),
                      b1: -2 * a * ((a - 1) + (a + 1) * c),
                      b2: a * ((a + 1) + (a - 1) * c - sa),
                      a0: (a + 1) - (a - 1) * c + sa,
                      a1: 2 * ((a - 1) - (a + 1) * c),
                      a2: (a + 1) - (a - 1) * c - sa)
    }

    static func highPass(sampleRate: Double, f0: Double, q: Double) -> Biquad {
        let w0 = 2 * Double.pi * f0 / sampleRate
        let alpha = sin(w0) / (2 * q)
        let c = cos(w0)
        return Biquad(b0: (1 + c) / 2, b1: -(1 + c), b2: (1 + c) / 2,
                      a0: 1 + alpha, a1: -2 * c, a2: 1 - alpha)
    }
}

/// Per-channel K-weighting filter chain with state, for streaming use.
nonisolated struct KWeightingFilter {
    private var stages: [[Biquad]]

    init(sampleRate: Double, channels: Int) {
        let shelf = Biquad.highShelf(sampleRate: sampleRate, f0: 1681.974450955533,
                                     gainDB: 3.999843853973347, q: 0.7071752369554196)
        let hp = Biquad.highPass(sampleRate: sampleRate, f0: 38.13547087602444, q: 0.5003270373238773)
        stages = Array(repeating: [shelf, hp], count: channels)
    }

    /// Filters `channel`'s samples in place.
    mutating func process(channel: Int, _ x: UnsafeMutableBufferPointer<Float>) {
        stages[channel][0].process(x)
        stages[channel][1].process(x)
    }
}

/// Integrated loudness per BS.1770-4 from K-weighted mean-square values at 100 frames per second.
nonisolated enum Loudness {
    static let framesPerSecond = 100
    static let blockFrames = 40   // 400 ms blocks
    static let blockHop = 10      // 75 % overlap

    static func loudness(ofMeanSquare ms: Double) -> Double {
        -0.691 + 10 * log10(max(ms, 1e-20))
    }

    /// `kPower[i]` is the K-weighted mean square (summed over channels) of frame i.
    static func integrated(kPower: [Double]) -> Double {
        guard kPower.count >= blockFrames else {
            return loudness(ofMeanSquare: kPower.reduce(0, +) / Double(max(kPower.count, 1)))
        }
        var blocks: [Double] = []
        blocks.reserveCapacity(kPower.count / blockHop)
        var sum = kPower[0..<blockFrames].reduce(0, +)
        var start = 0
        while true {
            blocks.append(sum / Double(blockFrames))
            let next = start + blockHop
            if next + blockFrames > kPower.count { break }
            for i in start..<next { sum -= kPower[i] }
            for i in (start + blockFrames)..<(next + blockFrames) { sum += kPower[i] }
            start = next
        }
        let absGate = blocks.filter { loudness(ofMeanSquare: $0) > -70 }
        guard !absGate.isEmpty else { return -70 }
        let ungated = loudness(ofMeanSquare: absGate.reduce(0, +) / Double(absGate.count))
        let relGated = absGate.filter { loudness(ofMeanSquare: $0) > ungated - 10 }
        guard !relGated.isEmpty else { return ungated }
        return loudness(ofMeanSquare: relGated.reduce(0, +) / Double(relGated.count))
    }
}

import Foundation
import AVFoundation
import Accelerate

nonisolated enum LevelingPhase: String, Sendable {
    case analyzing = "Analyzing"
    case leveling = "Leveling"
}

nonisolated struct LevelingProgress: Sendable {
    var phase: LevelingPhase
    /// Overall completion, 0...1.
    var fraction: Double
}

nonisolated struct LevelingReport: Sendable {
    var outputURL: URL
    /// The leveled-audio WAV written alongside a video output, when requested.
    var audioSidecarURL: URL?
    var duration: Double
    var inputLoudness: Double
    var outputLoudness: Double
    var limiterGainReduction: Double // peak dB
    var minGain: Double
    var maxGain: Double
    var activeFraction: Double
    /// Mouth clicks repaired (0 when the de-clicker was off).
    var clicksRemoved: Int = 0
    /// Breaths turned down (0 when breath control was off).
    var breathsReduced: Int = 0
    /// Share of the recording (0...1) protected as music-only (0 when music protection was off or
    /// the classifier was unavailable).
    var musicFraction: Double = 0
    /// True when the output is an audition of the removed clicks, the breaths or the music only.
    var isAudition: Bool = false
}

/// A sample-streaming effect with a fixed latency, run ahead of the leveler.
nonisolated protocol StreamingEffect: AnyObject {
    var latency: Int { get }
    func process(planar: inout [[Float]], count: Int) throws
    func flush() throws -> [[Float]]
}

extension VoiceIsolator: StreamingEffect {}
extension MouthDeclicker: StreamingEffect {}

/// Runs effects in sequence and trims each one's latency, so the chain's output is aligned with
/// its input and, after `flush()`, exactly as long.
nonisolated final class EffectChain {
    let effects: [StreamingEffect]
    private var discard: [Int]
    let channels: Int

    init(effects: [StreamingEffect], channels: Int) {
        self.effects = effects
        self.channels = channels
        discard = effects.map(\.latency)
    }

    var isEmpty: Bool { effects.isEmpty }

    /// Processes `count` samples; on return `planar` holds the aligned output and the returned
    /// value is how many samples of it are valid (fewer than `count` only at the very start).
    func process(planar: inout [[Float]], count: Int) throws -> Int {
        var n = count
        for (i, effect) in effects.enumerated() where n > 0 {
            try effect.process(planar: &planar, count: n)
            if discard[i] > 0 {
                let d = min(discard[i], n)
                for c in 0..<channels { planar[c].replaceSubrange(0..<(n - d), with: planar[c][d..<n]) }
                n -= d
                discard[i] -= d
            }
        }
        return n
    }

    /// Flushes every effect in turn; the result is the chain's final samples.
    func flush() throws -> ([[Float]], Int) {
        var out = Array(repeating: [Float](), count: channels)
        var n = 0
        for (i, effect) in effects.enumerated() {
            // Push what the earlier effects produced through this one, then add its own tail.
            if n > 0 { try effect.process(planar: &out, count: n) }
            let tail = try effect.flush()
            for c in 0..<channels { out[c].replaceSubrange(n..<out[c].count, with: []); out[c].append(contentsOf: tail[c]) }
            n += effect.latency
            if discard[i] > 0 {
                let d = min(discard[i], n)
                for c in 0..<channels { out[c].removeFirst(d) }
                n -= d
                discard[i] -= d
            }
        }
        return (out, n)
    }
}

/// Levels one file: analyse the whole mix, build the gain curve, then render it into a copy of
/// the source with the audio track swapped (video is passed through untouched).
nonisolated enum LevelingEngine {
    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "qt"]

    static func isVideo(_ url: URL) -> Bool { videoExtensions.contains(url.pathExtension.lowercased()) }

    /// The extension the output should have for a given source.
    static func outputExtension(for source: URL) -> String {
        let ext = source.pathExtension.lowercased()
        if isVideo(source) { return ext == "qt" ? "mov" : ext }
        return ext == "wav" || ext == "aif" || ext == "aiff" ? "wav" : "m4a"
    }

    static func fileType(forExtension ext: String) -> AVFileType {
        switch ext.lowercased() {
        case "mp4", "m4v": return .mp4
        case "mov", "qt": return .mov
        case "wav": return .wav
        default: return .m4a
        }
    }

    static func process(source: URL,
                        destination: URL,
                        parameters: LevelingParameters,
                        truePeakCeiling: Double,
                        forceMono: Bool = false,
                        audioSidecar: URL? = nil,
                        voiceIsolation: Double? = nil,
                        mouthDeclick: MouthDeclickParameters? = nil,
                        breathControl: BreathControlParameters? = nil,
                        musicProtection: MusicProtectionParameters? = nil,
                        progress: @escaping @Sendable (LevelingProgress) -> Void,
                        isCancelled: @escaping @Sendable () -> Bool = { false }) async throws -> LevelingReport {
        let asset = AVURLAsset(url: source)
        let (format, tracks) = try await MixedAudioReader.probe(asset: asset, forceMono: forceMono)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let duration = try await asset.load(.duration).seconds
        let expectedFrames = max(1.0, duration * format.sampleRate)
        let reader = MixedAudioReader(asset: asset, format: format, tracks: tracks)
        let analyzeShare = 0.3

        // Pass 1: analysis. The clean-up effects that change the waveform run here in order (voice
        // isolation, mouth de-click), so the leveler analyses what it will level. Voice isolation
        // is slow, so its output is cached for the render pass; the de-clicker alone is cheap and
        // deterministic and is simply run again. Breath control only measures here; its gain is
        // decided after the leveler's. Music protection classifies the audio as read from the source
        // (before any effect changes it) and, like breath control, only measures here.
        var analyzer = FrameAnalyzer(sampleRate: format.sampleRate, channels: format.channels)
        var breathAnalyzer = breathControl != nil ? BreathAnalyzer(sampleRate: format.sampleRate, channels: format.channels) : nil
        let musicDetector = musicProtection != nil ? MusicDetector(sampleRate: format.sampleRate, channels: format.channels) : nil
        var seen: Int64 = 0
        var lastReport = 0.0
        var isolator: VoiceIsolator?
        var cache: PlanarAudioCache?
        var audioStart: CMTime?
        if let amount = voiceIsolation, amount > 0 {
            isolator = try VoiceIsolator(sampleRate: format.sampleRate, channels: format.channels, amount: amount)
            cache = try PlanarAudioCache(channels: format.channels)
        }
        defer { isolator?.stop(); cache?.remove() }
        func makeDeclicker() -> MouthDeclicker? {
            guard let mouthDeclick, mouthDeclick.sensitivity > 0 else { return nil }
            return MouthDeclicker(sampleRate: format.sampleRate, channels: format.channels, parameters: mouthDeclick)
        }
        let declicker = makeDeclicker()
        var effects: [StreamingEffect] = []
        if let isolator { effects.append(isolator) }
        if let declicker { effects.append(declicker) }
        let chain = EffectChain(effects: effects, channels: format.channels)
        do {
            try await reader.read { planar, count, pts in
                if isCancelled() { throw LevelerError.cancelled }
                if audioStart == nil { audioStart = pts }
                // Before the chain: it changes `planar` in place and shifts it by its latency.
                musicDetector?.append(planar: planar, count: count)
                var n = count
                if !chain.isEmpty { n = try chain.process(planar: &planar, count: count) }
                if n > 0 {
                    analyzer.append(planar: planar, count: n)
                    breathAnalyzer?.append(planar: planar, count: n)
                    try cache?.append(planar: planar, count: n)
                }
                seen += Int64(count)
                let f = Double(seen) / expectedFrames
                if f - lastReport > 0.005 {
                    lastReport = f
                    progress(LevelingProgress(phase: .analyzing, fraction: min(1, f) * analyzeShare))
                }
            }
            if !chain.isEmpty {
                let (tail, n) = try chain.flush()
                if n > 0 {
                    analyzer.append(planar: tail, count: n)
                    breathAnalyzer?.append(planar: tail, count: n)
                    try cache?.append(planar: tail, count: n)
                }
            }
            try cache?.finishWriting()
        }
        let analysis = analyzer.finish()
        let clicksRemoved = declicker?.detectedClickCount ?? 0

        // Music-only passages, one flag per analysis frame. Nil (feature off, or classifier
        // unavailable or failed) means the leveler runs exactly as it does without the feature.
        var musicMask: [Bool]?
        if let musicProtection, let musicDetector {
            musicMask = musicDetector.finish(frameCount: analysis.frameCount,
                                             framesPerSecond: Double(Loudness.framesPerSecond),
                                             parameters: musicProtection)
        }

        // Breath control is the last gain stage. Breaths are found on the audio as recorded, where
        // they stand out from speech; the leveler analyses the audio as if they were already gone,
        // so it neither tracks nor lifts them; and the reduction is then worked out against the
        // leveled level, which makes the target the level a breath has in the output.
        var breath: BreathGainBuilder.Result?
        let levelerCurve: GainCurve
        if let breathControl, var breathAnalyzer {
            let features = breathAnalyzer.finish(totalFrames: analysis.totalFrames)
            let detection = BreathGainBuilder.detect(features: features, parameters: breathControl)
            levelerCurve = GainCurveBuilder.build(from: analysis.applyingGain(dB: detection.mask.map { $0 * -40 }),
                                                  parameters: parameters, limiterCeilingDB: truePeakCeiling,
                                                  musicMask: musicMask)
            breath = BreathGainBuilder.gain(for: detection, features: features, levelerGainDB: levelerCurve.gainDB,
                                            parameters: breathControl)
        } else {
            levelerCurve = GainCurveBuilder.build(from: analysis, parameters: parameters, limiterCeilingDB: truePeakCeiling,
                                                  musicMask: musicMask)
        }

        // The gain actually rendered: leveler + breath reduction, or an audition mask.
        let clicksOnly = mouthDeclick?.outputClicksOnly == true && declicker != nil
        let breathsOnly = !clicksOnly && breathControl?.outputBreathsOnly == true
        let musicOnly = !clicksOnly && !breathsOnly && musicProtection?.outputMusicOnly == true && musicMask != nil
        var gainDB = levelerCurve.gainDB
        if clicksOnly {
            gainDB = [Double](repeating: 0, count: gainDB.count)
        } else if breathsOnly, let breath {
            gainDB = breath.mask.map { $0 > 0 ? 20 * log10($0) : -120 }
        } else if musicOnly, let musicMask {
            // The protected passages as recorded, with 50 ms edges, and silence elsewhere.
            let soft = GainCurveBuilder.gaussianFilter(musicMask.map { $0 ? 1.0 : 0.0 }, sigma: 5)
            gainDB = soft.map { $0 > 0.001 ? 20 * log10($0) : -120 }
        } else if let breath {
            for i in gainDB.indices where i < breath.gainDB.count { gainDB[i] += breath.gainDB[i] }
        }
        let curve = GainCurve(gainDB: gainDB, frameLength: analysis.frameLength, inputLoudness: levelerCurve.inputLoudness,
                              predictedOutputLoudness: levelerCurve.predictedOutputLoudness, activeFraction: levelerCurve.activeFraction)

        // Pass 2: apply gain + limiter, write the output
        let outputExt = outputExtension(for: source)
        let encoding: MediaWriter.Encoding = (videoTracks.isEmpty && outputExt == "wav") ? .pcm24 : .aac
        let writer = try await MediaWriter(url: destination, fileType: fileType(forExtension: outputExt),
                                           sampleRate: format.sampleRate, channels: format.channels,
                                           encoding: encoding, asset: asset, videoTracks: videoTracks)
        // Optional WAV of the same leveled audio next to a video output.
        var sidecar: MediaWriter?
        if let audioSidecar, !videoTracks.isEmpty {
            do {
                sidecar = try await MediaWriter(url: audioSidecar, fileType: .wav, sampleRate: format.sampleRate,
                                                channels: format.channels, encoding: .pcm24, asset: asset, videoTracks: [])
            } catch {
                writer.cancel()
                throw error
            }
        }
        var limiter = TruePeakLimiter(channels: format.channels, sampleRate: format.sampleRate, ceilingDB: truePeakCeiling)
        var outputMeter = FrameAnalyzer(sampleRate: format.sampleRate, channels: format.channels)
        let frameLength = analysis.frameLength
        let timescale = CMTimeScale(format.sampleRate)
        var position: Int64 = 0            // samples consumed from the source
        var written: Int64 = 0             // samples written
        var gainBuf: [Float] = []
        var discard = limiter.totalDelay   // leading samples of pure latency to drop
        seen = 0; lastReport = 0
        // The render step is the same whether samples come from the source or the isolated cache.
        let render: (inout [[Float]], Int) async throws -> Void = { planar, count in
                if isCancelled() { throw LevelerError.cancelled }
                // Per-sample gain: linear ramps between the 10 ms frame values.
                if gainBuf.count < count { gainBuf = [Float](repeating: 1, count: count) }
                var filled = 0
                while filled < count {
                    let s = position + Int64(filled)
                    let frame = Int(s / Int64(frameLength))
                    let offsetInFrame = Int(s % Int64(frameLength))
                    let len = min(count - filled, frameLength - offsetInFrame)
                    let g0 = curve.linear(at: frame), g1 = curve.linear(at: frame + 1)
                    let step = (g1 - g0) / Float(frameLength)
                    var start = g0 + step * Float(offsetInFrame)
                    var st = step
                    gainBuf.withUnsafeMutableBufferPointer { vDSP_vramp(&start, &st, $0.baseAddress! + filled, 1, vDSP_Length(len)) }
                    filled += len
                }
                for c in 0..<format.channels {
                    planar[c].withUnsafeMutableBufferPointer { p in
                        vDSP_vmul(p.baseAddress!, 1, gainBuf, 1, p.baseAddress!, 1, vDSP_Length(count))
                    }
                }
                position += Int64(count)
                limiter.process(planar: &planar, count: count)
                // Drop the limiter's latency so the output stays aligned with the video.
                var out = planar
                var n = count
                if discard > 0 {
                    let d = min(discard, count)
                    for c in 0..<format.channels { out[c] = Array(out[c][d..<count]) }
                    n = count - d
                    discard -= d
                }
                if n > 0 {
                    outputMeter.append(planar: out, count: n)
                    let pts = audioStart! + CMTime(value: written, timescale: timescale)
                    try await writer.appendAudio(planar: out, count: n, at: pts)
                    try await sidecar?.appendAudio(planar: out, count: n, at: pts)
                    written += Int64(n)
                }
                seen += Int64(count)
                let f = Double(seen) / expectedFrames
                if f - lastReport > 0.005 {
                    lastReport = f
                    progress(LevelingProgress(phase: .leveling, fraction: analyzeShare + min(1, f) * (1 - analyzeShare)))
                }
        }
        do {
            if let cache {
                try await cache.read { planar, count in try await render(&planar, count) }
            } else if let declicker2 = makeDeclicker() {
                // Same deterministic repair as the analysis pass, aligned by trimming its latency.
                let chain2 = EffectChain(effects: [declicker2], channels: format.channels)
                try await reader.read { planar, count, _ in
                    let n = try chain2.process(planar: &planar, count: count)
                    if n > 0 { try await render(&planar, n) }
                }
                let (tail, n) = try chain2.flush()
                if n > 0 { var t = tail; try await render(&t, n) }
            } else {
                try await reader.read { planar, count, _ in try await render(&planar, count) }
            }
            let tail = limiter.flush()
            if limiter.totalDelay > 0 {
                outputMeter.append(planar: tail, count: limiter.totalDelay)
                let pts = (audioStart ?? .zero) + CMTime(value: written, timescale: timescale)
                try await writer.appendAudio(planar: tail, count: limiter.totalDelay, at: pts)
                try await sidecar?.appendAudio(planar: tail, count: limiter.totalDelay, at: pts)
                written += Int64(limiter.totalDelay)
            }
            try await writer.finish()
            try await sidecar?.finish()
        } catch {
            writer.cancel()
            sidecar?.cancel()
            throw error
        }
        progress(LevelingProgress(phase: .leveling, fraction: 1))
        let outputLoudness = Loudness.integrated(kPower: outputMeter.finish().kPower)

        return LevelingReport(outputURL: destination, audioSidecarURL: sidecar?.url, duration: duration,
                              inputLoudness: curve.inputLoudness, outputLoudness: outputLoudness,
                              limiterGainReduction: limiter.maxGainReduction,
                              minGain: clicksOnly || breathsOnly || musicOnly ? 0 : levelerCurve.minGain,
                              maxGain: clicksOnly || breathsOnly || musicOnly ? 0 : levelerCurve.maxGain,
                              activeFraction: curve.activeFraction,
                              clicksRemoved: clicksRemoved,
                              breathsReduced: breath?.regions.count ?? 0,
                              musicFraction: musicMask.map { mask in Double(mask.filter { $0 }.count) / Double(max(1, mask.count)) } ?? 0,
                              isAudition: clicksOnly || breathsOnly || musicOnly)
    }
}

nonisolated extension FrameAnalysis {
    /// The same analysis with a per-frame gain (dB) applied to every measurement.
    func applyingGain(dB gain: [Double]) -> FrameAnalysis {
        var p = power, k = kPower, pk = peak
        for i in 0..<min(frameCount, gain.count) where gain[i] != 0 {
            let lin = pow(10, gain[i] / 20)
            p[i] *= lin * lin; k[i] *= lin * lin; pk[i] *= lin
        }
        return FrameAnalysis(sampleRate: sampleRate, channels: channels, frameLength: frameLength,
                             power: p, kPower: k, peak: pk, totalFrames: totalFrames)
    }
}

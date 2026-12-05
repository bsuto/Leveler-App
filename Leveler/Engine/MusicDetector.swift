import Foundation
import AVFoundation
import SoundAnalysis

/// Settings of music protection.
nonisolated struct MusicProtectionParameters: Sendable, Equatable {
    /// 0 (only unmistakable music) … 100 (anything music-like). 50 suits most podcasts.
    var sensitivity: Double = 50
    /// Output only the passages that were protected, for auditioning.
    var outputMusicOnly = false

    /// A window counts as music when its "music" confidence is at least this…
    var musicThreshold: Double { 0.8 - 0.004 * min(100, max(0, sensitivity)) }
    /// …and its "speech" confidence is below this, so speech over a music bed is still leveled.
    var speechCeiling: Double { 0.2 + 0.003 * min(100, max(0, sensitivity)) }
    /// Music-only runs shorter than this are treated as speech (a false positive costs more than a miss).
    var minMusicSeconds: Double { 2.0 }
    /// Non-music gaps shorter than this, between two music runs, are bridged.
    var bridgeSeconds: Double { 0.6 }
}

/// Finds passages that are music and nothing else, using Apple's built-in sound classifier.
///
/// Audio is streamed in from the analysis pass, so there is no extra decode. The classifier
/// reports, for roughly one-second windows, a confidence for each of its labels; only "music"
/// and "speech" are used. A passage is *music-only* when music is confident and speech is not.
/// Speech over a music bed is therefore not music-only and is leveled as usual.
///
/// The detector fails safe: if the classifier cannot be created, lacks those two labels, or
/// reports an error, `finish` returns nil and the leveler behaves exactly as it does without
/// music protection.
nonisolated final class MusicDetector: NSObject, SNResultsObserving, @unchecked Sendable {
    static let musicLabel = "music"
    static let speechLabel = "speech"

    struct Window: Sendable {
        var start: Double
        var duration: Double
        var music: Double
        var speech: Double
    }

    private let format: AVAudioFormat
    private let analyzer: SNAudioStreamAnalyzer
    private let lock = NSLock()
    private let completed = DispatchSemaphore(value: 0)
    private var windows: [Window] = []
    private var failed = false
    private var position: AVAudioFramePosition = 0

    init?(sampleRate: Double, channels: Int) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels)),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        let known = Set(request.knownClassifications)
        guard known.contains(Self.musicLabel), known.contains(Self.speechLabel) else { return nil }
        self.format = format
        analyzer = SNAudioStreamAnalyzer(format: format)
        super.init()
        do { try analyzer.add(request, withObserver: self) } catch { return nil }
    }

    /// Feeds `count` samples per channel. Must be called in order, from one task at a time, with
    /// the audio as read from the source (before any clean-up effect changes it).
    func append(planar: [[Float]], count: Int) {
        guard count > 0, !isFailed,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let data = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        for c in 0..<Int(format.channelCount) {
            planar[c].withUnsafeBufferPointer { src in data[c].update(from: src.baseAddress!, count: count) }
        }
        analyzer.analyze(buffer, atAudioFramePosition: position)
        position += AVAudioFramePosition(count)
    }

    /// Completes the analysis and returns one flag per 10 ms frame, true where the passage is
    /// music-only; nil if nothing usable was produced.
    func finish(frameCount: Int, framesPerSecond: Double, parameters: MusicProtectionParameters) -> [Bool]? {
        analyzer.completeAnalysis()
        _ = completed.wait(timeout: .now() + 10)
        lock.lock()
        let result = windows
        let didFail = failed
        lock.unlock()
        guard !didFail, !result.isEmpty, frameCount > 0 else { return nil }
        return Self.buildMask(windows: result, frameCount: frameCount, framesPerSecond: framesPerSecond,
                              parameters: parameters)
    }

    private var isFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return failed
    }

    // MARK: - SNResultsObserving

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        let music = result.classification(forIdentifier: Self.musicLabel)?.confidence ?? 0
        let speech = result.classification(forIdentifier: Self.speechLabel)?.confidence ?? 0
        lock.lock()
        windows.append(Window(start: result.timeRange.start.seconds, duration: result.timeRange.duration.seconds,
                              music: music, speech: speech))
        lock.unlock()
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        lock.lock(); failed = true; lock.unlock()
        completed.signal()
    }

    func requestDidComplete(_ request: SNRequest) {
        completed.signal()
    }

    // MARK: - Mask

    /// Turns classifier windows into a per-frame music-only mask. Pure, so it can be tested.
    static func buildMask(windows: [Window], frameCount: Int, framesPerSecond fps: Double,
                          parameters p: MusicProtectionParameters) -> [Bool] {
        let sorted = windows.sorted { $0.start < $1.start }
        guard !sorted.isEmpty, frameCount > 0 else { return [Bool](repeating: false, count: max(0, frameCount)) }
        // Each window speaks for the stretch of time nearest its centre, whatever the overlap.
        let centres = sorted.map { $0.start + $0.duration / 2 }
        var mask = [Bool](repeating: false, count: frameCount)
        var k = 0
        for i in 0..<frameCount {
            let t = (Double(i) + 0.5) / fps
            while k + 1 < sorted.count && t >= (centres[k] + centres[k + 1]) / 2 { k += 1 }
            mask[i] = sorted[k].music >= p.musicThreshold && sorted[k].speech < p.speechCeiling
        }
        // Bridge short gaps inside music, then drop short music runs.
        flipShortRuns(&mask, value: false, maxFrames: Int(p.bridgeSeconds * fps), needsBothNeighbours: true)
        flipShortRuns(&mask, value: true, maxFrames: Int(p.minMusicSeconds * fps), needsBothNeighbours: false)
        return mask
    }

    /// Flips runs of `value` shorter than `maxFrames` to the opposite value.
    static func flipShortRuns(_ x: inout [Bool], value: Bool, maxFrames: Int, needsBothNeighbours: Bool) {
        let n = x.count
        var i = 0
        while i < n {
            if x[i] != value { i += 1; continue }
            var j = i
            while j < n && x[j] == value { j += 1 }
            if j - i < maxFrames && (!needsBothNeighbours || (i > 0 && j < n)) {
                for k in i..<j { x[k] = !value }
            }
            i = j
        }
    }
}

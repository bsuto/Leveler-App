import Foundation
import AVFoundation
import AudioToolbox

/// Runs audio through Apple's Voice Isolation effect (the AUSoundIsolation audio unit) offline,
/// chunk by chunk, with the unit's latency compensated so output stays aligned with the input.
nonisolated final class VoiceIsolator {
    let sampleRate: Double
    let channels: Int
    /// Samples of delay the effect introduces; the first `latency` output samples are discarded.
    private(set) var latency: Int = 0

    private let engine = AVAudioEngine()
    private let effect: AVAudioUnitEffect
    private let format: AVAudioFormat
    private let queue: SampleQueue
    private let renderBuffer: AVAudioPCMBuffer
    private let maxFrames: AVAudioFrameCount = 4096

    /// Hands pushed samples to the engine's source node during offline rendering.
    private final class SampleQueue: @unchecked Sendable {
        var planar: [[Float]] = []
        var position = 0
        var available = 0
    }

    /// `amount` is the wet/dry mix in percent: 100 removes as much non-voice sound as possible.
    init(sampleRate: Double, channels: Int, amount: Double) throws {
        self.sampleRate = sampleRate
        self.channels = channels
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels)) else {
            throw LevelerError.unreadable("unsupported audio format for voice isolation")
        }
        self.format = format
        let description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                    componentSubType: kAudioUnitSubType_AUSoundIsolation,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        effect = AVAudioUnitEffect(audioComponentDescription: description)
        let queue = SampleQueue()
        self.queue = queue
        let channelCount = channels
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let frames = Int(frameCount)
            let take = min(frames, queue.available)
            for c in 0..<channelCount {
                guard let data = buffers[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                if take > 0 {
                    queue.planar[c].withUnsafeBufferPointer { src in
                        data.update(from: src.baseAddress! + queue.position, count: take)
                    }
                }
                if take < frames { (data + take).update(repeating: 0, count: frames - take) }
            }
            queue.position += take
            queue.available -= take
            return noErr
        }
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxFrames)
        if let tree = effect.auAudioUnit.parameterTree {
            tree.parameter(withAddress: AUParameterAddress(kAUSoundIsolationParam_WetDryMixPercent))?.value = Float(min(100, max(0, amount)))
            tree.parameter(withAddress: AUParameterAddress(kAUSoundIsolationParam_SoundToIsolate))?.value = Float(kAUSoundIsolationSoundType_HighQualityVoice)
        }
        guard let renderBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxFrames) else {
            throw LevelerError.unreadable("could not allocate voice isolation buffer")
        }
        self.renderBuffer = renderBuffer
        try engine.start()
        latency = Int((effect.auAudioUnit.latency * sampleRate).rounded())
    }

    /// Processes `count` samples per channel in place. Output is delayed by `latency` samples.
    func process(planar: inout [[Float]], count: Int) throws {
        guard count > 0 else { return }
        queue.planar = planar
        queue.position = 0
        queue.available = count
        var rendered = 0
        while rendered < count {
            let n = AVAudioFrameCount(min(Int(maxFrames), count - rendered))
            let status = try engine.renderOffline(n, to: renderBuffer)
            guard status == .success, let data = renderBuffer.floatChannelData else {
                throw LevelerError.unreadable("voice isolation rendering failed")
            }
            let got = Int(renderBuffer.frameLength)
            for c in 0..<channels {
                planar[c].withUnsafeMutableBufferPointer { dst in
                    (dst.baseAddress! + rendered).update(from: data[c], count: got)
                }
            }
            rendered += got
            if got == 0 { throw LevelerError.unreadable("voice isolation produced no audio") }
        }
    }

    /// Pushes silence for the latency and returns the final `latency` samples per channel.
    func flush() throws -> [[Float]] {
        var tail = Array(repeating: [Float](repeating: 0, count: latency), count: channels)
        if latency > 0 { try process(planar: &tail, count: latency) }
        return tail
    }

    func stop() { engine.stop() }
}

/// Raw float32 planar cache of processed audio, so the render pass can re-read isolated audio
/// without running the effect twice.
nonisolated final class PlanarAudioCache {
    let url: URL
    let channels: Int
    private var handle: FileHandle?
    private(set) var frames: Int64 = 0

    init(channels: Int) throws {
        self.channels = channels
        url = FileManager.default.temporaryDirectory.appendingPathComponent("Leveler-isolated-\(UUID().uuidString).f32")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    func append(planar: [[Float]], count: Int) throws {
        guard count > 0, let handle else { return }
        var interleaved = [Float](repeating: 0, count: count * channels)
        for c in 0..<channels {
            planar[c].withUnsafeBufferPointer { src in
                var i = c
                for f in 0..<count { interleaved[i] = src[f]; i += channels }
            }
        }
        try interleaved.withUnsafeBytes { try handle.write(contentsOf: Data($0)) }
        frames += Int64(count)
    }

    func finishWriting() throws {
        try handle?.close()
        handle = nil
    }

    /// Streams the cache back in chunks of `chunk` frames.
    func read(chunk: Int = 32768, _ body: (_ planar: inout [[Float]], _ count: Int) async throws -> Void) async throws {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var planar = Array(repeating: [Float](repeating: 0, count: chunk), count: channels)
        while true {
            let data = try reader.read(upToCount: chunk * channels * 4) ?? Data()
            if data.isEmpty { break }
            let count = data.count / (channels * 4)
            data.withUnsafeBytes { raw in
                let interleaved = raw.bindMemory(to: Float.self)
                for c in 0..<channels {
                    planar[c].withUnsafeMutableBufferPointer { dst in
                        var i = c
                        for f in 0..<count { dst[f] = interleaved[i]; i += channels }
                    }
                }
            }
            try await body(&planar, count)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

import Foundation
import AVFoundation
import CoreMedia

/// Writes the leveled audio (AAC or 24-bit PCM) and, for video sources, copies the video
/// tracks through untouched, all with one AVAssetWriter so timing and AAC priming stay correct.
///
/// Each video track is pumped by its own task from an `AVAssetReaderOutput.Provider` into an
/// `AVAssetWriterInput.SampleBufferReceiver`; the writer's async `append` applies back-pressure,
/// so the audio appends from the engine and the video copies interleave without manual pacing.
nonisolated final class MediaWriter {
    enum Encoding { case aac, pcm24 }

    let url: URL
    let sampleRate: Double
    let channels: Int
    private let writer: AVAssetWriter
    private let audioReceiver: AVAssetWriterInput.SampleBufferReceiver
    private let formatDescription: CMAudioFormatDescription
    private let videoReader: AVAssetReader?
    private var videoTasks: [Task<Void, Error>] = []

    init(url: URL, fileType: AVFileType, sampleRate: Double, channels: Int, encoding: Encoding,
         asset: AVURLAsset, videoTracks: [AVAssetTrack]) async throws {
        self.url = url
        self.sampleRate = sampleRate
        self.channels = channels
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        writer.metadata = try await asset.load(.metadata)

        // Audio
        let settings: [String: Any]
        switch encoding {
        case .aac:
            settings = [AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: sampleRate,
                        AVNumberOfChannelsKey: channels,
                        AVEncoderBitRateKey: channels >= 2 ? 256_000 : 160_000]
        case .pcm24:
            settings = [AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: sampleRate,
                        AVNumberOfChannelsKey: channels,
                        AVLinearPCMBitDepthKey: 24,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false]
        }
        let asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        do {
            formatDescription = try CMAudioFormatDescription(audioStreamBasicDescription: asbd)
        } catch {
            throw LevelerError.writerFailed("format description: \(error.localizedDescription)")
        }
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: formatDescription)
        guard writer.canAdd(audioInput) else { throw LevelerError.writerFailed("cannot add audio input") }
        audioReceiver = writer.inputReceiver(for: audioInput)

        // Video passthrough
        var pipes: [(AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>,
                     AVAssetWriterInput.SampleBufferReceiver)] = []
        if !videoTracks.isEmpty {
            let reader = try AVAssetReader(asset: asset)
            for track in videoTracks {
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                guard reader.canAdd(output) else { throw LevelerError.writerFailed("cannot read video track") }
                let hint = try await track.load(.formatDescriptions).first
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: hint)
                input.transform = try await track.load(.preferredTransform)
                input.mediaTimeScale = try await track.load(.naturalTimeScale)
                guard writer.canAdd(input) else { throw LevelerError.writerFailed("cannot pass video through") }
                pipes.append((reader.outputProvider(for: output), writer.inputReceiver(for: input)))
            }
            do {
                try reader.start()
            } catch {
                throw LevelerError.writerFailed("cannot start video reader: \(error.localizedDescription)")
            }
            videoReader = reader
        } else {
            videoReader = nil
        }

        do {
            try writer.start()
        } catch {
            throw LevelerError.writerFailed(error.localizedDescription)
        }
        writer.startSession(atSourceTime: .zero)

        for (provider, receiver) in pipes {
            videoTasks.append(Task.detached(priority: .userInitiated) {
                while let sample = try await provider.next() {
                    try await receiver.append(sample)
                }
                receiver.finish()
            })
        }
    }

    func appendAudio(planar: [[Float]], count: Int, at pts: CMTime) async throws {
        guard count > 0 else { return }
        let bytes = count * channels * 4
        var interleaved = [Float](repeating: 0, count: count * channels)
        for c in 0..<channels {
            planar[c].withUnsafeBufferPointer { src in
                var i = c
                for f in 0..<count { interleaved[i] = src[f]; i += channels }
            }
        }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                                                        blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                        dataLength: bytes, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw LevelerError.writerFailed("block buffer \(status)") }
        status = interleaved.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard status == noErr else { throw LevelerError.writerFailed("block copy \(status)") }
        let pcm = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(
            audioDataBuffer: CMReadOnlyDataBlockBuffer(unsafeBlockBuffer: block),
            formatDescription: formatDescription, sampleCount: count, presentationTimeStamp: pts)
        do {
            try await audioReceiver.append(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(pcm))
        } catch {
            throw LevelerError.writerFailed(writer.error?.localizedDescription ?? error.localizedDescription)
        }
    }

    func finish() async throws {
        audioReceiver.finish()
        for task in videoTasks {
            do {
                try await task.value
            } catch {
                throw LevelerError.writerFailed(writer.error?.localizedDescription ?? error.localizedDescription)
            }
        }
        videoReader?.cancelReading()
        await writer.finishWriting()
        if writer.status != .completed {
            throw LevelerError.writerFailed(writer.error?.localizedDescription ?? "finishWriting failed")
        }
    }

    func cancel() {
        videoTasks.forEach { $0.cancel() }
        writer.cancelWriting()
        videoReader?.cancelReading()
        try? FileManager.default.removeItem(at: url)
    }
}

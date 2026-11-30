import Foundation
import AVFoundation
import CoreMedia

nonisolated enum LevelerError: LocalizedError {
    case noAudioTrack
    case unreadable(String)
    case writerFailed(String)
    case exportFailed(String)
    case cancelled
    case destinationUnavailable

    var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "This file has no audio track to level."
        case .unreadable(let why): return "Couldn't read the file: \(why)"
        case .writerFailed(let why): return "Couldn't write the leveled audio: \(why)"
        case .exportFailed(let why): return "Couldn't write the output file: \(why)"
        case .cancelled: return "Cancelled."
        case .destinationUnavailable: return "No destination folder was chosen."
        }
    }
}

/// Describes the mixed-down audio format we read from a source asset.
nonisolated struct SourceAudioFormat: Sendable {
    let sampleRate: Double
    let channels: Int
    let trackCount: Int
}

/// Reads all audio tracks of an asset mixed to a single stream of planar Float32 chunks.
nonisolated final class MixedAudioReader {
    let asset: AVURLAsset
    let format: SourceAudioFormat
    private let tracks: [AVAssetTrack]

    /// Inspects the audio tracks. With `forceMono` the mix is downmixed to one channel;
    /// otherwise stereo is kept when any track has more than one channel.
    static func probe(asset: AVURLAsset, forceMono: Bool = false) async throws -> (SourceAudioFormat, [AVAssetTrack]) {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw LevelerError.noAudioTrack }
        var sampleRate = 0.0
        var channels = 1
        for t in tracks {
            let descs = try await t.load(.formatDescriptions)
            for d in descs {
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee {
                    sampleRate = max(sampleRate, asbd.mSampleRate)
                    if asbd.mChannelsPerFrame >= 2 { channels = 2 }
                }
            }
        }
        if sampleRate <= 0 { sampleRate = 48000 }
        if forceMono { channels = 1 }
        return (SourceAudioFormat(sampleRate: sampleRate, channels: channels, trackCount: tracks.count), tracks)
    }

    init(asset: AVURLAsset, format: SourceAudioFormat, tracks: [AVAssetTrack]) {
        self.asset = asset
        self.format = format
        self.tracks = tracks
    }

    /// Streams the whole asset from the beginning. `body` receives planar buffers, the sample
    /// count, and the presentation time of the first sample.
    func read(_ body: (_ planar: inout [[Float]], _ count: Int, _ pts: CMTime) async throws -> Void) async throws {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        guard reader.canAdd(output) else { throw LevelerError.unreadable("audio mix output not supported") }
        let provider = reader.outputProvider(for: output)
        do {
            try reader.start()
        } catch {
            throw LevelerError.unreadable(error.localizedDescription)
        }
        defer { reader.cancelReading() }

        let ch = format.channels
        var planar = Array(repeating: [Float](), count: ch)
        do {
            while let sample = try await provider.next() {
                let frames = sample.sampleCount
                guard frames > 0 else { continue }
                try sample.withUnsafeSampleBuffer { sb in
                    try sb.withAudioBufferList { abl, _ in
                        guard let buf = abl.unsafePointer.pointee.mBuffers.mData else { return }
                        let interleaved = buf.assumingMemoryBound(to: Float.self)
                        for c in 0..<ch {
                            if planar[c].count < frames { planar[c] = [Float](repeating: 0, count: frames) }
                            planar[c].withUnsafeMutableBufferPointer { dst in
                                var i = c
                                for f in 0..<frames { dst[f] = interleaved[i]; i += ch }
                            }
                        }
                    }
                }
                try await body(&planar, frames, sample.presentationTimeStamp)
            }
        } catch let error as LevelerError {
            throw error
        } catch {
            throw LevelerError.unreadable(error.localizedDescription)
        }
    }
}

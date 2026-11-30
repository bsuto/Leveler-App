import Foundation
import Observation
import Synchronization

/// Thread-safe cancellation flag shared between the UI and the engine.
nonisolated final class CancelToken: Sendable {
    private let flag = Mutex(false)
    var isCancelled: Bool { flag.withLock { $0 } }
    func cancel() { flag.withLock { $0 = true } }
}

/// One file in the queue and everything the UI shows about it.
@MainActor @Observable
final class LevelingJob: Identifiable {
    enum State: Equatable {
        case waiting
        case running
        case finished
        case failed(String)
        case cancelled
    }

    let id = UUID()
    let sourceURL: URL
    var state: State = .waiting
    var phase: LevelingPhase = .analyzing
    var progress: Double = 0
    var report: LevelingReport?
    var startedAt: Date?
    var finishedAt: Date?
    /// Where the leveled copy was written, once known.
    var outputURL: URL?
    /// Queued by a watched folder rather than by the user; doesn't bring the window forward.
    var isFromWatchedFolder = false
    nonisolated let cancelToken = CancelToken()

    init(sourceURL: URL) { self.sourceURL = sourceURL }

    var fileName: String { sourceURL.lastPathComponent }
    var isActive: Bool { state == .waiting || state == .running }

    func cancel() {
        cancelToken.cancel()
        if state == .waiting { state = .cancelled }
    }

    var statusText: String {
        switch state {
        case .waiting: return "Waiting…"
        case .running: return "\(phase.rawValue)… \(Int(progress * 100))%"
        case .cancelled: return "Cancelled"
        case .failed(let message): return message
        case .finished:
            guard let r = report else { return "Done" }
            let elapsed: String
            if let s = startedAt, let f = finishedAt { elapsed = " in \(Self.format(seconds: f.timeIntervalSince(s)))" } else { elapsed = "" }
            return String(format: "%.1f → %.1f LUFS · %@ leveled%@",
                          r.inputLoudness, r.outputLoudness, Self.format(seconds: r.duration), elapsed)
        }
    }

    nonisolated static func format(seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return String(format: "%d:%02d", s / 60, s % 60) }
        return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
}

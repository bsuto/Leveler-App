import Foundation

/// What Leveler does with a file that lands in a watched folder: queue it like a dropped file and
/// wait for the leveled copy. Leveled copies themselves are never picked up again.
@MainActor
enum WatchProcessor {
    static func accepts(_ url: URL) -> Bool {
        guard JobQueue.accepts(url) else { return false }
        let base = url.deletingPathExtension().lastPathComponent
        return !(base.hasSuffix(" leveled") || base.range(of: #" leveled \d+$"#, options: .regularExpression) != nil)
    }

    static func level(_ url: URL) async throws -> URL? {
        let job = LevelingJob(sourceURL: url)
        job.isFromWatchedFolder = true
        JobQueue.shared.add(job)
        while job.isActive {
            try await Task.sleep(for: .milliseconds(500))
        }
        switch job.state {
        case .finished: return job.outputURL
        case .failed(let message): throw WatchError.failed(message)
        case .cancelled: throw WatchError.cancelled
        default: return job.outputURL
        }
    }

    enum WatchError: LocalizedError {
        case failed(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .failed(let message): message
            case .cancelled: "Leveling was cancelled."
            }
        }
    }
}

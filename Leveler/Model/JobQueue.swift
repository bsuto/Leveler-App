import Foundation
import AppKit
import Observation
import UniformTypeIdentifiers

/// Owns the list of jobs and runs them one after another.
@MainActor @Observable
final class JobQueue {
    static let shared = JobQueue()

    private(set) var jobs: [LevelingJob] = []
    private var isProcessing = false
    private let settings = LevelerSettings.shared

    static let acceptedTypes: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audio, .wav, .aiff, .mp3, .mpeg4Audio]

    static func accepts(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .audiovisualContent)
    }

    func add(_ urls: [URL]) {
        for url in urls where Self.accepts(url) {
            jobs.append(LevelingJob(sourceURL: url))
        }
        processNext()
    }

    func add(_ job: LevelingJob) {
        jobs.append(job)
        processNext()
    }

    func remove(_ job: LevelingJob) {
        job.cancel()
        jobs.removeAll { $0.id == job.id }
    }

    func clearFinished() {
        jobs.removeAll { !$0.isActive }
    }

    var hasFinished: Bool { jobs.contains { !$0.isActive } }

    private func processNext() {
        guard !isProcessing, let job = jobs.first(where: { $0.state == .waiting }) else { return }
        isProcessing = true
        Task { await run(job); isProcessing = false; processNext() }
    }

    private func run(_ job: LevelingJob) async {
        job.state = .running
        job.startedAt = Date()
        var scopes: [URL] = []
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Leveling audio")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        if job.sourceURL.startAccessingSecurityScopedResource() { scopes.append(job.sourceURL) }
        do {
            guard let destination = await resolveDestination(for: job.sourceURL, scopes: &scopes) else {
                job.state = .cancelled
                return
            }
            job.outputURL = destination
            let parameters = settings.levelingParameters
            let ceiling = settings.truePeakCeiling
            let forceMono = settings.outputChannels == .mono
            let voiceIsolation: Double? = settings.voiceIsolation ? settings.voiceIsolationAmount : nil
            let mouthDeclick = settings.mouthDeclickParameters
            let breathControl = settings.breathControlParameters
            let musicProtection = settings.musicProtectionParameters
            var sidecar: URL?
            if settings.exportWAVWithVideo && LevelingEngine.isVideo(job.sourceURL) {
                sidecar = Self.uniqueURL(in: destination.deletingLastPathComponent(),
                                         baseName: destination.deletingPathExtension().lastPathComponent, ext: "wav")
            }
            let token = job.cancelToken
            let source = job.sourceURL
            let report = try await Task.detached(priority: .userInitiated) {
                try await LevelingEngine.process(source: source, destination: destination, parameters: parameters,
                                                 truePeakCeiling: ceiling,
                                                 forceMono: forceMono,
                                                 audioSidecar: sidecar,
                                                 voiceIsolation: voiceIsolation,
                                                 mouthDeclick: mouthDeclick,
                                                 breathControl: breathControl,
                                                 musicProtection: musicProtection,
                                                 progress: { p in
                                                     Task { @MainActor in
                                                         job.phase = p.phase
                                                         job.progress = p.fraction
                                                     }
                                                 },
                                                 isCancelled: { token.isCancelled })
            }.value
            job.report = report
            job.progress = 1
            job.finishedAt = Date()
            job.state = .finished
            if settings.revealWhenDone {
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            }
        } catch LevelerError.cancelled {
            job.state = .cancelled
        } catch {
            job.state = .failed(error.localizedDescription)
        }
    }

    // MARK: Destination

    /// Works out where the output goes, asking the user when the sandbox or settings require it.
    /// Any security scopes started along the way are appended to `scopes` for the caller to end.
    private func resolveDestination(for source: URL, scopes: inout [URL]) async -> URL? {
        let ext = LevelingEngine.outputExtension(for: source)
        let baseName = source.deletingPathExtension().lastPathComponent + " leveled"
        let sourceFolder = source.deletingLastPathComponent()

        switch settings.saveMode {
        case .askEveryTime:
            return await askForFile(named: baseName, ext: ext, in: sourceFolder)

        case .fixedFolder:
            var folder = settings.resolveFixedFolder()
            if folder == nil {
                folder = await askForFolder(startingAt: nil,
                                            message: "Choose the folder where leveled files should be saved.")
                if let folder {
                    settings.setFixedFolder(folder)
                    _ = folder.startAccessingSecurityScopedResource()
                }
            }
            guard let folder else { return nil }
            scopes.append(folder)
            return Self.uniqueURL(in: folder, baseName: baseName, ext: ext)

        case .nextToOriginal:
            if FileManager.default.isWritableFile(atPath: sourceFolder.path) {
                return Self.uniqueURL(in: sourceFolder, baseName: baseName, ext: ext)
            }
            if let granted = settings.grantedFolder(containing: sourceFolder) {
                scopes.append(granted)
                return Self.uniqueURL(in: sourceFolder, baseName: baseName, ext: ext)
            }
            // The sandbox only lets us write where the user has pointed us. Ask once per folder.
            if let folder = await askForFolder(startingAt: sourceFolder,
                                               message: "Leveler needs permission to save next to “\(source.lastPathComponent)”.\nClick Allow to save leveled files into this folder.") {
                settings.rememberGrant(for: folder)
                _ = folder.startAccessingSecurityScopedResource()
                scopes.append(folder)
                let target = sourceFolder.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path) ? sourceFolder : folder
                return Self.uniqueURL(in: target, baseName: baseName, ext: ext)
            }
            return await askForFile(named: baseName, ext: ext, in: sourceFolder)
        }
    }

    private static func uniqueURL(in folder: URL, baseName: String, ext: String) -> URL {
        var candidate = folder.appendingPathComponent(baseName).appendingPathExtension(ext)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(baseName) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return candidate
    }

    private func askForFile(named baseName: String, ext: String, in folder: URL) async -> URL? {
        let panel = NSSavePanel()
        panel.title = "Save Leveled File"
        panel.nameFieldStringValue = Self.uniqueURL(in: folder, baseName: baseName, ext: ext).lastPathComponent
        panel.directoryURL = folder
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        let response = await panel.begin()
        guard response == .OK, let url = panel.url else { return nil }
        return url
    }

    private func askForFolder(startingAt folder: URL?, message: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        panel.message = message
        panel.directoryURL = folder
        let response = await panel.begin()
        guard response == .OK, let url = panel.url else { return nil }
        return url
    }
}

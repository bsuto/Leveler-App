import Foundation
import Observation

enum SaveMode: String, CaseIterable, Identifiable {
    case nextToOriginal
    case askEveryTime
    case fixedFolder

    var id: String { rawValue }
    var title: String {
        switch self {
        case .nextToOriginal: "Next to the original"
        case .askEveryTime: "Ask every time"
        case .fixedFolder: "Always use a folder"
        }
    }
}

enum OutputChannels: String, CaseIterable, Identifiable {
    case keepOriginal
    case mono

    var id: String { rawValue }
    var title: String {
        switch self {
        case .keepOriginal: "Keep as is"
        case .mono: "Mono"
        }
    }
}

struct LoudnessPreset: Identifiable {
    let name: String
    let loudness: Double
    let ceiling: Double
    var id: String { name }

    static let all: [LoudnessPreset] = [
        .init(name: "Apple Podcasts", loudness: -16, ceiling: -1),
        .init(name: "Match Primary Tech", loudness: -15, ceiling: -1),
        .init(name: "YouTube / Spotify", loudness: -14, ceiling: -1),
        .init(name: "Broadcast (EBU R128)", loudness: -23, ceiling: -1),
    ]
}

/// User preferences, persisted in UserDefaults.
@MainActor @Observable
final class LevelerSettings {
    static let shared = LevelerSettings()

    private let defaults = UserDefaults.standard
    private enum Key {
        static let target = "targetLoudness"
        static let ceiling = "truePeakCeiling"
        static let saveMode = "saveMode"
        static let fixedFolder = "fixedFolderBookmark"
        static let folderGrants = "folderAccessBookmarks"
        static let revealWhenDone = "revealWhenDone"
        static let outputChannels = "outputChannels"
        static let exportWAVWithVideo = "exportWAVWithVideo"
        static let voiceIsolation = "voiceIsolation"
        static let voiceIsolationAmount = "voiceIsolationAmount"
        static let mouthDeclick = "mouthDeclick"
        static let mouthDeclickSensitivity = "mouthDeclickSensitivity"
        static let mouthDeclickSkew = "mouthDeclickSkew"
        static let mouthDeclickWidening = "mouthDeclickWidening"
        static let mouthDeclickClicksOnly = "mouthDeclickClicksOnly"
        static let breathControl = "breathControl"
        static let breathControlMode = "breathControlMode"
        static let breathControlGain = "breathControlGain"
        static let breathControlTarget = "breathControlTarget"
        static let breathControlSensitivity = "breathControlSensitivity"
        static let breathControlBreathsOnly = "breathControlBreathsOnly"
        static let musicProtection = "musicProtection"
        static let musicProtectionSensitivity = "musicProtectionSensitivity"
        static let musicProtectionMusicOnly = "musicProtectionMusicOnly"
    }

    var targetLoudness: Double {
        didSet { defaults.set(targetLoudness, forKey: Key.target) }
    }
    var truePeakCeiling: Double {
        didSet { defaults.set(truePeakCeiling, forKey: Key.ceiling) }
    }
    var saveMode: SaveMode {
        didSet { defaults.set(saveMode.rawValue, forKey: Key.saveMode) }
    }
    var revealWhenDone: Bool {
        didSet { defaults.set(revealWhenDone, forKey: Key.revealWhenDone) }
    }
    var outputChannels: OutputChannels {
        didSet { defaults.set(outputChannels.rawValue, forKey: Key.outputChannels) }
    }
    /// For video sources, also write the leveled audio as a WAV next to the video.
    var exportWAVWithVideo: Bool {
        didSet { defaults.set(exportWAVWithVideo, forKey: Key.exportWAVWithVideo) }
    }
    /// Run Apple's Voice Isolation effect on the audio before leveling.
    var voiceIsolation: Bool {
        didSet { defaults.set(voiceIsolation, forKey: Key.voiceIsolation) }
    }
    /// Voice Isolation strength (wet/dry mix), 0–100 percent.
    var voiceIsolationAmount: Double {
        didSet { defaults.set(voiceIsolationAmount, forKey: Key.voiceIsolationAmount) }
    }
    /// Repair mouth clicks (lip smacks, saliva ticks) before leveling.
    var mouthDeclick: Bool {
        didSet { defaults.set(mouthDeclick, forKey: Key.mouthDeclick) }
    }
    /// De-click sensitivity, 0–10.
    var mouthDeclickSensitivity: Double {
        didSet { defaults.set(mouthDeclickSensitivity, forKey: Key.mouthDeclickSensitivity) }
    }
    /// De-click frequency skew, −10 (low) … 10 (high).
    var mouthDeclickSkew: Double {
        didSet { defaults.set(mouthDeclickSkew, forKey: Key.mouthDeclickSkew) }
    }
    /// Extra milliseconds repaired around each click, 0–10.
    var mouthDeclickWidening: Double {
        didSet { defaults.set(mouthDeclickWidening, forKey: Key.mouthDeclickWidening) }
    }
    /// Audition: write only the removed clicks.
    var mouthDeclickClicksOnly: Bool {
        didSet { defaults.set(mouthDeclickClicksOnly, forKey: Key.mouthDeclickClicksOnly) }
    }
    /// Turn breaths down (the last gain stage, after the leveler).
    var breathControl: Bool {
        didSet { defaults.set(breathControl, forKey: Key.breathControl) }
    }
    var breathControlMode: BreathControlParameters.Mode {
        didSet { defaults.set(breathControlMode.rawValue, forKey: Key.breathControlMode) }
    }
    /// Fixed reduction in Gain mode, dB (negative).
    var breathControlGain: Double {
        didSet { defaults.set(breathControlGain, forKey: Key.breathControlGain) }
    }
    /// Level breaths are brought down to in Target mode, dBFS.
    var breathControlTarget: Double {
        didSet { defaults.set(breathControlTarget, forKey: Key.breathControlTarget) }
    }
    /// Breath detection sensitivity, 0–100.
    var breathControlSensitivity: Double {
        didSet { defaults.set(breathControlSensitivity, forKey: Key.breathControlSensitivity) }
    }
    /// Audition: write only the breaths.
    var breathControlBreathsOnly: Bool {
        didSet { defaults.set(breathControlBreathsOnly, forKey: Key.breathControlBreathsOnly) }
    }
    /// Keep the leveler from riding passages that are music and nothing else.
    var musicProtection: Bool {
        didSet { defaults.set(musicProtection, forKey: Key.musicProtection) }
    }
    /// Music detection sensitivity, 0–100.
    var musicProtectionSensitivity: Double {
        didSet { defaults.set(musicProtectionSensitivity, forKey: Key.musicProtectionSensitivity) }
    }
    /// Audition: write only the passages detected as music.
    var musicProtectionMusicOnly: Bool {
        didSet { defaults.set(musicProtectionMusicOnly, forKey: Key.musicProtectionMusicOnly) }
    }
    /// Security-scoped bookmark of the user's chosen output folder.
    private(set) var fixedFolderBookmark: Data? {
        didSet { defaults.set(fixedFolderBookmark, forKey: Key.fixedFolder) }
    }
    /// Folders the user has allowed us to save into, keyed by path, as security-scoped bookmarks.
    private(set) var folderGrants: [String: Data] {
        didSet { defaults.set(folderGrants, forKey: Key.folderGrants) }
    }

    private init() {
        targetLoudness = defaults.object(forKey: Key.target) as? Double ?? -16
        truePeakCeiling = defaults.object(forKey: Key.ceiling) as? Double ?? -1
        saveMode = SaveMode(rawValue: defaults.string(forKey: Key.saveMode) ?? "") ?? .nextToOriginal
        revealWhenDone = defaults.object(forKey: Key.revealWhenDone) as? Bool ?? false
        outputChannels = OutputChannels(rawValue: defaults.string(forKey: Key.outputChannels) ?? "") ?? .keepOriginal
        exportWAVWithVideo = defaults.object(forKey: Key.exportWAVWithVideo) as? Bool ?? false
        voiceIsolation = defaults.object(forKey: Key.voiceIsolation) as? Bool ?? false
        voiceIsolationAmount = defaults.object(forKey: Key.voiceIsolationAmount) as? Double ?? 100
        mouthDeclick = defaults.object(forKey: Key.mouthDeclick) as? Bool ?? false
        mouthDeclickSensitivity = defaults.object(forKey: Key.mouthDeclickSensitivity) as? Double ?? 4
        mouthDeclickSkew = defaults.object(forKey: Key.mouthDeclickSkew) as? Double ?? 0
        mouthDeclickWidening = defaults.object(forKey: Key.mouthDeclickWidening) as? Double ?? 0
        mouthDeclickClicksOnly = defaults.object(forKey: Key.mouthDeclickClicksOnly) as? Bool ?? false
        breathControl = defaults.object(forKey: Key.breathControl) as? Bool ?? false
        breathControlMode = BreathControlParameters.Mode(rawValue: defaults.string(forKey: Key.breathControlMode) ?? "") ?? .target
        breathControlGain = defaults.object(forKey: Key.breathControlGain) as? Double ?? -30
        breathControlTarget = defaults.object(forKey: Key.breathControlTarget) as? Double ?? -65
        breathControlSensitivity = defaults.object(forKey: Key.breathControlSensitivity) as? Double ?? 60
        breathControlBreathsOnly = defaults.object(forKey: Key.breathControlBreathsOnly) as? Bool ?? false
        musicProtection = defaults.object(forKey: Key.musicProtection) as? Bool ?? false
        musicProtectionSensitivity = defaults.object(forKey: Key.musicProtectionSensitivity) as? Double ?? 50
        musicProtectionMusicOnly = defaults.object(forKey: Key.musicProtectionMusicOnly) as? Bool ?? false
        fixedFolderBookmark = defaults.data(forKey: Key.fixedFolder)
        folderGrants = defaults.dictionary(forKey: Key.folderGrants) as? [String: Data] ?? [:]
    }

    var levelingParameters: LevelingParameters {
        var p = LevelingParameters()
        p.targetLoudness = targetLoudness
        return p
    }

    /// De-click settings for the engine, or nil when the de-clicker is off.
    var mouthDeclickParameters: MouthDeclickParameters? {
        guard mouthDeclick else { return nil }
        return MouthDeclickParameters(sensitivity: mouthDeclickSensitivity, frequencySkew: mouthDeclickSkew,
                                      clickWidening: mouthDeclickWidening, outputClicksOnly: mouthDeclickClicksOnly)
    }

    /// Breath control settings for the engine, or nil when it is off.
    var breathControlParameters: BreathControlParameters? {
        guard breathControl else { return nil }
        return BreathControlParameters(mode: breathControlMode, gain: breathControlGain, targetLevel: breathControlTarget,
                                       sensitivity: breathControlSensitivity, outputBreathsOnly: breathControlBreathsOnly)
    }

    /// Music protection settings for the engine, or nil when it is off.
    var musicProtectionParameters: MusicProtectionParameters? {
        guard musicProtection else { return nil }
        return MusicProtectionParameters(sensitivity: musicProtectionSensitivity, outputMusicOnly: musicProtectionMusicOnly)
    }

    // MARK: Folder bookmarks

    func setFixedFolder(_ url: URL) {
        fixedFolderBookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// The fixed folder, if its bookmark still resolves. The caller owns the security scope.
    func resolveFixedFolder() -> URL? {
        guard let data = fixedFolderBookmark else { return nil }
        return Self.resolve(bookmark: data)
    }

    var fixedFolderDisplayPath: String? {
        guard let data = fixedFolderBookmark,
              let url = Self.resolve(bookmark: data, startAccessing: false) else { return nil }
        return url.path(percentEncoded: false)
    }

    func rememberGrant(for folder: URL) {
        guard let data = try? folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
        folderGrants[folder.standardizedFileURL.path] = data
    }

    /// A previously granted folder that contains `folder`, with its security scope started.
    func grantedFolder(containing folder: URL) -> URL? {
        let path = folder.standardizedFileURL.path
        let candidates = folderGrants.keys.filter { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
            .sorted { $0.count > $1.count }
        for key in candidates {
            if let data = folderGrants[key], let url = Self.resolve(bookmark: data) { return url }
            folderGrants[key] = nil
        }
        return nil
    }

    func forgetAllGrants() { folderGrants = [:] }

    private static func resolve(bookmark: Data, startAccessing: Bool = true) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if startAccessing {
            guard url.startAccessingSecurityScopedResource() else { return nil }
        }
        return url
    }
}

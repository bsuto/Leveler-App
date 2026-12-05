import SwiftUI

struct SettingsView: View {
    @Bindable private var settings = LevelerSettings.shared
    @Environment(AppUpdater.self) private var updater

    var body: some View {
        Form {
            Section("Loudness") {
                LabeledContent("Target") {
                    HStack {
                        Slider(value: $settings.targetLoudness, in: -24 ... -10, step: 0.5)
                        Text(String(format: "%.1f LUFS", settings.targetLoudness))
                            .monospacedDigit()
                            .frame(width: 84, alignment: .trailing)
                    }
                }
                LabeledContent("True-peak ceiling") {
                    HStack {
                        Slider(value: $settings.truePeakCeiling, in: -3 ... -0.5, step: 0.5)
                        Text(String(format: "%.1f dBTP", settings.truePeakCeiling))
                            .monospacedDigit()
                            .frame(width: 84, alignment: .trailing)
                    }
                }
                LabeledContent("Presets") {
                    HStack {
                        ForEach(LoudnessPreset.all) { preset in
                            Button(preset.name) {
                                settings.targetLoudness = preset.loudness
                                settings.truePeakCeiling = preset.ceiling
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Text("Leveling is a slow, look-ahead gain ride that keeps speech at a steady level without pumping noise in pauses, followed by a true-peak limiter. Nothing else is changed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Audio") {
                Picker("Channels", selection: $settings.outputChannels) {
                    ForEach(OutputChannels.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                Text(settings.outputChannels == .mono
                     ? "Audio is mixed down to a single channel before leveling."
                     : "Stereo stays stereo and mono stays mono. Multiple audio tracks are mixed together.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Voice Isolation", isOn: $settings.voiceIsolation)
                if settings.voiceIsolation {
                    LabeledContent("Strength") {
                        HStack {
                            Slider(value: $settings.voiceIsolationAmount, in: 0 ... 100, step: 5)
                            Text(String(format: "%.0f%%", settings.voiceIsolationAmount))
                                .monospacedDigit()
                                .frame(width: 84, alignment: .trailing)
                        }
                    }
                    Text("Uses Apple's Voice Isolation to reduce background noise and room sound before leveling. 100% removes the most; lower values keep more of the room. Processing takes longer with it on.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Also save a WAV of the leveled audio for video files", isOn: $settings.exportWAVWithVideo)
                if settings.exportWAVWithVideo {
                    Text("A 24-bit WAV with the same name is written next to the leveled video.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Mouth De-click") {
                Toggle("Remove mouth clicks", isOn: $settings.mouthDeclick)
                if settings.mouthDeclick {
                    SettingSlider(title: "Sensitivity", value: $settings.mouthDeclickSensitivity, range: 0 ... 10, step: 0.1,
                                  format: { String(format: "%.1f", $0) })
                    SettingSlider(title: "Frequency skew", value: $settings.mouthDeclickSkew, range: -10 ... 10, step: 0.5,
                                  format: { String(format: "%.1f", $0) }, minLabel: "LF", maxLabel: "HF")
                    SettingSlider(title: "Click widening", value: $settings.mouthDeclickWidening, range: 0 ... 10, step: 0.5,
                                  format: { String(format: "%.1f ms", $0) })
                    Toggle("Output clicks only", isOn: $settings.mouthDeclickClicksOnly)
                    if settings.mouthDeclickClicksOnly {
                        Text("Only the removed clicks are saved, without leveling, so you can hear what the de-clicker takes out.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text("Finds short, low-level clicks from the lips and tongue and repairs them before leveling, leaving the speech underneath intact. Higher sensitivity catches fainter clicks but may start to soften consonants; 4 suits most close-miked speech. Frequency skew moves the detection toward low or high frequencies, and widening repairs a little more around each click.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Breath Control") {
                Toggle("Reduce breaths", isOn: $settings.breathControl)
                if settings.breathControl {
                    Picker("Mode", selection: $settings.breathControlMode) {
                        Text("Gain").tag(BreathControlParameters.Mode.gain)
                        Text("Target").tag(BreathControlParameters.Mode.target)
                    }
                    .pickerStyle(.segmented)
                    if settings.breathControlMode == .target {
                        SettingSlider(title: "Target level", value: $settings.breathControlTarget, range: -90 ... -30, step: 0.5,
                                      format: { String(format: "%.1f dBFS", $0) })
                    } else {
                        SettingSlider(title: "Gain", value: $settings.breathControlGain, range: -60 ... 0, step: 0.5,
                                      format: { String(format: "%.1f dB", $0) })
                    }
                    SettingSlider(title: "Sensitivity", value: $settings.breathControlSensitivity, range: 0 ... 100, step: 1,
                                  format: { String(format: "%.0f", $0) })
                    Toggle("Output breaths only", isOn: $settings.breathControlBreathsOnly)
                    if settings.breathControlBreathsOnly && !settings.mouthDeclickClicksOnly {
                        Text("Only the breaths are saved, without leveling, so you can hear what breath control finds.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text(settings.breathControlMode == .target
                         ? "Finds breaths between words and, after leveling, brings each one down to the target level, never below the room tone. The target is the level a breath has in the finished file. Higher sensitivity catches softer breaths but may touch quiet consonants."
                         : "Finds breaths between words and, after leveling, turns each one down by the same amount, never below the room tone. Higher sensitivity catches softer breaths but may touch quiet consonants.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Music Protection") {
                Toggle("Protect music", isOn: $settings.musicProtection)
                if settings.musicProtection {
                    SettingSlider(title: "Sensitivity", value: $settings.musicProtectionSensitivity, range: 0 ... 100, step: 1,
                                  format: { String(format: "%.0f", $0) })
                    Toggle("Output music only", isOn: $settings.musicProtectionMusicOnly)
                    if settings.musicProtectionMusicOnly
                        && !(settings.mouthDeclick && settings.mouthDeclickClicksOnly)
                        && !(settings.breathControl && settings.breathControlBreathsOnly) {
                        Text("Only the passages detected as music are saved, without leveling, so you can hear what is being protected.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text("Finds passages that are music and nothing else, such as intros, outros and stingers, and gives each one a steady level so fades in and out keep their shape. Speech over music is still leveled. Higher sensitivity protects quieter or less clear music but may protect some speech. Analysis takes a little longer with it on.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Save Location") {
                Picker("Save leveled files", selection: $settings.saveMode) {
                    ForEach(SaveMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)

                if settings.saveMode == .fixedFolder {
                    LabeledContent("Folder") {
                        HStack {
                            Text(settings.fixedFolderDisplayPath ?? "Not chosen")
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(settings.fixedFolderDisplayPath == nil ? .secondary : .primary)
                            Button("Choose…") { chooseFolder() }
                        }
                    }
                }
                Toggle("Show in Finder when finished", isOn: $settings.revealWhenDone)
            }

            WatchedFoldersSettings()

            Section("Updates") {
                @Bindable var updater = updater
                Toggle("Automatically check for updates", isOn: $updater.automaticallyChecksForUpdates)
                LabeledContent("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))") {
                    Button("Check for Updates…") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, maxWidth: 520, minHeight: 320, maxHeight: .infinity)
        .background(SettingsWindowSizer())
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder where leveled files should be saved."
        if panel.runModal() == .OK, let url = panel.url {
            settings.setFixedFolder(url)
        }
    }
}

#if os(macOS)
/// Sizes the Settings window to its content and lets the user change its height.
///
/// SwiftUI's `Settings` scene creates a window without the resizable style bit, and the natural
/// height of the grouped form (with Mouth De-click and Breath Control expanded) is taller than
/// most displays. This view sits behind the form, finds the window and its scroll view, and:
/// - adds `.resizable` so the window can be dragged taller or shorter (width stays fixed through
///   the form's frame, which SwiftUI applies as the window's min and max content width);
/// - sets the window height to the form's content height, clamped to the screen, whenever the
///   content height changes (a section turning on or off), so the window always fits the settings
///   and the form scrolls when the window is shorter than they are.
private struct SettingsWindowSizer: NSViewRepresentable {
    func makeNSView(context: Context) -> SizerView { SizerView() }
    func updateNSView(_ view: SizerView, context: Context) {}

    final class SizerView: NSView {
        private var observation: NSObjectProtocol?
        private var appliedHeight: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.styleMask.insert(.resizable)
            window.contentMinSize.height = 320
            window.contentMaxSize.height = .greatestFiniteMagnitude
            observe()
            fit()
        }

        override func layout() {
            super.layout()
            if observation == nil { observe() }
            fit()
        }

        private func scrollView() -> NSScrollView? {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for sub in view.subviews { if let found = find(sub) { return found } }
                return nil
            }
            return window?.contentView.flatMap(find)
        }

        private func observe() {
            guard observation == nil, let document = scrollView()?.documentView else { return }
            document.postsFrameChangedNotifications = true
            observation = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: document, queue: .main) { [weak self] _ in
                self?.fit()
            }
        }

        private func fit() {
            guard let window, let scroll = scrollView(), let document = scroll.documentView else { return }
            let content = document.frame.height + scroll.contentInsets.top + scroll.contentInsets.bottom
            guard content > 0, abs(content - appliedHeight) > 0.5 else { return }
            appliedHeight = content
            let screen = (window.screen ?? NSScreen.main)?.visibleFrame
            let chrome = window.frame.height - window.contentLayoutRect.height
            let maxContent = screen.map { $0.height - chrome - 24 } ?? content
            let height = max(window.contentMinSize.height, min(content, maxContent))
            var frame = window.frame
            let top = frame.maxY
            frame.size.height = height + chrome
            frame.origin.y = top - frame.height
            if let screen, frame.minY < screen.minY { frame.origin.y = screen.minY }
            window.setFrame(frame, display: true, animate: window.isVisible)
        }

        deinit { if let observation { NotificationCenter.default.removeObserver(observation) } }
    }
}
#endif

/// A labelled slider with a value readout: a form row on Mac, a stacked row on iPhone and iPad.
private struct SettingSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: (Double) -> String
    var minLabel: String? = nil
    var maxLabel: String? = nil

    var body: some View {
        #if os(macOS)
        LabeledContent(title) {
            HStack {
                slider
                Text(format(value))
                    .monospacedDigit()
                    .frame(width: 84, alignment: .trailing)
            }
        }
        #else
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value)).monospacedDigit().foregroundStyle(.secondary)
            }
            slider
        }
        #endif
    }

    private var slider: some View {
        HStack {
            if let minLabel { Text(minLabel).font(.caption).foregroundStyle(.secondary) }
            Slider(value: $value, in: range, step: step)
            if let maxLabel { Text(maxLabel).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

#Preview {
    SettingsView().environment(AppUpdater())
}

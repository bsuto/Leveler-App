import SwiftUI

@main
struct LevelerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    private let queue = JobQueue.shared
    @State private var updater = AppUpdater()

    var body: some Scene {
        Window("Leveler", id: "main") {
            ContentView()
                .environment(queue)
                .environment(updater)
                .frame(minWidth: 460, minHeight: 360)
                .task { showSettingsIfRequested() }
        }
        .defaultSize(width: 520, height: 440)
        // When the app is launched by opening files, AppKit skips the default window; make sure
        // the window is up whenever something lands in the queue.
        .onChange(of: queue.jobs.count) { _, count in
            if count > 0, queue.jobs.last?.isFromWatchedFolder == false { openWindow(id: "main") }
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open…") { openFiles() }
                    .keyboardShortcut("o")
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { openWindow(id: "settings") }
                    .keyboardShortcut(",")
            }
        }

        // A plain window rather than a `Settings` scene: SwiftUI creates Settings windows without
        // the resizable style bit (and puts it back if it is added), and with every section
        // expanded the settings form is taller than most displays. SettingsView fixes the width,
        // sizes the window to its content and lets the height be dragged.
        Window("Leveler Settings", id: "settings") {
            SettingsView()
                .environment(updater)
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
    }

    /// Debug builds only: `Leveler --show-settings` opens the Settings window on launch, which is
    /// how the Mac screenshots are staged.
    private func showSettingsIfRequested() {
        #if DEBUG
        if CommandLine.arguments.contains("--show-settings") { openWindow(id: "settings") }
        #endif
    }

    private func openFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = JobQueue.acceptedTypes
        panel.message = "Choose video or audio files to level."
        if panel.runModal() == .OK {
            queue.add(panel.urls)
        }
    }
}

/// Receives files opened from the Finder, the Dock icon, or `open -a Leveler file`.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        launchedAtLogin = LoginItem.launchEventIsLoginItem
        Notifier.install()
        FolderWatcher.shared.configure(accepts: WatchProcessor.accepts, process: WatchProcessor.level)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if LoginItem.launchEventIsLoginItem { launchedAtLogin = true }
        if launchedAtLogin {
            // Started by the system at login to watch folders: stay out of the way.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }.forEach { $0.close() }
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        JobQueue.shared.add(urls)
    }

    /// Quit with the last window unless something is still being leveled or a folder is being watched.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !JobQueue.shared.jobs.contains { $0.isActive } && !FolderWatcher.shared.isWatching
    }
}

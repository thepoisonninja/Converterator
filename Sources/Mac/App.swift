// Converterator — App entry point, app delegate (Dock, Open With, Finder service) and menu commands.
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import UserNotifications
import CryptoKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Notifier.connect()
        // "Convert with Converterator" in Finder's right-click menu (declared as NSServices in Info.plist).
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        // Fetch newer Redump DATs in the background (at most once a day; can be turned off in Settings).
        MainActor.assumeIsolated {
            RedumpDB.shared.updateFromWeb()
            WatchFolder.shared.restart()
        }
        // Check for a newer version (quietly: only says something if there is one), once the window is up.
        if UpdateChecker.checkAtLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                MainActor.assumeIsolated { UpdateChecker.shared.check(quietly: true) }
            }
        }
    }

    /// The Finder service: adds the selected files and folders, and starts converting if that's turned on.
    @objc func convertFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        MainActor.assumeIsolated {
            let c = Converter.shared
            c.add(urls)
            NSApp.activate(ignoringOtherApps: true)
            if c.startFromFinder && !c.isRunning && c.toolsReady && c.hasQueued { c.start() }
        }
    }

    /// Files dropped on the Dock icon or opened with "Open With → Converterator".
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { Converter.shared.add(urls) }
    }
}

@main
struct ConverteratorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject private var c = Converter.shared
    @AppStorage("menuBarProgress") private var menuBarProgress = true
    var body: some Scene {
        Window("Converterator", id: "main") { ContentView() }
            .defaultSize(width: 640, height: 520)
            .commands { AppCommands() }
        Window("Library", id: "library") { LibraryWindow() }
            .defaultSize(width: 940, height: 660)
        Settings { SettingsView() }
        // Progress in the menu bar while converting (can be turned off in Settings).
        MenuBarExtra(isInserted: Binding(get: { menuBarProgress && (c.isRunning || c.isPaused) }, set: { _ in })) {
            MenuBarProgress()
        } label: {
            Image(systemName: c.isPaused ? "pause.circle" : "opticaldisc")
            Text(c.isPaused ? "Paused" : "\(Int(c.batchProgress * 100))%")
        }
    }
}

/// Menu bar items and their keyboard shortcuts.
struct AppCommands: Commands {
    @ObservedObject private var c = Converter.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { UpdateChecker.shared.check() }
        }
        CommandGroup(replacing: .newItem) {
            Button("Add Files…") { NotificationCenter.default.post(name: .addFiles, object: nil) }
                .keyboardShortcut("o")
                .disabled(c.isRunning)
            Divider()
            Button("Library…") { openWindow.library(LibraryNav.shared.page ?? .overview) }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Button("Library Report…") { openWindow.library(.overview) }
            Button("Check Against Redump…") { openWindow.library(.redump) }
            Button("Check for Damaged Files…") { openWindow.library(.damage) }
            Button("Clean Up Originals…") { openWindow.library(.cleanup) }
            Button("Download Artwork…") { openWindow.library(.artwork) }
        }
        CommandMenu("Convert") {
            Button(c.isPaused ? "Resume" : "Convert") { NotificationCenter.default.post(name: .startConverting, object: nil) }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(c.isRunning || !c.toolsReady || !c.hasQueued)
            Button("Pause After This File") { c.pause() }
                .keyboardShortcut("p")
                .disabled(!c.isRunning)
            Button("Stop Converting…") { NotificationCenter.default.post(name: .stopConverting, object: nil) }
                .keyboardShortcut(".")
                .disabled(!c.isRunning && !c.isPaused)
            Divider()
            Button("Clear Finished") { c.clearFinished() }
                .keyboardShortcut("k")
                .disabled(c.isRunning || c.jobs.isEmpty)
            Button("Retry Failed") { c.retryFailed() }
                .keyboardShortcut("r")
                .disabled(c.isRunning || !c.jobs.contains { $0.state == .failed })
            Button("Clear All") { c.clearAll() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(c.isRunning || c.jobs.isEmpty)
        }
        CommandGroup(replacing: .help) {
            Button("Converterator Help") {
                NSWorkspace.shared.open(URL(string: "https://github.com/\(UpdateChecker.repo)#readme")!)
            }
            Button("Welcome to Converterator") {
                openWindow(id: "main")
                NotificationCenter.default.post(name: .showWelcome, object: nil)
            }
            Divider()
            Button("Copy Diagnostic Info") { Diagnostics.copy() }
            Button("Report a Bug…") { Diagnostics.reportBug() }
            Button("Suggest a Feature…") {
                NSWorkspace.shared.open(URL(string: "https://github.com/\(UpdateChecker.repo)/issues/new?template=feature_request.yml")!)
            }
        }
        CommandGroup(after: .toolbar) {
            Button("Show or Hide Log") { NotificationCenter.default.post(name: .toggleLog, object: nil) }
                .keyboardShortcut("l")
        }
    }
}

/// The menu bar item's menu while converting: where the batch is, and Pause, Resume or Stop.
struct MenuBarProgress: View {
    @ObservedObject private var c = Converter.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let total = c.batchJobs.count, finished = c.batchDoneCount + c.batchFailedCount
        if c.isRunning {
            Text("Converting \(min(finished + 1, total)) of \(total) · \(Int(c.batchProgress * 100))%")
            if let current = c.jobs.first(where: { $0.state == .working }) { Text(current.url.lastPathComponent) }
            if let left = c.batchTimeRemaining(now: Date()) { Text(Converter.describeRemaining(left)) }
        } else if c.isPaused {
            Text("Paused · \(finished) of \(total) done")
        }
        Divider()
        Button("Show Converterator") { NSApp.activate(ignoringOtherApps: true); openWindow(id: "main") }
        if c.isRunning {
            Button("Pause After This File") { c.pause() }
        } else if c.isPaused {
            Button("Resume") { c.start() }
        }
        Button("Stop Converting…") {
            NSApp.activate(ignoringOtherApps: true); openWindow(id: "main")
            NotificationCenter.default.post(name: .stopConverting, object: nil)
        }
    }
}

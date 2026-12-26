import SwiftUI
import AppKit

@main
struct CastLightApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var deviceManager = CaptureDeviceManager()
    @StateObject private var settings = AppSettings.shared

    var body: some Scene {
        Window("CastLight", id: "lobby") {
            LobbyView()
                .environmentObject(deviceManager)
                .environmentObject(settings)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .commands {
            CastLightCommands(settings: settings, deviceManager: deviceManager)
        }

        WindowGroup("CastLight Display", id: "viewer", for: ViewerLaunchTarget.self) { $target in
            if let target {
                ViewerContainer(target: target)
                    .environmentObject(deviceManager)
                    .environmentObject(settings)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 720)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView()
                .environmentObject(deviceManager)
                .environmentObject(settings)
                .preferredColorScheme(.dark)
        }
    }
}

/// Menu bar commands. The Playback menu works on the viewer in the key window; its shortcuts are the ones the old
/// viewer toolbar had, so they keep working while the on-screen controls are hidden.
struct CastLightCommands: Commands {
    @ObservedObject var settings: AppSettings
    let deviceManager: CaptureDeviceManager
    @FocusedValue(\.viewer) private var viewer
    @Environment(\.openWindow) private var openWindow

    private var frameGenBinding: Binding<Bool> {
        Binding(get: { settings.frameGenMode != .off }, set: { settings.frameGenMode = $0 ? .autoSmart : .off })
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Show Home Window") { openWindow(id: "lobby") }
                .keyboardShortcut("0", modifiers: [.command, .shift])
            Divider()
            Button("Open Recording…") { PlaybackActions.openRecording(settings: settings, openWindow: openWindow) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            if let last = PlaybackActions.lastRecording(settings) {
                Button("Play \(last.lastPathComponent)") { PlaybackActions.playFile(last, openWindow: openWindow) }
            }
            Menu("Test Pattern") {
                ForEach(SimulatorProfile.allCases) { profile in
                    Button(profile.label) { PlaybackActions.playTestPattern(profile, settings: settings, openWindow: openWindow) }
                }
            }
            Divider()
            Button("Look for Capture Cards Again") { deviceManager.refresh() }
            Button("Show Recordings in Finder") { NSWorkspace.shared.open(MediaRecorder.recordingsDir) }
            Button("Show Session Logs in Finder") { NSWorkspace.shared.open(DiagnosticsRecorder.sessionsRootURL) }
            Button("Reveal App Log in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Log.shared.logFileURL]) }
        }

        CommandMenu("Playback") {
            ForEach(Array(PlayMode.allCases.enumerated()), id: \.element) { index, mode in
                Toggle(mode.title, isOn: Binding(get: { settings.playMode == mode }, set: { if $0 { settings.apply(mode) } }))
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
            Toggle("Frame Generation", isOn: frameGenBinding)
                .keyboardShortcut("g", modifiers: .command)
            Divider()
            Toggle("Compare Before and After", isOn: $settings.splitScreenEnabled)
                .keyboardShortcut("\\", modifiers: .command)
            Toggle("Show Stats", isOn: $settings.showStats)
                .keyboardShortcut("i", modifiers: .command)
            Button("Picture, Motion and Sound…") { viewer?.ui.togglePanel() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(viewer == nil)
            Divider()
            Toggle("Mute", isOn: $settings.audioMuted)
                .keyboardShortcut("m", modifiers: .command)
                .disabled(viewer == nil)
            Divider()
            Button("Take Screenshot") { viewer?.session.takeScreenshot() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(viewer == nil)
            Button("Save Before/After Pair") { viewer?.session.captureReferenceSnapshotNow() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(viewer == nil)
            Button("Start or Stop Recording") { viewer?.session.toggleRecording() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(viewer == nil)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        log("App", "CastLight started (log: \(Log.shared.logFileURL.path))")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

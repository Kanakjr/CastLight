import SwiftUI
import AppKit

/// What a viewer window shows. Its identity is the source (capture card, file or simulator profile), not the launch:
/// SwiftUI's `openWindow(value:)` brings an existing window with an equal value to the front instead of opening a
/// second one, so clicking "Launch" twice (or two clicks racing) focuses the one viewer.
struct ViewerLaunchTarget: Hashable, Codable, Identifiable {
    let id: String
    let kind: SourceKind
    let title: String
    let deviceID: String?
    let videoFilePath: String?
    let simulatorProfile: SimulatorProfile?

    init(kind: SourceKind, title: String, deviceID: String? = nil, videoFilePath: String? = nil, simulatorProfile: SimulatorProfile? = nil) {
        self.id = Self.sourceKey(kind: kind, deviceID: deviceID, videoFilePath: videoFilePath, simulatorProfile: simulatorProfile)
        self.kind = kind
        self.title = title
        self.deviceID = deviceID
        self.videoFilePath = videoFilePath
        self.simulatorProfile = simulatorProfile
    }

    static func sourceKey(kind: SourceKind, deviceID: String?, videoFilePath: String?, simulatorProfile: SimulatorProfile?) -> String {
        switch kind {
        case .uvcCard: return "uvc:" + (deviceID ?? "")
        case .videoFile: return "file:" + (videoFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? "")
        case .simulator: return "sim:" + (simulatorProfile?.rawValue ?? "")
        }
    }

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Second line of defence against duplicate viewers: one live viewer per source. A capture card can only feed one
/// session anyway; a second window on it would fight the first for the device.
@MainActor
enum ViewerRegistry {
    private static var open: Set<String> = []

    /// True if the caller now owns the source; false if another viewer already shows it.
    static func claim(_ id: String) -> Bool { open.insert(id).inserted }
    static func release(_ id: String) { open.remove(id) }
    static func isOpen(_ id: String) -> Bool { open.contains(id) }
}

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

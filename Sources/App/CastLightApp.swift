import SwiftUI
import AppKit

struct ViewerLaunchTarget: Hashable, Codable, Identifiable {
    let id: UUID
    let kind: SourceKind
    let title: String
    let deviceID: String?
    let videoFilePath: String?
    let simulatorProfile: SimulatorProfile?

    init(kind: SourceKind, title: String, deviceID: String? = nil, videoFilePath: String? = nil, simulatorProfile: SimulatorProfile? = nil) {
        self.id = UUID()
        self.kind = kind
        self.title = title
        self.deviceID = deviceID
        self.videoFilePath = videoFilePath
        self.simulatorProfile = simulatorProfile
    }
}

@main
struct CastLightApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var deviceManager = CaptureDeviceManager()
    @StateObject private var settings = AppSettings.shared

    var body: some Scene {
        WindowGroup("CastLight", id: "lobby") {
            LobbyView()
                .environmentObject(deviceManager)
                .environmentObject(settings)
                .frame(minWidth: 880, minHeight: 580)
                .preferredColorScheme(.dark)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Reveal Log in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Log.shared.logFileURL])
                }
            }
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

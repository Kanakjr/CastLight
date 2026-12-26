import SwiftUI
import UIKit

@main
struct CastLightPadApp: App {
    @StateObject private var model = PadModel()
    @StateObject private var settings = AppSettings.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.monitor)
                .environmentObject(settings)
                .preferredColorScheme(.dark)
                .tint(CastTheme.accent)
        }
        .onChange(of: scenePhase) { _, phase in model.scenePhaseChanged(phase) }
        .commands { PadCommands(model: model, settings: settings) }
    }
}

struct RootView: View {
    @EnvironmentObject var model: PadModel

    var body: some View {
        ZStack {
            CastTheme.windowBg.ignoresSafeArea()
            if let session = model.session {
                PadViewer(session: session)
                    .id(ObjectIdentifier(session))
                    .transition(.opacity)
            } else {
                PadHome()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: model.session.map(ObjectIdentifier.init))
        .statusBarHidden(model.session != nil)
        .persistentSystemOverlays(model.session != nil ? .hidden : .automatic)
    }
}

/// The same shortcuts as the Mac app, for a keyboard attached to the iPad.
struct PadCommands: Commands {
    @ObservedObject var model: PadModel
    @ObservedObject var settings: AppSettings

    var body: some Commands {
        CommandMenu("Playback") {
            ForEach(Array(PlayMode.allCases.enumerated()), id: \.element) { index, mode in
                Button(mode.title) { settings.apply(mode) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
            Divider()
            Button(settings.splitScreenEnabled ? "Stop Comparing" : "Compare Before and After") { settings.splitScreenEnabled.toggle() }
                .keyboardShortcut("\\", modifiers: .command)
            Button(settings.showStats ? "Hide Stats" : "Show Stats") { settings.showStats.toggle() }
                .keyboardShortcut("i", modifiers: .command)
            Button(settings.audioMuted ? "Unmute" : "Mute") { settings.audioMuted.toggle() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Divider()
            Button("Take Screenshot") { model.session?.takeScreenshot() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model.session == nil)
            Button("Start or Stop Recording") { model.session?.toggleRecording() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.session == nil)
            Button("Close") { model.close() }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(model.session == nil)
        }
    }
}

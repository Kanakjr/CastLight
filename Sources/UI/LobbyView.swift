import SwiftUI
import UniformTypeIdentifiers
import AppKit

/// The home window: which capture card is connected, one Play button, and how the game should feel.
/// Capture formats, picture tuning and the test sources live in Settings (⌘,) and the File menu.
struct LobbyView: View {
    @EnvironmentObject var deviceManager: CaptureDeviceManager
    @EnvironmentObject var settings: AppSettings
    @Environment(\.openWindow) private var openWindow

    /// Capture cards and other external video devices; built-in and Continuity cameras aren't offered on the home screen.
    private var captureCards: [CaptureVideoDeviceInfo] { deviceManager.videoDevices.filter(\.isExternal) }

    private var selectedCard: CaptureVideoDeviceInfo? {
        captureCards.first { $0.id == settings.selectedVideoDeviceID } ?? captureCards.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            header
            deviceCard
            modePicker
            footer
        }
        .padding(.horizontal, 28)
        .padding(.top, 34)
        .padding(.bottom, 24)
        .frame(width: 620)
        .background(CastTheme.windowBg)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 14) {
            AppIconImage(size: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text("CastLight")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text("Play your console on this Mac")
                    .foregroundStyle(CastTheme.secondaryText)
            }
            Spacer()
            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.system(size: 16))
            }
            .buttonStyle(.borderless)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
    }

    // MARK: Capture card

    @ViewBuilder
    private var deviceCard: some View {
        if let card = selectedCard {
            HStack(spacing: 16) {
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(CastTheme.accent)
                    .frame(width: 52, height: 52)
                    .background(CastTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 4) {
                    deviceName(card)
                    HStack(spacing: 6) {
                        Circle().fill(CastTheme.accent).frame(width: 7, height: 7)
                        Text(formatSummary)
                            .font(.callout)
                            .foregroundStyle(CastTheme.accent)
                    }
                }
                Spacer()
                Button {
                    openWindow(id: "viewer", value: ViewerLaunchTarget(kind: .uvcCard, title: card.name, deviceID: card.id))
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .buttonStyle(CastPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .help("Play (Return)")
            }
            .padding(18)
            .castCard()
        } else {
            HStack(spacing: 16) {
                Image(systemName: "cable.connector.horizontal")
                    .font(.system(size: 24))
                    .foregroundStyle(CastTheme.secondaryText)
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Connect your capture card")
                        .font(.headline)
                    Text("Plug the HDMI capture card into a USB 3 port and turn on your console. It shows up here on its own.")
                        .font(.callout)
                        .foregroundStyle(CastTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Check again") { deviceManager.refresh() }
            }
            .padding(18)
            .castCard()
        }
    }

    @ViewBuilder
    private func deviceName(_ card: CaptureVideoDeviceInfo) -> some View {
        if captureCards.count > 1 {
            Menu {
                ForEach(captureCards) { dev in
                    Button(dev.name) { select(dev) }
                }
            } label: {
                Text(card.name).font(.headline)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        } else {
            Text(card.name).font(.headline)
        }
    }

    private func select(_ dev: CaptureVideoDeviceInfo) {
        settings.selectedVideoDeviceID = dev.id
        if let audio = deviceManager.matchAudioDevice(for: dev) { settings.selectedAudioDeviceID = audio.id }
    }

    /// "1080p · 60 fps · sound on": what Play will ask the card for (changed in Settings → Capture).
    private var formatSummary: String {
        let fps = settings.preferredFPS.truncatingRemainder(dividingBy: 1) == 0
            ? "\(Int(settings.preferredFPS))" : String(format: "%.2f", settings.preferredFPS)
        return "\(settings.preferredHeight)p · \(fps) fps · " + (settings.audioEnabled ? "sound on" : "sound off")
    }

    // MARK: Modes

    private var modePicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("How should it feel?")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(CastTheme.secondaryText)
            HStack(spacing: 10) {
                ForEach(PlayMode.allCases) { mode in
                    modeCard(mode)
                }
            }
            Group {
                if let mode = settings.playMode {
                    Text(mode.detail)
                } else {
                    Text("You've changed the motion settings by hand. Pick a mode to go back to it.")
                }
            }
            .font(.callout)
            .foregroundStyle(CastTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 36, alignment: .topLeading)
        }
    }

    private func modeCard(_ mode: PlayMode) -> some View {
        let selected = settings.playMode == mode
        return Button {
            settings.apply(mode)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: mode.symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(selected ? CastTheme.accent : CastTheme.secondaryText)
                    .frame(height: 20, alignment: .leading)
                Text(mode.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Text(mode.tagline)
                    .font(.caption)
                    .foregroundStyle(CastTheme.secondaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 82, alignment: .topLeading)
            .padding(12)
            .background(selected ? CastTheme.accent.opacity(0.13) : CastTheme.cardBg, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? CastTheme.accent : CastTheme.cardStroke, lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(mode.title): \(mode.tagline)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if let last = PlaybackActions.lastRecording(settings) {
                Menu {
                    Button("Play \(last.lastPathComponent)") { PlaybackActions.playFile(last, openWindow: openWindow) }
                } label: {
                    Label("Play a recording…", systemImage: "film")
                } primaryAction: {
                    PlaybackActions.openRecording(settings: settings, openWindow: openWindow)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } else {
                Button {
                    PlaybackActions.openRecording(settings: settings, openWindow: openWindow)
                } label: {
                    Label("Play a recording…", systemImage: "film")
                }
                .buttonStyle(.borderless)
            }
            Spacer()
            Text("Return to play · ⌘, for settings")
                .font(.caption)
                .foregroundStyle(CastTheme.secondaryText)
        }
    }
}

/// Actions shared by the home window and the menu bar.
@MainActor
enum PlaybackActions {
    static func openRecording(settings: AppSettings, openWindow: OpenWindowAction) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie]
        panel.canChooseDirectories = false
        panel.message = "Choose a gameplay recording to play through CastLight"
        if !settings.lastVideoFilePath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: settings.lastVideoFilePath).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.lastVideoFilePath = url.path
        playFile(url, openWindow: openWindow)
    }

    /// The recording played last, if it's still there.
    static func lastRecording(_ settings: AppSettings) -> URL? {
        guard !settings.lastVideoFilePath.isEmpty, FileManager.default.fileExists(atPath: settings.lastVideoFilePath) else { return nil }
        return URL(fileURLWithPath: settings.lastVideoFilePath)
    }

    static func playFile(_ url: URL, openWindow: OpenWindowAction) {
        openWindow(id: "viewer", value: ViewerLaunchTarget(kind: .videoFile, title: url.lastPathComponent, videoFilePath: url.path))
    }

    static func playTestPattern(_ profile: SimulatorProfile, settings: AppSettings, openWindow: OpenWindowAction) {
        settings.simulatorProfile = profile
        openWindow(id: "viewer", value: ViewerLaunchTarget(kind: .simulator, title: profile.label, simulatorProfile: profile))
    }
}

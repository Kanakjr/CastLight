import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct LobbyView: View {
    @EnvironmentObject var deviceManager: CaptureDeviceManager
    @EnvironmentObject var settings: AppSettings
    @Environment(\.openWindow) private var openWindow

    var selectedDevice: CaptureVideoDeviceInfo? {
        deviceManager.device(for: settings.selectedVideoDeviceID)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                captureCardSection
                presetsSection
                testingSourcesSection
            }
            .padding(28)
            .frame(maxWidth: 960)
            .frame(maxWidth: .infinity)
        }
        .background(CastTheme.windowBg)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(LinearGradient(colors: [CastTheme.accent, Color(red: 0.08, green: 0.45, blue: 0.85)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 52, height: 52)
                Image(systemName: "tv.and.mediabox")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("CastLight")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Low-latency HDMI capture · MetalFX upscaling · ML & Optical-Flow frame generation")
                    .font(.subheadline)
                    .foregroundStyle(CastTheme.secondaryText)
            }
            Spacer()
            Button {
                NSWorkspace.shared.open(DiagnosticsRecorder.sessionsRootURL)
            } label: {
                Label("Logs & Captures", systemImage: "folder")
            }
            .buttonStyle(.bordered)

            Button {
                deviceManager.refresh()
            } label: {
                Label("Refresh Devices", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: Capture Card

    private var captureCardSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("HDMI Capture Card", systemImage: "cable.connector.horizontal")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                if let dev = selectedDevice {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(dev.isExternal ? CastTheme.accent : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(dev.isExternal ? "Connected: \(dev.name)" : "Camera: \(dev.name)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(dev.isExternal ? CastTheme.accent : Color.orange)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.06), in: Capsule())
                } else {
                    Text("No USB capture card detected")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            if deviceManager.videoDevices.isEmpty {
                Text("Plug in your USB 3.0 HDMI capture card (e.g., UGREEN 15389) or use the Simulator / Video File test modes below.")
                    .font(.callout)
                    .foregroundStyle(CastTheme.secondaryText)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        Text("Video Device").foregroundStyle(CastTheme.secondaryText).frame(width: 120, alignment: .leading)
                        Picker("", selection: $settings.selectedVideoDeviceID) {
                            ForEach(deviceManager.videoDevices) { dev in
                                Text(dev.isExternal ? "\(dev.name) (HDMI/UVC)" : dev.name).tag(dev.id)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: settings.selectedVideoDeviceID) { _, newID in
                            if let dev = deviceManager.device(for: newID),
                               let audio = deviceManager.matchAudioDevice(for: dev) {
                                settings.selectedAudioDeviceID = audio.id
                            }
                        }
                    }

                    if let dev = selectedDevice, !dev.formats.isEmpty {
                        GridRow {
                            Text("Resolution & FPS").foregroundStyle(CastTheme.secondaryText)
                            HStack(spacing: 10) {
                                Picker("", selection: resolutionBinding(for: dev)) {
                                    ForEach(dev.formats) { mode in
                                        Text(mode.summaryLabel).tag(mode.id)
                                    }
                                }
                                .labelsHidden()

                                Picker("FPS", selection: $settings.preferredFPS) {
                                    ForEach(availableFPS(for: dev), id: \.self) { fps in
                                        Text("\(Int(fps)) fps").tag(fps)
                                    }
                                }
                                .frame(width: 110)
                            }
                        }
                    }

                    GridRow {
                        Text("Pixel Format").foregroundStyle(CastTheme.secondaryText)
                        Picker("", selection: $settings.pixelFormatPreference) {
                            ForEach(PixelFormatPreference.allCases) { pref in
                                Text(pref.label).tag(pref)
                            }
                        }
                        .labelsHidden()
                    }

                    GridRow {
                        Text("USB Audio Input").foregroundStyle(CastTheme.secondaryText)
                        HStack(spacing: 10) {
                            Toggle("", isOn: $settings.audioEnabled).labelsHidden().toggleStyle(.switch)
                            Picker("", selection: $settings.selectedAudioDeviceID) {
                                Text("None").tag("")
                                ForEach(deviceManager.audioDevices) { adev in
                                    Text(adev.name).tag(adev.id)
                                }
                            }
                            .labelsHidden()
                            .disabled(!settings.audioEnabled)
                        }
                    }
                }

                if settings.preferredFPS < 59 || settings.frameGenMode != .off || !settings.drawOnArrival {
                    HStack(spacing: 10) {
                        Image(systemName: "gauge.with.dots.needle.67percent")
                            .foregroundStyle(.orange)
                        Text(latencyHintText)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                        Button("Switch to Low-Lag 60fps") {
                            if let dev = selectedDevice,
                               let f60 = dev.formats.first(where: { $0.width == 1920 && $0.height == 1080 && $0.maxFPS >= 59 }) {
                                settings.preferredWidth = f60.width
                                settings.preferredHeight = f60.height
                                settings.preferredFPS = f60.maxFPS
                            } else {
                                settings.preferredWidth = 1920
                                settings.preferredHeight = 1080
                                settings.preferredFPS = 60
                            }
                            settings.frameGenMode = .off
                            settings.drawOnArrival = true
                            settings.framePacing = false
                            settings.audioDelayMs = 0
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.35)))
                }

                HStack(spacing: 12) {
                    Button {
                        guard let dev = selectedDevice else { return }
                        openWindow(id: "viewer", value: ViewerLaunchTarget(kind: .uvcCard, title: dev.name, deviceID: dev.id))
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill")
                            Text("Launch HDMI Viewer")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(CastTheme.accent)
                    .disabled(selectedDevice == nil)
                }
                .padding(.top, 4)
            }
        }
        .padding(18)
        .background(CastTheme.cardBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08)))
    }

    // MARK: Presets

    private var presetsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("One-Click Enhancement Presets")
                .font(.headline)
                .foregroundStyle(.white)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(ExperiencePreset.allCases) { preset in
                    Button {
                        settings.applyPreset(preset)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(preset.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Spacer()
                                Image(systemName: "sparkles")
                                    .foregroundStyle(CastTheme.accent)
                            }
                            Text(preset.subtitle)
                                .font(.caption)
                                .foregroundStyle(CastTheme.secondaryText)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(CastTheme.surfaceBg, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Simulator & Video File Testing

    private var testingSourcesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Test & Benchmark Without Console (Same GPU Pipeline)", systemImage: "cpu")
                .font(.headline)
                .foregroundStyle(.white)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Game Motion Simulator")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Picker("", selection: $settings.simulatorProfile) {
                        ForEach(SimulatorProfile.allCases) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    .labelsHidden()
                    Button {
                        openWindow(
                            id: "viewer",
                            value: ViewerLaunchTarget(kind: .simulator, title: settings.simulatorProfile.label, simulatorProfile: settings.simulatorProfile)
                        )
                    } label: {
                        Label("Launch Simulator", systemImage: "waveform.path.ecg")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.24, green: 0.56, blue: 0.96))
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CastTheme.cardBg, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08)))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Gameplay Clip Loop (.mp4 / .mov)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(settings.lastVideoFilePath.isEmpty ? "No clip selected yet" : URL(fileURLWithPath: settings.lastVideoFilePath).lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(CastTheme.secondaryText)
                        .lineLimit(1)
                    HStack {
                        Button("Choose Video…") {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie]
                            panel.canChooseDirectories = false
                            if panel.runModal() == .OK, let url = panel.url {
                                settings.lastVideoFilePath = url.path
                            }
                        }
                        .buttonStyle(.bordered)

                        Button {
                            guard !settings.lastVideoFilePath.isEmpty else { return }
                            let url = URL(fileURLWithPath: settings.lastVideoFilePath)
                            openWindow(id: "viewer", value: ViewerLaunchTarget(kind: .videoFile, title: url.lastPathComponent, videoFilePath: url.path))
                        } label: {
                            Label("Play Clip", systemImage: "film")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(settings.lastVideoFilePath.isEmpty)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CastTheme.cardBg, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08)))
            }
        }
    }

    private var latencyHintText: String {
        var reasons: [String] = []
        if settings.preferredFPS < 59 { reasons.append("\(Int(settings.preferredFPS)) fps capture adds \(Int((1000.0 / max(1, settings.preferredFPS)).rounded())) ms") }
        if settings.frameGenMode != .off { reasons.append("Frame Gen adds ~25–35 ms") }
        if !settings.drawOnArrival { reasons.append("Vsync pacing adds up to 16 ms") }
        return reasons.joined(separator: " · ") + " — for responsive driving, use 1080p60 + Frame Gen Off."
    }

    // MARK: Format Helpers

    private func resolutionBinding(for dev: CaptureVideoDeviceInfo) -> Binding<String> {
        let currentID = "\(settings.preferredWidth)x\(settings.preferredHeight)"
        let validID = dev.formats.contains(where: { $0.id == currentID }) ? currentID : (dev.formats.first?.id ?? "1920x1080")
        return Binding(
            get: { validID },
            set: { newID in
                if let mode = dev.formats.first(where: { $0.id == newID }) {
                    settings.preferredWidth = mode.width
                    settings.preferredHeight = mode.height
                    if !mode.availableFPS.contains(settings.preferredFPS) {
                        settings.preferredFPS = mode.maxFPS
                    }
                }
            }
        )
    }

    private func availableFPS(for dev: CaptureVideoDeviceInfo) -> [Double] {
        let currentID = "\(settings.preferredWidth)x\(settings.preferredHeight)"
        return dev.formats.first(where: { $0.id == currentID })?.availableFPS ?? [60, 30]
    }
}

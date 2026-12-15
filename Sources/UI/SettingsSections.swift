import SwiftUI
import UniformTypeIdentifiers
import AppKit

// Form sections shared by the Settings window (⌘,) and the viewer's settings panel. The panel shows the everyday
// controls; the Settings window adds the fine tuning (`showAdvanced`).

struct PictureSettingsSection: View {
    @EnvironmentObject var settings: AppSettings
    var showAdvanced = false

    var body: some View {
        Section("Picture") {
            Picker("Upscaling", selection: $settings.upscaler) {
                ForEach(UpscalerMode.allCases) { Text($0.label).tag($0) }
            }
            LabeledContent("Sharpness") {
                HStack {
                    Slider(value: Binding(get: { Double(settings.sharpness) }, set: { settings.sharpness = Int($0.rounded()) }),
                           in: 0...10, step: 1)
                        .labelsHidden()
                    Text(settings.sharpness == 0 ? "Off" : "\(settings.sharpness)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 28, alignment: .trailing)
                }
            }
            Picker("Look", selection: $settings.lutPreset) {
                ForEach(LUTPreset.allCases) { Text($0.label).tag($0) }
            }
            if settings.lutPreset == .customFile {
                LabeledContent("File") {
                    HStack {
                        Text(settings.customLUTPath.isEmpty ? "None chosen" : URL(fileURLWithPath: settings.customLUTPath).lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") { pickCubeLUT() }
                    }
                }
            }
            if settings.lutPreset != .none {
                LabeledContent("Look strength") {
                    HStack {
                        Slider(value: $settings.lutIntensity, in: 0...1).labelsHidden()
                        Text("\(Int((settings.lutIntensity * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }
            Picker("Fit", selection: $settings.scaling) {
                ForEach(ScalingMode.allCases) { Text($0.label).tag($0) }
            }
        }
        if showAdvanced {
            Section("Fine tuning") {
                Toggle("Smooth out banding in skies and gradients", isOn: $settings.deband)
                Toggle("Sharper colour edges", isOn: $settings.chromaUpsampling)
                Picker("Video range", selection: $settings.videoRange) {
                    ForEach(VideoRange.allCases) { Text($0.label).tag($0) }
                }
                Picker("HDR boost", selection: $settings.edrExpansion) {
                    ForEach(EDRExpansion.allCases) { Text($0.label).tag($0) }
                }
                Picker("Rotation", selection: $settings.rotation) {
                    ForEach(DisplayRotation.allCases) { Text($0.label).tag($0) }
                }
                LabeledContent("Trim edges") {
                    HStack {
                        Slider(value: $settings.overscanPercent, in: 0...8, step: 0.5).labelsHidden()
                        Text(String(format: "%.1f%%", settings.overscanPercent))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                Toggle("Glow in the black bars", isOn: $settings.ambientBars)
            }
        }
    }

    private func pickCubeLUT() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.canChooseDirectories = false
        panel.message = "Choose a .cube colour lookup table"
        if panel.runModal() == .OK, let url = panel.url {
            settings.customLUTPath = url.path
            settings.lutPreset = .customFile
        }
    }
}

struct MotionSettingsSection: View {
    @EnvironmentObject var settings: AppSettings
    var showAdvanced = false

    private var modeBinding: Binding<PlayMode?> {
        Binding(get: { settings.playMode }, set: { if let m = $0 { settings.apply(m) } })
    }

    var body: some View {
        Section {
            Picker("Mode", selection: modeBinding) {
                ForEach(PlayMode.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Motion")
        } footer: {
            Text(settings.playMode?.detail ?? "Custom: the frame generation settings were changed by hand. Pick a mode to reset them.")
                .foregroundStyle(.secondary)
        }
        if showAdvanced {
            Section {
                Picker("Engine", selection: $settings.frameGenMode) {
                    ForEach(FrameGenEngineMode.allCases) { Text($0.label).tag($0) }
                }
                Picker("Add frames to", selection: $settings.frameGenTarget) {
                    ForEach(FrameGenTargetMode.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Show each frame as soon as it arrives", isOn: $settings.drawOnArrival)
                Toggle("Even frame pacing", isOn: $settings.framePacing)
            } header: {
                Text("Frame generation")
            } footer: {
                Text("Frame generation adds an in-between frame to 30 fps games. It holds each real frame back by about half a frame, so turn it off (⌘G) for the quickest response.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Match the display's refresh rate in full screen", isOn: $settings.matchDisplayRefresh)
            } footer: {
                Text("For example 75 Hz → 60 Hz while you play, so every frame is shown for the same time. Switched back when you leave full screen.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct SoundSettingsSection: View {
    @EnvironmentObject var settings: AppSettings
    /// The delay in use right now, when a game is playing.
    var appliedDelayMs: Double?

    var body: some View {
        Section("Sound") {
            Toggle("Play the console's sound", isOn: $settings.audioEnabled)
            Group {
                LabeledContent("Volume") {
                    Slider(value: $settings.audioVolume, in: 0...1.5).labelsHidden()
                }
                Toggle("Mute (⌘M)", isOn: $settings.audioMuted)
                Toggle("Keep sound in sync automatically", isOn: $settings.audioSyncAuto)
                if settings.audioSyncAuto {
                    LabeledContent("Fine-tune") {
                        HStack {
                            Slider(value: $settings.audioTrimMs, in: -60...150, step: 2).labelsHidden()
                            Text("\(Int(settings.audioTrimMs.rounded())) ms")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 52, alignment: .trailing)
                        }
                    }
                    if let appliedDelayMs {
                        LabeledContent("Sound delay now", value: "\(Int(appliedDelayMs.rounded())) ms")
                    }
                } else {
                    LabeledContent("Sound delay") {
                        HStack {
                            Slider(value: $settings.audioDelayMs, in: 0...250, step: 2).labelsHidden()
                            Text("\(Int(settings.audioDelayMs.rounded())) ms")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 52, alignment: .trailing)
                        }
                    }
                }
            }
            .disabled(!settings.audioEnabled)
        }
    }
}

/// Which card to capture from and in what format.
struct CaptureSettingsSection: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var deviceManager: CaptureDeviceManager

    private var device: CaptureVideoDeviceInfo? { deviceManager.device(for: settings.selectedVideoDeviceID) }

    var body: some View {
        Section {
            if deviceManager.videoDevices.isEmpty {
                Text("No capture card connected.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Capture card", selection: $settings.selectedVideoDeviceID) {
                    ForEach(deviceManager.videoDevices) { dev in
                        Text(dev.isExternal ? dev.name : "\(dev.name) (camera)").tag(dev.id)
                    }
                }
                .onChange(of: settings.selectedVideoDeviceID) { _, newID in
                    if let dev = deviceManager.device(for: newID), let audio = deviceManager.matchAudioDevice(for: dev) {
                        settings.selectedAudioDeviceID = audio.id
                    }
                }
                if let dev = device, !dev.formats.isEmpty {
                    Picker("Resolution", selection: resolutionBinding(dev)) {
                        ForEach(dev.formats) { Text($0.resolutionLabel).tag($0.id) }
                    }
                    Picker("Frame rate", selection: $settings.preferredFPS) {
                        ForEach(availableFPS(dev), id: \.self) { fps in
                            Text(fps.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(fps)) fps" : String(format: "%.2f fps", fps)).tag(fps)
                        }
                    }
                }
                Picker("Colour format", selection: $settings.pixelFormatPreference) {
                    ForEach(PixelFormatPreference.allCases) { Text($0.label).tag($0) }
                }
                Picker("Sound input", selection: $settings.selectedAudioDeviceID) {
                    Text("None").tag("")
                    ForEach(deviceManager.audioDevices) { Text($0.name).tag($0.id) }
                }
            }
        } header: {
            Text("Capture")
        } footer: {
            Text("1080p at 60 fps is the quickest. The card can also send 1440p at 30 fps for more detail, with frame generation making it smooth.")
                .foregroundStyle(.secondary)
        }
        Section {
            Button("Look for capture cards again") { deviceManager.refresh() }
        }
    }

    private func resolutionBinding(_ dev: CaptureVideoDeviceInfo) -> Binding<String> {
        let currentID = "\(settings.preferredWidth)x\(settings.preferredHeight)"
        let validID = dev.formats.contains(where: { $0.id == currentID }) ? currentID : (dev.formats.first?.id ?? "1920x1080")
        return Binding(
            get: { validID },
            set: { newID in
                guard let mode = dev.formats.first(where: { $0.id == newID }) else { return }
                settings.preferredWidth = mode.width
                settings.preferredHeight = mode.height
                if !mode.availableFPS.contains(settings.preferredFPS) { settings.preferredFPS = mode.maxFPS }
            }
        )
    }

    private func availableFPS(_ dev: CaptureVideoDeviceInfo) -> [Double] {
        let currentID = "\(settings.preferredWidth)x\(settings.preferredHeight)"
        return dev.formats.first(where: { $0.id == currentID })?.availableFPS ?? [60, 30]
    }
}

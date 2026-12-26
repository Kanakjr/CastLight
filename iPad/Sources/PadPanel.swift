import SwiftUI

/// Picture, motion, sound and capture settings, over the game or as a sheet from the home screen.
struct PadPanel: View {
    var session: ViewerSession?
    var onClose: () -> Void
    @State private var page: Page = .picture

    enum Page: String, CaseIterable, Identifiable {
        case picture = "Picture", motion = "Motion", sound = "Sound", card = "Card"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("Page", selection: $page) {
                    ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close settings")
            }
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .padding(.top, 10)

            Form {
                switch page {
                case .picture: PicturePage()
                case .motion: MotionPage()
                case .sound: if let session { LiveSoundPage(session: session) } else { SoundPage(delayMs: nil) }
                case .card: CardPage()
                }
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 12, for: .scrollContent)
        }
    }
}

private struct ValueSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent(title) { Text(text).monospacedDigit() }
            Slider(value: $value, in: range, step: step) { Text(title) }
        }
    }
}

private struct PicturePage: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Section {
            Picker("Upscaling", selection: $settings.upscaler) {
                ForEach(UpscalerMode.allCases) { Text($0.label).tag($0) }
            }
            ValueSlider(title: "Sharpness", value: Binding(get: { Double(settings.sharpness) }, set: { settings.sharpness = Int($0.rounded()) }),
                        range: 0...10, step: 1, text: settings.sharpness == 0 ? "Off" : "\(settings.sharpness)")
            Picker("Look", selection: $settings.lutPreset) {
                ForEach(LUTPreset.allCases.filter { $0 != .customFile }) { Text($0.label).tag($0) }
            }
            if settings.lutPreset != .none {
                ValueSlider(title: "Look strength", value: $settings.lutIntensity, range: 0...1, step: 0.05,
                            text: "\(Int((settings.lutIntensity * 100).rounded()))%")
            }
            Picker("HDR boost", selection: $settings.edrExpansion) {
                ForEach(EDRExpansion.allCases) { Text($0.label).tag($0) }
            }
        }
        Section {
            Picker("Fit", selection: $settings.scaling) {
                ForEach(ScalingMode.allCases) { Text($0.label).tag($0) }
            }
            Toggle("Glow in the black bars", isOn: $settings.ambientBars)
        } footer: {
            Text("Pinch or double-tap the picture to switch between the whole picture and filling the screen.")
        }
        Section("Fine tuning") {
            Toggle("Smooth out banding", isOn: $settings.deband)
            Toggle("Sharper colour edges", isOn: $settings.chromaUpsampling)
            Picker("Video range", selection: $settings.videoRange) {
                ForEach(VideoRange.allCases) { Text($0.label).tag($0) }
            }
            ValueSlider(title: "Trim edges", value: $settings.overscanPercent, range: 0...8, step: 0.5,
                        text: String(format: "%.1f%%", settings.overscanPercent))
        }
        Section {
            Toggle("Show stats", isOn: $settings.showStats)
            if settings.showStats { Toggle("Detailed stats", isOn: $settings.detailedStats) }
        }
    }
}

private struct MotionPage: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Section {
            ForEach(PlayMode.allCases) { mode in
                Button { settings.apply(mode) } label: {
                    HStack(spacing: 14) {
                        Image(systemName: mode.symbol)
                            .frame(width: 26)
                            .foregroundStyle(CastTheme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.title).foregroundStyle(.white)
                            Text(mode.padDetail).font(.footnote).foregroundStyle(CastTheme.secondaryText)
                        }
                        Spacer()
                        if settings.playMode == mode { Image(systemName: "checkmark").foregroundStyle(CastTheme.accent) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(settings.playMode == mode ? .isSelected : [])
            }
        } footer: {
            if settings.playMode == nil { Text("Custom settings are in use. Pick a mode to replace them.") }
        }
        Section("Fine tuning") {
            Picker("Extra frames", selection: $settings.frameGenMode) {
                ForEach(FrameGenEngineMode.allCases) { Text($0.label).tag($0) }
            }
        }
    }
}

private struct LiveSoundPage: View {
    @ObservedObject var session: ViewerSession
    var body: some View { SoundPage(delayMs: session.telemetry.audioDelayMs) }
}

private struct SoundPage: View {
    @EnvironmentObject var settings: AppSettings
    let delayMs: Double?

    var body: some View {
        Section {
            Toggle("Play the game's sound", isOn: $settings.audioEnabled)
            ValueSlider(title: "Volume", value: $settings.audioVolume, range: 0...1.5, step: 0.05,
                        text: "\(Int((settings.audioVolume * 100).rounded()))%")
            Toggle("Mute", isOn: $settings.audioMuted)
        }
        Section {
            Toggle("Keep sound in sync", isOn: $settings.audioSyncAuto)
            if settings.audioSyncAuto {
                ValueSlider(title: "Adjust", value: $settings.audioTrimMs, range: -60...150, step: 2, text: "\(Int(settings.audioTrimMs.rounded())) ms")
                if let delayMs { LabeledContent("Sound delay now", value: "\(Int(delayMs.rounded())) ms") }
            } else {
                ValueSlider(title: "Sound delay", value: $settings.audioDelayMs, range: 0...250, step: 2, text: "\(Int(settings.audioDelayMs.rounded())) ms")
            }
        } footer: {
            Text("Bluetooth headphones add their own delay, so sound arrives late on them. For quick games use the speakers or a wired headset.")
        }
    }
}

private struct CardPage: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var monitor: CardMonitor

    private var modeID: Binding<String> {
        Binding(get: { "\(settings.preferredWidth)x\(settings.preferredHeight)" }, set: { id in
            guard let mode = monitor.card?.modes.first(where: { $0.id == id }) else { return }
            settings.preferredWidth = mode.width
            settings.preferredHeight = mode.height
            if !mode.rates.contains(settings.preferredFPS) { settings.preferredFPS = mode.rates.first ?? 60 }
        })
    }

    var body: some View {
        Section {
            if let card = monitor.card {
                LabeledContent("Capture card", value: card.name)
                Picker("Size", selection: modeID) {
                    ForEach(card.modes) { Text($0.label).tag($0.id) }
                }
                Picker("Frame rate", selection: $settings.preferredFPS) {
                    ForEach(card.modes.first(where: { $0.id == modeID.wrappedValue })?.rates ?? [settings.preferredFPS], id: \.self) {
                        Text("\(Int($0)) fps").tag($0)
                    }
                }
            } else {
                Text("No capture card connected").foregroundStyle(CastTheme.secondaryText)
            }
        } footer: {
            Text("1080p at 60 fps is the quickest. A new size is used the next time the picture starts.")
        }
        Section {
            Picker("Recordings", selection: $settings.recordingCodec) {
                Text("HEVC (small files)").tag(RecordingCodec.hevc)
                Text("H.264 (plays anywhere)").tag(RecordingCodec.h264)
            }
            Toggle("Record the improved picture", isOn: $settings.recordProcessedOutput)
        } footer: {
            Text("Recordings and screenshots are in the Files app, under On My iPad, CastLight.")
        }
    }
}

extension PlayMode {
    /// The Mac's help text quotes delays measured on a Mac; these are the iPad's.
    var padDetail: String {
        switch self {
        case .fastest: "No extra frames, the least delay."
        case .balanced: "Doubles 30 fps games to 60. Menus and 60 fps games pass straight through."
        case .smoothest: "Like Balanced, with every frame shown for the same time."
        }
    }
}

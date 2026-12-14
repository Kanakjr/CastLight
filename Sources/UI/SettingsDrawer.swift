import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct SettingsDrawer: View {
    @ObservedObject var session: ViewerSession
    @Binding var isOpen: Bool
    @Binding var showStats: Bool
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.30)
                .ignoresSafeArea()
                .onTapGesture { isOpen = false }

            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(CastTheme.accent)
                    Text("Live Picture & Audio")
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Done") { isOpen = false }
                        .buttonStyle(.bordered)
                }
                .padding(16)

                Divider().opacity(0.2)

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        section("Upscaling & Clarity") {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Quick Live Presets")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(CastTheme.secondaryText)
                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                                    ForEach(UpscaleQuickPreset.allCases) { preset in
                                        let active = settings.matches(preset)
                                        Button {
                                            settings.applyUpscalePreset(preset)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(preset.title)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(active ? .white : .primary)
                                                    .lineLimit(1)
                                                Text(preset.subtitle)
                                                    .font(.caption2)
                                                    .foregroundStyle(active ? Color.white.opacity(0.85) : CastTheme.secondaryText)
                                                    .lineLimit(1)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 6)
                                            .background(
                                                RoundedRectangle(cornerRadius: 8)
                                                    .fill(active ? CastTheme.accent.opacity(0.24) : Color.white.opacity(0.05))
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8)
                                                    .stroke(active ? CastTheme.accent : Color.white.opacity(0.10), lineWidth: 1)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            Divider().opacity(0.15)

                            Picker("Upscaler", selection: $settings.upscaler) {
                                ForEach(UpscalerMode.allCases) { m in Text(m.label).tag(m) }
                            }
                            HStack {
                                Text(settings.upscaler == .nvidiaNIS ? "Directional Sharpness (NIS)" : "Sharpening (CAS)")
                                Spacer()
                                Text(settings.sharpness == 0 ? "Off" : "\(settings.sharpness)")
                                    .foregroundStyle(CastTheme.secondaryText)
                            }
                            Slider(value: Binding(
                                get: { Double(settings.sharpness) },
                                set: { settings.sharpness = Int($0.rounded()) }
                            ), in: 0...10, step: 1)

                            Toggle("Debanding (smooth 8-bit skies)", isOn: $settings.deband)
                            Toggle("Luma-guided chroma edges", isOn: $settings.chromaUpsampling)
                            Picker("Video Range", selection: $settings.videoRange) {
                                ForEach(VideoRange.allCases) { r in Text(r.label).tag(r) }
                            }
                            Picker("HDR / EDR Expansion", selection: $settings.edrExpansion) {
                                ForEach(EDRExpansion.allCases) { e in Text(e.label).tag(e) }
                            }
                        }

                        section("Frame Generation (2× FPS)") {
                            Picker("Engine", selection: $settings.frameGenMode) {
                                ForEach(FrameGenEngineMode.allCases) { m in Text(m.label).tag(m) }
                            }
                            Picker("Target Cadence", selection: $settings.frameGenTarget) {
                                ForEach(FrameGenTargetMode.allCases) { t in Text(t.label).tag(t) }
                            }
                            Toggle("Draw frames on arrival (lowest latency)", isOn: $settings.drawOnArrival)
                            Toggle("Smooth frame pacing (even cadence)", isOn: $settings.framePacing)
                            if settings.frameGenMode != .off {
                                Text("Frame Gen holds each real frame back ~25–35 ms (half a frame plus compute time). Press ⌘G to turn it off for the fastest response.")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }

                        section("Color Grading (3D LUT) & Comparison") {
                            Toggle("Before / After Split Screen (⌘\\)", isOn: $settings.splitScreenEnabled)
                            if settings.splitScreenEnabled {
                                HStack {
                                    Text("Split Divider")
                                    Slider(value: $settings.splitScreenPosition, in: 0.08...0.92)
                                }
                            }
                            Picker("LUT Preset", selection: $settings.lutPreset) {
                                ForEach(LUTPreset.allCases) { l in Text(l.label).tag(l) }
                            }
                            if settings.lutPreset == .customFile {
                                HStack {
                                    Text(settings.customLUTPath.isEmpty ? "No .cube file" : URL(fileURLWithPath: settings.customLUTPath).lastPathComponent)
                                        .font(.caption)
                                        .foregroundStyle(CastTheme.secondaryText)
                                        .lineLimit(1)
                                    Spacer()
                                    Button("Load .cube…") { pickCubeLUT() }
                                        .buttonStyle(.bordered)
                                }
                            }
                            if settings.lutPreset != .none {
                                HStack {
                                    Text("LUT Intensity")
                                    Spacer()
                                    Text("\(Int((settings.lutIntensity * 100).rounded()))%")
                                        .foregroundStyle(CastTheme.secondaryText)
                                }
                                Slider(value: $settings.lutIntensity, in: 0...1)
                            }
                        }

                        section("Geometry & Display") {
                            Picker("Scaling", selection: $settings.scaling) {
                                ForEach(ScalingMode.allCases) { s in Text(s.label).tag(s) }
                            }
                            Picker("Rotation", selection: $settings.rotation) {
                                ForEach(DisplayRotation.allCases) { r in Text(r.label).tag(r) }
                            }
                            HStack {
                                Text("Overscan Crop")
                                Spacer()
                                Text(String(format: "%.1f%%", settings.overscanPercent))
                                    .foregroundStyle(CastTheme.secondaryText)
                            }
                            Slider(value: $settings.overscanPercent, in: 0...8, step: 0.5)
                            Toggle("Ambient letterbox glow", isOn: $settings.ambientBars)
                            Toggle("Match display refresh in fullscreen (e.g. 75 → 60 Hz)", isOn: $settings.matchDisplayRefresh)
                            Toggle("Stats HUD (⌘I)", isOn: $showStats)
                        }

                        section("Audio & Lip-Sync") {
                            Toggle("Enable capture audio", isOn: $settings.audioEnabled)
                            Toggle("Mute (⌘M)", isOn: $settings.audioMuted)
                            HStack {
                                Text("Volume")
                                Slider(value: $settings.audioVolume, in: 0...1.5)
                            }
                            Toggle("Automatic lip-sync (follows video latency)", isOn: $settings.audioSyncAuto)
                            if settings.audioSyncAuto {
                                HStack {
                                    Text("Lip-Sync Trim")
                                    Spacer()
                                    Text("\(Int(settings.audioTrimMs.rounded())) ms · applied \(Int(session.telemetry.audioDelayMs.rounded())) ms")
                                        .foregroundStyle(CastTheme.accent)
                                }
                                Slider(value: $settings.audioTrimMs, in: -60...150, step: 2)
                            } else {
                                HStack {
                                    Text("Lip-Sync Delay")
                                    Spacer()
                                    Text("\(Int(settings.audioDelayMs.rounded())) ms")
                                        .foregroundStyle(CastTheme.accent)
                                }
                                Slider(value: $settings.audioDelayMs, in: 0...250, step: 2)
                            }
                        }

                        section("Capture & Recording") {
                            Picker("Video Codec", selection: $settings.recordingCodec) {
                                ForEach(RecordingCodec.allCases) { c in Text(c.label).tag(c) }
                            }
                            Toggle("Record upscaled + graded output", isOn: $settings.recordProcessedOutput)
                        }

                        section("Diagnostics & Reference Captures") {
                            Toggle("Auto-log metrics & Before/After pairs", isOn: $settings.diagnosticsEnabled)
                            if settings.diagnosticsEnabled {
                                Picker("Auto Snapshot Every", selection: $settings.diagnosticsSnapshotIntervalSec) {
                                    Text("15 sec").tag(15.0)
                                    Text("30 sec").tag(30.0)
                                    Text("60 sec").tag(60.0)
                                    Text("120 sec").tag(120.0)
                                }
                            }
                            HStack(spacing: 8) {
                                Button("Capture Pair (⌘⇧S)") {
                                    session.captureReferenceSnapshotNow()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(CastTheme.accent)

                                Button("Sessions Folder") {
                                    NSWorkspace.shared.open(DiagnosticsRecorder.sessionsRootURL)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .frame(width: 390)
            .background(Color(white: 0.08).opacity(0.95))
            .overlay(Rectangle().frame(width: 1).foregroundStyle(Color.white.opacity(0.1)), alignment: .leading)
        }
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.bold))
                .textCase(.uppercase)
                .foregroundStyle(CastTheme.accent)
            VStack(alignment: .leading, spacing: 8) {
                content()
            }
            .padding(12)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func pickCubeLUT() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            settings.customLUTPath = url.path
            settings.lutPreset = .customFile
        }
    }
}

import SwiftUI
import AppKit

/// The Settings window (⌘,): everything the home window and the viewer panel leave out.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Capture", systemImage: "cable.connector.horizontal") {
                SettingsPage { CaptureSettingsSection() }
            }
            Tab("Picture", systemImage: "sparkles.tv") {
                SettingsPage { PictureSettingsSection(showAdvanced: true) }
            }
            Tab("Motion", systemImage: "circle.lefthalf.filled") {
                SettingsPage { MotionSettingsSection(showAdvanced: true) }
            }
            Tab("Sound", systemImage: "speaker.wave.2") {
                SettingsPage { SoundSettingsSection() }
            }
            Tab("Recording", systemImage: "record.circle") {
                SettingsPage { RecordingSettingsSection() }
            }
            Tab("Advanced", systemImage: "gearshape.2") {
                SettingsPage { AdvancedSettingsSection() }
            }
        }
        .frame(width: 560, height: 520)
    }
}

private struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        Form { content }
            .formStyle(.grouped)
    }
}

struct RecordingSettingsSection: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Section {
            Picker("Format", selection: $settings.recordingCodec) {
                ForEach(RecordingCodec.allCases) { Text($0.label).tag($0) }
            }
            Picker("Record", selection: $settings.recordProcessedOutput) {
                Text("What you see (upscaled, with your look)").tag(true)
                Text("The console's original picture").tag(false)
            }
            LabeledContent("Saved to") {
                Button("~/Movies/CastLight") { NSWorkspace.shared.open(MediaRecorder.recordingsDir) }
                    .buttonStyle(.link)
            }
        } header: {
            Text("Recordings")
        } footer: {
            Text("⌘R starts and stops a recording; ⌘S saves a screenshot.")
                .foregroundStyle(.secondary)
        }
        Section {
            Toggle("Keep a session log", isOn: $settings.diagnosticsEnabled)
            if settings.diagnosticsEnabled {
                Picker("Before/after snapshot every", selection: $settings.diagnosticsSnapshotIntervalSec) {
                    Text("15 seconds").tag(15.0)
                    Text("30 seconds").tag(30.0)
                    Text("60 seconds").tag(60.0)
                    Text("2 minutes").tag(120.0)
                }
            }
            LabeledContent("Session logs") {
                Button("Show in Finder") { NSWorkspace.shared.open(DiagnosticsRecorder.sessionsRootURL) }
                    .buttonStyle(.link)
            }
        } header: {
            Text("Session log")
        } footer: {
            Text("Each session saves frame timing and a few before/after pictures, to check quality and smoothness later.")
                .foregroundStyle(.secondary)
        }
    }
}

struct AdvancedSettingsSection: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Section("Window") {
            Toggle("Open games in full screen", isOn: $settings.startFullscreen)
            Toggle("Show stats (⌘I)", isOn: $settings.showStats)
            Toggle("Detailed stats", isOn: $settings.detailedStats)
                .disabled(!settings.showStats)
        }
        Section {
            LabeledContent("App log") {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Log.shared.logFileURL]) }
                    .buttonStyle(.link)
            }
        } header: {
            Text("Troubleshooting")
        } footer: {
            Text("Test patterns and recordings play through the same picture pipeline as the console: File → Open Recording… (⇧⌘O) and File → Test Pattern.")
                .foregroundStyle(.secondary)
        }
    }
}

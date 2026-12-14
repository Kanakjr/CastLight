import SwiftUI

struct StatsOverlay: View {
    let telemetry: ViewerTelemetry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(telemetry.inputResolution)
                    .fontWeight(.bold)
                Text(telemetry.pixelFormat)
                    .foregroundStyle(CastTheme.accent)
                Text(String(format: "%.0f in → %.0f game → %.0f shown fps", telemetry.inputFPS, telemetry.gameFPS, telemetry.outputFPS))
            }
            Text("upscale: \(telemetry.upscaleSummary)")
            Text("frame gen: \(telemetry.frameGenSummary)")
            Text("render: \(telemetry.renderTiming)")
            Text("latency: \(telemetry.latencySummary)")
            Text("pacing: \(telemetry.pacingSummary)")
            Text("luma: \(telemetry.lumaSummary)")
            Text(String(format: "audio buffer: %.1f ms (delay %.0f ms%@)", telemetry.audioBufferedMs, telemetry.audioDelayMs, telemetry.audioSyncSummary))
            Text("session log: \(telemetry.diagnosticsActive ? "active (\(telemetry.snapshotsSaved) before/after)" : "off")")
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white)
        .padding(10)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.12)))
        .allowsHitTesting(false)
    }
}

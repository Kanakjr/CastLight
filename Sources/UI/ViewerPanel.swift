import SwiftUI

/// The viewer's settings panel (⌘O): the everyday picture, motion and sound controls. The rest is in Settings (⌘,).
struct ViewerPanel: View {
    @ObservedObject var session: ViewerSession
    @ObservedObject var ui: ViewerUIState
    @EnvironmentObject var settings: AppSettings
    @Environment(\.openSettings) private var openSettings

    enum Page: String, CaseIterable, Identifiable {
        case picture = "Picture", motion = "Motion", sound = "Sound"
        var id: String { rawValue }
    }
    @State private var page: Page = .picture

    /// Fits the panel to the rows the page shows, so a short page doesn't leave an empty block.
    private var panelHeight: CGFloat {
        let rowHeight: CGFloat = 38, fourRows: CGFloat = 290
        switch page {
        case .picture:
            let rows = 4 + (settings.lutPreset == .customFile ? 1 : 0) + (settings.lutPreset != .none ? 1 : 0)
            return fourRows + rowHeight * CGFloat(rows - 4)
        case .motion:
            return 262
        case .sound:
            let rows = settings.audioSyncAuto ? 6 : 5
            return fourRows + rowHeight * CGFloat(rows - 4)
        }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { ui.togglePanel() }

            VStack(spacing: 0) {
                HStack {
                    Picker("Page", selection: $page) {
                        ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Button {
                        ui.togglePanel()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .help("Close (Esc)")
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 4)

                Form {
                    switch page {
                    case .picture: PictureSettingsSection()
                    case .motion: MotionSettingsSection()
                    case .sound: SoundSettingsSection(appliedDelayMs: session.telemetry.audioDelayMs)
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)

                Button("All settings…") { openSettings() }
                    .buttonStyle(.link)
                    .foregroundStyle(CastTheme.accent)
                    .padding(.bottom, 14)
            }
            .frame(width: 360, height: panelHeight)
            .animation(.easeOut(duration: 0.15), value: panelHeight)
            .castGlassCard(cornerRadius: 18)
            .padding(14)
            .onHover { ui.pointerOverControls = $0 }
        }
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }
}

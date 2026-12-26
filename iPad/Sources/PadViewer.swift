import SwiftUI
import UIKit

struct PadViewer: View {
    @ObservedObject var session: ViewerSession
    @EnvironmentObject var model: PadModel
    @EnvironmentObject var settings: AppSettings
    @State private var controlsVisible = true
    @State private var panelOpen = false
    @State private var lastActivity = Date()

    private static let idleSeconds = 3.5

    private var isRunning: Bool {
        if case .running = session.state { return true }
        return false
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let renderer = session.renderer {
                PadMetalView(renderer: renderer, onTap: toggleControls, onZoom: zoom)
                    .ignoresSafeArea()
            }

            if settings.splitScreenEnabled { CompareOverlay().ignoresSafeArea() }

            statusCard

            if settings.showStats {
                Group {
                    if settings.detailedStats { StatsOverlay(telemetry: session.telemetry) } else { StatsPill(telemetry: session.telemetry) }
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            if let toast = session.toastMessage {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    // Not glass: blurring the moving picture behind it upset the frame timing for as long as it showed.
                    .background(.black.opacity(0.68), in: Capsule())
                    .padding(.top, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }

            if controlsVisible || !isRunning {
                topBar.transition(.opacity)
                if isRunning { controlBar.transition(.opacity) }
            }
            // A recording has to be visible, and stoppable, even while the controls are hidden.
            if session.isRecording, !controlsVisible { recordingBadge }

            if panelOpen {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { setPanel(false) }
                PadPanel(session: session) { setPanel(false) }
                    .frame(width: 400)
                    .frame(maxHeight: 620)
                    .castGlassCard(cornerRadius: 28)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: session.toastMessage)
        .animation(.easeOut(duration: 0.2), value: isRunning)
        .defersSystemGestures(on: .all)
        .modifier(ApplySettings(session: session))
        .task(id: lastActivity) {
            try? await Task.sleep(for: .seconds(Self.idleSeconds))
            guard !Task.isCancelled, !panelOpen, isRunning, !UIAccessibility.isVoiceOverRunning else { return }
            withAnimation(.easeIn(duration: 0.3)) { controlsVisible = false }
        }
        .onChange(of: isRunning) { lastActivity = Date() }
    }

    // MARK: Actions

    private func noteActivity() { lastActivity = Date() }

    private func toggleControls() {
        withAnimation(.easeOut(duration: 0.18)) { controlsVisible.toggle() }
        if controlsVisible { noteActivity() }
    }

    private func setPanel(_ open: Bool) {
        withAnimation(.easeOut(duration: 0.22)) { panelOpen = open }
        noteActivity()
    }

    private func zoom(_ fill: Bool?) {
        let toFill = fill ?? (settings.scaling != .zoom)
        guard (settings.scaling == .zoom) != toFill else { return }
        settings.scaling = toFill ? .zoom : .fit
        session.showToast(toFill ? "Filling the screen, the sides are cropped" : "Showing the whole picture")
    }

    // MARK: Bars

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { model.close() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .castGlassCapsule()
            .accessibilityLabel("Close")
            Text(session.target.title)
                .font(.headline)
                .lineLimit(1)
                .shadow(color: .black.opacity(0.6), radius: 4)
        }
        .foregroundStyle(.white)
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var controlBar: some View {
        HStack(spacing: 4) {
            Picker("Mode", selection: Binding(get: { settings.playMode }, set: { if let m = $0 { settings.apply(m); noteActivity() } })) {
                ForEach(PlayMode.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .pickerStyle(.segmented)
            .frame(width: 290)
            .padding(.trailing, 8)

            barButton(settings.audioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                      settings.audioMuted ? "Unmute" : "Mute", active: false) { settings.audioMuted.toggle() }
            barButton("camera.fill", "Take a screenshot", active: false) { session.takeScreenshot() }
            barButton(session.isRecording ? "stop.circle.fill" : "record.circle",
                      session.isRecording ? "Stop recording" : "Record", active: false,
                      tint: session.isRecording ? .red : nil) { session.toggleRecording() }
            barButton(settings.splitScreenEnabled ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
                      "Compare before and after", active: settings.splitScreenEnabled) { settings.splitScreenEnabled.toggle() }
            barButton(settings.scaling == .zoom ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      settings.scaling == .zoom ? "Show the whole picture" : "Fill the screen", active: false) { zoom(nil) }
            barButton("slider.horizontal.3", "Picture, motion and sound", active: panelOpen) { setPanel(!panelOpen) }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .castGlassCapsule()
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private func barButton(_ symbol: String, _ label: String, active: Bool, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button {
            action()
            noteActivity()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 46, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint ?? (active ? CastTheme.accent : .white))
        .accessibilityLabel(label)
        .hoverEffect(.highlight)
    }

    private var recordingBadge: some View {
        Circle()
            .fill(.red)
            .frame(width: 12, height: 12)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
            .accessibilityLabel("Recording")
    }

    // MARK: Status

    @ViewBuilder
    private var statusCard: some View {
        switch session.state {
        case .idle, .requestingPermissions:
            card("Waiting for access", "iPadOS treats the capture card as a camera and a microphone. Allow both to see and hear the game.", busy: true)
        case .starting(let message):
            card(session.target.title, message, busy: true)
        case .failed(let message):
            card("Can't show the picture", message, busy: false)
        case .running, .stopped:
            EmptyView()
        }
    }

    private func card(_ title: String, _ detail: String, busy: Bool) -> some View {
        VStack(spacing: 14) {
            Text(title).font(.title2.weight(.semibold)).foregroundStyle(.white)
            Text(detail)
                .multilineTextAlignment(.center)
                .foregroundStyle(CastTheme.secondaryText)
                .frame(maxWidth: 440)
            if busy {
                ProgressView()
            } else if CaptureAccess.video == .denied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(CastPrimaryButtonStyle())
            } else {
                Button("Close") { model.close() }
                    .buttonStyle(CastPrimaryButtonStyle())
            }
        }
        .padding(32)
        .castGlassCard(cornerRadius: 28)
    }
}

/// The draggable line between the card's own picture and CastLight's.
private struct CompareOverlay: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        GeometryReader { geo in
            label("Original", .white)
                .position(x: 70, y: geo.size.height * 0.5 - 44)
            label("CastLight", CastTheme.accent)
                .position(x: geo.size.width - 74, y: geo.size.height * 0.5 - 44)
            Circle()
                .fill(.white)
                .frame(width: 44, height: 44)
                .overlay(Image(systemName: "arrow.left.and.right").font(.system(size: 16, weight: .bold)).foregroundStyle(.black))
                .shadow(radius: 6)
                .contentShape(Circle().inset(by: -16))
                .position(x: geo.size.width * settings.splitScreenPosition, y: geo.size.height * 0.5)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local).onChanged { v in
                    settings.splitScreenPosition = min(0.95, max(0.05, v.location.x / max(1, geo.size.width)))
                })
                .accessibilityLabel("Comparison line")
        }
    }

    private func label(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.black.opacity(0.65), in: Capsule())
            .allowsHitTesting(false)
    }
}

/// Passes every settings change on to the running session.
private struct ApplySettings: ViewModifier {
    let session: ViewerSession
    @EnvironmentObject var settings: AppSettings

    func body(content: Content) -> some View {
        content.onReceive(settings.objectWillChange.debounce(for: .milliseconds(15), scheduler: RunLoop.main)) { _ in
            session.applySettings()
        }
    }
}

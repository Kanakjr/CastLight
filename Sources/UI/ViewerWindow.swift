import SwiftUI
import MetalKit
import AppKit

enum ViewerWindowRef {
    nonisolated(unsafe) static weak var current: NSWindow?
}

struct ViewerContainer: View {
    let target: ViewerLaunchTarget
    @State private var session: ViewerSession?
    @State private var ownsSource = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let session {
                ViewerView(session: session)
            } else {
                Color.black
            }
        }
        .onAppear {
            if session == nil {
                guard ViewerRegistry.claim(target.id) else {
                    log("App", "Viewer for \(target.title) is already open; closing the duplicate window")
                    dismiss()
                    return
                }
                ownsSource = true
                let s = ViewerSession(target: target)
                session = s
                s.start()
            }
        }
        .onDisappear {
            guard ownsSource else { return }
            ownsSource = false
            ViewerRegistry.release(target.id)
            DisplayRefreshMatcher.shared.restore()
            session?.stop()
        }
        .navigationTitle(target.title)
    }
}

struct ViewerView: View {
    @ObservedObject var session: ViewerSession
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    @State private var showStats = AppSettings.shared.showStats
    @State private var drawerOpen = false
    @State private var isFullScreen = false

    var body: some View {
        audioChangeModifiers(frameAndLutChangeModifiers(pictureChangeModifiers(windowModifiers(contentStack))))
    }

    private var contentStack: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let renderer = session.renderer {
                MetalDisplayView(renderer: renderer)
                    .ignoresSafeArea()
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                        session.updateTargetDisplaySize(newSize)
                    }
            }

            if settings.splitScreenEnabled {
                splitScreenOverlay
            }

            statusCardOverlay

            floatingToolbar
                .padding(12)
                .padding(.leading, isFullScreen ? 0 : 70)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if showStats {
                StatsOverlay(telemetry: session.telemetry)
                    .padding(12)
                    .padding(.top, 50)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            if let toast = session.toastMessage {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .castGlassCapsule()
                    .padding(.bottom, 22)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.opacity)
            }

            if drawerOpen {
                SettingsDrawer(session: session, isOpen: $drawerOpen, showStats: $showStats)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func windowModifiers<V: View>(_ view: V) -> some View {
        view
            .background(ViewerWindowAccessor())
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { n in
                if (n.object as? NSWindow) === ViewerWindowRef.current { isFullScreen = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { n in
                guard let w = n.object as? NSWindow, w === ViewerWindowRef.current else { return }
                engageRefreshMatch(w)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { n in
                if (n.object as? NSWindow) === ViewerWindowRef.current {
                    isFullScreen = false
                    DisplayRefreshMatcher.shared.restore()
                }
            }
            .onChange(of: settings.matchDisplayRefresh) { _, on in
                if !on { DisplayRefreshMatcher.shared.restore() }
                else if isFullScreen, let w = ViewerWindowRef.current { engageRefreshMatch(w) }
            }
            .onChange(of: session.contentFPS) { _, _ in
                // The source may report its rate after the window is already fullscreen (e.g. startFullscreen).
                if isFullScreen, DisplayRefreshMatcher.shared.switchedDisplay == nil, let w = ViewerWindowRef.current { engageRefreshMatch(w) }
            }
    }

    private func engageRefreshMatch(_ window: NSWindow) {
        guard settings.matchDisplayRefresh, session.contentFPS > 1 else { return }
        if let msg = DisplayRefreshMatcher.shared.engage(window: window, contentFPS: session.contentFPS) {
            session.showToast(msg)
        }
    }

    private func pictureChangeModifiers<V: View>(_ view: V) -> some View {
        view
            .onChange(of: settings.scaling) { session.applySettings() }
            .onChange(of: settings.rotation) { session.applySettings() }
            .onChange(of: settings.overscanPercent) { session.applySettings() }
            .onChange(of: settings.upscaler) { session.applySettings() }
            .onChange(of: settings.deband) { session.applySettings() }
            .onChange(of: settings.sharpness) { session.applySettings() }
            .onChange(of: settings.edrExpansion) { session.applySettings() }
            .onChange(of: settings.ambientBars) { session.applySettings() }
            .onChange(of: settings.chromaUpsampling) { session.applySettings() }
            .onChange(of: settings.videoRange) { session.applySettings() }
    }

    private func frameAndLutChangeModifiers<V: View>(_ view: V) -> some View {
        view
            .onChange(of: settings.drawOnArrival) { session.applySettings() }
            .onChange(of: settings.framePacing) { session.applySettings() }
            .onChange(of: settings.frameGenMode) { session.applySettings() }
            .onChange(of: settings.frameGenTarget) { session.applySettings() }
            .onChange(of: settings.lutPreset) { session.applySettings() }
            .onChange(of: settings.lutIntensity) { session.applySettings() }
            .onChange(of: settings.customLUTPath) { session.applySettings() }
            .onChange(of: settings.splitScreenEnabled) { session.applySettings() }
            .onChange(of: settings.splitScreenPosition) { session.applySettings() }
    }

    private func audioChangeModifiers<V: View>(_ view: V) -> some View {
        view
            .onChange(of: settings.audioEnabled) { session.applySettings() }
            .onChange(of: settings.audioMuted) { session.applySettings() }
            .onChange(of: settings.audioVolume) { session.applySettings() }
            .onChange(of: settings.audioDelayMs) { session.applySettings() }
            .onChange(of: settings.audioSyncAuto) { session.applySettings() }
            .onChange(of: settings.audioTrimMs) { session.applySettings() }
            .onChange(of: settings.recordProcessedOutput) { session.applySettings() }
    }

    // MARK: Split-Screen Overlay

    private var splitScreenOverlay: some View {
        GeometryReader { geo in
            ZStack {
                HStack {
                    Text("RAW INPUT")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(.leading, 16)
                    Spacer()
                    Text("CASTLIGHT ENHANCED")
                        .font(.caption2.bold())
                        .foregroundStyle(CastTheme.accent)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(.trailing, 16)
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 18)

                // Draggable handle on the divider line
                Circle()
                    .fill(.white)
                    .frame(width: 26, height: 26)
                    .overlay(Image(systemName: "arrow.left.and.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.black))
                    .shadow(radius: 4)
                    .position(x: geo.size.width * settings.splitScreenPosition, y: geo.size.height * 0.5)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                settings.splitScreenPosition = min(0.95, max(0.05, val.location.x / max(1, geo.size.width)))
                            }
                    )
            }
        }
    }

    // MARK: Floating Controls

    private var floatingToolbar: some View {
        HStack(spacing: 14) {
            Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                ViewerWindowRef.current?.toggleFullScreen(nil)
            }
            .keyboardShortcut("f", modifiers: [.command, .control])

            Button("Split Screen", systemImage: settings.splitScreenEnabled ? "rectangle.split.2x1.fill" : "rectangle.split.2x1") {
                settings.splitScreenEnabled.toggle()
            }
            .keyboardShortcut("\\", modifiers: .command)
            .foregroundStyle(settings.splitScreenEnabled ? CastTheme.accent : .white)

            Button("Frame Generation", systemImage: settings.frameGenMode == .off ? "bolt.slash" : "bolt.fill") {
                settings.frameGenMode = (settings.frameGenMode == .off) ? .autoSmart : .off
            }
            .keyboardShortcut("g", modifiers: .command)
            .foregroundStyle(settings.frameGenMode == .off ? .white : CastTheme.accent)

            Button("Screenshot", systemImage: "camera") {
                session.takeScreenshot()
            }
            .keyboardShortcut("s", modifiers: .command)
            .help("Save Processed Screenshot (⌘S)")

            Button("Before/After Pair", systemImage: "camera.on.rectangle") {
                session.captureReferenceSnapshotNow()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .help("Save Before/After Reference Pair & Metrics (⌘⇧S)")

            Button(session.isRecording ? "Stop Recording" : "Record", systemImage: session.isRecording ? "record.circle.fill" : "record.circle") {
                session.toggleRecording()
            }
            .keyboardShortcut("r", modifiers: .command)
            .foregroundStyle(session.isRecording ? Color.red : .white)

            Button("Mute Audio", systemImage: settings.audioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                settings.audioMuted.toggle()
            }
            .keyboardShortcut("m", modifiers: .command)

            Button("Stats", systemImage: "chart.bar") {
                showStats.toggle()
            }
            .keyboardShortcut("i", modifiers: .command)

            Button("Settings", systemImage: "slider.horizontal.3") {
                withAnimation(.easeOut(duration: 0.18)) { drawerOpen.toggle() }
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Close", systemImage: "xmark.circle") {
                session.stop()
                dismiss()
            }
            .keyboardShortcut(.escape, modifiers: [])
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .font(.system(size: 15))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .castGlassCapsule()
    }

    @ViewBuilder
    private var statusCardOverlay: some View {
        switch session.state {
        case .idle, .requestingPermissions:
            statusCard(title: session.target.title, detail: "Requesting capture access…", spinner: true)
        case .starting(let msg):
            statusCard(title: session.target.title, detail: msg, spinner: true)
        case .failed(let msg):
            statusCard(title: "Capture Unavailable", detail: msg, spinner: false)
        case .running, .stopped:
            EmptyView()
        }
    }

    private func statusCard(title: String, detail: String, spinner: Bool) -> some View {
        VStack(spacing: 12) {
            if spinner { ProgressView().controlSize(.large) }
            Text(title).font(.title3.bold()).foregroundStyle(.white)
            Text(detail).multilineTextAlignment(.center).foregroundStyle(CastTheme.secondaryText).frame(maxWidth: 420)
            Button("Close") { session.stop(); dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .background(Color(white: 0.12).opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct MetalDisplayView: NSViewRepresentable {
    let renderer: MetalVideoRenderer

    func makeNSView(context: Context) -> MTKView {
        let view = DisplayMTKView()
        renderer.configure(view)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {}
}

final class DisplayMTKView: MTKView {
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }
    /// Hide the cursor over the video after it has been still for a moment. (It used to be hidden on every mouse-moved
    /// event, so while moving it blinked off and on with each event and looked like it was stuttering.)
    static let cursorIdleSeconds = 2.0
    private var lastMouseMove: CFTimeInterval = 0
    private var hideCheckScheduled = false

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        lastMouseMove = CACurrentMediaTime()
        scheduleCursorHideCheck(after: Self.cursorIdleSeconds)
    }

    private func scheduleCursorHideCheck(after delay: Double) {
        guard !hideCheckScheduled else { return }
        hideCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.hideCheckScheduled = false
            let idle = CACurrentMediaTime() - self.lastMouseMove
            if idle < Self.cursorIdleSeconds {
                self.scheduleCursorHideCheck(after: Self.cursorIdleSeconds - idle)
                return
            }
            guard let window = self.window, window.isKeyWindow,
                  self.bounds.contains(self.convert(window.mouseLocationOutsideOfEventStream, from: nil)) else { return }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
}

struct ViewerWindowAccessor: NSViewRepresentable {
    final class Probe: NSView {
        private var configured = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window, !configured else { return }
            configured = true
            ViewerWindowRef.current = w
            w.collectionBehavior.insert(.fullScreenPrimary)
            w.backgroundColor = .black
            w.titlebarAppearsTransparent = true
            w.titlebarSeparatorStyle = .none
            if AppSettings.shared.startFullscreen, !w.styleMask.contains(.fullScreen) {
                DispatchQueue.main.async { w.toggleFullScreen(nil) }
            }
        }
    }
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

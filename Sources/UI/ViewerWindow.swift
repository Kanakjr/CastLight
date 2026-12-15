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

/// Viewer chrome state: whether the controls are showing, the settings panel, and the window.
/// The controls hide after the pointer has been still for `idleSeconds`; while hidden they're removed from the view
/// tree, not just faded, so in full screen nothing but the video is drawn over the window.
@MainActor
final class ViewerUIState: ObservableObject {
    static let idleSeconds = 2.0
    @Published private(set) var controlsVisible = true {
        didSet { setTitlebarVisible(controlsVisible) }
    }
    @Published var panelOpen = false
    @Published var isFullScreen = false
    weak var window: NSWindow?
    var pointerOverControls = false {
        didSet { if pointerOverControls { noteActivity() } }
    }
    private var menuOpen = false
    private var lastActivity = CACurrentMediaTime()
    private var checkScheduled = false
    nonisolated(unsafe) private var menuObservers: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        // AppKit can show the title bar again when the window becomes key; keep it in step with the controls.
        menuObservers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] n in
            let key = (n.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let window = self.window, key == ObjectIdentifier(window) else { return }
                self.setTitlebarVisible(self.controlsVisible)
            }
        })
        menuObservers.append(nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuOpen = true }
        })
        menuObservers.append(nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menuOpen = false
                self?.noteActivity()
            }
        })
        scheduleCheck(after: Self.idleSeconds)
    }

    deinit {
        menuObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The pointer moved or a control was used: show the controls and restart the idle timer.
    func noteActivity() {
        lastActivity = CACurrentMediaTime()
        if !controlsVisible {
            withAnimation(.easeOut(duration: 0.15)) { controlsVisible = true }
        }
        scheduleCheck(after: Self.idleSeconds)
    }

    func togglePanel() {
        withAnimation(.easeOut(duration: 0.18)) { panelOpen.toggle() }
        noteActivity()
    }

    private func scheduleCheck(after delay: Double) {
        guard !checkScheduled else { return }
        checkScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.checkScheduled = false
            let idle = CACurrentMediaTime() - self.lastActivity
            if idle < Self.idleSeconds {
                self.scheduleCheck(after: Self.idleSeconds - idle)
            } else if self.pointerOverControls || self.panelOpen || self.menuOpen {
                self.scheduleCheck(after: Self.idleSeconds)
            } else if self.controlsVisible {
                withAnimation(.easeIn(duration: 0.35)) { self.controlsVisible = false }
            }
        }
    }

    /// The window's close/minimize/zoom buttons come and go with the controls.
    private func setTitlebarVisible(_ visible: Bool) {
        guard let window else { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = visible ? 0.15 : 0.35
            buttons.forEach { $0.animator().alphaValue = visible ? 1 : 0 }
        }
    }
}

/// What the menu bar's Playback commands act on: the viewer in the key window.
struct ViewerFocus {
    let session: ViewerSession
    let ui: ViewerUIState
}

extension FocusedValues {
    @Entry var viewer: ViewerFocus?
}

struct ViewerView: View {
    @ObservedObject var session: ViewerSession
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ui = ViewerUIState()
    @State private var keyMonitor: Any?

    private var isRunning: Bool {
        if case .running = session.state { return true }
        return false
    }

    var body: some View {
        audioChangeModifiers(frameAndLutChangeModifiers(pictureChangeModifiers(windowModifiers(contentStack))))
            .focusedSceneValue(\.viewer, ViewerFocus(session: session, ui: ui))
            .onAppear { installKeyMonitor() }
            .onDisappear { removeKeyMonitor() }
    }

    private var contentStack: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let renderer = session.renderer {
                MetalDisplayView(renderer: renderer, onActivity: { [weak ui] in ui?.noteActivity() })
                    .ignoresSafeArea()
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                        session.updateTargetDisplaySize(newSize)
                    }
            }

            if settings.splitScreenEnabled {
                splitScreenOverlay
            }

            statusCardOverlay

            if settings.showStats {
                Group {
                    if settings.detailedStats {
                        StatsOverlay(telemetry: session.telemetry)
                    } else {
                        StatsPill(telemetry: session.telemetry)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            if let toast = session.toastMessage {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .castGlassCapsule()
                    .padding(.bottom, 76)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.opacity)
            }

            if ui.controlsVisible || !isRunning {
                controlBar
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.opacity)
            }

            if ui.panelOpen {
                ViewerPanel(session: session, ui: ui)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func windowModifiers<V: View>(_ view: V) -> some View {
        view
            .background(ViewerWindowAccessor { [weak ui] w in ui?.window = w })
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { n in
                if let w = n.object as? NSWindow, w === ui.window { ui.isFullScreen = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { n in
                guard let w = n.object as? NSWindow, w === ui.window else { return }
                engageRefreshMatch(w)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { n in
                if let w = n.object as? NSWindow, w === ui.window {
                    ui.isFullScreen = false
                    DisplayRefreshMatcher.shared.restore()
                }
            }
            .onChange(of: settings.matchDisplayRefresh) { _, on in
                if !on { DisplayRefreshMatcher.shared.restore() }
                else if ui.isFullScreen, let w = ui.window { engageRefreshMatch(w) }
            }
            .onChange(of: session.contentFPS) { _, _ in
                // The source may report its rate after the window is already fullscreen (e.g. startFullscreen).
                if ui.isFullScreen, DisplayRefreshMatcher.shared.switchedDisplay == nil, let w = ui.window { engageRefreshMatch(w) }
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
                    Text("Original")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(.leading, 16)
                    Spacer()
                    Text("CastLight")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CastTheme.accent)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(.trailing, 16)
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 18)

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

    // MARK: Controls

    private var controlBar: some View {
        HStack(spacing: 2) {
            modeMenu
            Divider().frame(height: 18).padding(.horizontal, 8)
            barButton(settings.audioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                      help: settings.audioMuted ? "Unmute (⌘M)" : "Mute (⌘M)") { settings.audioMuted.toggle() }
            barButton("camera", help: "Screenshot (⌘S)") { session.takeScreenshot() }
            barButton(session.isRecording ? "stop.circle.fill" : "record.circle",
                      help: session.isRecording ? "Stop recording (⌘R)" : "Record (⌘R)",
                      tint: session.isRecording ? .red : nil) { session.toggleRecording() }
            barButton(settings.splitScreenEnabled ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
                      help: "Compare before and after (⌘\\)", active: settings.splitScreenEnabled) { settings.splitScreenEnabled.toggle() }
            barButton("slider.horizontal.3", help: "Picture, motion and sound (⌘O)", active: ui.panelOpen) { ui.togglePanel() }
            barButton(ui.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      help: ui.isFullScreen ? "Exit full screen (⌃⌘F)" : "Full screen (⌃⌘F)") { ui.window?.toggleFullScreen(nil) }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .castGlassCapsule()
        .onHover { ui.pointerOverControls = $0 }
    }

    private var modeMenu: some View {
        Menu {
            ForEach(PlayMode.allCases) { mode in
                Toggle(isOn: Binding(get: { settings.playMode == mode }, set: { if $0 { settings.apply(mode) } })) {
                    Text("\(mode.title): \(mode.tagline)")
                }
            }
            Divider()
            Button("More options…") { ui.togglePanel() }
        } label: {
            Label(settings.playMode?.title ?? "Custom", systemImage: (settings.playMode ?? .balanced).symbol)
                .font(.system(size: 13, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("How it plays: Fastest, Balanced or Smoothest (⌘1, ⌘2, ⌘3)")
    }

    private func barButton(_ symbol: String, help: String, active: Bool = false, tint: Color? = nil,
                           action: @escaping () -> Void) -> some View {
        Button {
            action()
            ui.noteActivity()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint ?? (active ? CastTheme.accent : .white))
        .help(help)
        .accessibilityLabel(help)
    }

    /// Esc closes the settings panel if it's open, otherwise the viewer.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak ui, weak session] event in
            guard event.keyCode == 53, let ui, event.window === ui.window else { return event }
            if ui.panelOpen {
                ui.togglePanel()
            } else {
                session?.stop()
                ui.window?.close()
            }
            return nil
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    @ViewBuilder
    private var statusCardOverlay: some View {
        switch session.state {
        case .idle, .requestingPermissions:
            statusCard(title: session.target.title,
                       detail: "Waiting for camera and microphone access. If macOS is asking, answer there.", spinner: true)
        case .starting(let msg):
            statusCard(title: session.target.title, detail: msg, spinner: true)
        case .failed(let msg):
            statusCard(title: "Can't show the picture", detail: msg, spinner: false)
        case .running, .stopped:
            EmptyView()
        }
    }

    private func statusCard(title: String, detail: String, spinner: Bool) -> some View {
        VStack(spacing: 14) {
            AppIconImage(size: 56)
            Text(title).font(.title3.bold()).foregroundStyle(.white)
            Text(detail)
                .multilineTextAlignment(.center)
                .foregroundStyle(CastTheme.secondaryText)
                .frame(maxWidth: 420)
            if spinner { ProgressView().controlSize(.small) }
            Button("Close") { session.stop(); dismiss() }
        }
        .padding(28)
        .castGlassCard(cornerRadius: 18)
    }
}

struct MetalDisplayView: NSViewRepresentable {
    let renderer: MetalVideoRenderer
    /// Called when the pointer moves or clicks over the video.
    var onActivity: (() -> Void)?

    func makeNSView(context: Context) -> MTKView {
        let view = DisplayMTKView()
        view.onActivity = onActivity
        renderer.configure(view)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        (nsView as? DisplayMTKView)?.onActivity = onActivity
    }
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

    var onActivity: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onActivity?()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onActivity?()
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
    var onWindow: (NSWindow) -> Void = { _ in }

    final class Probe: NSView {
        private var configured = false
        var onWindow: (NSWindow) -> Void = { _ in }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window, !configured else { return }
            configured = true
            ViewerWindowRef.current = w
            onWindow(w)
            w.collectionBehavior.insert(.fullScreenPrimary)
            w.backgroundColor = .black
            w.titlebarAppearsTransparent = true
            w.titlebarSeparatorStyle = .none
            if AppSettings.shared.startFullscreen, !w.styleMask.contains(.fullScreen) {
                DispatchQueue.main.async { w.toggleFullScreen(nil) }
            }
        }
    }
    func makeNSView(context: Context) -> NSView {
        let probe = Probe()
        probe.onWindow = onWindow
        return probe
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

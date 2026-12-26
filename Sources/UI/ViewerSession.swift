import Foundation
import SwiftUI
import CoreVideo
import QuartzCore
import AVFoundation
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

struct ViewerTelemetry {
    var sourceLabel = "-"
    var inputResolution = "-"
    var pixelFormat = "-"
    var inputFPS: Double = 0
    var gameFPS: Double = 0
    var outputFPS: Double = 0
    var upscaleSummary = "-"
    var frameGenSummary = "off"
    var renderTiming = "-"
    var latencySummary = "-"
    var pacingSummary = "-"
    var lumaSummary = "-"
    var audioBufferedMs: Double = 0
    var audioDelayMs: Double = 0
    var audioSyncSummary = ""
    var snapshotsSaved = 0
    var diagnosticsActive = false
    /// Size of the picture on screen, in pixels (0 until the first frame).
    var outputHeight = 0
    /// Average time from a frame reaching CastLight to it being on screen.
    var latencyMs: Double = 0
}

@MainActor
final class ViewerSession: ObservableObject {
    @Published var state: CaptureSourceState = .idle
    /// Frame rate of the incoming video signal (0 until the source is running).
    var contentFPS: Double {
        if case .running(_, _, let fps, _) = state { return fps }
        return 0
    }
    @Published var telemetry = ViewerTelemetry()
    @Published var isRecording = false
    @Published var toastMessage: String?

    let target: ViewerLaunchTarget
    let renderer: MetalVideoRenderer?
    let rendererError: String?

    private let frameGen: FrameGenerator?
    private let audioEngine = CaptureAudioEngine()
    private let recorder = MediaRecorder()
    private var diagnostics: DiagnosticsRecorder?
    /// Held from `start()` to `stop()`: low-latency scheduling, no idle system sleep and no idle display sleep.
    private var playbackActivity: NSObjectProtocol?
    private var captureSource: CaptureSource?
    private var telemetryTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var lastSampleLogAt: CFTimeInterval = 0
    private var snapshotInFlight = false
    private var recordProcessed = true
    private let recStateLock = NSLock()
    nonisolated(unsafe) private var _recordingActive = false

    init(target: ViewerLaunchTarget) {
        self.target = target
        do {
            let r = try MetalVideoRenderer()
            self.renderer = r
            self.frameGen = FrameGenerator(renderer: r)
            self.rendererError = nil
        } catch {
            self.renderer = nil
            self.frameGen = nil
            self.rendererError = error.localizedDescription
        }
        applySettings()
    }

    func start() {
        guard let renderer, let frameGen else {
            state = .failed(rendererError ?? "Metal renderer failed to initialize.")
            return
        }

        let settings = AppSettings.shared
        if playbackActivity == nil {
            playbackActivity = ProcessInfo.processInfo.beginActivity(
                options: Self.playbackActivityOptions,
                reason: Self.activityReason(for: target.kind)
            )
        }
        #if os(iOS)
        audioEngine.usesCard = target.kind == .uvcCard
        // The card's sound is started below, once microphone access is settled.
        if target.kind != .uvcCard { audioEngine.start() }
        #else
        audioEngine.start()
        #endif

        if settings.diagnosticsEnabled {
            diagnostics = DiagnosticsRecorder(
                sourceTitle: target.title,
                snapshotIntervalSec: settings.diagnosticsSnapshotIntervalSec,
                maxAutoSnapshots: settings.diagnosticsMaxSnapshots
            )
            lastSampleLogAt = 0
        }

        let source: CaptureSource
        switch target.kind {
        case .uvcCard:
            #if os(iOS)
            // The picture comes from the capture session; the card's sound is read by the audio engine itself, in the
            // same callback that feeds the speakers.
            let card = CardCaptureSource(
                deviceID: target.deviceID ?? settings.selectedVideoDeviceID,
                preferredWidth: settings.preferredWidth,
                preferredHeight: settings.preferredHeight,
                preferredFPS: settings.preferredFPS,
                pixelFormatPref: settings.pixelFormatPreference
            )
            audioEngine.onCardPCM = { [weak self, weak card] ptr, frames, hostSeconds in
                guard let self, let card, self.recStateLock.withLock({ self._recordingActive }) else { return }
                let ptsNs = card.mediaClockNs(hostSeconds: hostSeconds)
                let arr = Array(UnsafeBufferPointer(start: ptr, count: frames * 2))
                self.recorder.appendAudio(interleavedStereo: arr, sampleRate: CaptureAudioEngine.sampleRate,
                                          ptsSeconds: Double(ptsNs) / 1_000_000_000.0)
            }
            card.onAccessDecided = { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.captureSource != nil, self.renderer?.suspended != true else { return }
                    self.audioEngine.start()
                }
            }
            source = card
            #else
            source = UVCCaptureSource(
                videoDeviceID: target.deviceID ?? settings.selectedVideoDeviceID,
                audioDeviceID: settings.audioEnabled ? settings.selectedAudioDeviceID : nil,
                preferredWidth: settings.preferredWidth,
                preferredHeight: settings.preferredHeight,
                preferredFPS: settings.preferredFPS,
                pixelFormatPref: settings.pixelFormatPreference
            )
            #endif
        case .simulator:
            source = SyntheticSource(profile: target.simulatorProfile ?? settings.simulatorProfile)
        case .videoFile:
            let path = target.videoFilePath ?? settings.lastVideoFilePath
            source = VideoFileSource(url: URL(fileURLWithPath: path))
            renderer.deepPresentQueue = true
        }

        source.onStateChange = { [weak self] st in
            Task { @MainActor [weak self] in
                self?.state = st
            }
        }

        source.onVideoFrame = { [weak self, weak frameGen] frame in
            if let self {
                self.recStateLock.lock()
                let recRaw = self._recordingActive && !self.recordProcessed
                self.recStateLock.unlock()
                if recRaw {
                    self.recorder.appendVideo(pixelBuffer: frame.pixelBuffer, ptsSeconds: Double(frame.ptsNs) / 1_000_000_000.0)
                }
            }
            #if os(iOS)
            self?.audioEngine.notePicture(ptsNs: frame.ptsNs, at: frame.arrivedAt)
            #endif
            frameGen?.ingest(frame)
        }

        source.onAudioPCM = { [weak self] ptr, frames, sampleRate, _, ptsNs in
            guard let self else { return }
            #if os(iOS)
            self.audioEngine.enqueue(samples: ptr, frameCount: frames, sampleRate: sampleRate, ptsNs: ptsNs)
            #else
            self.audioEngine.enqueue(samples: ptr, frameCount: frames, sampleRate: sampleRate)
            #endif
            self.recStateLock.lock()
            let rec = self._recordingActive
            self.recStateLock.unlock()
            if rec {
                // Same media clock as CapturedFrame.ptsNs (previously CACurrentMediaTime(), which put audio days off).
                let arr = Array(UnsafeBufferPointer(start: ptr, count: frames * 2))
                self.recorder.appendAudio(interleavedStereo: arr, sampleRate: sampleRate, ptsSeconds: Double(ptsNs) / 1_000_000_000.0)
            }
        }

        captureSource = source
        source.start()

        telemetryTask = Task { [weak self, weak renderer, weak frameGen] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, let renderer, let frameGen else { return }
                let dims = renderer.sourceDimensions
                let drawDims = renderer.drawableDimensions
                let curDiag = self.diagnostics
                self.updateAutoLipSync(force: false)
                #if os(iOS)
                self.updateThermalHold()
                #endif
                self.telemetry = ViewerTelemetry(
                    sourceLabel: self.target.title,
                    inputResolution: dims.0 > 0 ? "\(dims.0)×\(dims.1)" : "-",
                    pixelFormat: renderer.pixelFormatName,
                    inputFPS: renderer.fpsIn,
                    gameFPS: frameGen.gameFPS > 0 ? frameGen.gameFPS : renderer.fpsIn,
                    outputFPS: renderer.fpsOut,
                    upscaleSummary: renderer.upscaleStatus,
                    frameGenSummary: frameGen.status,
                    renderTiming: renderer.timingSummary,
                    latencySummary: renderer.latencySummary,
                    pacingSummary: renderer.pacingSummary,
                    lumaSummary: renderer.lumaSummary,
                    audioBufferedMs: self.audioEngine.bufferedMs,
                    audioDelayMs: self.appliedAudioDelayMs,
                    audioSyncSummary: self.audioSyncSummary,
                    snapshotsSaved: curDiag?.totalSnapshotsSaved ?? 0,
                    diagnosticsActive: curDiag != nil,
                    outputHeight: Self.pictureHeight(source: dims, screen: drawDims),
                    latencyMs: renderer.avgLatencyMs
                )

                let now = CACurrentMediaTime()
                if let curDiag, dims.0 > 0, now - self.lastSampleLogAt >= 2.0 {
                    self.lastSampleLogAt = now
                    curDiag.recordTelemetry(
                        inputRes: "\(dims.0)×\(dims.1)",
                        drawableRes: drawDims.0 > 0 ? "\(drawDims.0)×\(drawDims.1)" : "-",
                        pixelFormat: renderer.pixelFormatName,
                        inputFPS: renderer.fpsIn,
                        gameFPS: frameGen.gameFPS > 0 ? frameGen.gameFPS : renderer.fpsIn,
                        outputFPS: renderer.fpsOut,
                        gpuMs: renderer.avgGPUMs,
                        totalRenderMs: renderer.avgTotalMs,
                        displayLatencyMs: renderer.avgLatencyMs,
                        p95LatencyMs: renderer.p95LatencyMs,
                        droppedFrames: renderer.droppedFrames,
                        frameGenStatus: frameGen.status,
                        upscaleStatus: renderer.upscaleStatus,
                        audioBufferedMs: self.audioEngine.bufferedMs,
                        audioDelayMs: self.appliedAudioDelayMs,
                        lumaSummary: renderer.lumaSummary,
                        settings: self.settingsSnapshot(),
                        extra: self.presentationExtras(renderer)
                    )
                }

                if Self.takesAutoSnapshots, let curDiag, !self.snapshotInFlight, dims.0 > 0, curDiag.shouldTakeAutoSnapshot() {
                    self.capturePair(isAuto: true, showToastOnSave: false)
                }
            }
        }
    }

    func stop() {
        telemetryTask?.cancel()
        telemetryTask = nil
        if isRecording { toggleRecording() }
        captureSource?.stop()
        captureSource = nil
        audioEngine.stop()
        frameGen?.reset()
        renderer?.cancelPendingCaptures()
        if let dir = diagnostics?.sessionDir { renderer?.frameTrace.write(to: dir.appendingPathComponent("frames.csv")) }
        diagnostics?.finish()
        diagnostics = nil
        if let playbackActivity {
            ProcessInfo.processInfo.endActivity(playbackActivity)
            self.playbackActivity = nil
        }
    }

    /// While a viewer plays: `.userInteractive` (which includes no idle system sleep), `.latencyCritical`, and
    /// `.idleDisplaySleepDisabled`. A game played on the console's controller gives the Mac no keyboard or mouse
    /// input, so without that last option the display goes dark after the idle time set in System Settings.
    nonisolated static let playbackActivityOptions: ProcessInfo.ActivityOptions = [
        .userInteractive, .latencyCritical, .idleDisplaySleepDisabled,
    ]

    /// The reason macOS shows for the activity (`pmset -g assertions`, Activity Monitor's Preventing Sleep column).
    nonisolated static func activityReason(for kind: SourceKind) -> String {
        switch kind {
        case .uvcCard: return "Live HDMI Capture"
        case .videoFile: return "Playing a recording"
        case .simulator: return "Playing a test pattern"
        }
    }

    #if os(iOS)
    /// Called when the app leaves or returns to the screen. In the background iPadOS stops the capture card and
    /// refuses GPU and video-processor work, so everything pauses; a recording is finished first.
    func setForeground(_ foreground: Bool) {
        guard captureSource != nil, let renderer, let frameGen else { return }
        if foreground {
            guard renderer.suspended else { return }
            frameGen.reset()
            renderer.suspended = false
            audioEngine.start()
        } else {
            guard !renderer.suspended else { return }
            if isRecording { toggleRecording() }
            renderer.suspended = true
            audioEngine.stop()
            // iPadOS may end a suspended app without telling it, so keep what's been measured so far.
            if let dir = diagnostics?.sessionDir { renderer.frameTrace.write(to: dir.appendingPathComponent("frames.csv")) }
        }
    }

    /// Frame generation is held off while the iPad is hot, so it cools down instead of iPadOS slowing everything.
    @Published private(set) var heldForHeat = false

    private func updateThermalHold() {
        let state = ProcessInfo.processInfo.thermalState
        let hold = state == .critical || state == .serious || (heldForHeat && state == .fair)
        guard hold != heldForHeat else { return }
        heldForHeat = hold
        log("App", "Thermal state \(state.rawValue): frame generation \(hold ? "held" : "allowed")")
        applySettings()
        if AppSettings.shared.frameGenMode != .off {
            showToast(hold ? "The iPad is hot, so extra frames are paused" : "The iPad has cooled down, extra frames are back")
        }
    }
    #endif

    func applySettings() {
        let s = AppSettings.shared
        renderer?.scaling = s.scaling
        renderer?.rotation = s.rotation
        renderer?.overscanPercent = s.overscanPercent
        renderer?.upscaler = s.upscaler
        renderer?.deband = s.deband
        renderer?.sharpness = s.sharpness
        renderer?.edr = s.edrExpansion
        renderer?.ambient = s.ambientBars
        renderer?.chromaUpsampling = s.chromaUpsampling
        renderer?.videoRange = s.videoRange
        renderer?.drawOnArrival = s.drawOnArrival
        #if os(macOS)
        renderer?.framePacing = s.framePacing
        #endif
        renderer?.lutPreset = s.lutPreset
        renderer?.lutIntensity = s.lutIntensity
        renderer?.customLUTPath = s.customLUTPath
        renderer?.splitScreenEnabled = s.splitScreenEnabled
        renderer?.splitScreenPosition = s.splitScreenPosition

        #if os(iOS)
        // The iPad's display can be told when to show a frame, which beats the Mac's tick-driven pacer.
        renderer?.framePacing = false
        if s.framePacing {
            renderer?.setPresentTiming(generating: .held, otherwise: .steady)
        } else {
            renderer?.setPresentTiming(generating: .steady, otherwise: .immediate)
        }
        frameGen?.mode = heldForHeat ? .off : s.frameGenMode
        #else
        frameGen?.mode = s.frameGenMode
        #endif
        frameGen?.targetMode = s.frameGenTarget
        frameGen?.videoRange = s.videoRange

        audioEngine.enabled = s.audioEnabled
        audioEngine.muted = s.audioMuted
        audioEngine.volume = Float(s.audioVolume)
        if s.audioSyncAuto {
            updateAutoLipSync(force: true)
        } else {
            appliedAudioDelayMs = s.audioDelayMs
            audioEngine.setDelayMs(s.audioDelayMs)
        }

        recordProcessed = s.recordProcessedOutput

        if captureSource != nil {
            if s.diagnosticsEnabled && diagnostics == nil {
                diagnostics = DiagnosticsRecorder(
                    sourceTitle: target.title,
                    snapshotIntervalSec: s.diagnosticsSnapshotIntervalSec,
                    maxAutoSnapshots: s.diagnosticsMaxSnapshots
                )
                lastSampleLogAt = 0
            } else if !s.diagnosticsEnabled && diagnostics != nil {
                diagnostics?.finish()
                diagnostics = nil
            }
        }
    }

    func updateTargetDisplaySize(_ size: CGSize) {
        frameGen?.setTargetDisplaySize(width: Int(size.width), height: Int(size.height))
    }

    func takeScreenshot() {
        guard let renderer else {
            showToast("No frame available yet")
            return
        }
        renderer.captureScreenshot { [weak self] url in
            Task { @MainActor [weak self] in
                if let url {
                    self?.showToast("Screenshot saved: \(url.lastPathComponent)")
                } else {
                    self?.showToast("No frame available yet")
                }
            }
        }
    }

    /// Full-size before/after PNGs every so often. Not on the iPad: each pair costs GPU time and storage mid-game.
    private static var takesAutoSnapshots: Bool {
        #if os(iOS)
        false
        #else
        true
        #endif
    }

    func captureReferenceSnapshotNow() {
        if diagnostics == nil {
            let s = AppSettings.shared
            diagnostics = DiagnosticsRecorder(
                sourceTitle: target.title,
                snapshotIntervalSec: s.diagnosticsSnapshotIntervalSec,
                maxAutoSnapshots: s.diagnosticsMaxSnapshots
            )
            lastSampleLogAt = 0
        }
        capturePair(isAuto: false, showToastOnSave: true)
    }

    private func capturePair(isAuto: Bool, showToastOnSave: Bool) {
        guard !snapshotInFlight, let renderer, let diag = diagnostics else { return }
        snapshotInFlight = true
        let snap = settingsSnapshot()
        let avgLat = renderer.avgLatencyMs
        renderer.captureReferencePair { [weak self, weak diag] pair in
            guard let pair, let diag else {
                Task { @MainActor [weak self] in
                    self?.snapshotInFlight = false
                    if showToastOnSave { self?.showToast("No frame available yet") }
                }
                return
            }
            diag.saveBeforeAfterPair(
                beforePB: pair.0,
                afterPB: pair.1,
                isAuto: isAuto,
                settings: snap,
                displayLatencyMs: avgLat
            ) { [weak self] idx, beforeURL, _, sharpGain in
                Task { @MainActor [weak self] in
                    self?.snapshotInFlight = false
                    if showToastOnSave {
                        let folder = beforeURL.deletingLastPathComponent().lastPathComponent
                        self?.showToast(String(format: "Saved Before/After #%d (×%.2f sharpness) → %@", idx, sharpGain, folder))
                    }
                }
            }
        }
    }

    private func settingsSnapshot() -> [String: String] {
        let s = AppSettings.shared
        return [
            "upscaler": s.upscaler.rawValue,
            "sharpness": "\(s.sharpness)",
            "deband": s.deband ? "on" : "off",
            "chromaUpsampling": s.chromaUpsampling ? "on" : "off",
            "lut": s.lutPreset.rawValue,
            "frameGen": s.frameGenMode.rawValue,
            "drawOnArrival": s.drawOnArrival ? "on" : "off",
            "framePacing": s.framePacing ? "on" : "off",
            "videoRange": s.videoRange.rawValue,
            "edr": s.edrExpansion.rawValue
        ]
    }

    func toggleRecording() {
        let s = AppSettings.shared
        if isRecording {
            recStateLock.lock(); _recordingActive = false; recStateLock.unlock()
            renderer?.onRecordingFrame = nil
            renderer?.recordingSize = nil
            isRecording = false
            recorder.stopRecording { [weak self] result in
                Task { @MainActor [weak self] in
                    switch result {
                    case .success(let r):
                        self?.showToast(String(format: "Recording saved: %@ (%d frames, %d dropped, %.1f s)",
                                               r.url.lastPathComponent, r.framesWritten, r.droppedTotal, r.durationSeconds))
                    case .failure(let err):
                        self?.showToast(err.localizedDescription)
                    }
                }
            }
        } else {
            let dims = renderer?.sourceDimensions ?? (1920, 1080)
            let drawDims = renderer?.drawableDimensions ?? (1920, 1080)
            let w = max(640, dims.0 > 0 ? dims.0 : s.preferredWidth)
            let h = max(360, dims.1 > 0 ? dims.1 : s.preferredHeight)
            let outW = s.recordProcessedOutput ? max(640, drawDims.0) : w
            let outH = s.recordProcessedOutput ? max(360, drawDims.1) : h
            recordProcessed = s.recordProcessedOutput
            var meta = settingsSnapshot()
            meta["mode"] = s.recordProcessedOutput ? "processed" : "raw"
            meta["source"] = target.title
            meta["inputResolution"] = "\(dims.0)×\(dims.1)"
            meta["pixelFormat"] = renderer?.pixelFormatName ?? "-"
            meta["appVersion"] = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
            recorder.onFailure = { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self, self.isRecording else { return }
                    self.showToast("Recording error: \(msg)")
                    self.toggleRecording()
                }
            }

            recorder.startRecording(width: outW, height: outH, codec: s.recordingCodec, metadata: meta) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch result {
                    case .success(let url):
                        if self.recordProcessed {
                            self.renderer?.recordingSize = (outW, outH)
                            self.renderer?.onRecordingFrame = { [weak self] pb, pts in
                                self?.recorder.appendVideo(pixelBuffer: pb, ptsSeconds: pts)
                            }
                        }
                        self.recStateLock.withLock { self._recordingActive = true }
                        self.isRecording = true
                        self.showToast("Recording → \(url.lastPathComponent)")
                    case .failure(let err):
                        self.showToast("Recording failed: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    // MARK: Lip-sync

    private var appliedAudioDelayMs: Double = 0
    private var outputDevice: LipSync.OutputDevice?
    private var outputDeviceCheckedAt: CFTimeInterval = 0

    private var audioSyncSummary: String {
        guard AppSettings.shared.audioSyncAuto else { return " · manual" }
        guard let dev = outputDevice else { return " · auto" }
        return String(format: " · auto: video %.0f − %@ %.0f ms", renderer?.avgContentLatencyMs ?? 0,
                      dev.isBluetooth ? "Bluetooth" : "output", dev.latencyMs)
    }

    /// Keeps the audio delay equal to video latency minus speaker latency (plus the user's trim).
    private func updateAutoLipSync(force: Bool) {
        let s = AppSettings.shared
        guard s.audioSyncAuto else { return }
        let now = CACurrentMediaTime()
        if force || now - outputDeviceCheckedAt > 5 {
            outputDeviceCheckedAt = now
            let dev = LipSync.defaultOutputDevice()
            if dev?.name != outputDevice?.name {
                log("Audio", String(format: "Output device: %@ (latency %.1f ms%@)", dev?.name ?? "none", dev?.latencyMs ?? 0,
                                    dev?.isBluetooth == true ? ", Bluetooth" : ""))
            }
            outputDevice = dev
        }
        let target = LipSync.autoDelayMs(videoLatencyMs: renderer?.avgContentLatencyMs ?? 0,
                                         outputLatencyMs: outputDevice?.latencyMs ?? 0,
                                         trimMs: s.audioTrimMs)
        if force || abs(target - appliedAudioDelayMs) >= LipSync.hysteresisMs {
            appliedAudioDelayMs = target
            audioEngine.setDelayMs(target)
        }
    }

    /// Present-interval jitter, display refresh and window visibility, so judder and throttled (hidden-window)
    /// samples can be told apart in metrics.jsonl.
    private func presentationExtras(_ renderer: MetalVideoRenderer) -> [String: Any] {
        let iv = renderer.presentIntervals
        var extra: [String: Any] = [
            "videoContentLatencyMs": (renderer.avgContentLatencyMs * 100).rounded() / 100,
            "audioOutputLatencyMs": ((outputDevice?.latencyMs ?? 0) * 100).rounded() / 100,
            "audioSyncAuto": AppSettings.shared.audioSyncAuto,
            "presentIntervalMs": (iv.mean * 100).rounded() / 100,
            "presentJitterMs": (iv.sd * 100).rounded() / 100,
            "presentP95Ms": (iv.p95 * 100).rounded() / 100
        ]
        #if os(iOS)
        let route = AVAudioSession.sharedInstance().currentRoute
        extra["thermalState"] = ProcessInfo.processInfo.thermalState.rawValue
        extra["lowPower"] = ProcessInfo.processInfo.isLowPowerModeEnabled
        extra["battery"] = (Double(UIDevice.current.batteryLevel) * 100).rounded()
        extra["charging"] = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        extra["audioRoute"] = "\(route.inputs.first?.portName ?? "no input") → \(route.outputs.first?.portName ?? "no output")"
        extra["audioState"] = audioEngine.stateSummary
        #else
        if let w = ViewerWindowRef.current {
            extra["windowVisible"] = w.occlusionState.contains(.visible)
            extra["fullscreen"] = w.styleMask.contains(.fullScreen)
            if let n = w.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               let mode = CGDisplayCopyDisplayMode(CGDirectDisplayID(n.uint32Value)) {
                extra["displayHz"] = (mode.refreshRate * 100).rounded() / 100
            }
        }
        #endif
        return extra
    }

    /// The height the stats line quotes. The Mac's screens are close to 16:9, so it's the drawable's; on the iPad's
    /// squarer screen a whole picture leaves bars, which aren't part of it.
    private static func pictureHeight(source: (Int, Int), screen: (Int, Int)) -> Int {
        #if os(iOS)
        guard AppSettings.shared.scaling == .fit, source.0 > 0 else { return screen.1 }
        return min(screen.1, Int((Double(screen.0) * Double(source.1) / Double(source.0)).rounded()))
        #else
        return screen.1
        #endif
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            if !Task.isCancelled { toastMessage = nil }
        }
    }
}

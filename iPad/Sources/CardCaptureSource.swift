import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore

/// Live video from a USB capture card on iPadOS, which exposes UVC cards as `.external` cameras.
///
/// Video only: the card's sound is a USB audio input that `CaptureAudioEngine` reads directly. The capture session is
/// told to leave the audio session alone so the two don't fight over the route.
///
/// Everything the card offers and everything that is chosen is logged, because cards differ and problems are usually
/// diagnosed from the log after the fact.
final class CardCaptureSource: NSObject, CaptureSource, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    var onVideoFrame: ((CapturedFrame) -> Void)?
    /// Unused here; see `CaptureAudioEngine.onCardPCM`.
    var onAudioPCM: ((UnsafePointer<Float>, Int, Double, Int, Int64) -> Void)?
    var onStateChange: ((CaptureSourceState) -> Void)?

    private let deviceID: String
    private let preferredWidth: Int, preferredHeight: Int
    private let preferredFPS: Double
    private let pixelFormatPref: PixelFormatPreference
    private let deviceTypes: [AVCaptureDevice.DeviceType]

    private let sessionQueue = DispatchQueue(label: "app.castlight.card.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "app.castlight.card.video", qos: .userInteractive)

    private var session: AVCaptureSession?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: DispatchSourceTimer?
    private var restarts = 0
    private var runningState: CaptureSourceState?
    private var toldNoPicture = false
    private var interrupted = false

    private let lock = NSLock()
    private var cancelled = false
    private var firstPtsNs: Int64?
    private var lastFrameAt: CFTimeInterval = 0
    private var sessionStartedAt: CFTimeInterval = 0
    private var activeFPS: Double = 60
    private var activeLabel = "Capture card"
    private var loggedFirstFrame = false
    private var lateFrames = 0
    /// Both permission questions have been answered; the card's sound can only be opened after that.
    var onAccessDecided: (@Sendable () -> Void)?

    init(deviceID: String, preferredWidth: Int, preferredHeight: Int, preferredFPS: Double, pixelFormatPref: PixelFormatPreference,
         deviceTypes: [AVCaptureDevice.DeviceType] = CardMonitor.deviceTypes) {
        self.deviceID = deviceID
        self.preferredWidth = preferredWidth
        self.preferredHeight = preferredHeight
        self.preferredFPS = preferredFPS
        self.pixelFormatPref = pixelFormatPref
        self.deviceTypes = deviceTypes
    }

    func start() {
        lock.withLock { cancelled = false; firstPtsNs = nil; loggedFirstFrame = false }
        onStateChange?(.requestingPermissions)
        Task {
            guard await CaptureAccess.request(.video) else {
                onStateChange?(.failed("CastLight isn't allowed to use the capture card. Turn on Camera for CastLight in the Settings app, under Apps."))
                return
            }
            // Without this the picture still works, silently.
            if !(await CaptureAccess.request(.audio)) { log("Capture", "Microphone access is off, so there's no sound from the card") }
            onAccessDecided?()
            sessionQueue.async { [weak self] in self?.configureAndStart() }
        }
    }

    func stop() {
        lock.withLock { cancelled = true }
        sessionQueue.async { [self] in
            tearDown()
            onStateChange?(.stopped)
        }
    }

    /// Host-clock seconds → nanoseconds on this source's media clock (the one `CapturedFrame.ptsNs` uses).
    func mediaClockNs(hostSeconds: Double) -> Int64 {
        let ns = Int64((hostSeconds * 1_000_000_000).rounded())
        return lock.withLock {
            if firstPtsNs == nil { firstPtsNs = ns }
            return ns - (firstPtsNs ?? ns)
        }
    }

    // MARK: Session

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func tearDown() {
        watchdog?.cancel(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let session, session.isRunning { session.stopRunning() }
        session = nil
        runningState = nil
    }

    private func configureAndStart() {
        guard !isCancelled else { return }
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: deviceTypes, mediaType: .video, position: .unspecified).devices
        guard let device = found.first(where: { $0.uniqueID == deviceID }) ?? found.first else {
            onStateChange?(.failed("The capture card isn't connected. Plug it into the iPad's USB-C port."))
            return
        }
        onStateChange?(.starting("Starting \(device.localizedName)…"))
        logFormats(of: device)

        let session = AVCaptureSession()
        session.automaticallyConfiguresApplicationAudioSession = false
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        session.beginConfiguration()
        // Keep the format chosen below; any other preset would replace it.
        if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }

        func fail(_ message: String) {
            session.commitConfiguration()
            log("Capture", "Failed: \(message)")
            onStateChange?(.failed(message))
        }

        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: device) } catch {
            return fail("\(device.localizedName) can't be opened: \(error.localizedDescription)")
        }
        guard session.canAddInput(input) else { return fail("\(device.localizedName) can't be used as a video input.") }
        session.addInput(input)

        let chosen = CaptureFormatPicker.pickFormat(device: device, width: preferredWidth, height: preferredHeight,
                                                    fps: preferredFPS, pref: pixelFormatPref)
        if let chosen { apply(chosen, to: device) }

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        guard session.canAddOutput(output) else { return fail("\(device.localizedName) doesn't deliver video frames.") }
        session.addOutput(output)
        choosePixelFormat(output, device: device)
        output.setSampleBufferDelegate(self, queue: videoQueue)

        // Lets the game keep running next to another app in Split View. Only offered to some apps, so ask first.
        if session.isMultitaskingCameraAccessSupported {
            session.isMultitaskingCameraAccessEnabled = true
        }
        log("Capture", "Split View capture \(session.isMultitaskingCameraAccessSupported ? "enabled" : "not available")")
        session.commitConfiguration()

        self.session = session
        observe(session)
        lock.withLock { lastFrameAt = 0; sessionStartedAt = CACurrentMediaTime() }
        do { try CaptureCalls.start(session) } catch {
            tearDown()
            onStateChange?(.failed("Capture couldn't start: \(error.localizedDescription)"))
            return
        }

        // Check the mode survived the start; put it back once if it didn't.
        if let chosen, device.activeFormat != chosen.format || abs(Self.fps(device) - chosen.fps) > 1 {
            log("Capture", "Mode changed on start to \(Self.describe(device.activeFormat)) @ \(Self.fps(device)); re-applying")
            apply(chosen, to: device)
        }
        let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let fps = Self.fps(device)
        let fourCC = fourCCString(CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription))
        lock.withLock {
            activeFPS = fps
            activeLabel = "\(device.localizedName) (\(size.width)×\(size.height) \(fourCC))"
        }
        log("Capture", String(format: "Running %@ at %.2f fps", activeLabel, fps))
        runningState = .running(width: Int(size.width), height: Int(size.height), fps: fps, format: fourCC)
        toldNoPicture = false
        startWatchdog()
    }

    private func apply(_ chosen: CaptureFormatPicker.ChosenFormat, to device: AVCaptureDevice) {
        do {
            try CaptureCalls.setFormat(chosen.format, frameDuration: chosen.frameDuration, on: device)
            log("Capture", String(format: "Chose %@ at %.2f fps", Self.describe(chosen.format), chosen.fps))
        } catch {
            log("Capture", "Setting \(Self.describe(chosen.format)) at \(chosen.fps) fps failed: \(error.localizedDescription)")
        }
    }

    /// Asks for frames in the card's own layout when the output offers it (no conversion), else the closest layout the
    /// renderer reads: 4:2:2 keeps the most colour detail, then 4:2:0.
    private func choosePixelFormat(_ output: AVCaptureVideoDataOutput, device: AVCaptureDevice) {
        let offered = output.availableVideoPixelFormatTypes
        let native = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
        let readable: [OSType] = [
            kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_422YpCbCr8,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_32BGRA,
        ]
        let order = (readable.contains(native) ? [native] : []) + readable
        log("Capture", "Output offers \(offered.map(fourCCString).joined(separator: ", ")); the card's mode is \(fourCCString(native))")
        for format in order where offered.contains(format) {
            do {
                try CaptureCalls.setPixelFormat(format, on: output)
                log("Capture", "Receiving frames as \(fourCCString(format))")
                return
            } catch {
                log("Capture", "\(fourCCString(format)) refused: \(error.localizedDescription)")
            }
        }
        log("Capture", "No preferred layout accepted; using the output's default")
    }

    private func observe(_ session: AVCaptureSession) {
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
                let error = n.userInfo?[AVCaptureSessionErrorKey] as? AVError
                log("Capture", "Session error: \(error?.localizedDescription ?? "unknown") (\(error?.code.rawValue ?? 0))")
                self?.sessionQueue.async { self?.restart(why: "session error") }
            },
            nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] n in
                let raw = n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
                let reason = raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
                log("Capture", "Interrupted (reason \(raw ?? -1))")
                self?.sessionQueue.async { self?.wasInterrupted(reason) }
            },
            nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
                log("Capture", "Interruption ended")
                self?.sessionQueue.async { self?.interruptionEnded() }
            },
        ]
    }

    private func wasInterrupted(_ reason: AVCaptureSession.InterruptionReason?) {
        interrupted = true
        switch reason {
        case .videoDeviceNotAvailableWithMultipleForegroundApps:
            onStateChange?(.starting("iPadOS pauses the capture card while another app shares the screen. Make CastLight full screen to carry on."))
        case .videoDeviceInUseByAnotherClient:
            onStateChange?(.starting("Another app is using the capture card. Close it to carry on."))
        case .videoDeviceNotAvailableDueToSystemPressure:
            onStateChange?(.starting("The iPad is too hot, so iPadOS paused the capture card. It carries on once the iPad cools down."))
        default:
            break   // in the background: nothing to show
        }
    }

    private func interruptionEnded() {
        interrupted = false
        lock.withLock { lastFrameAt = 0; sessionStartedAt = CACurrentMediaTime() }
        if let session, !session.isRunning { try? CaptureCalls.start(session) }
    }

    private func restart(why: String) {
        guard !isCancelled else { return }
        restarts += 1
        log("Capture", "Restarting capture (\(why), attempt \(restarts))")
        tearDown()
        let wait = min(5.0, 0.5 * Double(restarts))
        sessionQueue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.configureAndStart() }
    }

    /// Reports `running` when frames actually arrive, and says so when they don't.
    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: sessionQueue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.25, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.checkFrames() }
        watchdog = t
        t.resume()
    }

    private var reportedRunning = false

    private func checkFrames() {
        guard !isCancelled, !interrupted, let running = runningState else { return }
        let now = CACurrentMediaTime()
        let (last, started) = lock.withLock { (lastFrameAt, sessionStartedAt) }
        let quietFor = now - (last > 0 ? last : started)
        if last > 0, quietFor < 1.5 {
            if !reportedRunning || toldNoPicture {
                reportedRunning = true
                toldNoPicture = false
                restarts = 0
                onStateChange?(running)
            }
        } else if quietFor > 2.5, !toldNoPicture {
            toldNoPicture = true
            log("Capture", "No frames for \(String(format: "%.1f", quietFor)) s")
            onStateChange?(.starting("The card is connected but isn't sending a picture. Check that the console is on and its HDMI cable is in the card's input."))
        } else if quietFor > 9 {
            restart(why: "no frames")
        }
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let (fps, label, first) = lock.withLock {
            lastFrameAt = now
            let first = !loggedFirstFrame
            loggedFirstFrame = true
            return (activeFPS, activeLabel, first)
        }
        if first { logFirstFrame(pb, pts: pts, now: now) }
        onVideoFrame?(CapturedFrame(pixelBuffer: pb, ptsNs: mediaClockNs(hostSeconds: pts), arrivedAt: now, nominalFPS: fps, sourceLabel: label))
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lateFrames += 1
        if lateFrames == 1 || lateFrames % 100 == 0 {
            let why = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil)
            log("Capture", "\(lateFrames) frame(s) dropped before reaching the app (\(why.map { "\($0)" } ?? "no reason given"))")
        }
    }

    // MARK: Logging

    private func logFirstFrame(_ pb: CVPixelBuffer, pts: Double, now: Double) {
        func tag(_ key: CFString) -> String { (CVBufferCopyAttachment(pb, key, nil) as? String) ?? "untagged" }
        log("Capture", "First frame: \(CVPixelBufferGetWidth(pb))×\(CVPixelBufferGetHeight(pb)) "
            + "\(fourCCString(CVPixelBufferGetPixelFormatType(pb))), matrix \(tag(kCVImageBufferYCbCrMatrixKey)), "
            + "transfer \(tag(kCVImageBufferTransferFunctionKey)), primaries \(tag(kCVImageBufferColorPrimariesKey)), "
            + String(format: "%.1f ms after its timestamp", (now - pts) * 1000))
    }

    private func logFormats(of device: AVCaptureDevice) {
        log("Capture", "Card: \(device.localizedName), \(device.manufacturer), model \(device.modelID), \(device.formats.count) modes")
        for f in device.formats {
            let rates = f.videoSupportedFrameRateRanges.map { r in
                r.minFrameRate == r.maxFrameRate ? String(format: "%.2f", r.maxFrameRate) : String(format: "%.2f–%.2f", r.minFrameRate, r.maxFrameRate)
            }
            log("Capture", "  \(Self.describe(f)) @ \(rates.joined(separator: ", "))")
        }
    }

    private static func describe(_ f: AVCaptureDevice.Format) -> String {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return "\(d.width)×\(d.height) \(fourCCString(CMFormatDescriptionGetMediaSubType(f.formatDescription)))"
    }

    private static func fps(_ device: AVCaptureDevice) -> Double {
        let s = device.activeVideoMinFrameDuration.seconds
        return s > 0 ? 1 / s : 60
    }
}

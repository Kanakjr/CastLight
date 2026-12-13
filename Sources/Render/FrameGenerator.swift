import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
import QuartzCore

/// Unified 2x Frame Generation pipeline sitting between any `CaptureSource` and `MetalVideoRenderer`.
///
/// Features:
/// - **Smart 30-in-60 HDMI repeat detection**: Recognizes duplicated frames emitted when a 30 fps console game
///   runs over a 60 Hz HDMI link (like GTA VI Quality Mode) and drops duplicates while holding the next real frame.
/// - **Three real-time engines**:
///   1. **Apple ML (`VTLowLatencyFrameInterpolation`)**: Works up to 1080p on Apple M4 (~4 ms at 720p, ~11.8 ms at 1080p).
///   2. **MetalFX Optical Flow (`MTLFXFrameInterpolator` + GPU Pyramid Flow)**: Works at any resolution (including 2560×1440 @ 30→60 fps).
///   3. **Fast Metal Optical Flow**: Bidirectional GPU warp synthesis (~2–3 ms) for 60→120 fps or low overhead.
final class FrameGenerator: @unchecked Sendable {
    private let renderer: MetalVideoRenderer
    private let opticalFlow: OpticalFlowEngine?
    private let queue = DispatchQueue(label: "app.castlight.framegen", qos: .userInteractive)
    private let releaseQueue = DispatchQueue(label: "app.castlight.framegen.release", qos: .userInteractive)
    private let holdLock = NSLock()
    private let lock = NSLock()

    // Live configuration
    private var _mode: FrameGenEngineMode = .autoSmart
    private var _targetMode: FrameGenTargetMode = .thirtyFPSOnly
    private var _videoRange: VideoRange = .auto
    private var _targetSize: (Int, Int) = (2560, 1440)
    private var _status = "off"
    private var _gameFPS: Double = 0
    private var _shownFPS: Double = 0
    private var _processMs: Double = 0

    // Queue-only state
    private var vtEngine: AnyObject?
    private var vtUnsupportedSize: (w: Int, h: Int)?
    private var previous: (frame: CapturedFrame, signature: [UInt8])?
    private var lastSignature: [UInt8]?
    private var held: CapturedFrame?
    private var holdGeneration = 0
    private var intervalEMA: Double?
    private var processEMA: Double?
    private var sawRepeatsRecent = 0
    private var uniqueWindow = 0
    private var generatedWindow = 0
    private var windowStart = CACurrentMediaTime()

    init(renderer: MetalVideoRenderer) {
        self.renderer = renderer
        self.opticalFlow = try? OpticalFlowEngine(device: renderer.device, library: renderer.shaderLibrary)
    }

    var mode: FrameGenEngineMode {
        get { lock.lock(); defer { lock.unlock() }; return _mode }
        set {
            lock.lock(); let changed = newValue != _mode; _mode = newValue; lock.unlock()
            if changed { queue.async { [weak self] in self?.resetState(status: newValue == .off ? "off" : "priming") } }
        }
    }

    var targetMode: FrameGenTargetMode {
        get { lock.lock(); defer { lock.unlock() }; return _targetMode }
        set { lock.lock(); _targetMode = newValue; lock.unlock() }
    }

    var videoRange: VideoRange {
        get { lock.lock(); defer { lock.unlock() }; return _videoRange }
        set { lock.lock(); _videoRange = newValue; lock.unlock() }
    }

    func setTargetDisplaySize(width: Int, height: Int) {
        lock.lock(); _targetSize = (max(640, width), max(360, height)); lock.unlock()
    }

    var status: String { lock.lock(); defer { lock.unlock() }; return _status }
    var gameFPS: Double { lock.lock(); defer { lock.unlock() }; return _gameFPS }
    var processMs: Double { lock.lock(); defer { lock.unlock() }; return _processMs }

    func reset() {
        queue.async { [weak self] in self?.resetState(status: "reset") }
    }

    func ingest(_ frame: CapturedFrame) {
        let currentMode = mode
        guard currentMode != .off else {
            renderer.enqueue(RenderInputFrame(source: .pixelBuffer(frame.pixelBuffer), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
            setStatus("off", gameFPS: frame.nominalFPS, procMs: 0)
            return
        }
        queue.async { [weak self] in self?.processOnQueue(frame) }
    }

    private func setStatus(_ s: String, gameFPS: Double? = nil, procMs: Double? = nil) {
        lock.lock()
        _status = s
        if let gameFPS { _gameFPS = gameFPS }
        if let procMs { _processMs = procMs }
        lock.unlock()
    }

    private func resetState(status: String) {
        flushHeld()
        previous = nil
        lastSignature = nil
        intervalEMA = nil
        processEMA = nil
        sawRepeatsRecent = 0
        setStatus(status)
    }

    private func flushHeld() {
        let h: CapturedFrame? = holdLock.withLock {
            holdGeneration += 1
            let item = held
            held = nil
            return item
        }
        if let h {
            renderer.enqueue(RenderInputFrame(source: .pixelBuffer(h.pixelBuffer), ptsNs: h.ptsNs, arrivedAt: h.arrivedAt, isGenerated: false))
        }
    }

    private var hasScheduledHold: Bool {
        holdLock.withLock { held != nil }
    }

    private func passThrough(_ frame: CapturedFrame, status: String) {
        flushHeld()
        previous = nil
        setStatus(status)
        renderer.enqueue(RenderInputFrame(source: .pixelBuffer(frame.pixelBuffer), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
    }

    private func processOnQueue(_ frame: CapturedFrame) {
        let currentMode = mode
        let currentTarget = targetMode
        guard currentMode != .off else {
            passThrough(frame, status: "off"); return
        }

        let pb = frame.pixelBuffer
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let sig = Self.lumaSignature(pb)

        // Detect repeated HDMI frames (30 fps game inside 60 Hz signal)
        if let last = lastSignature, Self.isSameFrame(last, sig) {
            sawRepeatsRecent = min(30, sawRepeatsRecent + 2)
            // Drop repeat while a real frame is already scheduled in `held`; otherwise pass still menus through!
            if !hasScheduledHold {
                renderer.enqueue(RenderInputFrame(source: .pixelBuffer(pb), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
            }
            return
        }
        sawRepeatsRecent = max(0, sawRepeatsRecent - 1)
        lastSignature = sig

        let now = CACurrentMediaTime()
        uniqueWindow += 1
        if now - windowStart >= 1.0 {
            let gFPS = Double(uniqueWindow) / (now - windowStart)
            let genFPS = Double(generatedWindow) / (now - windowStart)
            lock.lock(); _gameFPS = gFPS; _shownFPS = gFPS + genFPS; lock.unlock()
            uniqueWindow = 0; generatedWindow = 0; windowStart = now
        }

        guard let prev = previous else {
            previous = (frame, sig)
            flushHeld()
            renderer.enqueue(RenderInputFrame(source: .pixelBuffer(pb), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
            return
        }

        let dt = Double(frame.ptsNs - prev.frame.ptsNs) / 1_000_000_000.0
        previous = (frame, sig)

        guard dt > 0.004, dt < 0.12 else {
            flushHeld()
            renderer.enqueue(RenderInputFrame(source: .pixelBuffer(pb), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
            return
        }
        intervalEMA = intervalEMA.map { $0 * 0.9 + dt * 0.1 } ?? dt
        let interval = intervalEMA!

        // In `thirtyFPSOnly` mode, bypass native 60 fps games (< 22 ms between unique frames) so we add 0 ms input lag.
        if currentTarget == .thirtyFPSOnly && interval < 0.022 && sawRepeatsRecent == 0 {
            flushHeld()
            renderer.enqueue(RenderInputFrame(source: .pixelBuffer(pb), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
            setStatus("bypassed (native \(Int((1 / interval).rounded())) fps)", gameFPS: 1.0 / interval, procMs: 0)
            return
        }

        if let p = processEMA, p > interval * 0.85 {
            flushHeld()
            renderer.enqueue(RenderInputFrame(source: .pixelBuffer(pb), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
            setStatus(String(format: "paused (%.0f ms > frame budget)", p * 1000))
            processEMA = p * 0.95
            return
        }

        let resolvedEngine = resolveEngine(mode: currentMode, width: w, height: h)
        let t0 = CACurrentMediaTime()
        let midSource = generateMidpoint(prev: prev.frame, curr: frame, engine: resolvedEngine, interval: interval)
        let took = CACurrentMediaTime() - t0

        guard let midSource else {
            flushHeld()
            renderer.enqueue(RenderInputFrame(source: .pixelBuffer(pb), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
            return
        }

        // Flush any stale un-released previous frame right before emitting the next midpoint (not before compute,
        // so the previous frame can release on its half-interval beat on `releaseQueue` while `generateMidpoint` runs).
        flushHeld()

        processEMA = processEMA.map { $0 * 0.9 + took * 0.1 } ?? took
        generatedWindow += 1

        let midPtsNs = prev.frame.ptsNs + (frame.ptsNs - prev.frame.ptsNs) / 2
        renderer.enqueue(RenderInputFrame(source: midSource, ptsNs: midPtsNs, arrivedAt: frame.arrivedAt, isGenerated: true))

        // Midpoints M_i and M_{i+1} emit one `interval` apart regardless of model compute time `took`, so scheduling
        // the real frame `interval / 2` after M_i on `releaseQueue` gives even 60 fps pacing without `pending` collisions.
        let halfDelay = min(0.030, max(0.004, interval * 0.5))
        let gen: Int = holdLock.withLock {
            held = frame
            holdGeneration += 1
            return holdGeneration
        }
        releaseQueue.asyncAfter(deadline: .now() + halfDelay) { [weak self] in
            guard let self else { return }
            let releaseFrame: CapturedFrame? = self.holdLock.withLock {
                guard self.holdGeneration == gen, let h = self.held else { return nil }
                self.held = nil
                return h
            }
            if let h = releaseFrame {
                self.renderer.enqueue(RenderInputFrame(source: .pixelBuffer(h.pixelBuffer), ptsNs: h.ptsNs, arrivedAt: h.arrivedAt, isGenerated: false))
            }
        }

        let gameRate = 1.0 / interval
        setStatus(
            String(format: "%@ · %.0f→%.0f fps · %.1f ms (+%.0f ms lag)",
                   resolvedEngine.shortLabel, gameRate, gameRate * 2.0, (processEMA ?? took) * 1000, max(interval / 2.0, processEMA ?? took) * 1000),
            gameFPS: gameRate,
            procMs: (processEMA ?? took) * 1000
        )
    }

    private func resolveEngine(mode: FrameGenEngineMode, width: Int, height: Int) -> FrameGenEngineMode {
        switch mode {
        case .autoSmart:
            let vtSupportedHere: Bool = {
                if #available(macOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
                return false
            }()
            let isVTUnsupported = vtUnsupportedSize.map { $0.w == width && $0.h == height } ?? false
            if vtSupportedHere, width <= 1920, height <= 1080, !isVTUnsupported {
                return .appleML
            }
            return .metalOpticalFlowQuality
        default:
            return mode
        }
    }

    private func generateMidpoint(prev: CapturedFrame, curr: CapturedFrame, engine: FrameGenEngineMode, interval: Double) -> RenderFrameSource? {
        let w = CVPixelBufferGetWidth(curr.pixelBuffer), h = CVPixelBufferGetHeight(curr.pixelBuffer)
        switch engine {
        case .appleML:
            if #available(macOS 26.0, *) {
                var eng = vtEngine as? VTFrameInterpolatorSession
                if eng == nil || eng!.width != w || eng!.height != h {
                    eng = VTFrameInterpolatorSession(width: w, height: h)
                    vtEngine = eng
                }
                if let eng {
                    switch eng.state {
                    case .loading:
                        setStatus("loading Apple ML for \(w)×\(h)…")
                        return nil
                    case .failed:
                        vtUnsupportedSize = (w, h)
                        // Seamless fallback to GPU Optical Flow
                        return generateMidpoint(prev: prev, curr: curr, engine: .metalOpticalFlowQuality, interval: interval)
                    case .ready:
                        if let outPB = eng.interpolate(prev.pixelBuffer, curr.pixelBuffer, prevPTS: prev.ptsNs, pts: curr.ptsNs) {
                            return .pixelBuffer(outPB)
                        }
                        return nil
                    }
                }
            }
            return generateMidpoint(prev: prev, curr: curr, engine: .metalOpticalFlowQuality, interval: interval)

        case .metalOpticalFlowQuality, .fastMetalOpticalFlow:
            guard let opticalFlow else { return nil }
            lock.lock(); let vr = _videoRange; lock.unlock()
            let hq = (engine == .metalOpticalFlowQuality)
            guard let tex = opticalFlow.interpolate(
                previous: prev.pixelBuffer, current: curr.pixelBuffer,
                videoRange: vr, highQuality: hq, phase: 0.5
            ) else { return nil }
            return .gpuTexture(tex, rawPixelBuffer: curr.pixelBuffer, sourceWidth: w, sourceHeight: h, preUpscaled: false)

        case .off, .autoSmart:
            return nil
        }
    }

    // MARK: Repeat-frame luma grid signature (420v / 420f / yuvs / 2vuy / BGRA)

    static let gridW = 160, gridH = 90

    static func lumaSignature(_ pb: CVPixelBuffer) -> [UInt8] {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard w >= 4, h >= 4 else { return [] }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        var out = [UInt8](repeating: 0, count: gridW * gridH)

        if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else { return [] }
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            for gy in 0..<gridH {
                let y = min(h - 2, (gy * 2 + 1) * h / (gridH * 2))
                for gx in 0..<gridW {
                    let x = min(w - 2, (gx * 2 + 1) * w / (gridW * 2))
                    let o = y * bpr + x
                    out[gy * gridW + gx] = UInt8((Int(base[o]) + Int(base[o + 1]) + Int(base[o + bpr]) + Int(base[o + bpr + 1])) >> 2)
                }
            }
            return out
        }

        if fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8 {
            guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return [] }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let yOff = (fmt == kCVPixelFormatType_422YpCbCr8) ? 1 : 0
            for gy in 0..<gridH {
                let y = min(h - 1, (gy * 2 + 1) * h / (gridH * 2))
                let row = base + y * bpr
                for gx in 0..<gridW {
                    let x = min(w - 2, (gx * 2 + 1) * w / (gridW * 2))
                    let y0 = Int(row[x * 2 + yOff])
                    let y1 = Int(row[(x + 1) * 2 + yOff])
                    out[gy * gridW + gx] = UInt8((y0 + y1) >> 1)
                }
            }
            return out
        }

        if fmt == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return [] }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for gy in 0..<gridH {
                let y = min(h - 1, (gy * 2 + 1) * h / (gridH * 2))
                let row = base + y * bpr
                for gx in 0..<gridW {
                    let x = min(w - 1, (gx * 2 + 1) * w / (gridW * 2))
                    let p = row + x * 4
                    // Fast luma approx (R*77 + G*150 + B*29) >> 8
                    out[gy * gridW + gx] = UInt8((Int(p[2]) * 77 + Int(p[1]) * 150 + Int(p[0]) * 29) >> 8)
                }
            }
            return out
        }
        return []
    }

    static func isSameFrame(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        var sum = 0, mx = 0
        for i in 0..<a.count {
            let d = abs(Int(a[i]) - Int(b[i]))
            sum += d
            if d > mx { mx = d }
        }
        // Tolerates tiny HDMI capture card ADC noise while catching small object/HUD motion.
        return Double(sum) / Double(a.count) < 0.85 && mx < 9
    }
}

/// VideoToolbox `VTLowLatencyFrameInterpolation` session wrapper (macOS 26+).
@available(macOS 26.0, *)
final class VTFrameInterpolatorSession: @unchecked Sendable {
    enum State { case loading, ready, failed(String) }
    let width: Int, height: Int
    private let lock = NSLock()
    private var _state: State = .loading
    var state: State { lock.lock(); defer { lock.unlock() }; return _state }

    private let processor = VTFrameProcessor()
    private var srcPool: CVPixelBufferPool?
    private var dstPool: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private var lastConverted: (pts: Int64, buffer: CVPixelBuffer)?

    init(width: Int, height: Int) {
        self.width = width; self.height = height
        DispatchQueue.global(qos: .userInitiated).async { [self] in start() }
    }

    deinit { processor.endSession() }

    private func start() {
        let t0 = Date()
        guard let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1) else {
            set(.failed("\(width)×\(height) unsupported")); return
        }
        do {
            try processor.startSession(configuration: cfg)
            srcPool = Self.pool(cfg.sourcePixelBufferAttributes)
            dstPool = Self.pool(cfg.destinationPixelBufferAttributes)
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
            guard srcPool != nil, dstPool != nil, transfer != nil else { set(.failed("buffer pool")); return }
            guard let a = alloc(srcPool), let b = alloc(srcPool), let d = alloc(dstPool) else { set(.failed("alloc")); return }
            if let err = run(previous: a, source: b, into: d, prevPTS: 0, pts: 16_666_667) {
                log("Render", "VT ML FrameInterp refused \(width)×\(height): \(err.localizedDescription)")
                set(.failed(err.localizedDescription))
                return
            }
            log("Render", "VT ML FrameInterp ready for \(width)×\(height) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            set(.ready)
        } catch {
            log("Render", "VT ML FrameInterp start failed: \(error.localizedDescription)")
            set(.failed(error.localizedDescription))
        }
    }

    private func set(_ s: State) { lock.lock(); _state = s; lock.unlock() }

    private static func pool(_ attrs: [String: Any]) -> CVPixelBufferPool? {
        var a = attrs
        a[kCVPixelBufferMetalCompatibilityKey as String] = true
        a[kCVPixelBufferIOSurfacePropertiesKey as String] = [:]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 6] as CFDictionary, a as CFDictionary, &pool)
        return pool
    }

    private func alloc(_ pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    private func converted(_ source: CVPixelBuffer, pts: Int64) -> CVPixelBuffer? {
        if let c = lastConverted, c.pts == pts { return c.buffer }
        guard let out = alloc(srcPool), let transfer,
              VTPixelTransferSessionTransferImage(transfer, from: source, to: out) == noErr else { return nil }
        return out
    }

    func interpolate(_ a: CVPixelBuffer, _ b: CVPixelBuffer, prevPTS: Int64, pts: Int64) -> CVPixelBuffer? {
        guard case .ready = state,
              let ca = converted(a, pts: prevPTS),
              let cb = converted(b, pts: pts),
              let dst = alloc(dstPool) else { return nil }
        lastConverted = (pts, cb)
        if let err = run(previous: ca, source: cb, into: dst, prevPTS: prevPTS, pts: pts) {
            if !(err is Timeout) { set(.failed(err.localizedDescription)) }
            return nil
        }
        CVBufferPropagateAttachments(b, dst)
        return dst
    }

    private func run(previous: CVPixelBuffer, source: CVPixelBuffer, into dst: CVPixelBuffer, prevPTS: Int64, pts: Int64) -> Error? {
        let t = { (ns: Int64) in CMTime(value: ns, timescale: 1_000_000_000) }
        guard let src = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: t(pts)),
              let prev = VTFrameProcessorFrame(buffer: previous, presentationTimeStamp: t(prevPTS)),
              let out = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: t(prevPTS + (pts - prevPTS) / 2)),
              let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: src, previousFrame: prev, interpolationPhase: [0.5], destinationFrames: [out]) else {
            return SetupErr()
        }
        let sema = DispatchSemaphore(value: 0)
        let box = ErrBox()
        processor.process(parameters: params) { _, err in
            box.error = err
            sema.signal()
        }
        guard sema.wait(timeout: .now() + 0.06) == .success else { return Timeout() }
        return box.error
    }

    private final class ErrBox: @unchecked Sendable { var error: Error? }
    private struct Timeout: LocalizedError { var errorDescription: String? { "timed out" } }
    private struct SetupErr: LocalizedError { var errorDescription: String? { "frame setup failed" } }
}

import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
import QuartzCore

/// Unified 2x Frame Generation pipeline sitting between any `CaptureSource` and `MetalVideoRenderer`.
///
/// - **Cadence detection**: classifies the gaps between unique frames. A 30 fps console game over a 60 Hz HDMI link
///   sends every frame twice (gaps of 2 source frames): only then does `thirtyFPSOnly` generate frames. Native 60 fps
///   content (gaps of 1 frame, including menus that are mostly still) and still pictures are passed straight through.
/// - **Clock-locked output**: a generated midpoint and the real frame after it are released at fixed offsets from the
///   source frame's own capture-clock time (`D` and `D + 1 frame`), where `D` is the measured p90 time to produce a
///   midpoint. Output therefore follows the HDMI 60 Hz clock instead of the jitter of the interpolation engine.
/// - **Engines**: Apple ML `VTLowLatencyFrameInterpolation` (≤1080p, macOS 26) and the GPU optical-flow engine
///   (any resolution; quality and fast variants).
final class FrameGenerator: @unchecked Sendable {
    enum Cadence: Equatable, Sendable {
        case priming      // not enough unique frames yet
        case native       // unique frames back to back (native 60 fps, or a mostly still menu animating at 60)
        case gameLike     // unique frames every 2–3 source frames (30 or 20 fps game inside a 60 Hz signal)
        case irregular    // anything else
    }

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
    private var _cadence: Cadence = .priming

    // Queue-only state
    private var vtEngine: AnyObject?
    private var vtUnsupportedSize: (w: Int, h: Int)?
    private var previous: (frame: CapturedFrame, signature: [UInt8])?
    private var lastSignature: [UInt8]?
    private var uniqueGaps: [Double] = []          // seconds between recent unique frames, newest last
    private var lastUniquePtsNs: Int64?
    private var hostOffsets: [Double] = []         // arrivedAt − pts, for mapping the capture clock to host time
    private var readyDelays: [Double] = []         // capture time → midpoint ready, recent samples
    private var computeEMA: Double?
    private var uniqueWindow = 0
    private var generatedWindow = 0
    private var windowStart = CACurrentMediaTime()

    // Frames scheduled on `releaseQueue` but not yet handed to the renderer (guarded by `holdLock`).
    private var pending: [(id: Int, frame: RenderInputFrame)] = []
    private var nextPendingID = 0

    static let gapHistory = 12
    static let stillAfter = 0.25

    /// Observer for every frame handed to the renderer (tests and diagnostics measure output cadence with it).
    var onEmit: (@Sendable (RenderInputFrame, CFTimeInterval) -> Void)?

    private func emit(_ frame: RenderInputFrame) {
        renderer.enqueue(frame)
        onEmit?(frame, CACurrentMediaTime())
    }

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
    var cadence: Cadence { lock.lock(); defer { lock.unlock() }; return _cadence }

    func reset() {
        queue.async { [weak self] in self?.resetState(status: "reset") }
    }

    func ingest(_ frame: CapturedFrame) {
        let currentMode = mode
        guard currentMode != .off else {
            emit(RenderInputFrame(source: .pixelBuffer(frame.pixelBuffer), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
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
        flushPending()
        previous = nil
        lastSignature = nil
        uniqueGaps.removeAll()
        lastUniquePtsNs = nil
        hostOffsets.removeAll()
        readyDelays.removeAll()
        computeEMA = nil
        lock.lock(); _cadence = .priming; lock.unlock()
        setStatus(status)
    }

    /// Hands every scheduled-but-unreleased frame to the renderer now, in order, and cancels their timers.
    private func flushPending() {
        let items: [RenderInputFrame] = holdLock.withLock {
            let f = pending.map(\.frame)
            pending.removeAll()
            return f
        }
        items.forEach(emit)
    }

    private var hasPending: Bool { holdLock.withLock { !pending.isEmpty } }

    /// Releases `frame` on `releaseQueue` at host time `at` (immediately if that time has passed). Release order
    /// always follows scheduling order.
    private func schedule(_ frame: RenderInputFrame, at: CFTimeInterval) {
        let id: Int = holdLock.withLock {
            nextPendingID += 1
            pending.append((nextPendingID, frame))
            return nextPendingID
        }
        let delay = max(0, at - CACurrentMediaTime())
        // Strict one-shot timer: `asyncAfter` may be coalesced by several ms, which shows up as output judder.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: releaseQueue)
        timer.schedule(deadline: .now() + delay, leeway: .microseconds(100))
        timer.setEventHandler { [weak self, timer] in
            timer.cancel()
            guard let self else { return }
            let ready: [RenderInputFrame] = self.holdLock.withLock {
                guard let idx = self.pending.firstIndex(where: { $0.id == id }) else { return [] }
                // Anything scheduled before this one goes out first (keeps order if timers fire together).
                let out = self.pending[...idx].map(\.frame)
                self.pending.removeFirst(idx + 1)
                return out
            }
            ready.forEach(self.emit)
        }
        timer.resume()
    }

    private func passThrough(_ frame: CapturedFrame) {
        flushPending()
        emit(RenderInputFrame(source: .pixelBuffer(frame.pixelBuffer), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
    }

    /// Classifies recent unique-frame gaps (in seconds) for a signal with `framePeriod` seconds per source frame.
    static func classify(gaps: [Double], framePeriod: Double) -> Cadence {
        guard gaps.count >= 6, framePeriod > 0 else { return .priming }
        var oneFrame = 0, twoOrThree = 0
        for g in gaps {
            let frames = g / framePeriod
            if frames < 1.5 { oneFrame += 1 } else if frames < 3.5 { twoOrThree += 1 }
        }
        let n = Double(gaps.count)
        if Double(oneFrame) / n >= 0.5 { return .native }
        if Double(twoOrThree) / n >= 0.6, Double(oneFrame) / n <= 0.25 { return .gameLike }
        return .irregular
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
    }

    private func updateWindow(unique: Bool, now: Double) {
        if unique { uniqueWindow += 1 }
        guard now - windowStart >= 1.0 else { return }
        let gFPS = Double(uniqueWindow) / (now - windowStart)
        let genFPS = Double(generatedWindow) / (now - windowStart)
        lock.lock(); _gameFPS = gFPS; _shownFPS = gFPS + genFPS; lock.unlock()
        uniqueWindow = 0; generatedWindow = 0; windowStart = now
    }

    private func processOnQueue(_ frame: CapturedFrame) {
        let currentMode = mode
        let currentTarget = targetMode
        guard currentMode != .off else {
            passThrough(frame); setStatus("off"); return
        }

        let pb = frame.pixelBuffer
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let framePeriod = 1.0 / (frame.nominalFPS > 1 ? frame.nominalFPS : 60)
        let ptsSec = Double(frame.ptsNs) / 1_000_000_000.0
        let now = CACurrentMediaTime()

        // Capture clock → host clock: the smallest recent (arrival − pts) is the least-delayed delivery.
        hostOffsets.append(frame.arrivedAt - ptsSec)
        if hostOffsets.count > 120 { hostOffsets.removeFirst(hostOffsets.count - 120) }
        let hostOffset = hostOffsets.min() ?? (frame.arrivedAt - ptsSec)

        let sig = Self.lumaSignature(pb)

        // Repeated HDMI frame (a 30 fps game sends each frame twice) or a still picture.
        if let last = lastSignature, Self.isSameFrame(last, sig) {
            updateWindow(unique: false, now: now)
            let sinceUnique = lastUniquePtsNs.map { Double(frame.ptsNs - $0) / 1_000_000_000.0 } ?? 0
            if sinceUnique > Self.stillAfter {
                setStatus("idle · still picture", gameFPS: 0, procMs: 0)
            }
            // The real frame is already scheduled to take this repeat's slot; otherwise show the repeat as is.
            if !hasPending {
                emit(RenderInputFrame(source: .pixelBuffer(pb), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false))
            }
            return
        }
        lastSignature = sig
        updateWindow(unique: true, now: now)

        if let lastPts = lastUniquePtsNs {
            uniqueGaps.append(Double(frame.ptsNs - lastPts) / 1_000_000_000.0)
            if uniqueGaps.count > Self.gapHistory { uniqueGaps.removeFirst(uniqueGaps.count - Self.gapHistory) }
        }
        lastUniquePtsNs = frame.ptsNs
        let cadence = Self.classify(gaps: uniqueGaps, framePeriod: framePeriod)
        lock.lock(); _cadence = cadence; lock.unlock()
        let medianGap = Self.percentile(uniqueGaps, 0.5)
        let rate = medianGap > 0 ? 1 / medianGap : 0

        guard let prev = previous else {
            previous = (frame, sig)
            passThrough(frame)
            setStatus("detecting cadence…")
            return
        }
        let gap = Double(frame.ptsNs - prev.frame.ptsNs) / 1_000_000_000.0
        previous = (frame, sig)

        // Don't interpolate across a still period, a stall or a timestamp jump.
        guard gap > 0.004, gap < 0.12 else {
            passThrough(frame); return
        }

        switch (cadence, currentTarget) {
        case (.priming, _):
            passThrough(frame); setStatus("detecting cadence…"); return
        case (.native, .thirtyFPSOnly):
            passThrough(frame); setStatus(String(format: "bypassed · native %.0f fps", rate), gameFPS: rate, procMs: 0); return
        case (.irregular, .thirtyFPSOnly):
            passThrough(frame); setStatus(String(format: "bypassed · irregular cadence (%.0f fps)", rate), gameFPS: rate, procMs: 0); return
        default:
            break
        }

        // Too slow for this cadence: the queue would back up. Pass through and retry as the estimate decays.
        if let c = computeEMA, c > medianGap * 0.85 {
            passThrough(frame)
            setStatus(String(format: "paused · %.0f ms > %.0f ms budget", c * 1000, medianGap * 850))
            computeEMA = c * 0.95
            return
        }

        let resolvedEngine = resolveEngine(mode: currentMode, width: w, height: h)
        let t0 = CACurrentMediaTime()
        let midSource = generateMidpoint(prev: prev.frame, curr: frame, engine: resolvedEngine, interval: gap)
        let done = CACurrentMediaTime()
        let took = done - t0

        guard let midSource else {
            passThrough(frame); return
        }
        computeEMA = computeEMA.map { $0 * 0.9 + took * 0.1 } ?? took
        generatedWindow += 1

        // Clock-locked release: midpoint at capture time + D, real frame one slot later.
        let captureHost = ptsSec + hostOffset
        readyDelays.append(done - captureHost)
        if readyDelays.count > 60 { readyDelays.removeFirst(readyDelays.count - 60) }
        let budget = min(0.040, max(0.004, Self.percentile(readyDelays, 0.9) + 0.0015))
        let slot = min(gap / 2, framePeriod)
        let midAt = captureHost + budget
        let midPtsNs = prev.frame.ptsNs + (frame.ptsNs - prev.frame.ptsNs) / 2
        schedule(RenderInputFrame(source: midSource, ptsNs: midPtsNs, arrivedAt: frame.arrivedAt, isGenerated: true), at: midAt)
        schedule(RenderInputFrame(source: .pixelBuffer(pb), ptsNs: frame.ptsNs, arrivedAt: frame.arrivedAt, isGenerated: false),
                 at: max(midAt, done) + slot)

        let gameRate = 1.0 / gap
        setStatus(
            String(format: "%@ · %.0f→%.0f fps · %.1f ms (+%.0f ms lag)",
                   resolvedEngine.shortLabel, rate > 0 ? rate : gameRate, (rate > 0 ? rate : gameRate) * 2.0,
                   (computeEMA ?? took) * 1000, (budget + slot) * 1000),
            gameFPS: rate > 0 ? rate : gameRate,
            procMs: (computeEMA ?? took) * 1000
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

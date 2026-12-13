import Foundation
import Metal
import MetalKit
#if canImport(MetalFX)
import MetalFX
#endif
import CoreVideo
import CoreMedia
import QuartzCore
import simd

enum RenderFrameSource: @unchecked Sendable {
    case pixelBuffer(CVPixelBuffer)
    case gpuTexture(MTLTexture, rawPixelBuffer: CVPixelBuffer?, sourceWidth: Int, sourceHeight: Int, preUpscaled: Bool)
}

struct RenderInputFrame: @unchecked Sendable {
    let source: RenderFrameSource
    let ptsNs: Int64
    let arrivedAt: CFTimeInterval
    let isGenerated: Bool
}

/// Zero-copy Metal + MetalFX + VideoToolbox ML video renderer.
/// Pipeline:
/// `CVPixelBuffer` (420v/420f/x420/yuvs/2vuy/BGRA) -> 10-bit `rgb10a2Unorm` -> optional VT ML SR -> MetalFX Spatial
/// -> CAS Sharpening + Debanding + 3D LUT + Before/After Split-Screen + Ambient Bars + EDR Present.
final class MetalVideoRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    static let intermediateFormat: MTLPixelFormat = .rgb10a2Unorm

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let shaderLibrary: MTLLibrary
    private var textureCache: CVMetalTextureCache?

    private var nv12Pipeline: MTLRenderPipelineState!
    private var yuy2Pipeline: MTLRenderPipelineState!
    private var bgraPipeline: MTLRenderPipelineState!
    private var presentPipeline: MTLRenderPipelineState!
    private var presentPipelineEDR: MTLRenderPipelineState!
    private var downsamplePipeline: MTLRenderPipelineState!
    private var ambientPipeline: MTLRenderPipelineState!
    private var fsr1Pipeline: MTLComputePipelineState!
    private var nisPipeline: MTLComputePipelineState!
    private var flowLumaPipeline: MTLComputePipelineState!
    private var flowDownPipeline: MTLComputePipelineState!
    private var flowMatchPipeline: MTLComputePipelineState!
    private var flowSmoothPipeline: MTLComputePipelineState!
    private var depthFillPipeline: MTLComputePipelineState!

    struct Config: Equatable {
        var scaling: ScalingMode = .fit
        var rotation: DisplayRotation = .deg0
        var overscanPercent: Double = 0.0
        var upscaler: UpscalerMode = .metalFXSpatial
        var deband = true
        var sharpness = 5
        var edr: EDRExpansion = .off
        var ambient = true
        var chromaUpsampling = true
        var videoRange: VideoRange = .auto
        var drawOnArrival = true
        var lutPreset: LUTPreset = .none
        var lutIntensity: Double = 1.0
        var customLUTPath: String = ""
        var splitScreenEnabled = false
        var splitScreenPosition: Double = 0.5
    }

    private struct LayoutKey: Equatable {
        var config: Config
        var width: Int, height: Int
        var edrDrawable: Bool
    }

    // MARK: Thread-shared state
    private let lock = NSLock()
    private var config = Config()
    private var pending: RenderInputFrame?
    private var paced = false
    private var pacer = FramePacer<RenderInputFrame>()
    private var pacerDroppedSeen = 0
    private var lastArrival: CFTimeInterval?
    private weak var layer: CAMetalLayer?
    private var headroom: Float = 1
    private var renderScheduled = false
    private var redrawRequested = false
    private var drawnSinceTick = false
    private var presentInFlight = false
    private var presentInFlightSince: CFTimeInterval = 0
    private static let presentTimeout: CFTimeInterval = 0.05
    private var tickKey: LayoutKey?
    private var statusText = "-"
    private var rendered = 0
    private var currentSourceDims = (0, 0)
    private var currentDrawableDims = (1280, 720)
    private var currentPixelFormatName = "-"

    // MARK: Settings accessors
    private func read<T>(_ key: KeyPath<Config, T>) -> T { lock.lock(); defer { lock.unlock() }; return config[keyPath: key] }
    private func write<T>(_ key: WritableKeyPath<Config, T>, _ value: T) { lock.lock(); config[keyPath: key] = value; lock.unlock() }

    var scaling: ScalingMode { get { read(\.scaling) } set { write(\.scaling, newValue) } }
    var rotation: DisplayRotation { get { read(\.rotation) } set { write(\.rotation, newValue) } }
    var overscanPercent: Double { get { read(\.overscanPercent) } set { write(\.overscanPercent, newValue) } }
    var upscaler: UpscalerMode { get { read(\.upscaler) } set { write(\.upscaler, newValue) } }
    var deband: Bool { get { read(\.deband) } set { write(\.deband, newValue) } }
    var sharpness: Int { get { read(\.sharpness) } set { write(\.sharpness, newValue) } }
    var edr: EDRExpansion { get { read(\.edr) } set { write(\.edr, newValue) } }
    var ambient: Bool { get { read(\.ambient) } set { write(\.ambient, newValue) } }
    var chromaUpsampling: Bool { get { read(\.chromaUpsampling) } set { write(\.chromaUpsampling, newValue) } }
    var videoRange: VideoRange { get { read(\.videoRange) } set { write(\.videoRange, newValue) } }
    var drawOnArrival: Bool { get { read(\.drawOnArrival) } set { write(\.drawOnArrival, newValue) } }
    var lutPreset: LUTPreset { get { read(\.lutPreset) } set { write(\.lutPreset, newValue) } }
    var lutIntensity: Double { get { read(\.lutIntensity) } set { write(\.lutIntensity, newValue) } }
    var customLUTPath: String { get { read(\.customLUTPath) } set { write(\.customLUTPath, newValue) } }
    var splitScreenEnabled: Bool { get { read(\.splitScreenEnabled) } set { write(\.splitScreenEnabled, newValue) } }
    var splitScreenPosition: Double { get { read(\.splitScreenPosition) } set { write(\.splitScreenPosition, newValue) } }

    var framePacing: Bool {
        get { lock.lock(); defer { lock.unlock() }; return paced }
        set {
            lock.lock(); defer { lock.unlock() }
            guard newValue != paced else { return }
            paced = newValue
            pacer.reset(); pacerDroppedSeen = 0
            pending = nil
        }
    }

    // MARK: Readouts
    var upscaleStatus: String { lock.lock(); defer { lock.unlock() }; return statusText }
    var timingSummary: String { timing.current }
    var latencySummary: String { timing.currentLatency }
    var avgLatencyMs: Double { timing.avgLatencyMs }
    var p95LatencyMs: Double { timing.p95LatencyMs }
    var avgGPUMs: Double { timing.avgGPUMs }
    var avgTotalMs: Double { timing.avgTotalMs }
    var pacingSummary: String { pacing.current }
    var droppedFrames: Int { pacing.totalDropped }
    var fpsIn: Double { pacing.fpsIn }
    var fpsOut: Double { pacing.fpsOut }
    var lumaSummary: String { lumaMeter.currentSummary }
    var sourceDimensions: (Int, Int) { lock.lock(); defer { lock.unlock() }; return currentSourceDims }
    var drawableDimensions: (Int, Int) { lock.lock(); defer { lock.unlock() }; return currentDrawableDims }
    var pixelFormatName: String { lock.lock(); defer { lock.unlock() }; return currentPixelFormatName }
    var onFrameSize: ((Int, Int) -> Void)?
    var onRecordingFrame: ((CVPixelBuffer, Double) -> Void)?

    // MARK: GPU state (guarded by `renderLock`)
    private let renderLock = NSLock()
    private let renderQueue = DispatchQueue(label: "app.castlight.render", qos: .userInteractive)
    private var rgbTexture: MTLTexture?
    private var rawTexture: MTLTexture?
    private var upscaledTexture: MTLTexture?
    private var computeUpscaledTexture: MTLTexture?
    #if canImport(MetalFX)
    private var scaler: MTLFXSpatialScaler?
    private var temporalScaler: MTLFXTemporalScaler?
    #endif
    private var scalerKey: (Int, Int, Int, Int) = (0, 0, 0, 0)
    private var temporalKey: (Int, Int, Int, Int) = (0, 0, 0, 0)
    private var temporalOutputTexture: MTLTexture?
    private var temporalDepthTexture: MTLTexture?
    private var temporalMotionTexture: MTLTexture?
    private var temporalPrevPyr: [MTLTexture] = []
    private var temporalCurrPyr: [MTLTexture] = []
    private var temporalFlowPyr: [MTLTexture] = []
    private var temporalDepthPrimed = false
    private var temporalNeedsReset = true
    private var ambientMips: MTLTexture?
    private var ambientTexture: MTLTexture?
    private var ambientPrimed = false
    private var ambientUpdatedAt: CFTimeInterval = 0
    private var frameSeed: Float = 0
    private var frameCount = 0
    private var metalFXActive = false
    private var lastUpscaler: UpscalerMode = .off
    private var lastSize = (0, 0)
    private var lastLayoutKey: LayoutKey?
    private var colorTaggedEDR: Bool?
    private var lastLUTKey: (LUTPreset, String)?
    private var lutTexture: MTLTexture?
    private var dummyLUTTexture: MTLTexture!
    private var rawMatchesRGB = false

    // One-shot offscreen captures & recording pools (keeps live CAMetalLayer framebufferOnly = true)
    private let captureLock = NSLock()
    private var pendingScreenshotCompletions: [@Sendable (URL?) -> Void] = []
    private var pendingReferencePairCompletions: [@Sendable ((CVPixelBuffer, CVPixelBuffer)?) -> Void] = []
    private var recordingPool: CVPixelBufferPool?
    private var recordingPoolSize = (0, 0)
    private var capturePool: CVPixelBufferPool?
    private var capturePoolSize = (0, 0)

    private let vtsrBox: AnyObject? = {
        if #available(macOS 26.0, *) { return VTSuperResolution() }
        return nil
    }()
    @available(macOS 26.0, *)
    private var vtsr: VTSuperResolution? { vtsrBox as? VTSuperResolution }

    private let pacing = PacingMeter()
    private let timing = FrameTiming()
    private let lumaMeter = LumaMeter()

    struct SetupError: LocalizedError { let errorDescription: String? }

    init(_: Void = ()) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SetupError(errorDescription: "Metal GPU device unavailable.")
        }
        self.device = device
        self.commandQueue = queue
        if let lib = try? device.makeDefaultLibrary(bundle: .main) {
            self.shaderLibrary = lib
        } else {
            let bundleCandidates: [Bundle] = [.main, Bundle(for: MetalVideoRenderer.self)]
            let url = bundleCandidates.compactMap { $0.url(forResource: "Shaders", withExtension: "metal") }.first
            guard let url, let source = try? String(contentsOf: url, encoding: .utf8) else {
                throw SetupError(errorDescription: "Missing Shaders.metal resource in app bundle.")
            }
            self.shaderLibrary = try device.makeLibrary(source: source, options: nil)
        }
        super.init()

        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        let lib = shaderLibrary
        func pipeline(_ frag: String, _ fmt: MTLPixelFormat, blend: Bool = false) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
            d.fragmentFunction = lib.makeFunction(name: frag)
            d.colorAttachments[0].pixelFormat = fmt
            if blend {
                d.colorAttachments[0].isBlendingEnabled = true
                d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        nv12Pipeline = try pipeline("nv12_fragment", Self.intermediateFormat)
        yuy2Pipeline = try pipeline("yuy2_fragment", Self.intermediateFormat)
        bgraPipeline = try pipeline("bgra_fragment", Self.intermediateFormat)
        presentPipeline = try pipeline("present_fragment", .bgra8Unorm)
        presentPipelineEDR = try pipeline("present_fragment", .rgba16Float)
        downsamplePipeline = try pipeline("downsample_fragment", .bgra8Unorm)
        ambientPipeline = try pipeline("ambient_fragment", .rgba16Float, blend: true)
        guard let fsrFn = lib.makeFunction(name: "fsr1_easu"),
              let nisFn = lib.makeFunction(name: "nvidia_nis_scaler"),
              let lumaFn = lib.makeFunction(name: "rgb_to_luma"),
              let downFn = lib.makeFunction(name: "luma_downsample_2x"),
              let matchFn = lib.makeFunction(name: "optical_flow_match"),
              let smoothFn = lib.makeFunction(name: "optical_flow_smooth_upscale"),
              let depthFn = lib.makeFunction(name: "fill_uniform_depth") else {
            throw SetupError(errorDescription: "Missing compute kernels in Shaders.metal.")
        }
        fsr1Pipeline = try device.makeComputePipelineState(function: fsrFn)
        nisPipeline = try device.makeComputePipelineState(function: nisFn)
        flowLumaPipeline = try device.makeComputePipelineState(function: lumaFn)
        flowDownPipeline = try device.makeComputePipelineState(function: downFn)
        flowMatchPipeline = try device.makeComputePipelineState(function: matchFn)
        flowSmoothPipeline = try device.makeComputePipelineState(function: smoothFn)
        depthFillPipeline = try device.makeComputePipelineState(function: depthFn)
        dummyLUTTexture = Self.makeDummy3DTexture(device: device)
    }

    func configure(_ view: MTKView) {
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        colorTaggedEDR = nil
        view.framebufferOnly = true
        if let metalLayer = view.layer as? CAMetalLayer {
            metalLayer.maximumDrawableCount = 2
            metalLayer.displaySyncEnabled = true
        }
        view.preferredFramesPerSecond = 120
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.delegate = self
        view.autoResizeDrawable = true
        lock.lock(); tickKey = nil; lock.unlock()
    }

    /// Captures a PNG screenshot off-screen on the next rendered frame (keeps display layer `framebufferOnly = true`).
    func captureScreenshot(completion: @escaping @Sendable (URL?) -> Void) {
        lock.lock()
        let hasFrame = rendered > 0
        lock.unlock()
        guard hasFrame else {
            completion(nil)
            return
        }
        captureLock.withLock {
            if pendingScreenshotCompletions.count < 4 {
                pendingScreenshotCompletions.append(completion)
            } else {
                completion(nil)
            }
        }
        requestOffscreenRedraw()
    }

    /// Captures a matched Before (raw unprocessed source) + After (enhanced output) pixel-buffer pair on the next frame.
    func captureReferencePair(completion: @escaping @Sendable ((CVPixelBuffer, CVPixelBuffer)?) -> Void) {
        lock.lock()
        let hasFrame = rendered > 0
        lock.unlock()
        guard hasFrame else {
            completion(nil)
            return
        }
        captureLock.withLock {
            if pendingReferencePairCompletions.count < 4 {
                pendingReferencePairCompletions.append(completion)
            } else {
                completion(nil)
            }
        }
        if rawMatchesRGB { requestOffscreenRedraw() }
    }

    func cancelPendingCaptures() {
        let (ss, pairs) = captureLock.withLock {
            let s = pendingScreenshotCompletions
            let p = pendingReferencePairCompletions
            pendingScreenshotCompletions.removeAll()
            pendingReferencePairCompletions.removeAll()
            return (s, p)
        }
        for cb in ss { cb(nil) }
        for cb in pairs { cb(nil) }
    }

    private func requestOffscreenRedraw() {
        lock.lock()
        let onArrival = drawsOnArrivalLocked
        var wake = false
        if onArrival {
            redrawRequested = true
            wake = scheduleRenderLocked()
        }
        lock.unlock()
        if wake { renderQueue.async { [weak self] in self?.drawArrivals() } }
    }

    // MARK: Frame Ingestion

    func enqueue(_ frame: RenderInputFrame) {
        switch frame.source {
        case .pixelBuffer(let pb):
            lumaMeter.sample(pb)
        case .gpuTexture(_, let rawPB, _, _, _):
            if let rawPB { lumaMeter.sample(rawPB) }
        }
        let now = CACurrentMediaTime()
        lock.lock()
        lastArrival = now
        var overwritten = 0, wake = false
        if paced {
            pacer.enqueue(frame, ptsNs: frame.ptsNs, at: now)
        } else {
            if pending != nil { overwritten = 1 }
            pending = frame
            wake = scheduleRenderLocked()
        }
        lock.unlock()
        pacing.arrived(at: now, dropped: overwritten)
        if wake { renderQueue.async { [weak self] in self?.drawArrivals() } }
    }

    // MARK: Draw on arrival

    private var drawsOnArrivalLocked: Bool { config.drawOnArrival && !paced && layer != nil }

    private func scheduleRenderLocked() -> Bool {
        guard drawsOnArrivalLocked, !renderScheduled else { return false }
        renderScheduled = true
        return true
    }

    private func drawArrivals() {
        while autoreleasepool(invoking: drawArrival) {}
    }

    private func drawArrival() -> Bool {
        lock.lock()
        guard drawsOnArrivalLocked, let layer, pending != nil || redrawRequested else {
            renderScheduled = false
            lock.unlock()
            return false
        }
        if presentInFlight, CACurrentMediaTime() - presentInFlightSince < Self.presentTimeout {
            renderScheduled = false
            lock.unlock()
            return false
        }
        lock.unlock()

        guard let drawable = layer.nextDrawable() else {
            lock.lock(); renderScheduled = false; lock.unlock()
            return false
        }

        lock.lock()
        guard drawsOnArrivalLocked else {
            renderScheduled = false
            lock.unlock()
            return false
        }
        let item = pending
        pending = nil
        redrawRequested = false
        let config = self.config, headroom = self.headroom
        presentInFlight = true
        presentInFlightSince = CACurrentMediaTime()
        lock.unlock()

        renderLock.lock()
        let shown = render(item, width: drawable.texture.width, height: drawable.texture.height,
                           edrDrawable: drawable.texture.pixelFormat == .rgba16Float,
                           config: config, headroom: headroom, at: CACurrentMediaTime(), force: true,
                           presentedHook: { [weak self] in self?.presentDone() }) { drawable }
        renderLock.unlock()

        lock.lock()
        if !shown { presentInFlight = false }
        if item != nil, shown { drawnSinceTick = true }
        lock.unlock()
        return true
    }

    private func presentDone() {
        lock.lock()
        presentInFlight = false
        let wake = (pending != nil || redrawRequested) && scheduleRenderLocked()
        lock.unlock()
        if wake { renderQueue.async { [weak self] in self?.drawArrivals() } }
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let tickTime = CACurrentMediaTime()
        lock.lock()
        let config = self.config
        lock.unlock()

        let wantEDR = config.edr != .off
        let metalLayer = view.layer as? CAMetalLayer
        if wantEDR != (view.colorPixelFormat == .rgba16Float) {
            view.colorPixelFormat = wantEDR ? .rgba16Float : .bgra8Unorm
        }
        if colorTaggedEDR != wantEDR, let metalLayer {
            colorTaggedEDR = wantEDR
            metalLayer.wantsExtendedDynamicRangeContent = wantEDR
            metalLayer.colorspace = CGColorSpace(name: wantEDR ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)
        }
        let headroom = Float(view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        let width = Int(view.drawableSize.width), height = Int(view.drawableSize.height)
        let key = LayoutKey(config: config, width: width, height: height, edrDrawable: wantEDR)

        lock.lock()
        layer = metalLayer
        self.headroom = headroom
        let isPaced = paced, onArrival = drawsOnArrivalLocked
        var item: RenderInputFrame?, newFrame = false, wake = false
        if onArrival {
            newFrame = drawnSinceTick
            drawnSinceTick = false
            if key != tickKey { tickKey = key; redrawRequested = true }
            wake = (pending != nil || redrawRequested) && scheduleRenderLocked()
        } else {
            item = isPaced ? pacer.dequeue(at: tickTime) : pending
            pending = nil
            newFrame = item != nil
            tickKey = nil
        }
        let pacerDropped = pacer.dropped - pacerDroppedSeen
        pacerDroppedSeen = pacer.dropped
        lock.unlock()

        _ = pacing.tick(at: tickTime, newFrame: newFrame, dropped: pacerDropped)
        if onArrival {
            if wake { renderQueue.async { [weak self] in self?.drawArrivals() } }
            return
        }
        renderLock.lock()
        render(item, width: width, height: height, edrDrawable: wantEDR, config: config, headroom: headroom, at: tickTime, force: false) {
            view.currentDrawable
        }
        renderLock.unlock()
    }

    // MARK: Main Render Pass

    static func sharpenLobe(sharpness: Int) -> Float {
        0.018 * Float(min(max(sharpness, 0), 10))
    }

    static func debandThreshold() -> Float {
        1.5 / 255.0
    }

    private struct LayoutGeometry {
        let targetW: Int
        let targetH: Int
        let uvScale: SIMD2<Float>
        let uvOffset: SIMD2<Float>
        let rotatedQuarter: Int
        let wantAmbient: Bool
    }

    private static func computeLayout(rawW: Int, rawH: Int, drawableW: Int, drawableH: Int, config: Config) -> LayoutGeometry {
        let rotatedQuarter = config.rotation.rawValue / 90
        let swapAxes = (rotatedQuarter % 2) == 1
        let sw = Double(max(1, swapAxes ? rawH : rawW))
        let sh = Double(max(1, swapAxes ? rawW : rawH))
        let dw = Double(drawableW), dh = Double(drawableH)

        var cw = dw, ch = dh
        switch config.scaling {
        case .stretch: break
        case .fit: let s = min(dw / sw, dh / sh); cw = sw * s; ch = sh * s
        case .zoom: let s = max(dw / sw, dh / sh); cw = sw * s; ch = sh * s
        }
        let targetW = Int((swapAxes ? ch : cw).rounded())
        let targetH = Int((swapAxes ? cw : ch).rounded())
        let uvScaleX = Float((swapAxes ? dh : dw) / (swapAxes ? ch : cw))
        let uvScaleY = Float((swapAxes ? dw : dh) / (swapAxes ? cw : ch))
        let uvOffX = Float(-((swapAxes ? dh : dw) - (swapAxes ? ch : cw)) / 2 / (swapAxes ? ch : cw))
        let uvOffY = Float(-((swapAxes ? dw : dh) - (swapAxes ? cw : ch)) / 2 / (swapAxes ? cw : ch))
        let wantAmbient = config.ambient && config.scaling == .fit && (dw - cw >= 1 || dh - ch >= 1)
        return LayoutGeometry(
            targetW: targetW,
            targetH: targetH,
            uvScale: SIMD2(uvScaleX, uvScaleY),
            uvOffset: SIMD2(uvOffX, uvOffY),
            rotatedQuarter: rotatedQuarter,
            wantAmbient: wantAmbient
        )
    }

    private func makeStatusLabel(rawW: Int, rawH: Int, outW: Int, outH: Int, preUpscaled: Bool,
                                 upscaleActive: Bool, vtActive: Bool, config: Config,
                                 edrDrawable: Bool, peak: Float) -> String {
        var parts: [String] = []
        if vtActive, #available(macOS 26.0, *) { parts.append("VT ML \(vtsr?.lastStatus ?? "")") }
        if upscaleActive {
            let tag: String
            if preUpscaled { tag = "MetalFX" }
            else {
                switch config.upscaler {
                case .fsr1: tag = "FSR 1.0"
                case .nvidiaNIS: tag = "NVIDIA NIS"
                case .metalFXTemporal: tag = "MetalFX Temporal"
                default: tag = "MetalFX"
                }
            }
            parts.append("\(tag) \(rawW)×\(rawH)→\(outW)×\(outH)")
        } else {
            parts.append("Bilinear \(rawW)×\(rawH)")
        }
        if config.sharpness > 0 {
            let sharpLabel = (upscaleActive && !preUpscaled && config.upscaler == .nvidiaNIS) ? "DirSharp" : "RCAS"
            parts.append("\(sharpLabel) \(config.sharpness)")
        }
        if config.deband { parts.append("Deband") }
        if config.lutPreset != .none && lutTexture != nil { parts.append("LUT \(config.lutPreset.label)") }
        if edrDrawable && config.edr != .off { parts.append(String(format: "EDR ×%.1f", peak)) }
        return parts.joined(separator: " · ")
    }

    private func makePresentParams(layout: LayoutGeometry, rgbWidth: Int, rgbHeight: Int,
                                   config: Config, peak: Float, edrDrawable: Bool,
                                   ambientActive: Bool, skipRCAS: Bool = false) -> PresentParams {
        let lobe = skipRCAS ? 0 : Self.sharpenLobe(sharpness: config.sharpness)
        let threshold = config.deband ? Self.debandThreshold() : 0
        return PresentParams(
            uv: SIMD4(layout.uvScale.x, layout.uvScale.y, layout.uvOffset.x, layout.uvOffset.y),
            deband: SIMD4(16 / Float(max(1, rgbWidth)), 16 / Float(max(1, rgbHeight)), threshold, 1.0 / 255.0),
            edr: SIMD4(peak, 0.5, frameSeed, edrDrawable ? 1 : 0),
            ambient: SIMD4(ambientActive ? 1 : 0, 0.75, 0.3, 1.15),
            sharpen: SIMD4(lobe, Float(max(0, min(0.10, config.overscanPercent / 100.0))), Float(layout.rotatedQuarter), 0),
            extras: SIMD4(Float(config.lutIntensity), config.splitScreenEnabled ? 1 : 0, Float(config.splitScreenPosition), lutTexture != nil ? 1 : 0)
        )
    }

    @discardableResult
    private func render(_ item: RenderInputFrame?, width: Int, height: Int, edrDrawable: Bool, config: Config,
                        headroom: Float, at tickTime: CFTimeInterval, force: Bool,
                        presentedHook: (() -> Void)? = nil, nextDrawable: () -> CAMetalDrawable?) -> Bool {
        let layoutKey = LayoutKey(config: config, width: width, height: height, edrDrawable: edrDrawable)
        let (wantScreenshot, wantPair) = captureLock.withLock {
            (!pendingScreenshotCompletions.isEmpty, !pendingReferencePairCompletions.isEmpty)
        }
        let canSatisfyPairWithoutNewItem = wantPair && rawMatchesRGB
        let needOffscreenCapture = wantScreenshot || canSatisfyPairWithoutNewItem
        if item == nil && (rgbTexture == nil || (!force && !needOffscreenCapture && layoutKey == lastLayoutKey)) { return false }
        lastLayoutKey = layoutKey
        guard width > 0, height > 0, let cmd = commandQueue.makeCommandBuffer() else { return false }
        lock.lock(); currentDrawableDims = (width, height); lock.unlock()

        if config.upscaler != lastUpscaler {
            if lastUpscaler == .videoToolboxPlusMetalFX, #available(macOS 26.0, *) { vtsr?.reset() }
            if config.upscaler == .metalFXTemporal { temporalNeedsReset = true }
            lastUpscaler = config.upscaler
        }

        // Update 3D LUT texture if selection changed
        let lutKey = (config.lutPreset, config.customLUTPath)
        if lastLUTKey == nil || lastLUTKey! != lutKey {
            lastLUTKey = lutKey
            lutTexture = CubeLUT.loadTexture(preset: config.lutPreset, customPath: config.customLUTPath, device: device)
        }

        let peak = edrDrawable && config.edr != .off ? max(1, min(config.edr.peak, headroom)) : 1

        // Source dimensions (swapped for 90/270 deg rotation when computing fit/zoom)
        var rawW = lastSize.0, rawH = lastSize.1
        var preUpscaled = false
        if let item {
            switch item.source {
            case .pixelBuffer(let pb):
                rawW = CVPixelBufferGetWidth(pb); rawH = CVPixelBufferGetHeight(pb)
            case .gpuTexture(_, _, let sw, let sh, let pu):
                rawW = sw; rawH = sh; preUpscaled = pu
            }
        }
        let layout = Self.computeLayout(rawW: rawW, rawH: rawH, drawableW: width, drawableH: height, config: config)

        let encodeStart = CACurrentMediaTime()
        var vtActive = false
        if let item {
            let keepRaw = config.splitScreenEnabled || wantPair
            switch item.source {
            case .pixelBuffer(let pb):
                vtActive = convert(pb, ptsNs: item.ptsNs, cmd: cmd, targetWidth: layout.targetW, targetHeight: layout.targetH,
                                   upscaler: config.upscaler, chromaUpsampling: config.chromaUpsampling,
                                   videoRange: config.videoRange, keepRaw: keepRaw)
                rawMatchesRGB = keepRaw
            case .gpuTexture(let tex, let rawPB, let srcW, let srcH, _):
                if (srcW, srcH) != lastSize {
                    lastSize = (srcW, srcH)
                    lock.lock(); currentSourceDims = (srcW, srcH); lock.unlock()
                    let cb = onFrameSize
                    DispatchQueue.main.async { cb?(srcW, srcH) }
                }
                rgbTexture = tex
                if keepRaw, let rawPB {
                    _ = convert(rawPB, ptsNs: item.ptsNs, cmd: cmd, targetWidth: srcW, targetHeight: srcH,
                                upscaler: .off, chromaUpsampling: false, videoRange: config.videoRange,
                                keepRaw: true, writeIntoRawOnly: true)
                    rawMatchesRGB = true
                } else {
                    rawMatchesRGB = false
                }
            }
        }

        guard let rgb = rgbTexture, let drawable = nextDrawable() else {
            if item != nil { cmd.commit() }
            return false
        }

        if !layout.wantAmbient { ambientPrimed = false }
        else if item != nil || !ambientPrimed { updateAmbient(from: rgb, cmd: cmd, at: tickTime) }
        let ambientSource = layout.wantAmbient && ambientPrimed ? ambientTexture : nil

        var source: MTLTexture = rgb
        if !preUpscaled, config.upscaler != .off, layout.targetW >= rgb.width, layout.targetH >= rgb.height,
           layout.targetW * layout.targetH > rgb.width * rgb.height, layout.targetW <= 16384, layout.targetH <= 16384 {
            if config.upscaler == .metalFXTemporal && item == nil, let cachedTemporal = temporalOutputTexture,
               cachedTemporal.width == layout.targetW, cachedTemporal.height == layout.targetH {
                source = cachedTemporal; metalFXActive = true
            } else if let up = upscale(rgb, to: layout.targetW, layout.targetH, mode: config.upscaler, sharpness: config.sharpness, cmd) {
                source = up; metalFXActive = true
            } else { metalFXActive = false }
        } else {
            metalFXActive = preUpscaled
        }

        var label = ""
        if item != nil {
            label = makeStatusLabel(rawW: rawW, rawH: rawH, outW: source.width, outH: source.height,
                                    preUpscaled: preUpscaled, upscaleActive: metalFXActive, vtActive: vtActive,
                                    config: config, edrDrawable: edrDrawable, peak: peak)
            frameSeed = Float((frameCount &* 37) % 1024)
        }

        var params = makePresentParams(layout: layout, rgbWidth: rgb.width, rgbHeight: rgb.height,
                                       config: config, peak: peak, edrDrawable: edrDrawable,
                                       ambientActive: ambientSource != nil,
                                       skipRCAS: metalFXActive && !preUpscaled && config.upscaler == .nvidiaNIS)

        let rawSource = rawTexture ?? rgb

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        enc.setRenderPipelineState(edrDrawable ? presentPipelineEDR : presentPipeline)
        enc.setFragmentTexture(source, index: 0)
        enc.setFragmentTexture(ambientSource ?? source, index: 1)
        enc.setFragmentTexture(rawSource, index: 2)
        enc.setFragmentTexture(lutTexture ?? dummyLUTTexture, index: 3)
        enc.setFragmentBytes(&params, length: MemoryLayout<PresentParams>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        // SDR params for bgra8Unorm off-screen outputs (recording, screenshots, before/after pairs)
        var sdrParams = params
        sdrParams.edr.w = 0
        let outW = drawable.texture.width
        let outH = drawable.texture.height

        // Optional processed recording tap
        if let item, let recCB = onRecordingFrame,
           let recPB = makeOffscreenPixelBuffer(pool: &recordingPool, poolSize: &recordingPoolSize, minCount: 6, width: outW, height: outH),
           let recTex = encodeOffscreenPresent(into: recPB, source: source, ambientSource: ambientSource,
                                               rawSource: rawSource, params: sdrParams, cmd: cmd) {
            let ptsSec = Double(item.ptsNs) / 1_000_000_000.0
            cmd.addCompletedHandler { _ in
                _ = recTex
                recCB(recPB, ptsSec)
            }
        }

        // Drain any one-shot off-screen screenshot or reference pair captures
        let (ssCallbacks, pairCallbacks) = captureLock.withLock {
            let ss = pendingScreenshotCompletions
            pendingScreenshotCompletions.removeAll()
            let pairs: [@Sendable ((CVPixelBuffer, CVPixelBuffer)?) -> Void]
            if rawMatchesRGB {
                pairs = pendingReferencePairCompletions
                pendingReferencePairCompletions.removeAll()
            } else {
                pairs = []
            }
            return (ss, pairs)
        }

        if !ssCallbacks.isEmpty {
            if let ssPB = makeOffscreenPixelBuffer(pool: &capturePool, poolSize: &capturePoolSize, minCount: 4, width: outW, height: outH),
               let ssTex = encodeOffscreenPresent(into: ssPB, source: source, ambientSource: ambientSource,
                                                  rawSource: rawSource, params: sdrParams, cmd: cmd) {
                cmd.addCompletedHandler { _ in
                    DispatchQueue.global(qos: .utility).async {
                        _ = ssTex
                        let url = MediaRecorder.saveScreenshot(pixelBuffer: ssPB)
                        for cb in ssCallbacks { cb(url) }
                    }
                }
            } else {
                for cb in ssCallbacks { cb(nil) }
            }
        }

        if !pairCallbacks.isEmpty {
            var beforeParams = sdrParams
            beforeParams.extras.y = 1.0  // splitActive = true
            beforeParams.extras.z = 2.0  // splitPos > 1.0 -> full raw side, no divider line
            var afterParams = sdrParams
            afterParams.extras.y = 0.0   // splitActive = false -> full enhanced output

            if let beforePB = makeOffscreenPixelBuffer(pool: &capturePool, poolSize: &capturePoolSize, minCount: 4, width: outW, height: outH),
               let afterPB = makeOffscreenPixelBuffer(pool: &capturePool, poolSize: &capturePoolSize, minCount: 4, width: outW, height: outH),
               let beforeTex = encodeOffscreenPresent(into: beforePB, source: source, ambientSource: ambientSource,
                                                      rawSource: rawSource, params: beforeParams, cmd: cmd),
               let afterTex = encodeOffscreenPresent(into: afterPB, source: source, ambientSource: ambientSource,
                                                     rawSource: rawSource, params: afterParams, cmd: cmd) {
                cmd.addCompletedHandler { _ in
                    DispatchQueue.global(qos: .utility).async {
                        _ = beforeTex
                        _ = afterTex
                        for cb in pairCallbacks { cb((beforePB, afterPB)) }
                    }
                }
            } else {
                for cb in pairCallbacks { cb(nil) }
            }
        }

        if let item {
            let arrivedAt = item.arrivedAt
            Self.whenPresented(drawable, cmd) { [pacing, timing] time in
                pacing.presented(at: time, drawn: tickTime)
                timing.addDisplayLatency((time - arrivedAt) * 1000)
            }
        }
        if let presentedHook {
            Self.whenPresented(drawable, cmd) { _ in presentedHook() }
        }
        cmd.present(drawable)
        if item != nil {
            cmd.addCompletedHandler { [timing] cb in
                timing.add(gpu: (cb.gpuEndTime - cb.gpuStartTime) * 1000, total: (CACurrentMediaTime() - encodeStart) * 1000)
            }
        }
        cmd.commit()

        if item != nil {
            frameCount += 1
            lock.lock()
            statusText = label
            rendered = frameCount
            lock.unlock()
        }
        return true
    }

    private static func whenPresented(_ drawable: CAMetalDrawable, _ cmd: MTLCommandBuffer, _ body: @escaping (CFTimeInterval) -> Void) {
        drawable.addPresentedHandler { body($0.presentedTime) }
    }

    private struct PresentParams {
        var uv: SIMD4<Float>
        var deband: SIMD4<Float>
        var edr: SIMD4<Float>
        var ambient: SIMD4<Float>
        var sharpen: SIMD4<Float>
        var extras: SIMD4<Float>
    }

    // MARK: YUV/BGRA -> RGB

    struct YUVParams {
        var matrix: simd_float3x3
        var offset: SIMD3<Float>
        var scale: SIMD3<Float>
        var chroma: SIMD4<Float> = .zero
    }

    static let chromaLumaSigma: Float = 0.05

    static func yuvParams(fullRange: Bool, matrix709: Bool, tenBit: Bool = false) -> YUVParams {
        let m: simd_float3x3 = matrix709
            ? simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.1873, 1.8556), SIMD3(1.5748, -0.4681, 0)))
            : simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.3441, 1.772), SIMD3(1.402, -0.7141, 0)))
        let unit: Double = tenBit ? 65535.0 / 64 : 255
        let peak: Double = tenBit ? 1023 : 255, black: Double = tenBit ? 64 : 16, mid: Double = tenBit ? 512 : 128
        let ySpan: Double = tenBit ? 876 : 219, cSpan: Double = tenBit ? 896 : 224
        if fullRange {
            return YUVParams(matrix: m, offset: SIMD3(0, Float(mid / unit), Float(mid / unit)), scale: SIMD3(repeating: Float(unit / peak)))
        }
        return YUVParams(matrix: m, offset: SIMD3(Float(black / unit), Float(mid / unit), Float(mid / unit)),
                         scale: SIMD3(Float(unit / ySpan), Float(unit / cSpan), Float(unit / cSpan)))
    }

    private func ensureRGB(_ w: Int, _ h: Int, isRaw: Bool = false) -> MTLTexture {
        if isRaw, let t = rawTexture, t.width == w, t.height == h { return t }
        if !isRaw, let t = rgbTexture, t.width == w, t.height == h { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.intermediateFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        let t = device.makeTexture(descriptor: d)!
        if isRaw { rawTexture = t } else { rgbTexture = t }
        return t
    }

    @discardableResult
    private func convert(_ base: CVPixelBuffer, ptsNs: Int64, cmd: MTLCommandBuffer, targetWidth: Int, targetHeight: Int,
                         upscaler: UpscalerMode, chromaUpsampling: Bool, videoRange: VideoRange,
                         keepRaw: Bool, writeIntoRawOnly: Bool = false) -> Bool {
        let w = CVPixelBufferGetWidth(base), h = CVPixelBufferGetHeight(base)
        let fmtStr = fourCCString(CVPixelBufferGetPixelFormatType(base))
        if (w, h) != lastSize && !writeIntoRawOnly {
            lastSize = (w, h)
            lock.lock()
            currentSourceDims = (w, h)
            currentPixelFormatName = fmtStr
            lock.unlock()
            let cb = onFrameSize
            DispatchQueue.main.async { cb?(w, h) }
        } else if !writeIntoRawOnly {
            lock.lock(); currentPixelFormatName = fmtStr; lock.unlock()
        }

        if keepRaw && !writeIntoRawOnly {
            let rawTarget = ensureRGB(w, h, isRaw: true)
            encodeSingleConvert(base, into: rawTarget, chromaUpsampling: false, videoRange: videoRange, cmd: cmd)
        }

        if writeIntoRawOnly {
            let rawTarget = ensureRGB(w, h, isRaw: true)
            encodeSingleConvert(base, into: rawTarget, chromaUpsampling: false, videoRange: videoRange, cmd: cmd)
            return false
        }

        var pb = base
        var vtApplied = false
        let srcFmt = CVPixelBufferGetPixelFormatType(pb)
        let vtCompatible = srcFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || srcFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || srcFmt == kCVPixelFormatType_422YpCbCr8_yuvs
            || srcFmt == kCVPixelFormatType_422YpCbCr8
        if vtCompatible, upscaler == .videoToolboxPlusMetalFX, #available(macOS 26.0, *), VTSuperResolution.isSupported,
           let up = vtsr?.process(pb, pts: CMTime(value: ptsNs, timescale: 1_000_000_000),
                                  targetWidth: targetWidth, targetHeight: targetHeight, cmd: cmd) {
            pb = up
            vtApplied = true
        }

        let target = ensureRGB(CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), isRaw: false)
        encodeSingleConvert(pb, into: target, chromaUpsampling: chromaUpsampling, videoRange: vtApplied ? .auto : videoRange, cmd: cmd)
        return vtApplied
    }

    private func encodeSingleConvert(_ pb: CVPixelBuffer, into target: MTLTexture, chromaUpsampling: Bool,
                                     videoRange: VideoRange, cmd: MTLCommandBuffer) {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        var is709 = true
        if let m = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String {
            is709 = m != (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        }

        if fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8 {
            guard let cache = textureCache else { enc.endEncoding(); return }
            var tex: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rgba8Unorm, w / 2, h, 0, &tex)
            guard let tex, let mt = CVMetalTextureGetTexture(tex) else { enc.endEncoding(); return }
            let full = (videoRange == .full)
            var p = Self.yuvParams(fullRange: full, matrix709: is709)
            p.chroma = SIMD4(fmt == kCVPixelFormatType_422YpCbCr8 ? 1 : 0, 0, chromaUpsampling ? 1 : 0, 1 / Self.chromaLumaSigma)
            enc.setRenderPipelineState(yuy2Pipeline)
            enc.setFragmentTexture(mt, index: 0)
            enc.setFragmentBytes(&p, length: MemoryLayout<YUVParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.addCompletedHandler { _ in _ = tex; _ = pb }
            return
        }

        if fmt == kCVPixelFormatType_32BGRA {
            guard let tex = cvTexture(pb, plane: 0, .bgra8Unorm), let mt = CVMetalTextureGetTexture(tex) else { enc.endEncoding(); return }
            enc.setRenderPipelineState(bgraPipeline)
            enc.setFragmentTexture(mt, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.addCompletedHandler { _ in _ = tex; _ = pb }
            return
        }

        let tenBit = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        var full = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        switch videoRange {
        case .auto: break
        case .limited: full = false
        case .full: full = true
        }
        guard let y = cvTexture(pb, plane: 0, tenBit ? .r16Unorm : .r8Unorm),
              let uv = cvTexture(pb, plane: 1, tenBit ? .rg16Unorm : .rg8Unorm),
              let yt = CVMetalTextureGetTexture(y),
              let uvt = CVMetalTextureGetTexture(uv) else { enc.endEncoding(); return }

        var p = Self.yuvParams(fullRange: full, matrix709: is709, tenBit: tenBit)
        let siting = CVBufferCopyAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
        if siting == nil || siting == (kCVImageBufferChromaLocation_Left as String) {
            p.chroma.x = 0.25 / Float(max(1, CVPixelBufferGetWidthOfPlane(pb, 1)))
        }
        if chromaUpsampling { p.chroma.z = 1; p.chroma.w = 1 / Self.chromaLumaSigma }

        enc.setRenderPipelineState(nv12Pipeline)
        enc.setFragmentTexture(yt, index: 0)
        enc.setFragmentTexture(uvt, index: 1)
        enc.setFragmentBytes(&p, length: MemoryLayout<YUVParams>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.addCompletedHandler { _ in _ = y; _ = uv; _ = pb }
    }

    // MARK: MetalFX Spatial & Ambient

    private struct FSR1EASUParams {
        var con0: SIMD4<Float>
    }

    private struct NISParams {
        var kDetectRatio: Float
        var kDetectThres: Float
        var kMinContrastRatio: Float
        var kRatioNorm: Float

        var kContrastBoost: Float
        var kEps: Float
        var kSharpStartY: Float
        var kSharpScaleY: Float

        var kSharpStrengthMin: Float
        var kSharpStrengthScale: Float
        var kSharpLimitMin: Float
        var kSharpLimitScale: Float

        var kScaleX: Float
        var kScaleY: Float
        var kSrcNormX: Float
        var kSrcNormY: Float

        var inW: Int32
        var inH: Int32
        var outW: Int32
        var outH: Int32

        init(inW: Int, inH: Int, outW: Int, outH: Int, sharpness: Int) {
            let clamped = Float(min(max(sharpness, 0), 10)) / 10.0
            let slider = clamped - 0.5
            let maxScale: Float = slider >= 0 ? 1.25 : 1.75
            let minScale: Float = slider >= 0 ? 1.25 : 1.0
            let limitScale: Float = slider >= 0 ? 1.25 : 1.0

            kDetectRatio = 2 * 1127.0 / 1024.0
            kDetectThres = 64.0 / 1024.0
            kMinContrastRatio = 2.0
            let maxContrastRatio: Float = 10.0
            kRatioNorm = 1.0 / (maxContrastRatio - kMinContrastRatio)
            kContrastBoost = 1.0
            kEps = 1.0 / 255.0

            let sharpStartY: Float = 0.45
            let sharpEndY: Float = 0.9
            kSharpStartY = sharpStartY
            kSharpScaleY = 1.0 / (sharpEndY - sharpStartY)

            if sharpness <= 0 {
                kSharpStrengthMin = 0
                kSharpStrengthScale = 0
                kSharpLimitMin = 0.1
                kSharpLimitScale = 0
            } else {
                let strengthMin = max(0.0, 0.4 + slider * minScale * 1.2)
                let strengthMax = 1.6 + slider * maxScale * 1.8
                let limitMin = max(0.1, 0.14 + slider * limitScale * 0.32)
                let limitMax = 0.5 + slider * limitScale * 0.6
                kSharpStrengthMin = strengthMin
                kSharpStrengthScale = strengthMax - strengthMin
                kSharpLimitMin = limitMin
                kSharpLimitScale = limitMax - limitMin
            }

            kScaleX = Float(inW) / Float(max(1, outW))
            kScaleY = Float(inH) / Float(max(1, outH))
            kSrcNormX = 1.0 / Float(max(1, inW))
            kSrcNormY = 1.0 / Float(max(1, inH))
            self.inW = Int32(inW)
            self.inH = Int32(inH)
            self.outW = Int32(outW)
            self.outH = Int32(outH)
        }
    }

    private func ensureComputeUpscaledTexture(_ w: Int, _ h: Int, inW: Int, inH: Int, tag: String) -> MTLTexture? {
        if computeUpscaledTexture?.width != w || computeUpscaledTexture?.height != h {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.intermediateFormat, width: w, height: h, mipmapped: false)
            td.usage = [.shaderRead, .shaderWrite]
            td.storageMode = .private
            computeUpscaledTexture = device.makeTexture(descriptor: td)
            log("Render", "\(tag) \(inW)×\(inH) → \(w)×\(h)")
        }
        return computeUpscaledTexture
    }

    private struct TemporalFlowParams {
        var searchRadius: Int32
        var hasPrior: Int32
        var zeroBias: Float
        var pad: Float = 0
    }

    private func upscale(_ input: MTLTexture, to w: Int, _ h: Int, mode: UpscalerMode, sharpness: Int, _ cmd: MTLCommandBuffer) -> MTLTexture? {
        if mode == .fsr1 {
            return upscaleFSR1(input, to: w, h, cmd)
        }
        if mode == .nvidiaNIS {
            return upscaleNIS(input, to: w, h, sharpness: sharpness, cmd)
        }
        if mode == .metalFXTemporal {
            return upscaleTemporal(input, to: w, h, cmd)
        }
        #if canImport(MetalFX)
        let key = (input.width, input.height, w, h)
        if scaler == nil || scalerKey != key {
            let d = MTLFXSpatialScalerDescriptor()
            d.inputWidth = input.width; d.inputHeight = input.height
            d.outputWidth = w; d.outputHeight = h
            d.colorTextureFormat = input.pixelFormat
            d.outputTextureFormat = Self.intermediateFormat
            d.colorProcessingMode = .perceptual
            guard MTLFXSpatialScalerDescriptor.supportsDevice(device), let s = d.makeSpatialScaler(device: device) else {
                return nil
            }
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.intermediateFormat, width: w, height: h, mipmapped: false)
            td.usage = s.outputTextureUsage.union(.shaderRead)
            td.storageMode = .private
            upscaledTexture = device.makeTexture(descriptor: td)
            scaler = s
            scalerKey = key
            log("Render", "MetalFX Spatial \(input.width)×\(input.height) → \(w)×\(h)")
        }
        guard let s = scaler, let out = upscaledTexture else { return nil }
        s.colorTexture = input
        s.outputTexture = out
        s.encode(commandBuffer: cmd)
        return out
        #else
        return nil
        #endif
    }

    private func dispatchCompute2D(_ enc: MTLComputeCommandEncoder, pso: MTLComputePipelineState, width w: Int, height h: Int) {
        let tw = min(16, pso.threadExecutionWidth)
        let th = max(1, min(16, pso.maxTotalThreadsPerThreadgroup / tw))
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    private func upscaleTemporal(_ input: MTLTexture, to w: Int, _ h: Int, _ cmd: MTLCommandBuffer) -> MTLTexture? {
        #if canImport(MetalFX)
        let inW = input.width, inH = input.height
        let key = (inW, inH, w, h)
        if temporalScaler == nil || temporalKey != key {
            let d = MTLFXTemporalScalerDescriptor()
            d.inputWidth = inW; d.inputHeight = inH
            d.outputWidth = w; d.outputHeight = h
            d.colorTextureFormat = input.pixelFormat
            d.depthTextureFormat = .r16Float
            d.motionTextureFormat = .rg16Float
            d.outputTextureFormat = Self.intermediateFormat
            d.isAutoExposureEnabled = true
            d.requiresSynchronousInitialization = true
            guard MTLFXTemporalScalerDescriptor.supportsDevice(device), let s = d.makeTemporalScaler(device: device) else {
                return nil
            }
            func makeTex(_ fmt: MTLPixelFormat, _ tw: Int, _ th: Int, usage: MTLTextureUsage) -> MTLTexture? {
                let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: max(1, tw), height: max(1, th), mipmapped: false)
                td.usage = usage
                td.storageMode = .private
                return device.makeTexture(descriptor: td)
            }
            temporalOutputTexture = makeTex(Self.intermediateFormat, w, h, usage: s.outputTextureUsage.union(.shaderRead))
            temporalDepthTexture = makeTex(.r16Float, inW, inH, usage: s.depthTextureUsage.union([.shaderRead, .shaderWrite]))
            temporalMotionTexture = makeTex(.rg16Float, inW, inH, usage: s.motionTextureUsage.union([.shaderRead, .shaderWrite]))

            let dims = [
                (max(8, inW), max(8, inH)),
                (max(8, inW / 2), max(8, inH / 2)),
                (max(8, inW / 4), max(8, inH / 4)),
                (max(8, inW / 8), max(8, inH / 8))
            ]
            temporalCurrPyr = dims.compactMap { makeTex(.r16Float, $0.0, $0.1, usage: [.shaderRead, .shaderWrite]) }
            temporalPrevPyr = dims.compactMap { makeTex(.r16Float, $0.0, $0.1, usage: [.shaderRead, .shaderWrite]) }
            temporalFlowPyr = dims.dropFirst().compactMap { makeTex(.rg16Float, $0.0, $0.1, usage: [.shaderRead, .shaderWrite]) }
            temporalScaler = s
            temporalKey = key
            temporalDepthPrimed = false
            temporalNeedsReset = true
            log("Render", "MetalFX Temporal \(inW)×\(inH) → \(w)×\(h) (GPU Optical Flow)")
        }
        guard let s = temporalScaler,
              let out = temporalOutputTexture,
              let depthTex = temporalDepthTexture,
              let motionTex = temporalMotionTexture,
              temporalCurrPyr.count == 4, temporalPrevPyr.count == 4, temporalFlowPyr.count == 3 else {
            return nil
        }

        if let enc = cmd.makeComputeCommandEncoder() {
            if !temporalDepthPrimed {
                enc.setComputePipelineState(depthFillPipeline)
                enc.setTexture(depthTex, index: 0)
                dispatchCompute2D(enc, pso: depthFillPipeline, width: depthTex.width, height: depthTex.height)
                temporalDepthPrimed = true
            }

            // Build current 4-level luma pyramid (reuse previous frame's swapped pyramid)
            enc.setComputePipelineState(flowLumaPipeline)
            enc.setTexture(input, index: 0)
            enc.setTexture(temporalCurrPyr[0], index: 1)
            dispatchCompute2D(enc, pso: flowLumaPipeline, width: temporalCurrPyr[0].width, height: temporalCurrPyr[0].height)

            enc.setComputePipelineState(flowDownPipeline)
            for i in 1..<temporalCurrPyr.count {
                enc.setTexture(temporalCurrPyr[i - 1], index: 0)
                enc.setTexture(temporalCurrPyr[i], index: 1)
                dispatchCompute2D(enc, pso: flowDownPipeline, width: temporalCurrPyr[i].width, height: temporalCurrPyr[i].height)
            }

            // Unidirectional curr -> prev coarse-to-fine block matching (matches MTLFXTemporalScaler's backward flow sign)
            if !temporalNeedsReset {
                enc.setComputePipelineState(flowMatchPipeline)
                for fIdx in stride(from: temporalFlowPyr.count - 1, through: 0, by: -1) {
                    let pIdx = fIdx + 1
                    let hasPrior = fIdx < temporalFlowPyr.count - 1
                    var fp = TemporalFlowParams(
                        searchRadius: hasPrior ? (fIdx == 0 ? 1 : 2) : 4,
                        hasPrior: hasPrior ? 1 : 0,
                        zeroBias: 0.002
                    )
                    enc.setTexture(temporalCurrPyr[pIdx], index: 0)
                    enc.setTexture(temporalPrevPyr[pIdx], index: 1)
                    enc.setTexture(hasPrior ? temporalFlowPyr[fIdx + 1] : temporalFlowPyr[fIdx], index: 2)
                    enc.setTexture(temporalFlowPyr[fIdx], index: 3)
                    enc.setBytes(&fp, length: MemoryLayout<TemporalFlowParams>.stride, index: 0)
                    dispatchCompute2D(enc, pso: flowMatchPipeline, width: temporalFlowPyr[fIdx].width, height: temporalFlowPyr[fIdx].height)
                }

                let l1 = temporalFlowPyr[0]
                var flowScale = SIMD2<Float>(Float(inW) / Float(l1.width), Float(inH) / Float(l1.height))
                enc.setComputePipelineState(flowSmoothPipeline)
                enc.setTexture(l1, index: 0)
                enc.setTexture(temporalCurrPyr[0], index: 1)
                enc.setTexture(motionTex, index: 2)
                enc.setBytes(&flowScale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
                dispatchCompute2D(enc, pso: flowSmoothPipeline, width: motionTex.width, height: motionTex.height)
            }
            enc.endEncoding()
        }

        s.colorTexture = input
        s.depthTexture = depthTex
        s.motionTexture = motionTex
        s.outputTexture = out
        s.inputContentWidth = inW
        s.inputContentHeight = inH
        s.motionVectorScaleX = 1.0
        s.motionVectorScaleY = 1.0
        s.jitterOffsetX = 0.0
        s.jitterOffsetY = 0.0
        s.isDepthReversed = false
        s.reset = temporalNeedsReset
        s.encode(commandBuffer: cmd)

        swap(&temporalCurrPyr, &temporalPrevPyr)
        temporalNeedsReset = false
        return out
        #else
        return nil
        #endif
    }

    private func upscaleFSR1(_ input: MTLTexture, to w: Int, _ h: Int, _ cmd: MTLCommandBuffer) -> MTLTexture? {
        guard let out = ensureComputeUpscaledTexture(w, h, inW: input.width, inH: input.height, tag: "AMD FSR 1.0 EASU"),
              let enc = cmd.makeComputeCommandEncoder() else { return nil }
        let sx = Float(input.width) / Float(max(1, w))
        let sy = Float(input.height) / Float(max(1, h))
        var p = FSR1EASUParams(con0: SIMD4(sx, sy, 0.5 * sx - 0.5, 0.5 * sy - 0.5))
        enc.setComputePipelineState(fsr1Pipeline)
        enc.setTexture(input, index: 0)
        enc.setTexture(out, index: 1)
        enc.setBytes(&p, length: MemoryLayout<FSR1EASUParams>.stride, index: 0)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1)
        enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        return out
    }

    private func upscaleNIS(_ input: MTLTexture, to w: Int, _ h: Int, sharpness: Int, _ cmd: MTLCommandBuffer) -> MTLTexture? {
        guard let out = ensureComputeUpscaledTexture(w, h, inW: input.width, inH: input.height, tag: "NVIDIA NIS"),
              let enc = cmd.makeComputeCommandEncoder() else { return nil }
        var p = NISParams(inW: input.width, inH: input.height, outW: w, outH: h, sharpness: sharpness)
        enc.setComputePipelineState(nisPipeline)
        enc.setTexture(input, index: 0)
        enc.setTexture(out, index: 1)
        enc.setBytes(&p, length: MemoryLayout<NISParams>.stride, index: 0)
        let tg = MTLSize(width: 256, height: 1, depth: 1)
        let grid = MTLSize(width: (w + 31) / 32, height: (h + 23) / 24, depth: 1)
        enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        return out
    }

    struct OffscreenRenderResult {
        let pixelBuffer: CVPixelBuffer
        let gpuMs: Double
        let metrics: ImageQualityMetrics
        let label: String
    }

    /// Renders a single frame synchronously through the exact Metal GPU pipeline (`convert -> upscale -> RCAS/Deband/LUT`)
    /// into an off-screen `32BGRA` `CVPixelBuffer` for verification and benchmarking.
    func benchmarkRender(_ pb: CVPixelBuffer, width: Int, height: Int, config: Config, iterations: Int = 5) -> OffscreenRenderResult? {
        let frames = Array(repeating: pb, count: max(1, iterations) + 1)
        let results = benchmarkSequence(frames, width: width, height: height, config: config, warmupCount: 1)
        guard let last = results.last else { return nil }
        let tail = results.dropFirst()
        let avgMs = tail.isEmpty ? last.gpuMs : tail.map(\.gpuMs).reduce(0, +) / Double(tail.count)
        return OffscreenRenderResult(pixelBuffer: last.pixelBuffer, gpuMs: avgMs, metrics: last.metrics, label: last.label)
    }

    /// Renders a sequential list of moving video frames through the exact Metal GPU pipeline (accumulating temporal history when enabled)
    /// and returns per-frame outputs + GPU timings (excluding the first `warmupCount` frames from `gpuMs` metrics).
    func benchmarkSequence(_ frames: [CVPixelBuffer], width: Int, height: Int, config: Config, warmupCount: Int = 1) -> [OffscreenRenderResult] {
        renderLock.lock(); defer { renderLock.unlock() }
        guard width > 0, height > 0, let first = frames.first else { return [] }

        let lutKey = (config.lutPreset, config.customLUTPath)
        if lastLUTKey == nil || lastLUTKey! != lutKey {
            lastLUTKey = lutKey
            lutTexture = CubeLUT.loadTexture(preset: config.lutPreset, customPath: config.customLUTPath, device: device)
        }

        if config.upscaler == .metalFXTemporal { temporalNeedsReset = true }
        let rawW = CVPixelBufferGetWidth(first), rawH = CVPixelBufferGetHeight(first)
        let layout = Self.computeLayout(rawW: rawW, rawH: rawH, drawableW: width, drawableH: height, config: config)

        var benchPool: CVPixelBufferPool?
        var benchPoolSize = (0, 0)
        var results: [OffscreenRenderResult] = []
        results.reserveCapacity(frames.count)

        for (idx, pb) in frames.enumerated() {
            guard let outPB = makeOffscreenPixelBuffer(pool: &benchPool, poolSize: &benchPoolSize, minCount: 2, width: width, height: height),
                  let cmd = commandQueue.makeCommandBuffer() else { return results }
            let vtActive = convert(pb, ptsNs: Int64(idx) * 16_666_667, cmd: cmd,
                                   targetWidth: layout.targetW, targetHeight: layout.targetH,
                                   upscaler: config.upscaler, chromaUpsampling: config.chromaUpsampling,
                                   videoRange: config.videoRange, keepRaw: config.splitScreenEnabled)
            guard let rgb = rgbTexture else { return results }
            var source: MTLTexture = rgb
            var upActive = false
            if config.upscaler != .off, layout.targetW >= rgb.width, layout.targetH >= rgb.height,
               layout.targetW * layout.targetH > rgb.width * rgb.height, layout.targetW <= 16384, layout.targetH <= 16384,
               let up = upscale(rgb, to: layout.targetW, layout.targetH, mode: config.upscaler, sharpness: config.sharpness, cmd) {
                source = up
                upActive = true
            }

            let params = makePresentParams(layout: layout, rgbWidth: rgb.width, rgbHeight: rgb.height,
                                           config: config, peak: 1, edrDrawable: false, ambientActive: false,
                                           skipRCAS: upActive && config.upscaler == .nvidiaNIS)
            guard encodeOffscreenPresent(into: outPB, source: source, ambientSource: nil,
                                         rawSource: rawTexture ?? rgb, params: params, cmd: cmd) != nil else {
                return results
            }
            cmd.commit()
            cmd.waitUntilCompleted()

            let gpuMs = (cmd.gpuEndTime - cmd.gpuStartTime) * 1000.0
            let label = makeStatusLabel(rawW: rawW, rawH: rawH, outW: source.width, outH: source.height,
                                        preUpscaled: false, upscaleActive: upActive, vtActive: vtActive,
                                        config: config, edrDrawable: false, peak: 1)
            let metrics = (idx >= max(0, warmupCount) || idx == frames.count - 1)
                ? DiagnosticsRecorder.analyzeQuality(pixelBuffer: outPB, step: 1)
                : ImageQualityMetrics(sharpness: 0, contrastStd: 0, saturationMean: 0, lumaMean: 0, lumaMin: 0, lumaMax: 0, below16Pct: 0, above235Pct: 0)
            results.append(OffscreenRenderResult(pixelBuffer: outPB, gpuMs: gpuMs, metrics: metrics, label: label))
        }
        return results
    }

    private func updateAmbient(from rgb: MTLTexture, cmd: MTLCommandBuffer, at now: CFTimeInterval) {
        let mw = max(1, rgb.width / 4), mh = max(1, rgb.height / 4)
        if ambientMips?.width != mw || ambientMips?.height != mh || ambientTexture == nil {
            let md = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: mw, height: mh, mipmapped: true)
            md.usage = [.renderTarget, .shaderRead]; md.storageMode = .private
            ambientMips = device.makeTexture(descriptor: md)
            let aw = min(32, mw), ah = max(1, Int((Double(aw) * Double(mh) / Double(mw)).rounded()))
            let ad = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: aw, height: ah, mipmapped: true)
            ad.usage = [.renderTarget, .shaderRead]; ad.storageMode = .private
            ambientTexture = device.makeTexture(descriptor: ad)
            ambientPrimed = false
        }
        guard let mips = ambientMips, let target = ambientTexture else { return }

        let down = MTLRenderPassDescriptor()
        down.colorAttachments[0].texture = mips
        down.colorAttachments[0].loadAction = .dontCare; down.colorAttachments[0].storeAction = .store
        guard let e1 = cmd.makeRenderCommandEncoder(descriptor: down) else { return }
        e1.setRenderPipelineState(downsamplePipeline)
        e1.setFragmentTexture(rgb, index: 0)
        e1.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e1.endEncoding()
        if mips.mipmapLevelCount > 1, let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: mips); blit.endEncoding()
        }

        let acc = MTLRenderPassDescriptor()
        acc.colorAttachments[0].texture = target
        acc.colorAttachments[0].loadAction = ambientPrimed ? .load : .clear
        acc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        acc.colorAttachments[0].storeAction = .store
        guard let e2 = cmd.makeRenderCommandEncoder(descriptor: acc) else { return }
        var p = SIMD4<Float>(ambientPrimed ? Float(1 - exp(-max(0, now - ambientUpdatedAt) / 0.06)) : 1, 0, 0, 0)
        ambientUpdatedAt = now
        e2.setRenderPipelineState(ambientPipeline)
        e2.setFragmentTexture(mips, index: 0)
        e2.setFragmentBytes(&p, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        e2.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e2.endEncoding()
        if target.mipmapLevelCount > 1, let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: target); blit.endEncoding()
        }
        ambientPrimed = true
    }

    private func cvTexture(_ pb: CVPixelBuffer, plane: Int, _ fmt: MTLPixelFormat) -> CVMetalTexture? {
        guard let cache = textureCache else { return nil }
        var tex: CVMetalTexture?
        let w = CVPixelBufferGetPlaneCount(pb) > 0 ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetPlaneCount(pb) > 0 ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, fmt, w, h, plane, &tex)
        return tex
    }

    private func encodeOffscreenPresent(
        into pb: CVPixelBuffer,
        source: MTLTexture,
        ambientSource: MTLTexture?,
        rawSource: MTLTexture,
        params: PresentParams,
        cmd: MTLCommandBuffer
    ) -> CVMetalTexture? {
        guard let cvTex = cvTexture(pb, plane: 0, .bgra8Unorm),
              let mtlTex = CVMetalTextureGetTexture(cvTex) else { return nil }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = mtlTex
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        var p = params
        enc.setRenderPipelineState(presentPipeline)
        enc.setFragmentTexture(source, index: 0)
        enc.setFragmentTexture(ambientSource ?? source, index: 1)
        enc.setFragmentTexture(rawSource, index: 2)
        enc.setFragmentTexture(lutTexture ?? dummyLUTTexture, index: 3)
        enc.setFragmentBytes(&p, length: MemoryLayout<PresentParams>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        return cvTex
    }

    private func makeOffscreenPixelBuffer(
        pool: inout CVPixelBufferPool?,
        poolSize: inout (Int, Int),
        minCount: Int,
        width w: Int,
        height h: Int
    ) -> CVPixelBuffer? {
        if pool == nil || poolSize != (w, h) {
            poolSize = (w, h)
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: minCount] as CFDictionary, attrs as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    private static func makeDummy3DTexture(device: MTLDevice) -> MTLTexture {
        let d = MTLTextureDescriptor()
        d.textureType = .type3D
        d.pixelFormat = .rgba32Float
        d.width = 1; d.height = 1; d.depth = 1
        d.usage = .shaderRead
        d.storageMode = .shared
        let tex = device.makeTexture(descriptor: d)!
        var px = SIMD4<Float>(0, 0, 0, 1)
        tex.replace(region: MTLRegionMake3D(0, 0, 0, 1, 1, 1), mipmapLevel: 0, slice: 0, withBytes: &px, bytesPerRow: 16, bytesPerImage: 16)
        return tex
    }
}

import Foundation
import CoreMedia
import CoreVideo
import Metal
import MetalFX
import QuartzCore
import Testing
import VideoToolbox
@testable import CastLight

// Replay lab, item 13 (docs/PLAN.md): newer frame-generation engines, scored next to the app's own.
//
// - VideoToolbox frame rate conversion (`VTFrameRateConversion`, normal and quality priority): Apple's high-quality
//   interpolator. It is not built for low latency, so its time matters as much as its score.
// - VideoToolbox optical flow (`VTOpticalFlow`, motion at 1/8 resolution) fed to the app's own upscale and synthesis
//   kernels (`optical_flow_smooth_upscale`, `fast_optical_flow_interpolate`): if this beats the Metal engine, its gap
//   is in motion estimation, not in building the frame.
// - MetalFX frame interpolation (`MTLFXFrameInterpolator`): built for games that hand it depth and motion vectors.
//   Here it gets VideoToolbox motion and a flat depth.
//
// All of these want 64-bit half-float RGBA (`RGhA`). Frames go yuvs → RGhA → engine → RGhA → yuvs through
// VideoToolbox and are then rendered by the app's own colour path, like ground truth. `LabColour` round trips
// measure what the conversion alone costs. None of this is in the app.

@available(macOS 26.0, *)
final class LabColour {
    let width: Int, height: Int
    private var toRGB: VTPixelTransferSession?
    private var fromRGB: VTPixelTransferSession?

    init?(width: Int, height: Int) {
        self.width = width; self.height = height
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &toRGB)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &fromRGB)
        guard toRGB != nil, fromRGB != nil else { return nil }
    }

    deinit {
        if let toRGB { VTPixelTransferSessionInvalidate(toRGB) }
        if let fromRGB { VTPixelTransferSessionInvalidate(fromRGB) }
    }

    /// Capture format → RGhA, with the colour attachments VideoToolbox sets.
    func rgb(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        guard let toRGB, let out = LabFrames.makeBuffer(width: width, height: height, format: kCVPixelFormatType_64RGBAHalf),
              VTPixelTransferSessionTransferImage(toRGB, from: pb, to: out) == noErr else { return nil }
        return out
    }

    /// RGhA → the pixel format, matrix, primaries and transfer function of `like`.
    func yuv(_ rgb: CVPixelBuffer, like: CVPixelBuffer) -> CVPixelBuffer? {
        guard let fromRGB,
              let out = LabFrames.makeBuffer(width: width, height: height, format: CVPixelBufferGetPixelFormatType(like)) else { return nil }
        let keys: [(CFString, CFString)] = [
            (kCVImageBufferYCbCrMatrixKey, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix),
            (kCVImageBufferColorPrimariesKey, kVTPixelTransferPropertyKey_DestinationColorPrimaries),
            (kCVImageBufferTransferFunctionKey, kVTPixelTransferPropertyKey_DestinationTransferFunction),
        ]
        for (attachment, property) in keys {
            if let v = CVBufferCopyAttachment(like, attachment, nil) { VTSessionSetProperty(fromRGB, key: property, value: v) }
        }
        CVBufferPropagateAttachments(like, out)
        guard VTPixelTransferSessionTransferImage(fromRGB, from: rgb, to: out) == noErr else { return nil }
        return out
    }
}

@available(macOS 26.0, *)
enum LabVT {
    final class Box: @unchecked Sendable {
        var error: Error?
        var ms = 0.0
    }
    struct TimedOut: LocalizedError { var errorDescription: String? { "timed out" } }
    struct SetupFailed: LocalizedError { var errorDescription: String? { "frame setup failed" } }

    static func time(_ ns: Int64) -> CMTime { CMTime(value: ns, timescale: 1_000_000_000) }

    /// Runs one request and waits for it; `ms` is the processor's own time, conversions excluded.
    static func run(_ processor: VTFrameProcessor, _ params: any VTFrameProcessorParameters,
                    timeout: Double) -> (error: Error?, ms: Double) {
        let sema = DispatchSemaphore(value: 0)
        let box = Box()
        let t0 = CACurrentMediaTime()
        processor.process(parameters: params) { _, err in
            box.error = err
            box.ms = (CACurrentMediaTime() - t0) * 1000
            sema.signal()
        }
        guard sema.wait(timeout: .now() + timeout) == .success else { return (TimedOut(), timeout * 1000) }
        return (box.error, box.ms)
    }
}

/// `VTFrameRateConversion` at phase 0.5. Unlike the low-latency interpolator, `sourceFrame` is the earlier frame and
/// `nextFrame` the later one. Each lab sample is unrelated to the last, so submissions are `.random`.
@available(macOS 26.0, *)
final class LabFrameRateConversion {
    let width: Int, height: Int
    private let processor = VTFrameProcessor()

    init?(width: Int, height: Int, quality: Bool) {
        self.width = width; self.height = height
        guard VTFrameRateConversionConfiguration.isSupported,
              let cfg = VTFrameRateConversionConfiguration(
                frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
                qualityPrioritization: quality ? .quality : .normal,
                revision: VTFrameRateConversionConfiguration.defaultRevision),
              (try? processor.startSession(configuration: cfg)) != nil else { return nil }
    }

    deinit { processor.endSession() }

    func interpolate(_ earlier: CVPixelBuffer, _ later: CVPixelBuffer, earlierPTS: Int64, laterPTS: Int64,
                     timeout: Double = 2) -> (output: CVPixelBuffer?, ms: Double, error: Error?) {
        guard let dst = LabFrames.makeBuffer(width: width, height: height, format: kCVPixelFormatType_64RGBAHalf),
              let src = VTFrameProcessorFrame(buffer: earlier, presentationTimeStamp: LabVT.time(earlierPTS)),
              let next = VTFrameProcessorFrame(buffer: later, presentationTimeStamp: LabVT.time(laterPTS)),
              let out = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: LabVT.time((earlierPTS + laterPTS) / 2)),
              let params = VTFrameRateConversionParameters(sourceFrame: src, nextFrame: next, opticalFlow: nil,
                                                           interpolationPhase: [0.5], submissionMode: .random,
                                                           destinationFrames: [out]) else {
            return (nil, 0, LabVT.SetupFailed())
        }
        let r = LabVT.run(processor, params, timeout: timeout)
        guard r.error == nil else { return (nil, r.ms, r.error) }
        CVBufferPropagateAttachments(earlier, dst)
        return (dst, r.ms, nil)
    }
}

/// `VTOpticalFlow`: forward (earlier → later) and backward flow, at the size the processor asks for (1/8 of the frame
/// on this Mac). Units and sign are found by the lab, not assumed.
@available(macOS 26.0, *)
final class LabVTOpticalFlow {
    let flowWidth: Int, flowHeight: Int, flowFormat: OSType
    private let processor = VTFrameProcessor()

    init?(width: Int, height: Int, quality: Bool) {
        guard VTOpticalFlowConfiguration.isSupported,
              let cfg = VTOpticalFlowConfiguration(frameWidth: width, frameHeight: height,
                                                   qualityPrioritization: quality ? .quality : .normal,
                                                   revision: VTOpticalFlowConfiguration.defaultRevision) else { return nil }
        let attrs = cfg.destinationPixelBufferAttributes
        flowWidth = (attrs[kCVPixelBufferWidthKey as String] as? NSNumber)?.intValue ?? width / 8
        flowHeight = (attrs[kCVPixelBufferHeightKey as String] as? NSNumber)?.intValue ?? height / 8
        flowFormat = (attrs[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
            ?? kCVPixelFormatType_TwoComponent16Half
        guard (try? processor.startSession(configuration: cfg)) != nil else { return nil }
    }

    deinit { processor.endSession() }

    func flow(_ earlier: CVPixelBuffer, _ later: CVPixelBuffer, earlierPTS: Int64, laterPTS: Int64,
              timeout: Double = 2) -> (forward: CVPixelBuffer, backward: CVPixelBuffer, ms: Double)? {
        guard let f = LabFrames.makeBuffer(width: flowWidth, height: flowHeight, format: flowFormat),
              let b = LabFrames.makeBuffer(width: flowWidth, height: flowHeight, format: flowFormat),
              let flow = VTFrameProcessorOpticalFlow(forwardFlow: f, backwardFlow: b),
              let src = VTFrameProcessorFrame(buffer: earlier, presentationTimeStamp: LabVT.time(earlierPTS)),
              let next = VTFrameProcessorFrame(buffer: later, presentationTimeStamp: LabVT.time(laterPTS)),
              let params = VTOpticalFlowParameters(sourceFrame: src, nextFrame: next, submissionMode: .random,
                                                   destinationOpticalFlow: flow) else { return nil }
        let r = LabVT.run(processor, params, timeout: timeout)
        return r.error == nil ? (f, b, r.ms) : nil
    }
}

/// The app's own optical-flow kernels, driven with outside flow: luma guides (`rgb_to_luma`), edge-aware upscale of
/// coarse flow to full resolution in pixels (`optical_flow_smooth_upscale`), and the bidirectional, occlusion-aware
/// synthesis (`fast_optical_flow_interpolate`), exactly as `OpticalFlowEngine` runs them after its own flow search.
final class LabFlowWarp {
    struct Convention: Hashable, CustomStringConvertible {
        /// Multiplies VideoToolbox's flow values to get full-resolution pixels (sign included).
        let scale: Float
        /// false: VideoToolbox's forward flow is earlier → later; true: it is later → earlier.
        let swapped: Bool
        var description: String { String(format: "×%g", scale) + (swapped ? ", swapped" : "") }
    }

    let device: MTLDevice
    let queue: MTLCommandQueue
    let width: Int, height: Int
    private var cache: CVMetalTextureCache?
    private let lumaPSO: MTLComputePipelineState
    private let smoothPSO: MTLComputePipelineState
    private let synthPSO: MTLComputePipelineState
    private let lumaPrev: MTLTexture, lumaCurr: MTLTexture
    /// Full-resolution flow in pixels, as the synthesis kernel and MetalFX take it.
    let currToPrev: MTLTexture, prevToCurr: MTLTexture

    init(device: MTLDevice, library: MTLLibrary, width: Int, height: Int) throws {
        self.device = device; self.width = width; self.height = height
        queue = try #require(device.makeCommandQueue())
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        func pso(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function: try #require(library.makeFunction(name: name)))
        }
        lumaPSO = try pso("rgb_to_luma")
        smoothPSO = try pso("optical_flow_smooth_upscale")
        synthPSO = try pso("fast_optical_flow_interpolate")
        func tex(_ fmt: MTLPixelFormat) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: width, height: height, mipmapped: false)
            d.storageMode = .private
            d.usage = [.shaderRead, .shaderWrite]
            return try #require(device.makeTexture(descriptor: d))
        }
        lumaPrev = try tex(.r16Float); lumaCurr = try tex(.r16Float)
        currToPrev = try tex(.rg16Float); prevToCurr = try tex(.rg16Float)
    }

    /// A Metal view of an IOSurface pixel buffer. Keep the returned `CVMetalTexture` alive until the GPU is done.
    func texture(_ pb: CVPixelBuffer, _ fmt: MTLPixelFormat) -> (MTLTexture, CVMetalTexture)? {
        guard let cache else { return nil }
        var cv: CVMetalTexture?
        let usage = MTLTextureUsage([.shaderRead, .shaderWrite, .renderTarget]).rawValue
        let attrs = [kCVMetalTextureUsage as String: NSNumber(value: usage)] as CFDictionary
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, attrs, fmt, CVPixelBufferGetWidth(pb),
                                                  CVPixelBufferGetHeight(pb), 0, &cv)
        guard let cv, let t = CVMetalTextureGetTexture(cv) else { return nil }
        return (t, cv)
    }

    static func gpuMs(_ cmd: MTLCommandBuffer) -> Double { max(0, cmd.gpuEndTime - cmd.gpuStartTime) * 1000 }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pso: MTLComputePipelineState, _ w: Int, _ h: Int) {
        enc.setComputePipelineState(pso)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        enc.dispatchThreadgroups(MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1), threadsPerThreadgroup: tg)
    }

    /// Fills `currToPrev` / `prevToCurr` from VideoToolbox's coarse flow. Returns GPU ms.
    func loadFlow(earlierRGB: CVPixelBuffer, laterRGB: CVPixelBuffer, forward: CVPixelBuffer, backward: CVPixelBuffer,
                  convention: Convention) -> Double? {
        guard let prevV = texture(earlierRGB, .rgba16Float), let currV = texture(laterRGB, .rgba16Float),
              let fwdV = texture(forward, .rg16Float), let bwdV = texture(backward, .rg16Float),
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
        let prev = prevV.0, curr = currV.0, fwd = fwdV.0, bwd = bwdV.0
        let prevToCurrSrc = convention.swapped ? bwd : fwd
        let currToPrevSrc = convention.swapped ? fwd : bwd
        enc.setTexture(prev, index: 0); enc.setTexture(lumaPrev, index: 1); dispatch(enc, lumaPSO, width, height)
        enc.setTexture(curr, index: 0); enc.setTexture(lumaCurr, index: 1); dispatch(enc, lumaPSO, width, height)
        var scale = SIMD2<Float>(repeating: convention.scale)
        // Same pairing as OpticalFlowEngine: curr → prev guided by the later frame, prev → curr by the earlier one.
        for (src, guide, dst) in [(currToPrevSrc, lumaCurr, currToPrev), (prevToCurrSrc, lumaPrev, prevToCurr)] {
            enc.setTexture(src, index: 0); enc.setTexture(guide, index: 1); enc.setTexture(dst, index: 2)
            enc.setBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            dispatch(enc, smoothPSO, width, height)
        }
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        withExtendedLifetime([prevV.1, currV.1, fwdV.1, bwdV.1]) {}
        return cmd.status == .completed ? Self.gpuMs(cmd) : nil
    }

    /// The app's synthesis kernel on the loaded flow; RGhA out. Returns GPU ms.
    func synthesize(earlierRGB: CVPixelBuffer, laterRGB: CVPixelBuffer, phase: Float) -> (CVPixelBuffer, Double)? {
        guard let out = LabFrames.makeBuffer(width: width, height: height, format: kCVPixelFormatType_64RGBAHalf),
              let prevV = texture(earlierRGB, .rgba16Float), let currV = texture(laterRGB, .rgba16Float),
              let dstV = texture(out, .rgba16Float),
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
        let prev = prevV.0, curr = currV.0, dst = dstV.0
        enc.setTexture(prev, index: 0); enc.setTexture(curr, index: 1)
        enc.setTexture(currToPrev, index: 2); enc.setTexture(prevToCurr, index: 3); enc.setTexture(dst, index: 4)
        var p = phase
        enc.setBytes(&p, length: MemoryLayout<Float>.stride, index: 0)
        dispatch(enc, synthPSO, width, height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        withExtendedLifetime([prevV.1, currV.1, dstV.1]) {}
        guard cmd.status == .completed else { return nil }
        CVBufferPropagateAttachments(earlierRGB, out)
        return (out, Self.gpuMs(cmd))
    }
}

/// `MTLFXFrameInterpolator` with outside motion (pixels, current → previous, as games supply it) and a flat depth.
@available(macOS 26.0, *)
final class LabMetalFXInterpolator {
    private let interpolator: MTLFXFrameInterpolator
    private let depth: MTLTexture
    private let warp: LabFlowWarp

    init?(warp: LabFlowWarp) {
        self.warp = warp
        let device = warp.device
        guard MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { return nil }
        let d = MTLFXFrameInterpolatorDescriptor()
        d.colorTextureFormat = .rgba16Float
        d.outputTextureFormat = .rgba16Float
        d.depthTextureFormat = .depth32Float
        d.motionTextureFormat = .rg16Float
        d.inputWidth = warp.width; d.inputHeight = warp.height
        d.outputWidth = warp.width; d.outputHeight = warp.height
        guard let fi = d.makeFrameInterpolator(device: device) else { return nil }
        interpolator = fi
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: warp.width,
                                                          height: warp.height, mipmapped: false)
        dd.storageMode = .private
        dd.usage = [.shaderRead, .renderTarget]
        guard let depth = device.makeTexture(descriptor: dd), let cmd = warp.queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 0.5
        cmd.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        self.depth = depth
    }

    /// Uses the flow last loaded into `warp` (`currToPrev`). Returns RGhA and GPU ms (of the last pass).
    /// `primeHistory`: first show it the earlier frame alone (history reset), as a game would have the frame before,
    /// then the pair without a reset, and keep the second result.
    func interpolate(earlierRGB: CVPixelBuffer, laterRGB: CVPixelBuffer, motionScale: SIMD2<Float>,
                     deltaTime: Float, primeHistory: Bool = false) -> (CVPixelBuffer, Double)? {
        if primeHistory {
            guard pass(earlierRGB: earlierRGB, laterRGB: earlierRGB, motionScale: motionScale, deltaTime: deltaTime,
                       reset: true) != nil else { return nil }
        }
        return pass(earlierRGB: earlierRGB, laterRGB: laterRGB, motionScale: motionScale, deltaTime: deltaTime,
                    reset: !primeHistory)
    }

    private func pass(earlierRGB: CVPixelBuffer, laterRGB: CVPixelBuffer, motionScale: SIMD2<Float>,
                      deltaTime: Float, reset: Bool) -> (CVPixelBuffer, Double)? {
        guard let out = LabFrames.makeBuffer(width: warp.width, height: warp.height, format: kCVPixelFormatType_64RGBAHalf),
              let prevV = warp.texture(earlierRGB, .rgba16Float), let currV = warp.texture(laterRGB, .rgba16Float),
              let dstV = warp.texture(out, .rgba16Float), let cmd = warp.queue.makeCommandBuffer() else { return nil }
        let prev = prevV.0, curr = currV.0, dst = dstV.0
        // Fill the output with a known colour first, so "returned the input" can't be stale memory.
        let clear = MTLRenderPassDescriptor()
        clear.colorAttachments[0].texture = dst
        clear.colorAttachments[0].loadAction = .clear
        clear.colorAttachments[0].storeAction = .store
        clear.colorAttachments[0].clearColor = MTLClearColor(red: 1, green: 0, blue: 1, alpha: 1)
        cmd.makeRenderCommandEncoder(descriptor: clear)?.endEncoding()
        interpolator.colorTexture = curr
        interpolator.prevColorTexture = prev
        interpolator.motionTexture = warp.currToPrev
        interpolator.depthTexture = depth
        interpolator.outputTexture = dst
        interpolator.motionVectorScaleX = motionScale.x
        interpolator.motionVectorScaleY = motionScale.y
        interpolator.deltaTime = deltaTime
        interpolator.nearPlane = 0.1
        interpolator.farPlane = 1000
        interpolator.fieldOfView = 60
        interpolator.aspectRatio = Float(warp.width) / Float(warp.height)
        interpolator.jitterOffsetX = 0
        interpolator.jitterOffsetY = 0
        interpolator.isDepthReversed = false
        interpolator.shouldResetHistory = reset
        interpolator.encode(commandBuffer: cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        withExtendedLifetime([prevV.1, currV.1, dstV.1]) {}
        guard cmd.status == .completed else { return nil }
        CVBufferPropagateAttachments(earlierRGB, out)
        return (out, LabFlowWarp.gpuMs(cmd))
    }
}

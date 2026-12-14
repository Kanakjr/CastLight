import Foundation
import Metal
import CoreVideo
import simd

/// GPU Pyramidal Optical Flow + Bidirectional Occlusion-Aware Frame Synthesis engine.
/// Works at ANY resolution (720p, 1080p, 1440p, 4K) on pure 2D RGB/YUV capture frames without needing depth buffers,
/// and outputs an `rgba16Float` / `rgb10a2Unorm` GPU texture directly into `MetalVideoRenderer` (where MetalFX Spatial
/// upscales it to the display resolution).
final class OpticalFlowEngine: @unchecked Sendable {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?

    private let nv12PSO: MTLRenderPipelineState
    private let yuy2PSO: MTLRenderPipelineState
    private let bgraPSO: MTLRenderPipelineState

    private let lumaPSO: MTLComputePipelineState
    private let downPSO: MTLComputePipelineState
    private let matchPSO: MTLComputePipelineState
    private let smoothPSO: MTLComputePipelineState
    private let synthPSO: MTLComputePipelineState

    private var width = 0
    private var height = 0

    private var prevRGB: MTLTexture?
    private var currRGB: MTLTexture?
    /// Output ring: each result stays untouched for the next two interpolations, so the renderer can still be reading
    /// (or re-drawing) the previous generated frame while the next one is computed.
    private var outTextures: [MTLTexture] = []
    private var outIndex = 0
    static let outputRingSize = 3

    // 4-level luma pyramid: L0 (w x h), L1 (w/2), L2 (w/4), L3 (w/8)
    private var prevPyr: [MTLTexture] = []
    private var currPyr: [MTLTexture] = []
    private var flowBackPyr: [MTLTexture] = []
    private var flowFwdPyr: [MTLTexture] = []
    private var fullFlowBack: MTLTexture?
    private var fullFlowFwd: MTLTexture?

    private struct FlowParams {
        var searchRadius: Int32
        var hasPrior: Int32
        var zeroBias: Float
        var pad: Float = 0
    }

    private struct YUVParams {
        var matrix: simd_float3x3
        var offset: SIMD3<Float>
        var scale: SIMD3<Float>
        var chroma: SIMD4<Float>
    }

    init(device: MTLDevice, library: MTLLibrary) throws {
        self.device = device
        guard let q = device.makeCommandQueue() else {
            throw NSError(domain: "OpticalFlowEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "No Metal command queue"])
        }
        self.commandQueue = q
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        func renderPSO(_ frag: String, fmt: MTLPixelFormat = .rgba16Float) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "fullscreen_vertex")
            d.fragmentFunction = library.makeFunction(name: frag)
            d.colorAttachments[0].pixelFormat = fmt
            return try device.makeRenderPipelineState(descriptor: d)
        }
        func computePSO(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw NSError(domain: "OpticalFlowEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "Missing kernel \(name)"])
            }
            return try device.makeComputePipelineState(function: fn)
        }

        nv12PSO = try renderPSO("nv12_fragment")
        yuy2PSO = try renderPSO("yuy2_fragment")
        bgraPSO = try renderPSO("bgra_fragment")

        lumaPSO = try computePSO("rgb_to_luma")
        downPSO = try computePSO("luma_downsample_2x")
        matchPSO = try computePSO("optical_flow_match")
        smoothPSO = try computePSO("optical_flow_smooth_upscale")
        synthPSO = try computePSO("fast_optical_flow_interpolate")
    }

    /// Interpolates at `phase` (0.5) between `previous` and `current` pixel buffers.
    /// `highQuality`: searches down to L1 (half-res) with wider radius + L0 smoothing; false uses a tighter search radius.
    func interpolate(
        previous: CVPixelBuffer,
        current: CVPixelBuffer,
        videoRange: VideoRange,
        highQuality: Bool,
        phase: Float = 0.5
    ) -> MTLTexture? {
        let w = CVPixelBufferGetWidth(current)
        let h = CVPixelBufferGetHeight(current)
        ensureTextures(w: w, h: h)

        guard let prevRGB, let currRGB, !outTextures.isEmpty,
              let fullFlowBack, let fullFlowFwd,
              let cmd = commandQueue.makeCommandBuffer() else { return nil }

        guard encodeConvert(previous, into: prevRGB, videoRange: videoRange, cmd: cmd),
              encodeConvert(current, into: currRGB, videoRange: videoRange, cmd: cmd) else {
            return nil
        }

        encodeLumaPyramid(rgb: prevRGB, pyramid: prevPyr, cmd: cmd)
        encodeLumaPyramid(rgb: currRGB, pyramid: currPyr, cmd: cmd)

        let refineRadius: Int32 = highQuality ? 3 : 2
        let baseRadius: Int32 = highQuality ? 5 : 4

        // Backward (curr -> prev) and Forward (prev -> curr) coarse-to-fine flow
        encodePyramidalFlow(srcPyr: currPyr, refPyr: prevPyr, flowPyr: flowBackPyr, baseRadius: baseRadius, refineRadius: refineRadius, cmd: cmd)
        encodePyramidalFlow(srcPyr: prevPyr, refPyr: currPyr, flowPyr: flowFwdPyr, baseRadius: baseRadius, refineRadius: refineRadius, cmd: cmd)

        if let enc = cmd.makeComputeCommandEncoder(), let l0b = flowBackPyr.first, let l0f = flowFwdPyr.first,
           let guideCurr = currPyr.first, let guidePrev = prevPyr.first {
            enc.setComputePipelineState(smoothPSO)

            var scaleB = SIMD2<Float>(Float(w) / Float(l0b.width), Float(h) / Float(l0b.height))
            enc.setTexture(l0b, index: 0)
            enc.setTexture(guideCurr, index: 1)
            enc.setTexture(fullFlowBack, index: 2)
            enc.setBytes(&scaleB, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            dispatch2D(enc, pso: smoothPSO, width: fullFlowBack.width, height: fullFlowBack.height)

            var scaleF = SIMD2<Float>(Float(w) / Float(l0f.width), Float(h) / Float(l0f.height))
            enc.setTexture(l0f, index: 0)
            enc.setTexture(guidePrev, index: 1)
            enc.setTexture(fullFlowFwd, index: 2)
            enc.setBytes(&scaleF, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            dispatch2D(enc, pso: smoothPSO, width: fullFlowFwd.width, height: fullFlowFwd.height)

            enc.endEncoding()
        }

        let outTexture = outTextures[outIndex]
        outIndex = (outIndex + 1) % outTextures.count
        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setComputePipelineState(synthPSO)
            enc.setTexture(prevRGB, index: 0)
            enc.setTexture(currRGB, index: 1)
            enc.setTexture(fullFlowBack, index: 2)
            enc.setTexture(fullFlowFwd, index: 3)
            enc.setTexture(outTexture, index: 4)
            var p = phase
            enc.setBytes(&p, length: MemoryLayout<Float>.stride, index: 0)
            dispatch2D(enc, pso: synthPSO, width: outTexture.width, height: outTexture.height)
            enc.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        return cmd.status == .completed ? outTexture : nil
    }

    private func ensureTextures(w: Int, h: Int) {
        if w == width && h == height && prevRGB != nil && !outTextures.isEmpty { return }
        width = w; height = h

        func makeTex(_ fmt: MTLPixelFormat, _ tw: Int, _ th: Int, usage: MTLTextureUsage) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: max(1, tw), height: max(1, th), mipmapped: false)
            d.usage = usage
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }

        prevRGB = makeTex(.rgba16Float, w, h, usage: [.renderTarget, .shaderRead, .shaderWrite])
        currRGB = makeTex(.rgba16Float, w, h, usage: [.renderTarget, .shaderRead, .shaderWrite])
        outTextures = (0..<Self.outputRingSize).compactMap { _ in
            makeTex(.rgb10a2Unorm, w, h, usage: [.renderTarget, .shaderRead, .shaderWrite])
        }
        outIndex = 0

        let dims = [
            (max(8, w), max(8, h)),
            (max(8, w / 2), max(8, h / 2)),
            (max(8, w / 4), max(8, h / 4)),
            (max(8, w / 8), max(8, h / 8))
        ]
        prevPyr = dims.compactMap { makeTex(.r16Float, $0.0, $0.1, usage: [.shaderRead, .shaderWrite]) }
        currPyr = dims.compactMap { makeTex(.r16Float, $0.0, $0.1, usage: [.shaderRead, .shaderWrite]) }

        let flowDims = Array(dims.dropFirst())
        flowBackPyr = flowDims.compactMap { makeTex(.rg16Float, $0.0, $0.1, usage: [.shaderRead, .shaderWrite]) }
        flowFwdPyr = flowDims.compactMap { makeTex(.rg16Float, $0.0, $0.1, usage: [.shaderRead, .shaderWrite]) }

        fullFlowBack = makeTex(.rg16Float, w, h, usage: [.shaderRead, .shaderWrite])
        fullFlowFwd = makeTex(.rg16Float, w, h, usage: [.shaderRead, .shaderWrite])
    }

    private func encodeLumaPyramid(rgb: MTLTexture, pyramid: [MTLTexture], cmd: MTLCommandBuffer) {
        guard pyramid.count >= 2, let enc = cmd.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(lumaPSO)
        enc.setTexture(rgb, index: 0)
        enc.setTexture(pyramid[0], index: 1)
        dispatch2D(enc, pso: lumaPSO, width: pyramid[0].width, height: pyramid[0].height)

        enc.setComputePipelineState(downPSO)
        for i in 1..<pyramid.count {
            enc.setTexture(pyramid[i - 1], index: 0)
            enc.setTexture(pyramid[i], index: 1)
            dispatch2D(enc, pso: downPSO, width: pyramid[i].width, height: pyramid[i].height)
        }
        enc.endEncoding()
    }

    private func encodePyramidalFlow(srcPyr: [MTLTexture], refPyr: [MTLTexture], flowPyr: [MTLTexture],
                                     baseRadius: Int32, refineRadius: Int32, cmd: MTLCommandBuffer) {
        guard srcPyr.count == 4, flowPyr.count == 3, let enc = cmd.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(matchPSO)
        for fIdx in stride(from: flowPyr.count - 1, through: 0, by: -1) {
            let pIdx = fIdx + 1
            let hasPrior = fIdx < flowPyr.count - 1
            var params = FlowParams(
                searchRadius: hasPrior ? refineRadius : baseRadius,
                hasPrior: hasPrior ? 1 : 0,
                zeroBias: 0.002
            )
            enc.setTexture(srcPyr[pIdx], index: 0)
            enc.setTexture(refPyr[pIdx], index: 1)
            enc.setTexture(hasPrior ? flowPyr[fIdx + 1] : flowPyr[fIdx], index: 2)
            enc.setTexture(flowPyr[fIdx], index: 3)
            enc.setBytes(&params, length: MemoryLayout<FlowParams>.stride, index: 0)
            dispatch2D(enc, pso: matchPSO, width: flowPyr[fIdx].width, height: flowPyr[fIdx].height)
        }
        enc.endEncoding()
    }

    private func encodeConvert(_ pb: CVPixelBuffer, into target: MTLTexture, videoRange: VideoRange, cmd: MTLCommandBuffer) -> Bool {
        guard let cache = textureCache else { return false }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }

        var is709 = true
        if let m = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String {
            is709 = m != (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        }

        if fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8 {
            var tex: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rgba8Unorm, w / 2, h, 0, &tex)
            guard let tex, let mt = CVMetalTextureGetTexture(tex) else { enc.endEncoding(); return false }
            let full = (videoRange == .full)
            var p = Self.makeYUVParams(fullRange: full, matrix709: is709, tenBit: false)
            p.chroma = SIMD4(fmt == kCVPixelFormatType_422YpCbCr8 ? 1 : 0, 0, 1, 20.0)
            enc.setRenderPipelineState(yuy2PSO)
            enc.setFragmentTexture(mt, index: 0)
            enc.setFragmentBytes(&p, length: MemoryLayout<YUVParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.addCompletedHandler { _ in _ = tex; _ = pb }
            return true
        }

        if fmt == kCVPixelFormatType_32BGRA {
            var tex: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &tex)
            guard let tex, let mt = CVMetalTextureGetTexture(tex) else { enc.endEncoding(); return false }
            enc.setRenderPipelineState(bgraPSO)
            enc.setFragmentTexture(mt, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.addCompletedHandler { _ in _ = tex; _ = pb }
            return true
        }

        let tenBit = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        var full = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        if videoRange == .limited { full = false } else if videoRange == .full { full = true }

        var yTex: CVMetalTexture?, uvTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, tenBit ? .r16Unorm : .r8Unorm, CVPixelBufferGetWidthOfPlane(pb, 0), CVPixelBufferGetHeightOfPlane(pb, 0), 0, &yTex)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, tenBit ? .rg16Unorm : .rg8Unorm, CVPixelBufferGetWidthOfPlane(pb, 1), CVPixelBufferGetHeightOfPlane(pb, 1), 1, &uvTex)
        guard let yTex, let uvTex, let ym = CVMetalTextureGetTexture(yTex), let uvm = CVMetalTextureGetTexture(uvTex) else {
            enc.endEncoding(); return false
        }
        var p = Self.makeYUVParams(fullRange: full, matrix709: is709, tenBit: tenBit)
        p.chroma = SIMD4(0.25 / Float(max(1, uvm.width)), 0, 1, 20.0)
        enc.setRenderPipelineState(nv12PSO)
        enc.setFragmentTexture(ym, index: 0)
        enc.setFragmentTexture(uvm, index: 1)
        enc.setFragmentBytes(&p, length: MemoryLayout<YUVParams>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.addCompletedHandler { _ in _ = yTex; _ = uvTex; _ = pb }
        return true
    }

    private func dispatch2D(_ enc: MTLComputeCommandEncoder, pso: MTLComputePipelineState, width w: Int, height h: Int) {
        let tw = min(16, pso.threadExecutionWidth)
        let th = max(1, min(16, pso.maxTotalThreadsPerThreadgroup / tw))
        let tg = MTLSize(width: tw, height: th, depth: 1)
        let grid = MTLSize(width: w, height: h, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
    }

    private static func makeYUVParams(fullRange: Bool, matrix709: Bool, tenBit: Bool) -> YUVParams {
        let m: simd_float3x3 = matrix709
            ? simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.1873, 1.8556), SIMD3(1.5748, -0.4681, 0)))
            : simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.3441, 1.772), SIMD3(1.402, -0.7141, 0)))
        let unit: Double = tenBit ? 65535.0 / 64 : 255
        let peak: Double = tenBit ? 1023 : 255, black: Double = tenBit ? 64 : 16, mid: Double = tenBit ? 512 : 128
        let ySpan: Double = tenBit ? 876 : 219, cSpan: Double = tenBit ? 896 : 224
        if fullRange {
            return YUVParams(matrix: m, offset: SIMD3(0, Float(mid / unit), Float(mid / unit)), scale: SIMD3(repeating: Float(unit / peak)), chroma: .zero)
        }
        return YUVParams(matrix: m, offset: SIMD3(Float(black / unit), Float(mid / unit), Float(mid / unit)),
                         scale: SIMD3(Float(unit / ySpan), Float(unit / cSpan), Float(unit / cSpan)), chroma: .zero)
    }
}

import Testing
import Metal
import CoreVideo
import QuartzCore
@testable import CastLight

struct OpticalFlowTests {
    static func readbackHorizontalCentre(_ tex: MTLTexture, device: MTLDevice, library: MTLLibrary) -> Double {
        let w = tex.width, h = tex.height
        // Read rgb10a2Unorm or rgba16Float uniformly via a tiny blit-compatible stage or convert to rgba16Float
        let q = device.makeCommandQueue()!
        let cmd = q.makeCommandBuffer()!

        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        let f16Tex = device.makeTexture(descriptor: d)!

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = f16Tex
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        let psoDesc = MTLRenderPipelineDescriptor()
        psoDesc.vertexFunction = library.makeFunction(name: "fullscreen_vertex")
        psoDesc.fragmentFunction = library.makeFunction(name: "bgra_fragment")
        psoDesc.colorAttachments[0].pixelFormat = .rgba16Float
        let pso = try! device.makeRenderPipelineState(descriptor: psoDesc)
        let enc = cmd.makeRenderCommandEncoder(descriptor: rpd)!
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(tex, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        let bytesPerRow = w * 8
        let buf = device.makeBuffer(length: bytesPerRow * h, options: .storageModeShared)!
        let blit = cmd.makeBlitCommandEncoder()!
        blit.copy(from: f16Tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: buf, destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * h)
        blit.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()

        let ptr = buf.contents().bindMemory(to: UInt16.self, capacity: w * h * 4)
        var sum = 0.0, cnt = 0.0
        for y in stride(from: h / 2 - 20, to: h / 2 + 20, by: 2) {
            for x in 0..<w {
                let rBits = ptr[(y * w + x) * 4]
                let r = Float(Float16(bitPattern: rBits))
                if r > 0.65 {
                    sum += Double(x)
                    cnt += 1
                }
            }
        }
        return cnt > 0 ? sum / cnt : -1
    }

    @Test func fastAndQualityOpticalFlowInterpolate720pAnd1440p() throws {
        let renderer = try MetalVideoRenderer()
        let engine = try OpticalFlowEngine(device: renderer.device, library: renderer.shaderLibrary)

        // 720p moving box
        let f0 = FrameGeneratorTests.make420v(width: 1280, height: 720, boxX: 300)
        let f1 = FrameGeneratorTests.make420v(width: 1280, height: 720, boxX: 332)
        let fastTex = try #require(engine.interpolate(previous: f0, current: f1, videoRange: .limited, highQuality: false, phase: 0.5))
        let fastX = Self.readbackHorizontalCentre(fastTex, device: renderer.device, library: renderer.shaderLibrary)
        #expect(fastX > 304 && fastX < 328)

        let hqTex = try #require(engine.interpolate(previous: f0, current: f1, videoRange: .limited, highQuality: true, phase: 0.5))
        let hqX = Self.readbackHorizontalCentre(hqTex, device: renderer.device, library: renderer.shaderLibrary)
        #expect(hqX > 304 && hqX < 328)

        // 1440p native QHD moving box (30 -> 60 fps)
        let q0 = FrameGeneratorTests.make420v(width: 2560, height: 1440, boxX: 600)
        let q1 = FrameGeneratorTests.make420v(width: 2560, height: 1440, boxX: 640)
        let t0 = CACurrentMediaTime()
        let qTex = try #require(engine.interpolate(previous: q0, current: q1, videoRange: .limited, highQuality: false, phase: 0.5))
        let ms = (CACurrentMediaTime() - t0) * 1000
        let qX = Self.readbackHorizontalCentre(qTex, device: renderer.device, library: renderer.shaderLibrary)
        print(String(format: "OpticalFlow 1440p fast=%.2f ms, center=%.1f (expected ~620)", ms, qX))
        #expect(qTex.width == 2560 && qTex.height == 1440)
        #expect(qX > 606 && qX < 634)
    }
}

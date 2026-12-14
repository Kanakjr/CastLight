import Foundation
import Testing
import Metal
import QuartzCore
import CoreVideo
@testable import CastLight

/// Regression for a texture overwrite between frame generation and the renderer: after showing an optical-flow
/// frame the renderer adopted the engine's output texture as its own conversion target, so the next captured frame
/// was converted INTO the engine's texture (and the engine wrote its next frame into what was on screen).
struct TextureOwnershipTests {
    static func sharedTexture(_ device: MTLDevice, _ w: Int, _ h: Int) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgb10a2Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead, .shaderWrite]
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)!
    }

    static func fill(_ tex: MTLTexture, red: Double, green: Double, device: MTLDevice) {
        let q = device.makeCommandQueue()!
        let cmd = q.makeCommandBuffer()!
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tex
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: red, green: green, blue: 0, alpha: 1)
        cmd.makeRenderCommandEncoder(descriptor: rpd)!.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
    }

    static func pixel(_ tex: MTLTexture, x: Int, y: Int) -> UInt32 {
        var v: UInt32 = 0
        tex.getBytes(&v, bytesPerRow: tex.width * 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return v
    }

    @Test func capturedFrameIsNeverConvertedIntoGeneratedFrameTexture() async throws {
        let renderer = try MetalVideoRenderer()
        let w = 640, h = 360
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: w, height: h)

        // A "generated" frame owned by someone else (the optical-flow engine), pure red.
        let generated = Self.sharedTexture(renderer.device, w, h)
        Self.fill(generated, red: 1, green: 0, device: renderer.device)
        let before = Self.pixel(generated, x: w / 2, y: h / 2)

        renderer.renderForTesting(RenderInputFrame(source: .gpuTexture(generated, rawPixelBuffer: nil, sourceWidth: w, sourceHeight: h,
                                                                       preUpscaled: false),
                                                   ptsNs: 0, arrivedAt: CACurrentMediaTime(), isGenerated: true), layer: layer)
        // Next captured (real) frame: grey yuvs, same size and format as the generated texture.
        let grey = FrameGeneratorTests.makeYUVS(width: w, height: h, boxX: -1000)
        renderer.renderForTesting(RenderInputFrame(source: .pixelBuffer(grey), ptsNs: 16_666_667, arrivedAt: CACurrentMediaTime(),
                                                   isGenerated: false), layer: layer)
        try await Task.sleep(nanoseconds: 200_000_000) // let the renderer's command buffers finish

        #expect(Self.pixel(generated, x: w / 2, y: h / 2) == before, "renderer wrote into a texture it doesn't own")
    }

    @Test func opticalFlowKeepsPreviousResultsIntact() throws {
        let renderer = try MetalVideoRenderer()
        let engine = try OpticalFlowEngine(device: renderer.device, library: renderer.shaderLibrary)
        let frames = (0..<5).map { FrameGeneratorTests.makeYUVS(width: 320, height: 180, boxX: 60 + $0 * 20) }
        var outs: [MTLTexture] = []
        for i in 1..<frames.count {
            let t = try #require(engine.interpolate(previous: frames[i - 1], current: frames[i], videoRange: .auto, highQuality: false))
            outs.append(t)
        }
        // Three consecutive results are three different textures; the ring wraps after that.
        #expect(outs[0] !== outs[1] && outs[1] !== outs[2] && outs[0] !== outs[2])
        #expect(outs[3] === outs[0])
    }
}

import Testing
import CoreVideo
import AVFoundation
@testable import CastLight

struct RenderPipelineTests {
    @Test func rendererInitializesAllMetalPipelines() throws {
        let renderer = try MetalVideoRenderer()
        #expect(renderer.device.name.isEmpty == false)
        #expect(MetalVideoRenderer.sharpenLobe(sharpness: 10) > 0.15)
    }

    @Test func lumaMeterHandles420vAndYUVS() throws {
        let pb420 = FrameGeneratorTests.make420v(width: 640, height: 360, boxX: 200)
        let h420 = try #require(LumaMeter.histogram(pb420))
        #expect(LumaMeter.rangeGuess(h420) == "Limited 16–235")

        let pbYuvs = FrameGeneratorTests.makeYUVS(width: 640, height: 360, boxX: 200)
        let hYuvs = try #require(LumaMeter.histogram(pbYuvs))
        #expect(LumaMeter.rangeGuess(hYuvs) == "Limited 16–235")
    }

    @Test func framePacerMaintainsSteadyCadence() {
        var pacer = FramePacer<Int>()
        for i in 0..<20 {
            let pts = Int64(i) * 16_666_667
            let arrival = Double(i) * 0.0166667 + (i % 2 == 0 ? 0.002 : -0.002)
            pacer.enqueue(i, ptsNs: pts, at: arrival)
            _ = pacer.dequeue(at: arrival + 0.01)
        }
        #expect(pacer.interval > 0.014 && pacer.interval < 0.019)
    }

    @Test func syntheticSourceStreamsFramesAndAudioIntoFrameGenerator() async throws {
        let renderer = try MetalVideoRenderer()
        let gen = FrameGenerator(renderer: renderer)
        gen.mode = .fastMetalOpticalFlow
        gen.targetMode = .thirtyFPSOnly

        let sim = SyntheticSource(profile: .crisp720p30)
        final class Counter: @unchecked Sendable {
            var video = 0
            var audio = 0
            let lock = NSLock()
        }
        let counter = Counter()
        sim.onVideoFrame = { frame in
            counter.lock.lock(); counter.video += 1; counter.lock.unlock()
            gen.ingest(frame)
        }
        sim.onAudioPCM = { _, frames, _, _ in
            counter.lock.lock(); counter.audio += frames; counter.lock.unlock()
        }
        sim.start()
        try await Task.sleep(nanoseconds: 350_000_000)
        sim.stop()

        let (vCount, aCount) = counter.lock.withLock { (counter.video, counter.audio) }
        #expect(vCount >= 5)
        #expect(aCount > 4000)
    }

    @Test func externalCaptureDeviceFormatSelectionPrefersYUVSAtRequestedSize() {
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
        guard let dev = discovery.devices.first else { return }
        if let f1080 = UVCCaptureSource.pickFormat(device: dev, width: 1920, height: 1080, fps: 60, pref: .autoBestChroma) {
            let dims = CMVideoFormatDescriptionGetDimensions(f1080.format.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f1080.format.formatDescription)
            #expect(dims.width == 1920 && dims.height == 1080)
            #expect(abs(f1080.fps - 60) < 0.05)
            #expect(sub == kCVPixelFormatType_422YpCbCr8_yuvs)
        }
        if let f1440 = UVCCaptureSource.pickFormat(device: dev, width: 2560, height: 1440, fps: 30, pref: .yuv420) {
            let dims = CMVideoFormatDescriptionGetDimensions(f1440.format.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f1440.format.formatDescription)
            #expect(dims.width == 2560 && dims.height == 1440)
            #expect(abs(f1440.fps - 30) < 0.05)
            #expect(sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        }
    }
}

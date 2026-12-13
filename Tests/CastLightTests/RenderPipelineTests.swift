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

    @Test func fsr1UpscalerReconstructsEdgesWithoutRingingOrArtifacts() throws {
        let renderer = try MetalVideoRenderer()
        let w = 320, h = 180
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, w, h, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &pb
        )
        let buf = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buf, [])
        if let base = CVPixelBufferGetBaseAddress(buf)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            for row in 0..<h {
                let line = base + row * bpr
                for col in 0..<w {
                    // Alternating 2px diagonal checkerboard pattern (reveals bilinear attenuation vs EASU+RCAS recovery)
                    let on = (((col + row) / 2) & 1) == 0
                    let v: UInt8 = on ? 220 : 40
                    let p = line + col * 4
                    p[0] = v; p[1] = v; p[2] = v; p[3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])

        var offCfg = MetalVideoRenderer.Config()
        offCfg.upscaler = .off
        offCfg.sharpness = 0
        offCfg.deband = false
        offCfg.ambient = false

        var fsrCfg = offCfg
        fsrCfg.upscaler = .fsr1
        fsrCfg.sharpness = 9

        let offRes = try #require(renderer.benchmarkRender(buf, width: 640, height: 360, config: offCfg, iterations: 1))
        let fsrRes = try #require(renderer.benchmarkRender(buf, width: 640, height: 360, config: fsrCfg, iterations: 1))

        #expect(fsrRes.label.contains("FSR 1.0 320×180→640×360"))
        #expect(CVPixelBufferGetWidth(fsrRes.pixelBuffer) == 640)
        #expect(CVPixelBufferGetHeight(fsrRes.pixelBuffer) == 360)
        #expect(fsrRes.metrics.sharpness > offRes.metrics.sharpness * 1.15)
        #expect(abs(fsrRes.metrics.lumaMean - offRes.metrics.lumaMean) < 0.02)

        var nisCfg = offCfg
        nisCfg.upscaler = .nvidiaNIS
        nisCfg.sharpness = 5

        let nisRes = try #require(renderer.benchmarkRender(buf, width: 640, height: 360, config: nisCfg, iterations: 1))
        #expect(nisRes.label.contains("NVIDIA NIS 320×180→640×360"))
        #expect(nisRes.label.contains("DirSharp 5"))
        #expect(CVPixelBufferGetWidth(nisRes.pixelBuffer) == 640)
        #expect(CVPixelBufferGetHeight(nisRes.pixelBuffer) == 360)
        #expect(nisRes.metrics.sharpness > offRes.metrics.sharpness * 1.15)
        #expect(abs(nisRes.metrics.lumaMean - offRes.metrics.lumaMean) < 0.02)

        // Temporal upscaler across a moving 4-frame sequence
        let movingFrames = (0..<4).map { i in
            FrameGeneratorTests.make420v(width: 640, height: 360, boxX: 240 + i * 16)
        }
        var tempCfg = offCfg
        tempCfg.upscaler = .metalFXTemporal
        tempCfg.sharpness = 5
        let tempResults = renderer.benchmarkSequence(movingFrames, width: 1280, height: 720, config: tempCfg, warmupCount: 1)
        #expect(tempResults.count == 4)
        let lastTemp = try #require(tempResults.last)
        #expect(lastTemp.label.contains("MetalFX Temporal 640×360→1280×720"))
        #expect(CVPixelBufferGetWidth(lastTemp.pixelBuffer) == 1280)
        #expect(lastTemp.metrics.sharpness > 0.0008)
        #expect(abs(lastTemp.metrics.lumaMean - 0.30) < 0.15)
    }
}

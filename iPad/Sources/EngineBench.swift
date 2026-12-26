import AVFoundation
import CoreVideo
import Metal
import QuartzCore
import VideoToolbox

/// Times the frame-generation engines on this iPad, at the pace a game would ask for them. Started with `-bench`
/// (see `PadAutomation`); the app never runs it by itself.
enum EngineBench {
    static func run(clip: URL?) async -> [String: Any] {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async { done.resume(returning: measure(clip: clip)) }
        }
    }

    private static func measure(clip: URL?) -> [String: Any] {
        var report: [String: Any] = ["thermalAtStart": ProcessInfo.processInfo.thermalState.rawValue]
        let frames = clip.map { load($0, limit: 24) } ?? []
        guard frames.count >= 2, let device = MTLCreateSystemDefaultDevice(),
              let library = try? MetalVideoRenderer.loadLibrary(device) else {
            report["error"] = "No frames to test with"
            return report
        }
        let w = CVPixelBufferGetWidth(frames[0]), h = CVPixelBufferGetHeight(frames[0])
        report["size"] = "\(w)x\(h)"
        report["mlSupported"] = VTLowLatencyFrameInterpolationConfiguration.isSupported

        if let ml = VTFrameInterpolatorSession(width: w, height: h) as VTFrameInterpolatorSession? {
            for _ in 0..<200 { if case .loading = ml.state { Thread.sleep(forTimeInterval: 0.05) } else { break } }
            if case .ready = ml.state {
                for hz in [30.0, 60.0] {
                    report["appleML_1point_at\(Int(hz))"] = time(count: 240, hz: hz) { i in
                        let a = frames[i % (frames.count - 1)], b = frames[i % (frames.count - 1) + 1]
                        return ml.interpolate(a, b, prevPTS: Int64(i) * 33_333_333, pts: Int64(i + 1) * 33_333_333) != nil
                    }
                }
            } else {
                report["appleML"] = "\(ml.state)"
            }
        }
        if let flow = try? OpticalFlowEngine(device: device, library: library) {
            for hq in [false, true] {
                report["flow_\(hq ? "quality" : "fast")_at30"] = time(count: 150, hz: 30) { i in
                    let k = i % (frames.count - 1)
                    return flow.interpolate(previous: frames[k], current: frames[k + 1], videoRange: .auto, highQuality: hq) != nil
                }
            }
        }
        report["thermalAtEnd"] = ProcessInfo.processInfo.thermalState.rawValue
        return report
    }

    private static func time(count: Int, hz: Double, _ work: (Int) -> Bool) -> [String: Any] {
        var ms: [Double] = [], failed = 0
        let start = CACurrentMediaTime()
        for i in 0..<count {
            let due = start + Double(i) / hz
            let wait = due - CACurrentMediaTime()
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            let t0 = CACurrentMediaTime()
            if !work(i) { failed += 1 }
            ms.append((CACurrentMediaTime() - t0) * 1000)
        }
        // The first second is the engine and the clocks warming up.
        let s = ms.dropFirst(Int(hz)).sorted()
        func p(_ q: Double) -> Double { ((s[min(s.count - 1, Int(Double(s.count - 1) * q))]) * 100).rounded() / 100 }
        return ["p50": p(0.5), "p90": p(0.9), "p99": p(0.99), "max": p(1), "failed": failed, "count": count]
    }

    private static func load(_ url: URL, limit: Int) -> [CVPixelBuffer] {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { return [] }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        reader.add(output)
        guard reader.startReading() else { return [] }
        var frames: [CVPixelBuffer] = [], last: [UInt8] = []
        while frames.count < limit, let sample = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            // A 30 fps game sends each frame twice; only the different ones are worth interpolating between.
            let sig = FrameGenerator.lumaSignature(pb)
            if FrameGenerator.isSameFrame(last, sig) { continue }
            last = sig
            frames.append(pb)
        }
        reader.cancelReading()
        return frames
    }
}

import Foundation
import Testing
import CoreVideo
import QuartzCore
@testable import CastLight

/// Regression for the live meter reading "Full 0–255, min 0, max 255, 50% below 16" on a limited-range signal whose
/// real luma spans 12.5–238.2: a blank first frame stayed in a whole-session histogram.
struct LumaMeterTests {
    /// yuvs frame with luma cycling through `values` (a vertical ramp of bands) and neutral chroma.
    static func frame(_ values: [UInt8], width: Int = 320, height: Int = 180) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_422YpCbCr8_yuvs,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb)
        let buf = pb!
        CVPixelBufferLockBaseAddress(buf, [])
        let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        for row in 0..<height {
            let line = base + row * bpr
            for col in 0..<width {
                line[col * 2] = values.isEmpty ? 0 : values[(col * values.count) / width]
                line[col * 2 + 1] = values.isEmpty ? 0 : 128
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return buf
    }

    static let limitedGame: [UInt8] = [13, 16, 30, 60, 90, 120, 150, 180, 210, 235, 238]
    static let fullRange: [UInt8] = [0, 2, 5, 40, 90, 140, 190, 240, 250, 255]

    private func feed(_ meter: LumaMeter, _ pb: CVPixelBuffer, frames: Int) {
        for _ in 0..<frames { meter.sample(pb) }
        meter.waitUntilIdle()
    }

    @Test func blankFirstFrameDoesNotFlipLimitedToFull() {
        let meter = LumaMeter()
        feed(meter, Self.frame([]), frames: 1)                      // blank startup frame (all zero)
        feed(meter, Self.frame(Self.limitedGame), frames: 600)       // 10 s of real limited-range video
        #expect(meter.currentSummary.hasPrefix("Limited 16–235"), "\(meter.currentSummary)")
        #expect(meter.currentSummary.contains("min 13"), "\(meter.currentSummary)")
    }

    @Test func fullRangeIsDetected() {
        let meter = LumaMeter()
        feed(meter, Self.frame(Self.fullRange), frames: 400)
        #expect(meter.currentSummary.hasPrefix("Full 0–255"), "\(meter.currentSummary)")
    }

    @Test func rollingWindowForgetsOldContent() {
        let meter = LumaMeter()
        feed(meter, Self.frame(Self.fullRange), frames: 400)
        #expect(meter.currentSummary.hasPrefix("Full"))
        feed(meter, Self.frame(Self.limitedGame), frames: LumaMeter.every * (LumaMeter.windowSamples + 1))
        #expect(meter.currentSummary.hasPrefix("Limited"), "\(meter.currentSummary)")
    }

    /// Live regression: the Xbox signal is limited range (a raw recording spans 11–239), but a few frames with 0/255
    /// pixels in the pooled window made the HUD read "Full 0–255".
    @Test func oddFramesWithExtremesStayLimited() {
        let meter = LumaMeter()
        let odd = Self.frame([0, 16, 60, 120, 180, 235, 255] + Array(repeating: 120, count: 93))   // ~2% at 0 and 255
        feed(meter, Self.frame(Self.limitedGame), frames: LumaMeter.warmupFrames + LumaMeter.every * 6)
        feed(meter, odd, frames: LumaMeter.every * 2)
        feed(meter, Self.frame(Self.limitedGame), frames: LumaMeter.every * 7)
        #expect(meter.currentSummary.hasPrefix("Limited 16–235"), "\(meter.currentSummary)")
        #expect(meter.currentSummary.contains("extremes in 2/15 samples"), "\(meter.currentSummary)")
    }

    @Test func fullRangeInMostSamplesIsFull() {
        let limited = LumaMeter.histogram(Self.frame(Self.limitedGame))!
        let full = LumaMeter.histogram(Self.frame(Self.fullRange))!
        #expect(LumaMeter.rangeGuess(samples: Array(repeating: full, count: 8) + Array(repeating: limited, count: 7)) == "Full 0–255")
        #expect(LumaMeter.rangeGuess(samples: Array(repeating: full, count: 7) + Array(repeating: limited, count: 8)) == "Limited 16–235")
    }

    @Test func midTonesOnlyAreUndetermined() {
        #expect(LumaMeter.rangeGuess(LumaMeter.histogram(Self.frame([60, 90, 120, 150]))!).hasPrefix("undetermined"))
    }

    @Test func referenceOvershootStaysLimited() {
        // The real reference capture: 0.30% below 16, none below 8, 0.04% above 235, max 238.
        var h = [Int](repeating: 0, count: 256)
        h[13] = 30; h[14] = 100; h[15] = 170          // 0.30%
        h[236] = 20; h[238] = 20                      // 0.04%
        h[120] = 100_000 - 340
        #expect(LumaMeter.rangeGuess(h) == "Limited 16–235")
    }

    /// Live regression: with Apple ML frame gen on, generated 420v frames (with 0/255 overshoot) were sampled too, and
    /// the HUD read "420v · Full 0–255" for a limited-range yuvs capture.
    @Test func rendererMetersCapturedFramesOnly() async throws {
        let renderer = try MetalVideoRenderer()
        let real = Self.frame(Self.limitedGame)
        let generatedFull = Self.frame(Self.fullRange)
        let generated420 = FrameGeneratorTests.make420v(width: 320, height: 180, boxX: 40)
        for i in 0..<400 {
            renderer.enqueue(RenderInputFrame(source: .pixelBuffer(real), ptsNs: Int64(i) * 33_333_333,
                                              arrivedAt: CACurrentMediaTime(), isGenerated: false))
            // Three generated frames per real one, so every-120th sampling of ALL frames would only ever hit
            // generated frames (index ≡ 3 mod 4), while sampling real frames only must ignore them.
            for g in 0..<3 {
                renderer.enqueue(RenderInputFrame(source: .pixelBuffer(g == 1 ? generatedFull : generated420),
                                                  ptsNs: Int64(i) * 33_333_333 + Int64(g + 1) * 8_000_000,
                                                  arrivedAt: CACurrentMediaTime(), isGenerated: true))
            }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(renderer.lumaSummary.hasPrefix("Limited 16–235"), "\(renderer.lumaSummary)")
        #expect(renderer.pixelFormatName == "yuvs")
    }
}

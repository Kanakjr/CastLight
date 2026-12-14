import Foundation
import Testing
import CoreVideo
@testable import CastLight

struct DiagnosticsTests {
    @Test func frameTimingComputesAverageAndP95Latency() {
        let timing = FrameTiming()
        #expect(timing.currentLatency == "-")

        for i in 1...30 {
            timing.addDisplayLatency(Double(10 + i))
        }

        #expect(timing.avgLatencyMs > 20.0 && timing.avgLatencyMs < 30.0)
        #expect(timing.p95LatencyMs >= timing.avgLatencyMs)
        #expect(timing.currentLatency.contains("ms"))
    }

    @Test func imageQualityMetricsDetectsSharpnessContrastAndSaturation() throws {
        let flat = try makeBGRA(width: 96, height: 96, patterned: false)
        let crisp = try makeBGRA(width: 96, height: 96, patterned: true)

        let flatMetrics = DiagnosticsRecorder.analyzeQuality(pixelBuffer: flat)
        let crispMetrics = DiagnosticsRecorder.analyzeQuality(pixelBuffer: crisp)

        #expect(crispMetrics.sharpness > flatMetrics.sharpness + 0.05)
        #expect(crispMetrics.contrastStd > flatMetrics.contrastStd + 0.05)
        #expect(crispMetrics.saturationMean > flatMetrics.saturationMean + 0.05)
    }

    @Test func diagnosticsRecorderWritesBeforeAfterPairAndSummary() async throws {
        let recorder = DiagnosticsRecorder(sourceTitle: "UnitTest", snapshotIntervalSec: 10.0, maxAutoSnapshots: 4)
        defer { try? FileManager.default.removeItem(at: recorder.sessionDir) }

        // Not on the first (often blank) frames; due 3 s into the session.
        #expect(recorder.shouldTakeAutoSnapshot() == false)
        #expect(recorder.shouldTakeAutoSnapshot(now: Date().addingTimeInterval(3.5)) == true)

        recorder.recordTelemetry(
            inputRes: "1920×1080",
            drawableRes: "2560×1440",
            pixelFormat: "yuvs",
            inputFPS: 60,
            gameFPS: 60,
            outputFPS: 60,
            gpuMs: 1.4,
            totalRenderMs: 2.1,
            displayLatencyMs: 14.5,
            p95LatencyMs: 17.8,
            droppedFrames: 0,
            frameGenStatus: "off",
            upscaleStatus: "MetalFX 1920×1080→2560×1440 · RCAS 6",
            audioBufferedMs: 8.0,
            audioDelayMs: 0,
            lumaSummary: "Limited 16–235",
            settings: ["upscaler": "metalFXSpatial", "frameGen": "off"]
        )

        let beforePB = try makeBGRA(width: 96, height: 96, patterned: false)
        let afterPB = try makeBGRA(width: 96, height: 96, patterned: true)

        let saved: (Int, URL, URL, Double) = await withCheckedContinuation { cont in
            recorder.saveBeforeAfterPair(
                beforePB: beforePB,
                afterPB: afterPB,
                isAuto: true,
                settings: ["upscaler": "metalFXSpatial"],
                displayLatencyMs: 14.5
            ) { idx, beforeURL, afterURL, sharpGain in
                cont.resume(returning: (idx, beforeURL, afterURL, sharpGain))
            }
        }

        recorder.finish()

        #expect(saved.0 == 1)
        #expect(saved.3 > 1.0)
        #expect(FileManager.default.fileExists(atPath: saved.1.path))
        #expect(FileManager.default.fileExists(atPath: saved.2.path))
        #expect(FileManager.default.fileExists(atPath: recorder.metricsFileURL.path))
        #expect(FileManager.default.fileExists(atPath: recorder.summaryFileURL.path))

        let summaryData = try Data(contentsOf: recorder.summaryFileURL)
        let summaryObj = try #require(JSONSerialization.jsonObject(with: summaryData) as? [String: Any])
        #expect((summaryObj["snapshots"] as? Int) == 1)
        #expect((summaryObj["samples"] as? Int) == 1)
        #expect(((summaryObj["avgDisplayLatencyMs"] as? Double) ?? 0) > 10.0)
    }

    private func makeBGRA(width: Int, height: Int, patterned: Bool) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &pb
        )
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height {
                let row = base + y * bpr
                for x in 0..<width {
                    let p = row + x * 4
                    if patterned {
                        let odd = ((x / 4) + (y / 4)) % 2 == 0
                        p[0] = odd ? 35 : 230   // B
                        p[1] = odd ? 220 : 40   // G
                        p[2] = odd ? 245 : 30   // R
                        p[3] = 255
                    } else {
                        // Gentle low-contrast, low-saturation texture so gradient > 0
                        let band = ((x / 8) + (y / 8)) % 2 == 0
                        p[0] = band ? 124 : 134
                        p[1] = band ? 124 : 134
                        p[2] = band ? 125 : 135
                        p[3] = 255
                    }
                }
            }
        }
        return buffer
    }
}

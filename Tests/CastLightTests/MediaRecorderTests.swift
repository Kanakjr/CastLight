import Foundation
import Testing
import AVFoundation
import CoreVideo
@testable import CastLight

/// Regression tests for the recorder bugs found in real sessions:
/// 4/5 recordings were unplayable (no moov atom) and the one valid file had audio starting ~17 days after video
/// because audio was stamped with `CACurrentMediaTime()` while video used the capture-relative clock.
struct MediaRecorderTests {
    private static func makeBuffer(_ format: OSType, width: Int, height: Int, fill: UInt8) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferCreate(nil, width, height, format, attrs as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, Int32(fill), CVPixelBufferGetBytesPerRow(pb) * height)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    /// Records 1 s of 60 fps video + 48 kHz audio on a shared clock that starts far from zero (like a long session),
    /// then checks the file decodes and both tracks start together.
    private func recordAndVerify(codec: RecordingCodec, pixelFormat: OSType, width: Int, height: Int) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("castlight-rec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = MediaRecorder()

        let url: URL = try await withCheckedThrowingContinuation { cont in
            recorder.startRecording(width: width, height: height, codec: codec, directory: dir,
                                    metadata: ["test": "true"]) { cont.resume(with: $0) }
        }

        let base = 3_600.0 // one hour into a capture session
        let audioChunk = 800 // 60 fps worth of 48 kHz samples
        let silence = [Float](repeating: 0.01, count: audioChunk * 2)
        for i in 0..<60 {
            let t = base + Double(i) / 60.0
            guard let pb = Self.makeBuffer(pixelFormat, width: width, height: height, fill: UInt8(40 + i)) else {
                Issue.record("pixel buffer alloc failed"); return
            }
            recorder.appendVideo(pixelBuffer: pb, ptsSeconds: t)
            recorder.appendAudio(interleavedStereo: silence, sampleRate: 48_000, ptsSeconds: t)
            if i == 30 {
                // Duplicate timestamp and wrong-size frame must be skipped, not kill the writer.
                recorder.appendVideo(pixelBuffer: pb, ptsSeconds: t)
                if let wrong = Self.makeBuffer(pixelFormat, width: width / 2, height: height / 2, fill: 0) {
                    recorder.appendVideo(pixelBuffer: wrong, ptsSeconds: t + 0.001)
                }
            }
            // Real-time 60 fps pacing: a reference recording must keep up with live capture without dropping frames.
            try await Task.sleep(nanoseconds: 16_666_667)
        }

        let result: RecordingResult = try await withCheckedThrowingContinuation { cont in
            recorder.stopRecording { cont.resume(with: $0) }
        }
        #expect(result.url == url)
        #expect(result.framesWritten >= 58, "written \(result.framesWritten), notReady \(result.droppedNotReady)")
        #expect(result.droppedNotReady <= 1)
        #expect(result.droppedNonMonotonic == 1)
        #expect(result.droppedSizeMismatch == 1)
        #expect(result.audioBuffersWritten >= 50)
        #expect(abs(result.durationSeconds - 59.0 / 60.0) < 0.05)

        let asset = AVURLAsset(url: url)
        let v = try await asset.loadTracks(withMediaType: .video)
        let a = try await asset.loadTracks(withMediaType: .audio)
        #expect(v.count == 1)
        #expect(a.count == 1)
        guard let vt = v.first, let at = a.first else { return }
        let vr = try await vt.load(.timeRange)
        let ar = try await at.load(.timeRange)
        let duration = try await asset.load(.duration)
        // Both tracks must start together and the movie must not be stretched by a mismatched audio clock.
        #expect(abs(CMTimeGetSeconds(vr.start) - CMTimeGetSeconds(ar.start)) < 0.05)
        #expect(CMTimeGetSeconds(duration) < 2.0)
        #expect(CMTimeGetSeconds(vr.duration) > 0.9)

        let sidecar = url.deletingPathExtension().appendingPathExtension("json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any]
        #expect(json?["status"] as? String == "completed")
        #expect((json?["framesWritten"] as? Int ?? 0) >= 58)
    }

    @Test func hevcProcessedRecordingIsPlayableAndInSync() async throws {
        try await recordAndVerify(codec: .hevc, pixelFormat: kCVPixelFormatType_32BGRA, width: 640, height: 360)
    }

    @Test func proResHQRawYUVSRecordingIsPlayableAndInSync() async throws {
        try await recordAndVerify(codec: .proRes422HQ, pixelFormat: kCVPixelFormatType_422YpCbCr8_yuvs, width: 640, height: 360)
    }
}

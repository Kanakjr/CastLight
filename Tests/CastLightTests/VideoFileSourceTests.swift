import Foundation
import Testing
import AVFoundation
import CoreVideo
@testable import CastLight

/// Reference-clip playback must reproduce the live capture path: 4:2:2 `yuvs` frames, original 60 fps timing and
/// the 30 fps game-repeat cadence, so later fixes can be judged on recorded frames instead of live play.
struct VideoFileSourceTests {
    private final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var frames: [(format: OSType, w: Int, h: Int, ptsNs: Int64, y: UInt8, cb: UInt8, sig: [UInt8])] = []
        var audioPts: [Int64] = []
    }

    private static func makeYUVS(width: Int, height: Int, y: UInt8) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_422YpCbCr8_yuvs, attrs as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        for row in 0..<height {
            let line = base + row * bpr
            for i in stride(from: 0, to: width * 2, by: 4) {
                line[i] = y; line[i + 1] = 128; line[i + 2] = y; line[i + 3] = 128 // Y0 Cb Y1 Cr
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    /// Writes a ProRes 422 HQ clip whose "game" runs at 30 fps inside a 60 fps signal (every frame sent twice).
    private func writeReferenceClip(in dir: URL) async throws -> URL {
        let recorder = MediaRecorder()
        let url: URL = try await withCheckedThrowingContinuation { cont in
            recorder.startRecording(width: 320, height: 180, codec: .proRes422HQ, directory: dir) { cont.resume(with: $0) }
        }
        let audio = [Float](repeating: 0.01, count: 800 * 2)
        for i in 0..<60 {
            let t = Double(i) / 60.0
            let y = UInt8(40 + (i / 2) * 6) // changes every 2nd frame
            guard let pb = Self.makeYUVS(width: 320, height: 180, y: y) else { Issue.record("alloc"); break }
            recorder.appendVideo(pixelBuffer: pb, ptsSeconds: t)
            recorder.appendAudio(interleavedStereo: audio, sampleRate: 48_000, ptsSeconds: t)
            try await Task.sleep(nanoseconds: 16_666_667)
        }
        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<RecordingResult, Error>) in
            recorder.stopRecording { cont.resume(with: $0) }
        }
        return url
    }

    @Test(.disabled(if: TestHardware.isVirtualMachine, "real-time ProRes playback needs the hardware decoder, which a virtual machine doesn't have"))
    func proResClipPlaysAs422WithOriginalCadence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("castlight-clip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await writeReferenceClip(in: dir)

        let source = VideoFileSource(url: url)
        let c = Collector()
        source.onVideoFrame = { f in
            let pb = f.pixelBuffer
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            var y: UInt8 = 0, cb: UInt8 = 0
            if CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_422YpCbCr8_yuvs,
               let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                let mid = base + (CVPixelBufferGetHeight(pb) / 2) * CVPixelBufferGetBytesPerRow(pb) + 160 * 2
                y = mid[0]; cb = mid[1]
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            let sig = FrameGenerator.lumaSignature(pb)
            c.lock.lock()
            c.frames.append((CVPixelBufferGetPixelFormatType(pb), CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), f.ptsNs, y, cb, sig))
            c.lock.unlock()
        }
        source.onAudioPCM = { _, _, _, _, pts in c.lock.lock(); c.audioPts.append(pts); c.lock.unlock() }
        source.start()
        try await Task.sleep(nanoseconds: 900_000_000) // one loop of the 1 s clip, minus margin
        source.stop()
        try await Task.sleep(nanoseconds: 50_000_000)

        let (frames, audio) = c.lock.withLock { (c.frames.filter { $0.ptsNs < 1_000_000_000 }, c.audioPts) }
        #expect(frames.count >= 45, "got \(frames.count) frames")
        #expect(frames.allSatisfy { $0.format == kCVPixelFormatType_422YpCbCr8_yuvs })
        #expect(frames.allSatisfy { $0.w == 320 && $0.h == 180 })

        // Values survive ProRes HQ round trip (limited-range 8-bit in, 10-bit codec, 8-bit out).
        for (i, f) in frames.enumerated() {
            let expected = Int(40 + (i / 2) * 6)
            #expect(abs(Int(f.y) - expected) <= 1, "frame \(i): Y \(f.y) expected \(expected)")
            #expect(abs(Int(f.cb) - 128) <= 1)
        }

        // Exact 60 fps timing and the 2-frame repeat cadence of a 30 fps game.
        let deltas = zip(frames.dropFirst(), frames).map { Double($0.ptsNs - $1.ptsNs) / 1e6 }
        #expect(deltas.allSatisfy { abs($0 - 16.667) < 0.1 }, "deltas \(deltas)")
        let repeats = zip(frames.dropFirst(), frames).filter { FrameGenerator.isSameFrame($0.sig, $1.sig) }.count
        let ratio = Double(repeats) / Double(frames.count - 1)
        #expect(ratio > 0.45 && ratio < 0.55, "repeat ratio \(ratio)")

        #expect(!audio.isEmpty)
        if let firstAudio = audio.first, let firstVideo = frames.first {
            #expect(abs(firstAudio - firstVideo.ptsNs) < 30_000_000)
        }
    }

    @Test func outputFormatFollowsSourceChroma() {
        #expect(VideoFileSource.preferredOutputFormat(codec: kCMVideoCodecType_AppleProRes422HQ) == kCVPixelFormatType_422YpCbCr8_yuvs)
        #expect(VideoFileSource.preferredOutputFormat(codec: kCMVideoCodecType_AppleProRes422) == kCVPixelFormatType_422YpCbCr8_yuvs)
        #expect(VideoFileSource.preferredOutputFormat(codec: kCMVideoCodecType_HEVC) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(VideoFileSource.preferredOutputFormat(codec: kCMVideoCodecType_H264) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }
}

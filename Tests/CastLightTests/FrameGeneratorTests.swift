import Testing
import Foundation
import QuartzCore
import CoreVideo
import CoreMedia
@testable import CastLight

struct FrameGeneratorTests {
    static func make420v(width w: Int, height h: Int, boxX: Int) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ] as CFDictionary, &pb)
        let buf = pb!
        CVPixelBufferLockBaseAddress(buf, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0)!.assumingMemoryBound(to: UInt8.self)
        let ybpr = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        for row in 0..<h {
            memset(y + row * ybpr, 60, w)
            if row >= h / 2 - 80 && row < h / 2 + 80 {
                let x0 = max(0, boxX - 80), x1 = min(w, boxX + 80)
                if x1 > x0 { memset(y + row * ybpr + x0, 235, x1 - x0) }
            }
        }
        let uv = CVPixelBufferGetBaseAddressOfPlane(buf, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvbpr = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
        for row in 0..<(h / 2) { memset(uv + row * uvbpr, 128, w) }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return buf
    }

    static func makeYUVS(width w: Int, height h: Int, boxX: Int) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_422YpCbCr8_yuvs, [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ] as CFDictionary, &pb)
        let buf = pb!
        CVPixelBufferLockBaseAddress(buf, [])
        let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        for row in 0..<h {
            let line = base + row * bpr
            let inRow = row >= h / 2 - 60 && row < h / 2 + 60
            for col in 0..<w {
                let isBox = inRow && col >= boxX - 60 && col < boxX + 60
                line[col * 2] = isBox ? 235 : 60
                line[col * 2 + 1] = 128
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return buf
    }

    static func boxCentre(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var sum = 0.0, count = 0.0
        for row in stride(from: h / 2 - 40, to: h / 2 + 40, by: 2) {
            let line = y + row * bpr
            for col in 0..<w where line[col] > 170 {
                sum += Double(col)
                count += 1
            }
        }
        return count > 0 ? sum / count : -1
    }

    @Test func repeatDetectionWorksAcrossFormats() {
        let a420 = Self.make420v(width: 1280, height: 720, boxX: 300)
        let b420 = Self.make420v(width: 1280, height: 720, boxX: 300)
        let c420 = Self.make420v(width: 1280, height: 720, boxX: 340)
        #expect(FrameGenerator.isSameFrame(FrameGenerator.lumaSignature(a420), FrameGenerator.lumaSignature(b420)))
        #expect(!FrameGenerator.isSameFrame(FrameGenerator.lumaSignature(a420), FrameGenerator.lumaSignature(c420)))

        let aY = Self.makeYUVS(width: 1280, height: 720, boxX: 300)
        let bY = Self.makeYUVS(width: 1280, height: 720, boxX: 300)
        let cY = Self.makeYUVS(width: 1280, height: 720, boxX: 340)
        #expect(FrameGenerator.isSameFrame(FrameGenerator.lumaSignature(aY), FrameGenerator.lumaSignature(bY)))
        #expect(!FrameGenerator.isSameFrame(FrameGenerator.lumaSignature(aY), FrameGenerator.lumaSignature(cY)))
    }

    @Test(.disabled(if: TestHardware.isVirtualMachine, "Apple ML frame interpolation (VideoToolbox) doesn't run in a virtual machine"))
    func appleMLSessionInterpolates720pAnd1080p() async throws {
        guard #available(macOS 26.0, *) else { return }
        for (w, h) in [(1280, 720), (1920, 1080)] {
            let eng = VTFrameInterpolatorSession(width: w, height: h)
            var waited = 0
            while case .loading = eng.state, waited < 200 {
                try await Task.sleep(nanoseconds: 20_000_000)
                waited += 1
            }
            guard case .ready = eng.state else {
                Issue.record("VTFrameInterpolatorSession not ready for \(w)x\(h)")
                continue
            }
            let x0 = w / 4
            let x1 = x0 + 32
            let f0 = Self.make420v(width: w, height: h, boxX: x0)
            let f1 = Self.make420v(width: w, height: h, boxX: x1)
            let mid = try #require(eng.interpolate(f0, f1, prevPTS: 0, pts: 33_333_333))
            let midX = Self.boxCentre(mid)
            #expect(midX > Double(x0) + 6 && midX < Double(x1) - 6)
        }
    }

    // MARK: Cadence detection

    @Test func cadenceClassification() {
        let p = 1.0 / 60
        #expect(FrameGenerator.classify(gaps: [p, p, p], framePeriod: p) == .priming)
        #expect(FrameGenerator.classify(gaps: Array(repeating: p, count: 12), framePeriod: p) == .native)
        #expect(FrameGenerator.classify(gaps: Array(repeating: 2 * p, count: 12), framePeriod: p) == .gameLike)
        // 30 fps game dipping to 20 fps now and then (the reference clip does this) is still a game.
        #expect(FrameGenerator.classify(gaps: [2, 2, 3, 2, 2, 2, 3, 2, 2, 2, 2, 2].map { $0 * p }, framePeriod: p) == .gameLike)
        // Mostly still menu that animates at 60 fps when it moves: long gaps plus back-to-back frames → native.
        #expect(FrameGenerator.classify(gaps: [1, 1, 1, 30, 1, 1, 1, 1, 45, 1, 1, 1].map { $0 * p }, framePeriod: p) == .native)
        // One noisy repeat misread as unique doesn't flip a 30 fps game to native.
        #expect(FrameGenerator.classify(gaps: [2, 2, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2].map { $0 * p }, framePeriod: p) == .gameLike)
        #expect(FrameGenerator.classify(gaps: [5, 6, 8, 5, 7, 9].map { $0 * p }, framePeriod: p) == .irregular)
    }

    private final class EmitLog: @unchecked Sendable {
        let lock = NSLock()
        var emits: [(t: Double, generated: Bool)] = []
    }

    /// Feeds `pattern` (box x position per 60 Hz frame; equal values = repeated frame) in real time and returns what
    /// the generator emitted plus its final status.
    private func run(_ pattern: [Int], target: FrameGenTargetMode = .thirtyFPSOnly) async throws -> (emits: [(t: Double, generated: Bool)], status: String, cadence: FrameGenerator.Cadence) {
        let renderer = try MetalVideoRenderer()
        let gen = FrameGenerator(renderer: renderer)
        gen.mode = .fastMetalOpticalFlow
        gen.targetMode = target
        let log = EmitLog()
        gen.onEmit = { f, t in log.lock.withLock { log.emits.append((t, f.isGenerated)) } }
        let frames = Dictionary(Set(pattern).map { ($0, Self.makeYUVS(width: 320, height: 180, boxX: $0)) }, uniquingKeysWith: { a, _ in a })
        let start = CACurrentMediaTime()
        for (i, x) in pattern.enumerated() {
            let due = start + Double(i) / 60
            let wait = due - CACurrentMediaTime()
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            gen.ingest(CapturedFrame(pixelBuffer: frames[x]!, ptsNs: Int64(i) * 16_666_667, arrivedAt: CACurrentMediaTime(),
                                     nominalFPS: 60, sourceLabel: "test"))
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        return (log.lock.withLock { log.emits }, gen.status, gen.cadence)
    }

    @Test(.disabled(if: TestHardware.isVirtualMachine, "needs Apple ML or a real GPU: in a virtual machine Apple ML is unavailable and the optical-flow fallback misses its 28 ms budget, so frame gen pauses"))
    func thirtyInSixtyGameIsDoubledOnAnEvenClock() async throws {
        let pattern = (0..<72).map { 60 + ($0 / 2) * 4 }          // moves every 2nd frame
        let r = try await run(pattern)
        #expect(r.cadence == .gameLike)
        #expect(r.status.contains("30→60"), "status \(r.status)")
        let generated = r.emits.filter(\.generated).count
        #expect(generated >= 20, "generated \(generated)")
        // Once running, outputs are one 60 Hz slot apart.
        let steady = r.emits.suffix(40).map(\.t)
        let iv = zip(steady.dropFirst(), steady).map { ($0 - $1) * 1000 }
        let jitter = IntervalStats(iv)
        #expect(abs(jitter.mean - 16.67) < 1.0 && jitter.p95 < 19.0, "intervals \(jitter)")
    }

    @Test func nativeSixtyIsBypassed() async throws {
        let r = try await run((0..<60).map { 60 + $0 * 3 })       // moves every frame
        #expect(r.cadence == .native)
        #expect(r.status.hasPrefix("bypassed · native"), "status \(r.status)")
        #expect(r.emits.filter(\.generated).isEmpty)
        #expect(r.emits.count == 60)
    }

    @Test func mostlyStillMenuAtSixtyIsBypassed() async throws {
        // Still for 20 frames, then a 6-frame animation at 60 fps, repeated: an Xbox menu, not a 30 fps game.
        var pattern: [Int] = []
        var x = 60
        for _ in 0..<4 {
            pattern += Array(repeating: x, count: 20)
            for _ in 0..<6 { x += 5; pattern.append(x) }
        }
        let r = try await run(pattern)
        #expect(r.emits.filter(\.generated).isEmpty, "generated \(r.emits.filter(\.generated).count)")
        #expect(r.cadence == .native)
    }

    @Test func stillPictureReportsIdle() async throws {
        var pattern = (0..<16).map { 60 + ($0 / 2) * 4 }            // a little 30 fps motion first
        pattern += Array(repeating: pattern.last!, count: 40)       // then a still screen
        let r = try await run(pattern)
        #expect(r.status == "idle · still picture", "status \(r.status)")
    }

    @Test(.disabled(if: TestHardware.isVirtualMachine, "needs a real GPU: generating at 120 Hz in real time, a virtual machine's GPU falls behind"))
    func alwaysDoubleGeneratesForNativeSixty() async throws {
        let r = try await run((0..<60).map { 60 + $0 * 3 }, target: .alwaysDouble)
        #expect(r.emits.filter(\.generated).count >= 20)
    }
}

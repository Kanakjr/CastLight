import Testing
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

    @Test func appleMLSessionInterpolates720pAnd1080p() async throws {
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
}

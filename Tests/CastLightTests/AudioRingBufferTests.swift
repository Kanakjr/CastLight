import Testing
@testable import CastLight

struct AudioRingBufferTests {
    @Test func ringBufferRespectsDelayAndPreservesSamples() {
        let ring = AudioRingBuffer(capacitySeconds: 1.0, sampleRate: 48_000)
        ring.setTargetDelayMs(20) // target ~ (20 + 12) * 48 = 1536 frames

        // Push 480 frames (10 ms) -> below target cushion, pop returns false (silence) when empty or building?
        // Actually once 1536 frames are pushed, pop returns true with exact samples!
        let chunk = 960
        let inA = [Float](repeating: 0.5, count: chunk * 2)
        let inB = [Float](repeating: 0.25, count: chunk * 2)
        inA.withUnsafeBufferPointer { ring.push(interleavedStereo: $0.baseAddress!, frameCount: chunk) }
        inB.withUnsafeBufferPointer { ring.push(interleavedStereo: $0.baseAddress!, frameCount: chunk) }

        #expect(ring.currentBufferedMs >= 39.0)

        var out = [Float](repeating: -1, count: 480 * 2)
        let ok = out.withUnsafeMutableBufferPointer { buf in
            ring.pop(into: buf.baseAddress!, frameCount: 480, gain: 0.5)
        }
        #expect(ok)
        #expect(abs(out[0] - 0.25) < 1e-5)
    }

    @Test func ringBufferPadsSilenceOnUnderrun() {
        let ring = AudioRingBuffer(capacitySeconds: 0.5, sampleRate: 48_000)
        var out = [Float](repeating: 1.0, count: 256 * 2)
        let ok = out.withUnsafeMutableBufferPointer { buf in
            ring.pop(into: buf.baseAddress!, frameCount: 256, gain: 1.0)
        }
        #expect(!ok)
        #expect(out.allSatisfy { $0 == 0 })
    }
}

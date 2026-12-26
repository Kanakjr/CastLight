import Foundation
import Testing
@testable import CastLight

/// The iPad's sound path: the card's sound goes in and comes out in the same callback, a fixed delay later.
struct DelayLineTests {
    /// Runs a rising ramp (each frame's value is its index) through the line and returns the left channel.
    private func run(_ line: DelayLine, blocks: Range<Int>, size: Int = 256) -> [Float] {
        var out: [Float] = []
        for b in blocks {
            let input = (0..<size).flatMap { i in [Float](repeating: Float(b * size + i), count: 2) }
            line.push(input, frames: size)
            var block = [Float](repeating: -1, count: size * 2)
            line.pull(into: &block, frames: size, gain: 1)
            out += stride(from: 0, to: size * 2, by: 2).map { block[$0] }
        }
        return out
    }

    @Test func delaysByExactlyTheAmountAsked() {
        let line = DelayLine()
        line.configure(delayFrames: 1000, slack: 96)
        let out = run(line, blocks: 0..<40)
        #expect(line.bufferedFrames == 1000)
        #expect(line.jumps == 0)
        // After the fade-in at the start, sample n comes out 1000 frames after it went in.
        for i in 4000..<10_000 { #expect(out[i] == Float(i - 1000)) }
    }

    @Test func noDelayPassesStraightThrough() {
        let line = DelayLine()
        line.configure(delayFrames: 0, slack: 96)
        let out = run(line, blocks: 0..<8)
        for i in 512..<2048 { #expect(out[i] == Float(i)) }
    }

    @Test func aChangedDelayMovesOnceAndWithoutAClick() {
        let line = DelayLine()
        line.configure(delayFrames: 2000, slack: 96)
        let before = run(line, blocks: 0..<40)
        line.configure(delayFrames: 1000, slack: 96)
        let after = run(line, blocks: 40..<60)
        #expect(line.jumps == 1)
        #expect(line.bufferedFrames == 1000)
        // The 1000-frame jump is spread over the crossfade: no single step is larger than a few frames' worth.
        let joined = Array(before.suffix(8)) + after
        #expect(zip(joined, joined.dropFirst()).allSatisfy { abs($1 - $0) < 8 })
    }

    @Test func smallChangesAreLeftAlone() {
        let line = DelayLine()
        line.configure(delayFrames: 1000, slack: 96)
        _ = run(line, blocks: 0..<20)
        line.configure(delayFrames: 1050, slack: 96)
        _ = run(line, blocks: 20..<30)
        #expect(line.jumps == 0)
    }

    @Test func clipSoundPlaysWhenItsDueDespiteArrivingInLargePieces() {
        // As a clip delivers it: 8192 frames at a time, up to 25 ms early (the first piece isn't early at all).
        let line = DelayLine()
        line.configure(delayFrames: 960, slack: 480)
        var pushed = 0, late: [Int] = []
        for step in 0..<3000 {
            let now = Double(step * 256) / 48_000
            while Double(pushed) / 48_000 <= now + 0.025 {
                let piece = (0..<8192).flatMap { i in [Float](repeating: Float(pushed + i), count: 2) }
                line.push(piece, frames: 8192, dueAt: Double(pushed) / 48_000 + Double(step % 5) * 0.001)
                pushed += 8192
            }
            var block = [Float](repeating: -1, count: 512)
            line.pull(into: &block, frames: 256, gain: 1, now: now)
            if step > 100 { late.append(step * 256 - Int(block[0])) }
        }
        #expect(line.jumps == 0)
        #expect(late.allSatisfy { abs($0 - 960) < 240 }, "\(late.min() ?? 0)...\(late.max() ?? 0)")
    }
}

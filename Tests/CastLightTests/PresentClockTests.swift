import Foundation
import Testing
@testable import CastLight

struct PresentClockTests {
    /// How long frames released every 1/60 s last on a display that starts one every 1/240 s and needs it 3.8 ms before.
    private func gaps(using clock: PresentClock?) -> [Double] {
        var clock = clock
        let refresh = 1.0 / 240, phase = 0.0013
        var shown: [Double] = []
        for i in 0..<1200 {
            // Releases wobble by 0.2 ms, and real frames (every other one) take the GPU longer than generated ones.
            let released = Double(i) / 60 + Double((i * 7) % 5) * 0.00005
            let needed = 0.0045 + (i % 2 == 0 ? 0.0025 : 0) + Double((i * 5) % 7) * 0.0002
            let earliest = max(clock?.target(releasedAt: released) ?? 0, released + needed + 0.0038)
            shown.append(phase + ((earliest - phase) / refresh).rounded(.up) * refresh)
            clock?.finished(after: needed)
        }
        return zip(shown.dropFirst(200), shown.dropFirst(201)).map { $1 - $0 }
    }

    @Test func framesLastEquallyLongWhateverTheGPUDoes() {
        let even = { (gaps: [Double]) in Double(gaps.filter { abs($0 - 1.0 / 60) < 0.0005 }.count) / Double(gaps.count) }
        #expect(even(gaps(using: PresentClock())) == 1)
        #expect(even(gaps(using: nil)) < 0.5)
    }

    @Test func saysNothingUntilItHasSeenAFewFrames() {
        var clock = PresentClock()
        for _ in 0..<11 { clock.finished(after: 0.008) }
        #expect(clock.target(releasedAt: 10) == nil)
        clock.finished(after: 0.008)
        #expect(abs((clock.target(releasedAt: 10) ?? 0) - 10.008 - PresentClock.handover) < 1e-9)
    }

    @Test func leadIgnoresSmallChangesAndFollowsLargeOnes() {
        var clock = PresentClock()
        for _ in 0..<120 { clock.finished(after: 0.008) }
        let first = clock.lead
        for _ in 0..<120 { clock.finished(after: 0.009) }
        #expect(clock.lead == first)
        for _ in 0..<120 { clock.finished(after: 0.014) }
        #expect(abs(clock.lead - first - 0.006) < 1e-9)
        for _ in 0..<120 { clock.finished(after: 0.09) }
        #expect(clock.lead == PresentClock.longestLead)
    }
}

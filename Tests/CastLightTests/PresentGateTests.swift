import Foundation
import Testing
@testable import CastLight

struct PresentGateTests {
    @Test func liveWithoutFrameGenKeepsOnePresentWaiting() {
        var gate = PresentGate()
        let ok1 = gate.canBegin(at: 0); #expect(ok1)
        let a = gate.begin(at: 0)
        let ok2 = gate.canBegin(at: 0.001); #expect(!ok2)
        gate.end(a)
        let ok3 = gate.canBegin(at: 0.002); #expect(ok3)
    }

    /// autoSmart on 60 fps content reports "bypassed · native 60 fps": real frames only, so it is the low-latency path.
    @Test func frameGenBypassedStaysAtOne() {
        var gate = PresentGate()
        for i in 0..<120 { _ = gate.arrived(generated: false, at: Double(i) / 60) }
        #expect(gate.limit(at: 2.0) == 1)
    }

    @Test func generatedFramesAllowTwoWhileTheyFlow() {
        var gate = PresentGate()
        _ = gate.arrived(generated: true, at: 10)
        #expect(gate.limit(at: 10.5) == 2)
        #expect(gate.limit(at: 11.1) == 1)
    }

    @Test func timedPresentsLeaveRoomForTheNextFrame() {
        var gate = PresentGate()
        gate.timedPresents = true
        let first = gate.canBegin(at: 0); #expect(first)
        _ = gate.begin(at: 0)
        let second = gate.canBegin(at: 1.0 / 60); #expect(second)
    }

    @Test func filePlaybackAlwaysAllowsTwo() {
        let gate = PresentGate(deepQueue: true)
        #expect(gate.limit(at: 0) == 2)
    }

    @Test func forgetsPresentsThatNeverLand() {
        var gate = PresentGate(timeout: 0.05)
        let lost = gate.begin(at: 0)
        let ok1 = gate.canBegin(at: 0.049); #expect(!ok1)
        let ok2 = gate.canBegin(at: 0.051); #expect(ok2)
        gate.end(lost)                       // a late report for a forgotten present is harmless
        #expect(gate.inFlight == 0)
    }

    /// Feeds 60 arrivals a second, of which `landedEvery`-th presents reach the screen (0: none), from `from` to `to`.
    /// Returns how many calls reported the lock.
    static func feed(_ gate: inout PresentGate, from: Double, to: Double, landedEvery: Int) -> Int {
        var found = 0, i = 0
        var t = from
        while t < to {
            if gate.arrived(generated: false, at: t) { found += 1 }
            if landedEvery > 0, i % landedEvery == 0, gate.landed(at: t + 0.001) { found += 1 }
            i += 1
            t += 1.0 / 60
        }
        return found
    }

    @Test func lockNeedsThreeSecondsAtHalfRate() {
        var gate = PresentGate()
        #expect(Self.feed(&gate, from: 0, to: 2.5, landedEvery: 2) == 0)
        #expect(gate.limit(at: 2.5) == 1)
        #expect(Self.feed(&gate, from: 2.5, to: 6, landedEvery: 2) == 1)
        #expect(gate.limit(at: 6) == 2)
        gate.resetLockDetection()
        #expect(gate.limit(at: 6) == 1)
    }

    /// Live regression: a fullscreen animation dropped ~29 frames in about a second and the first detector (a dozen
    /// drops in a second) latched two waiting presents for the whole session.
    @Test func fullscreenAnimationIsNotALock() {
        var gate = PresentGate()
        _ = Self.feed(&gate, from: 0, to: 3, landedEvery: 1)
        _ = Self.feed(&gate, from: 3, to: 4.5, landedEvery: 2)        // the animation
        _ = Self.feed(&gate, from: 4.5, to: 10, landedEvery: 1)
        #expect(gate.limit(at: 10) == 1)
    }

    @Test func hiddenWindowIsNotALock() {
        var gate = PresentGate()
        #expect(Self.feed(&gate, from: 0, to: 10, landedEvery: 0) == 0)
        #expect(gate.limit(at: 10) == 1)
    }

    /// Frames arrive every refresh at 60 Hz; each present takes `latency` to land. A newer arrival replaces a frame
    /// still waiting for the gate (a drop). Returns frames drawn in the last second of `seconds`.
    static func drawnInLastSecond(_ gate: PresentGate, latency: Double, generated: Bool = false, seconds: Double = 6) -> Int {
        var gate = gate
        let refresh = 1.0 / 60
        var landing: [(at: Double, token: Int)] = []
        var pending = false, drawn = 0
        var nextArrival = 0.0
        var t = 0.0
        while t < seconds {
            for l in landing where l.at <= t { gate.end(l.token); _ = gate.landed(at: t) }
            landing.removeAll { $0.at <= t }
            if t >= nextArrival {
                _ = gate.arrived(generated: generated, at: t)
                pending = true
                nextArrival += refresh
            }
            if pending, gate.canBegin(at: t) {
                landing.append((t + latency, gate.begin(at: t)))
                pending = false
                if t >= seconds - 1 { drawn += 1 }
            }
            t += 0.0005
        }
        return drawn
    }

    /// Live regression: clip playback presented every 33.4 ms (30 fps) on a 60 Hz display once presents started taking
    /// ~29 ms to land, because only one present could wait at a time.
    @Test func slowPresentsNoLongerHalveTheFrameRate() {
        #expect(Self.drawnInLastSecond(PresentGate(deepQueue: true), latency: 0.029) >= 59)
        #expect(Self.drawnInLastSecond(PresentGate(), latency: 0.029, generated: true) >= 59)
        // Live without frame gen starts with one waiting present. With presents landing two refreshes (33.4 ms) after
        // they start it sits at 30 fps until the detector sees three seconds of it, then recovers.
        #expect(Self.drawnInLastSecond(PresentGate(), latency: 0.0334, seconds: 2) <= 31)
        #expect(Self.drawnInLastSecond(PresentGate(), latency: 0.0334) >= 59)
    }

    @Test func fastPresentsAreUnaffected() {
        #expect(Self.drawnInLastSecond(PresentGate(), latency: 0.012) >= 59)
        #expect(Self.drawnInLastSecond(PresentGate(deepQueue: true), latency: 0.012) >= 59)
    }
}

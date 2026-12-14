import Foundation
import Testing
@testable import CastLight

struct PresentGateTests {
    @Test func limitsPresentsInFlight() {
        var gate = PresentGate(limit: 2, timeout: 0.05)
        let ok1 = gate.canBegin(at: 0); #expect(ok1)
        let a = gate.begin(at: 0)
        let ok2 = gate.canBegin(at: 0.001); #expect(ok2)
        _ = gate.begin(at: 0.001)
        let ok3 = gate.canBegin(at: 0.002); #expect(!ok3)
        gate.end(a)
        let ok4 = gate.canBegin(at: 0.003); #expect(ok4)
        #expect(gate.inFlight == 1)
    }

    @Test func forgetsPresentsThatNeverLand() {
        var gate = PresentGate(limit: 1, timeout: 0.05)
        let lost = gate.begin(at: 0)
        let ok5 = gate.canBegin(at: 0.049); #expect(!ok5)
        let ok6 = gate.canBegin(at: 0.051); #expect(ok6)
        gate.end(lost)                       // a late report for a forgotten present is harmless
        #expect(gate.inFlight == 0)
    }

    /// Frames arrive every refresh at 60 Hz; each present takes `latency` to land. A newer arrival replaces a frame
    /// still waiting for the gate (a drop). Returns frames drawn in one second.
    static func drawnPerSecond(limit: Int, latency: Double) -> Int {
        var gate = PresentGate(limit: limit, timeout: 0.05)
        let refresh = 1.0 / 60
        var landing: [(at: Double, token: Int)] = []
        var pending = false, drawn = 0
        var nextArrival = 0.0
        var t = 0.0
        while t < 1.0 {
            for l in landing where l.at <= t { gate.end(l.token) }
            landing.removeAll { $0.at <= t }
            if t >= nextArrival { pending = true; nextArrival += refresh }
            if pending, gate.canBegin(at: t) {
                landing.append((t + latency, gate.begin(at: t)))
                pending = false
                drawn += 1
            }
            t += 0.0005
        }
        return drawn
    }

    /// Live regression: clip playback presented every 33.4 ms (30 fps) on a 60 Hz display once presents started taking
    /// ~29 ms to land, because only one present could wait at a time.
    @Test func slowPresentsNoLongerHalveTheFrameRate() {
        #expect(Self.drawnPerSecond(limit: 1, latency: 0.029) < 40)
        #expect(Self.drawnPerSecond(limit: 2, latency: 0.029) >= 59)
    }

    @Test func fastPresentsAreUnaffected() {
        #expect(Self.drawnPerSecond(limit: 1, latency: 0.012) >= 59)
        #expect(Self.drawnPerSecond(limit: 2, latency: 0.012) >= 59)
    }
}

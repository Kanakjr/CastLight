import Foundation
import Testing
@testable import CastLight

struct LipSyncTests {
    @Test func delayFollowsVideoLatencyMinusSpeakerPath() {
        // Frame gen off: picture 20 ms behind, speakers 8 ms → audio waits 0 ms (20 − 8 − 12 cushion).
        #expect(LipSync.autoDelayMs(videoLatencyMs: 20, outputLatencyMs: 8, trimMs: 0) == 0)
        // Frame gen on: picture 45 ms behind → audio waits 25 ms more.
        #expect(LipSync.autoDelayMs(videoLatencyMs: 45, outputLatencyMs: 8, trimMs: 0) == 25)
        // Trim adds or removes on top.
        #expect(LipSync.autoDelayMs(videoLatencyMs: 45, outputLatencyMs: 8, trimMs: 10) == 35)
        #expect(LipSync.autoDelayMs(videoLatencyMs: 45, outputLatencyMs: 8, trimMs: -30) == 0)
    }

    @Test func slowSpeakersNeverGetNegativeDelay() {
        // Bluetooth headphones (~150 ms) are already later than the picture: nothing to add.
        #expect(LipSync.autoDelayMs(videoLatencyMs: 45, outputLatencyMs: 150, trimMs: 0) == 0)
    }

    @Test func unknownVideoLatencyUsesTrimOnly() {
        #expect(LipSync.autoDelayMs(videoLatencyMs: 0, outputLatencyMs: 8, trimMs: 0) == 0)
        #expect(LipSync.autoDelayMs(videoLatencyMs: 0, outputLatencyMs: 8, trimMs: 20) == 20)
    }

    @Test func clampsToRingBufferRange() {
        #expect(LipSync.autoDelayMs(videoLatencyMs: 900, outputLatencyMs: 0, trimMs: 0) == 300)
    }

    @Test func readsDefaultOutputDeviceLatency() {
        guard let dev = LipSync.defaultOutputDevice() else { return } // headless CI: no output device
        #expect(!dev.name.isEmpty)
        #expect(dev.latencyMs >= 0 && dev.latencyMs < 1000, "latency \(dev.latencyMs)")
        print("Default output: \(dev.name), \(String(format: "%.1f", dev.latencyMs)) ms, bluetooth=\(dev.isBluetooth)")
    }
}

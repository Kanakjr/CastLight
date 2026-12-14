import Foundation
import Testing
import AVFoundation
@testable import CastLight

@MainActor
struct CaptureDeviceManagerTests {
    @Test func burstOfHotPlugNotificationsRescansOnce() async throws {
        let manager = CaptureDeviceManager()
        #expect(manager.refreshCount == 1)
        for i in 0..<12 {
            NotificationCenter.default.post(name: i % 2 == 0 ? AVCaptureDevice.wasConnectedNotification
                                                              : AVCaptureDevice.wasDisconnectedNotification, object: nil)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: UInt64((CaptureDeviceManager.debounceSeconds + 0.4) * 1e9))
        #expect(manager.refreshCount == 2, "12 notifications within the debounce window → one rescan")
    }

    @Test func diffNamesAddedAndRemoved() {
        let d = CaptureDeviceManager.diff(old: ["UGREEN 15389", "MacBook Mic", "AirPods"], new: ["UGREEN 15389", "MacBook Mic", "BenQ"])
        #expect(d.added == ["BenQ"])
        #expect(d.removed == ["AirPods"])
        let same = CaptureDeviceManager.diff(old: ["A", "B"], new: ["B", "A"])
        #expect(same.added.isEmpty && same.removed.isEmpty)
    }
}

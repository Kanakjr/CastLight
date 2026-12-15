import Foundation
import IOKit.pwr_mgt
import Testing
@testable import CastLight

/// Item 19: a game played on the console's controller gives the Mac no input, so the viewer has to keep the display
/// awake itself. These tests ask the power manager which assertions the viewer's activity really creates.
struct PlaybackActivityTests {
    /// Assertions this process holds, as (type, name) pairs, from the same table `pmset -g assertions` reads.
    private func myAssertions() -> [(type: String, name: String)] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byPID = raw?.takeRetainedValue() as NSDictionary? else { return [] }
        let mine = byPID[NSNumber(value: getpid())] as? [NSDictionary] ?? []
        return mine.compactMap { a in
            guard let type = a[kIOPMAssertionTypeKey] as? String else { return nil }
            return (type, a[kIOPMAssertionNameKey] as? String ?? "")
        }
    }

    private func holds(_ type: String, named name: String) async -> Bool {
        // Creating and releasing an assertion is a synchronous call to powerd; poll briefly anyway.
        for _ in 0..<20 {
            if myAssertions().contains(where: { $0.type == type && $0.name == name }) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    @Test func viewerActivityKeepsTheDisplayAndSystemAwake() async throws {
        let reason = "CastLight test \(UUID().uuidString)"
        let activity = ProcessInfo.processInfo.beginActivity(options: ViewerSession.playbackActivityOptions,
                                                             reason: reason)
        #expect(await holds(kIOPMAssertPreventUserIdleDisplaySleep as String, named: reason))
        #expect(await holds(kIOPMAssertPreventUserIdleSystemSleep as String, named: reason))

        ProcessInfo.processInfo.endActivity(activity)
        var released = false
        for _ in 0..<20 {
            if !myAssertions().contains(where: { $0.name == reason }) { released = true; break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(released, "the assertions should go when the viewer stops")
    }

    @Test func reasonNamesTheSource() {
        #expect(ViewerSession.activityReason(for: .uvcCard) == "Live HDMI Capture")
        #expect(ViewerSession.activityReason(for: .videoFile) == "Playing a recording")
        #expect(ViewerSession.activityReason(for: .simulator) == "Playing a test pattern")
    }
}

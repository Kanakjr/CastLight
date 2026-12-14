import Foundation
import Testing
@testable import CastLight

/// Regression for one click on "Launch HDMI Viewer" opening two viewers: every launch value had a fresh UUID, so
/// SwiftUI's `openWindow(value:)` never found the existing window.
@MainActor
struct ViewerLaunchTargetTests {
    @Test func sameSourceIsTheSameWindowValue() throws {
        let a = ViewerLaunchTarget(kind: .uvcCard, title: "UGREEN 15389", deviceID: "0x1234")
        let b = ViewerLaunchTarget(kind: .uvcCard, title: "UGREEN 15389", deviceID: "0x1234")
        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
        #expect(a.id == "uvc:0x1234")

        // SwiftUI stores the value as Codable; a round trip must keep the identity.
        let decoded = try JSONDecoder().decode(ViewerLaunchTarget.self, from: JSONEncoder().encode(a))
        #expect(decoded == a)
    }

    @Test func differentSourcesAreDifferentWindows() {
        let card = ViewerLaunchTarget(kind: .uvcCard, title: "UGREEN 15389", deviceID: "0x1234")
        let other = ViewerLaunchTarget(kind: .uvcCard, title: "Other card", deviceID: "0x9999")
        let clip = ViewerLaunchTarget(kind: .videoFile, title: "a.mov", videoFilePath: "/tmp/a.mov")
        let sim = ViewerLaunchTarget(kind: .simulator, title: "Sim", simulatorProfile: SimulatorProfile.allCases.first)
        #expect(Set([card, other, clip, sim]).count == 4)
    }

    @Test func clipPathsAreNormalised() {
        let a = ViewerLaunchTarget(kind: .videoFile, title: "a.mov", videoFilePath: "/Users/x/Movies/../Movies/a.mov")
        let b = ViewerLaunchTarget(kind: .videoFile, title: "a.mov", videoFilePath: "/Users/x/Movies/a.mov")
        #expect(a == b)
    }

    @Test func registryAllowsOneViewerPerSource() {
        let id = "uvc:test-\(UUID())"
        #expect(ViewerRegistry.claim(id))
        #expect(!ViewerRegistry.claim(id), "second viewer for the same card must be refused")
        ViewerRegistry.release(id)
        #expect(ViewerRegistry.claim(id), "after closing, the source can be opened again")
        ViewerRegistry.release(id)
        #expect(!ViewerRegistry.isOpen(id))
    }
}

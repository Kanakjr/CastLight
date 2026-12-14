import Foundation
import Testing
import CoreGraphics
@testable import CastLight

struct DisplayRefreshMatcherTests {
    typealias M = DisplayRefreshMatcher.ModeInfo

    // The BenQ GW2790QT's real mode list (2560×1440 native, 1280×720 HiDPI) at 75 and 60 Hz.
    let benq: [M] = [
        M(width: 1280, height: 720, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 75),
        M(width: 1280, height: 720, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60),
        M(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 75),
        M(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60)
    ]

    @Test func switches75HzPanelTo60ForSixtyFPSVideo() {
        let idx = DisplayRefreshMatcher.bestModeIndex(current: benq[2], candidates: benq, contentFPS: 60.00024)
        #expect(idx == 3) // same 2560×1440 layout, 60 Hz — not the HiDPI 1280×720 one
    }

    @Test func keepsModeThatAlreadyMatches() {
        #expect(DisplayRefreshMatcher.bestModeIndex(current: benq[3], candidates: benq, contentFPS: 60) == nil)
        let hz120 = M(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 120)
        #expect(DisplayRefreshMatcher.bestModeIndex(current: hz120, candidates: [hz120], contentFPS: 60) == nil)
        // 59.94 Hz panels are close enough to 60 fps (one repeat every ~17 s).
        let ntsc = M(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 59.94)
        #expect(DisplayRefreshMatcher.bestModeIndex(current: ntsc, candidates: [ntsc], contentFPS: 60) == nil)
    }

    @Test func prefersHighestExactMultiple() {
        let size = (w: 2560, h: 1440)
        let modes = [144.0, 120.0, 60.0, 100.0].map {
            M(width: size.w, height: size.h, pixelWidth: size.w, pixelHeight: size.h, refreshRate: $0)
        }
        #expect(DisplayRefreshMatcher.bestModeIndex(current: modes[0], candidates: modes, contentFPS: 60) == 1) // 120 Hz
        #expect(DisplayRefreshMatcher.bestModeIndex(current: modes[0], candidates: modes, contentFPS: 50) == 3) // 100 Hz
    }

    @Test func leavesVariableRefreshAndUnknownRatesAlone() {
        let builtIn = M(width: 1512, height: 982, pixelWidth: 3024, pixelHeight: 1964, refreshRate: 0)
        #expect(DisplayRefreshMatcher.bestModeIndex(current: builtIn, candidates: [builtIn], contentFPS: 60) == nil)
        #expect(DisplayRefreshMatcher.bestModeIndex(current: benq[2], candidates: benq, contentFPS: 0) == nil)
        // No matching mode at the same size → don't switch.
        let only75 = [benq[2]]
        #expect(DisplayRefreshMatcher.bestModeIndex(current: benq[2], candidates: only75, contentFPS: 60) == nil)
    }

    @Test func cadenceErrorMath() {
        #expect(DisplayRefreshMatcher.cadenceError(refresh: 75, fps: 60) > 0.2)
        #expect(DisplayRefreshMatcher.cadenceError(refresh: 60, fps: 60.00024) < 0.0001)
        #expect(DisplayRefreshMatcher.cadenceError(refresh: 120, fps: 60) < 0.0001)
        #expect(DisplayRefreshMatcher.cadenceError(refresh: 60, fps: 30) < 0.0001)
    }
}

import Testing
@testable import CastLight

/// The home window's three modes map to motion settings, and settings changed by hand read as no mode ("Custom").
struct PlayModeTests {
    @Test func eachModeIsRecognisedFromItsOwnSettings() {
        for mode in PlayMode.allCases {
            #expect(PlayMode.matching(mode.motion) == mode)
        }
    }

    @Test func fastestTurnsFrameGenOffAndTheOthersUseAutomatic() {
        #expect(PlayMode.fastest.motion.frameGen == .off)
        #expect(PlayMode.balanced.motion.frameGen == .autoSmart)
        #expect(PlayMode.smoothest.motion.pacing && !PlayMode.balanced.motion.pacing)
        // Never 60 → 120: on a 60 or 75 Hz display that only adds delay.
        #expect(PlayMode.allCases.allSatisfy { $0.motion.target == .thirtyFPSOnly })
    }

    @Test func handPickedSettingsAreCustom() {
        // Fastest with any target still counts as Fastest: the target does nothing with frame gen off.
        #expect(PlayMode.matching(MotionSettings(frameGen: .off, target: .alwaysDouble, pacing: false, drawOnArrival: true)) == .fastest)
        #expect(PlayMode.matching(MotionSettings(frameGen: .appleML, target: .thirtyFPSOnly, pacing: false, drawOnArrival: true)) == nil)
        #expect(PlayMode.matching(MotionSettings(frameGen: .autoSmart, target: .alwaysDouble, pacing: false, drawOnArrival: true)) == nil)
        #expect(PlayMode.matching(MotionSettings(frameGen: .off, target: .thirtyFPSOnly, pacing: false, drawOnArrival: false)) == nil)
    }
}

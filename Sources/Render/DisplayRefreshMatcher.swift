import AppKit
import CoreGraphics

/// Matches the display refresh rate to the video while the viewer is fullscreen.
///
/// 60 fps video on a 75 Hz panel without Adaptive-Sync can't be shown evenly: frames are held for 1-1-1-2 refreshes
/// (13.3/13.3/13.3/26.7 ms), a visible judder 15 times a second, with or without frame generation. Switching the
/// panel to an exact multiple of the video rate (60 or 120 Hz) makes every frame last the same time.
///
/// The switch uses `CGCompleteDisplayConfiguration(.forAppOnly)`: macOS reverts it automatically if CastLight quits or
/// crashes, and `restore()` reverts it when the viewer leaves fullscreen or closes.
@MainActor
final class DisplayRefreshMatcher {
    static let shared = DisplayRefreshMatcher()

    struct ModeInfo: Equatable, Sendable {
        let width: Int
        let height: Int
        let pixelWidth: Int
        let pixelHeight: Int
        let refreshRate: Double
        let usable: Bool

        init(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double, usable: Bool = true) {
            self.width = width; self.height = height
            self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
            self.refreshRate = refreshRate; self.usable = usable
        }

        init(_ m: CGDisplayMode) {
            self.init(width: m.width, height: m.height, pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight,
                      refreshRate: m.refreshRate, usable: m.isUsableForDesktopGUI())
        }
    }

    private(set) var switchedDisplay: CGDirectDisplayID?

    /// How far `hz / fps` is from a whole number (0 = exact multiple). Displays reporting 0 Hz (variable-refresh
    /// built-ins) count as already matched.
    nonisolated static func cadenceError(refresh hz: Double, fps: Double) -> Double {
        guard hz > 0, fps > 1 else { return 0 }
        let ratio = hz / fps
        guard ratio >= 0.99 else { return 1 }
        return abs(ratio - ratio.rounded()) / ratio.rounded()
    }

    /// Picks the mode to switch to, or nil when the current mode already shows `fps` evenly or nothing better exists.
    /// Only modes with the same point and pixel size are considered, so the desktop layout and HiDPI scale don't change.
    /// Prefers the highest refresh that is an exact multiple (120 Hz over 60 Hz: each frame still lasts 2 refreshes,
    /// with less presentation latency).
    nonisolated static func bestModeIndex(current: ModeInfo, candidates: [ModeInfo], contentFPS: Double) -> Int? {
        let tolerance = 0.002 // 60.00 vs 59.94 Hz still counts as a match
        guard contentFPS > 1, cadenceError(refresh: current.refreshRate, fps: contentFPS) > tolerance else { return nil }
        let matches = candidates.indices.filter { i in
            let c = candidates[i]
            return c.usable && c.width == current.width && c.height == current.height
                && c.pixelWidth == current.pixelWidth && c.pixelHeight == current.pixelHeight
                && cadenceError(refresh: c.refreshRate, fps: contentFPS) <= tolerance
        }
        return matches.max { candidates[$0].refreshRate < candidates[$1].refreshRate }
    }

    /// Switches the window's display to match `contentFPS`. Returns a human-readable description when it switched.
    @discardableResult
    func engage(window: NSWindow, contentFPS: Double) -> String? {
        guard let number = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let display = CGDirectDisplayID(number.uint32Value)
        guard let current = CGDisplayCopyDisplayMode(display),
              let all = CGDisplayCopyAllDisplayModes(display, nil) as? [CGDisplayMode] else { return nil }
        guard let idx = Self.bestModeIndex(current: ModeInfo(current), candidates: all.map(ModeInfo.init), contentFPS: contentFPS) else {
            log("Display", String(format: "Refresh %.2f Hz already suits %.2f fps video (or no better mode); not switching", current.refreshRate, contentFPS))
            return nil
        }
        let target = all[idx]
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return nil }
        CGConfigureDisplayWithDisplayMode(config, display, target, nil)
        let err = CGCompleteDisplayConfiguration(config, .forAppOnly)
        guard err == .success else {
            log("Display", "Refresh switch to \(target.refreshRate) Hz failed: CGError \(err.rawValue)")
            return nil
        }
        switchedDisplay = display
        let msg = String(format: "Display %.0f Hz → %.0f Hz to match %.0f fps video", current.refreshRate, target.refreshRate, contentFPS)
        log("Display", msg + " (\(target.pixelWidth)×\(target.pixelHeight), app-only)")
        return msg
    }

    /// Puts the display back to the user's own mode.
    func restore() {
        guard let display = switchedDisplay else { return }
        switchedDisplay = nil
        CGRestorePermanentDisplayConfiguration()
        let hz = CGDisplayCopyDisplayMode(display)?.refreshRate ?? 0
        log("Display", String(format: "Display refresh restored (%.0f Hz)", hz))
    }
}

import CoreVideo
import Foundation
import QuartzCore
import UIKit
import VideoToolbox

/// Hands-free checks on a real iPad, started from the Mac:
///
///   xcrun devicectl device process launch --device <id> app.castlight.ipad -- -play pattern -seconds 30
///
/// `-play card | pattern | <file in Documents>` opens a viewer, `-set key=value` overrides a setting for this run only
/// (`yes` and `no` for switches), `-seconds` closes the viewer after that long, `-record` records meanwhile,
/// `-screenshot` takes one halfway, and `-bench <file>` times the frame engines on a clip. Results go to Documents/automation.json and the session logs.
/// `-remove <file in Documents>` deletes a file such a run needed or made. Without these arguments none of this runs.
@MainActor
enum PadAutomation {
    private static let args = ProcessInfo.processInfo.arguments
    private static func value(_ flag: String) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    /// True until the run is over; the app then behaves as if it had been opened normally.
    private(set) static var isActive = args.contains("-play") || args.contains("-bench")

    private static func finish(_ report: [String: Any], restoring saved: [String: Any]) {
        write(report)
        UserDefaults.standard.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        isActive = false
    }

    static func run(with model: PadModel) {
        // Clears away what a run left in Documents: there's no way to delete a file on the iPad from the Mac.
        for (i, a) in args.enumerated() where a == "-remove" && i + 1 < args.count {
            let file = URL.documentsDirectory.appendingPathComponent(args[i + 1]).standardizedFileURL
            guard file.path.hasPrefix(URL.documentsDirectory.standardizedFileURL.path + "/") else { continue }
            let removed = (try? FileManager.default.removeItem(at: file)) != nil
            log("Automation", "\(removed ? "Removed" : "Couldn't remove") \(args[i + 1])")
        }
        guard isActive else { return }
        // Overrides go in the argument domain, so they're never saved over the user's settings.
        let saved = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        var overrides = saved
        for (i, a) in args.enumerated() where a == "-set" && i + 1 < args.count {
            let parts = args[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[1] {
            case "yes": overrides[parts[0]] = true
            case "no": overrides[parts[0]] = false
            default: overrides[parts[0]] = Double(parts[1]) ?? parts[1]
            }
        }
        UserDefaults.standard.setVolatileDomain(overrides, forName: UserDefaults.argumentDomain)
        log("Automation", "Arguments: \(args.dropFirst().joined(separator: " "))")

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            if args.contains("-bench") {
                let clip = value("-bench").map { URL.documentsDirectory.appendingPathComponent($0) }
                let report = await EngineBench.run(clip: clip)
                finish(report, restoring: saved)
                return
            }
            switch value("-play") {
            case "pattern": model.playTestPattern(SimulatorProfile(rawValue: value("-profile") ?? "") ?? .gta30In60_1080p)
            case "card":
                guard let card = model.monitor.card else {
                    finish(["error": "No capture card connected"], restoring: saved)
                    return
                }
                model.play(card)
            case let file?: model.playFile(URL.documentsDirectory.appendingPathComponent(file))
            case nil: return
            }
            if let seconds = value("-seconds").flatMap(Double.init) {
                // A recording leaves out the first and last two seconds.
                let record = args.contains("-record")
                try? await Task.sleep(for: .seconds(2))
                if record { model.session?.toggleRecording() }
                try? await Task.sleep(for: .seconds((seconds - 4) / 2))
                if args.contains("-screenshot") { model.session?.takeScreenshot() }
                try? await Task.sleep(for: .seconds((seconds - 4) / 2))
                if record { model.session?.toggleRecording() }
                try? await Task.sleep(for: .seconds(2))
                model.close()
                finish(["finished": true], restoring: saved)
            }
        }
    }

    private static func write(_ report: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL.documentsDirectory.appendingPathComponent("automation.json"))
        log("Automation", "Done")
    }
}

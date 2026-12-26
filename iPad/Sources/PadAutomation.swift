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
/// (`yes` and `no` for switches), `-seconds` closes the viewer after that long, `-record` records meanwhile, and `-bench <file>` times the frame
/// engines on a clip. Results go to Documents/automation.json and the session logs. Without `-play` or `-bench` none of
/// this runs.
@MainActor
enum PadAutomation {
    private static let args = ProcessInfo.processInfo.arguments
    private static func value(_ flag: String) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    static var isActive: Bool { args.contains("-play") || args.contains("-bench") }

    static func run(with model: PadModel) {
        guard isActive else { return }
        // Overrides go in the argument domain, so they're never saved over the user's settings.
        var overrides = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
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
                write(report)
                return
            }
            switch value("-play") {
            case "pattern": model.playTestPattern(SimulatorProfile(rawValue: value("-profile") ?? "") ?? .gta30In60_1080p)
            case "card":
                guard let card = model.monitor.card else { write(["error": "No capture card connected"]); return }
                model.play(card)
            case let file?: model.playFile(URL.documentsDirectory.appendingPathComponent(file))
            case nil: return
            }
            if let seconds = value("-seconds").flatMap(Double.init) {
                if args.contains("-record") {
                    // Everything but the first and last two seconds, with a screenshot halfway.
                    try? await Task.sleep(for: .seconds(2))
                    model.session?.toggleRecording()
                    try? await Task.sleep(for: .seconds((seconds - 4) / 2))
                    model.session?.takeScreenshot()
                    try? await Task.sleep(for: .seconds((seconds - 4) / 2))
                    model.session?.toggleRecording()
                    try? await Task.sleep(for: .seconds(2))
                } else {
                    try? await Task.sleep(for: .seconds(seconds))
                }
                model.close()
                write(["finished": true])
            }
        }
    }

    private static func write(_ report: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL.documentsDirectory.appendingPathComponent("automation.json"))
        log("Automation", "Done")
    }
}

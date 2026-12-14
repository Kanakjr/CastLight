import Foundation
import Testing
import CoreVideo
import QuartzCore
@testable import CastLight

/// Opt-in replay of the real raw reference capture (see ~/Movies/CastLight/Reference/README.md).
/// Run with:
///   TEST_RUNNER_CASTLIGHT_REFERENCE=/path/to/reference.mov TEST_RUNNER_CASTLIGHT_REPLAY_SECONDS=20 \
///     xcodebuild test ... -only-testing:CastLightTests/ReferenceReplayTests
/// Results are printed and written as JSON next to the build products (`CASTLIGHT_REPLAY_OUT`, default /tmp).
struct ReferenceReplayTests {
    struct PlaybackReport: Codable {
        let file: String
        let seconds: Double
        let frames: Int
        let pixelFormat: String
        let deliveredFPS: Double
        let repeatRatio: Double
        let arrivalP95Ms: Double
        let arrivalMaxMs: Double
        let ptsDeltaMaxMs: Double
    }

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var formats = Set<OSType>()
        var pts: [Int64] = []
        var arrivals: [Double] = []
        var sigs: [[UInt8]] = []
    }

    static var referenceURL: URL? {
        guard let p = ProcessInfo.processInfo.environment["CASTLIGHT_REFERENCE"], !p.isEmpty else { return nil }
        return URL(fileURLWithPath: p)
    }

    static var replaySeconds: Double {
        Double(ProcessInfo.processInfo.environment["CASTLIGHT_REPLAY_SECONDS"] ?? "") ?? 20
    }

    static func writeReport<T: Encodable>(_ report: T, name: String) {
        let dir = ProcessInfo.processInfo.environment["CASTLIGHT_REPLAY_OUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(report) {
            try? data.write(to: dir.appendingPathComponent("\(name).json"))
            print("REPLAY \(name): \(String(decoding: data, as: UTF8.self))")
        }
    }

    @Test func referencePlaysBackLikeLiveCapture() async throws {
        guard let url = Self.referenceURL else { return }
        let seconds = Self.replaySeconds
        let source = VideoFileSource(url: url)
        let box = Box()
        source.onVideoFrame = { f in
            let sig = FrameGenerator.lumaSignature(f.pixelBuffer)
            box.lock.withLock {
                box.formats.insert(CVPixelBufferGetPixelFormatType(f.pixelBuffer))
                box.pts.append(f.ptsNs)
                box.arrivals.append(f.arrivedAt)
                box.sigs.append(sig)
            }
        }
        source.start()
        try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        source.stop()
        try await Task.sleep(nanoseconds: 100_000_000)

        let (formats, pts, arrivals, sigs) = box.lock.withLock { (box.formats, box.pts, box.arrivals, box.sigs) }
        #expect(formats == [kCVPixelFormatType_422YpCbCr8_yuvs])
        let arrivalDeltas = zip(arrivals.dropFirst(), arrivals).map { ($0 - $1) * 1000 }.sorted()
        let ptsDeltas = zip(pts.dropFirst(), pts).map { Double($0 - $1) / 1e6 }
        let repeats = zip(sigs.dropFirst(), sigs).filter { FrameGenerator.isSameFrame($0, $1) }.count
        let report = PlaybackReport(
            file: url.lastPathComponent,
            seconds: seconds,
            frames: pts.count,
            pixelFormat: formats.map { $0 == kCVPixelFormatType_422YpCbCr8_yuvs ? "yuvs" : String($0) }.joined(separator: ","),
            deliveredFPS: Double(pts.count) / seconds,
            repeatRatio: Double(repeats) / Double(max(1, sigs.count - 1)),
            arrivalP95Ms: arrivalDeltas.isEmpty ? 0 : arrivalDeltas[Int(Double(arrivalDeltas.count - 1) * 0.95)],
            arrivalMaxMs: arrivalDeltas.last ?? 0,
            ptsDeltaMaxMs: ptsDeltas.max() ?? 0
        )
        Self.writeReport(report, name: "playback")
        #expect(report.deliveredFPS > 58)
        #expect(report.ptsDeltaMaxMs < 17.0)
        #expect(report.repeatRatio > 0.40 && report.repeatRatio < 0.60)
    }

    struct FrameGenReport: Codable {
        let seconds: Double
        let inputFrames: Int
        let emitted: Int
        let generated: Int
        let outFPS: Double
        let emitIntervalMeanMs: Double
        let emitIntervalSdMs: Double
        let emitIntervalP95Ms: Double
        let realFrameDelayMeanMs: Double
        let realFrameDelayP95Ms: Double
        let mailboxDrops60HzPerSec: Double
        let emptyVsyncs60HzPerSec: Double
        let mailboxDrops75HzPerSec: Double
        let inputMailboxDrops60HzPerSec: Double
        let statuses: [String]
    }

    private final class EmitBox: @unchecked Sendable {
        let lock = NSLock()
        var emits: [(t: Double, generated: Bool, arrivedAt: Double)] = []
        var inputs = 0
        var inputArrivals: [Double] = []
        var statuses: [String: Int] = [:]
    }

    /// Simulates a display that shows the newest frame at each vsync ("mailbox"): frames that arrive in the same
    /// vsync interval as a later one are never seen.
    static func mailbox(_ times: [Double], hz: Double) -> (drops: Int, empty: Int) {
        guard let first = times.first, let last = times.last, last > first else { return (0, 0) }
        let period = 1.0 / hz
        var counts = [Int](repeating: 0, count: Int((last - first) / period) + 2)
        for t in times { counts[Int((t - first) / period)] += 1 }
        return (counts.reduce(0) { $0 + max(0, $1 - 1) }, counts.dropLast().filter { $0 == 0 }.count)
    }

    @Test func frameGenerationOnReference() async throws {
        guard let url = Self.referenceURL else { return }
        let seconds = Self.replaySeconds
        let renderer = try MetalVideoRenderer()
        let gen = FrameGenerator(renderer: renderer)
        let modeName = ProcessInfo.processInfo.environment["CASTLIGHT_FRAMEGEN_MODE"] ?? "autoSmart"
        gen.mode = FrameGenEngineMode(rawValue: modeName) ?? .autoSmart
        gen.targetMode = .thirtyFPSOnly
        let box = EmitBox()
        gen.onEmit = { f, t in box.lock.withLock { box.emits.append((t, f.isGenerated, f.arrivedAt)) } }
        let source = VideoFileSource(url: url)
        source.onVideoFrame = { f in
            box.lock.withLock { box.inputs += 1; box.inputArrivals.append(f.arrivedAt) }
            gen.ingest(f)
        }
        source.start()
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            try await Task.sleep(nanoseconds: 250_000_000)
            let st = gen.status
            box.lock.withLock { box.statuses[st, default: 0] += 1 }
        }
        source.stop()
        try await Task.sleep(nanoseconds: 200_000_000)

        let (emits, inputs, statuses, inputArrivals) = box.lock.withLock { (box.emits, box.inputs, box.statuses, box.inputArrivals) }
        // Skip the first 2 s (engine load / priming).
        let t0 = (emits.first?.t ?? 0) + 2.0
        let steady = emits.filter { $0.t >= t0 }
        let times = steady.map(\.t)
        let iv = IntervalStats(zip(times.dropFirst(), times).map { ($0 - $1) * 1000 })
        let delays = steady.filter { !$0.generated }.map { ($0.t - $0.arrivedAt) * 1000 }.sorted()
        let dur = max(0.001, (times.last ?? 0) - (times.first ?? 0))
        let m60 = Self.mailbox(times, hz: 60), m75 = Self.mailbox(times, hz: 75)
        let inputSteady = inputArrivals.filter { $0 >= t0 }
        let mIn = Self.mailbox(inputSteady, hz: 60)
        let inDur = max(0.001, (inputSteady.last ?? 0) - (inputSteady.first ?? 0))
        let topStatuses = statuses.sorted { $0.value > $1.value }.prefix(6).map { "\($0.value)× \($0.key)" }
        let report = FrameGenReport(
            seconds: seconds, inputFrames: inputs, emitted: steady.count,
            generated: steady.filter(\.generated).count,
            outFPS: Double(steady.count) / dur,
            emitIntervalMeanMs: iv.mean, emitIntervalSdMs: iv.sd, emitIntervalP95Ms: iv.p95,
            realFrameDelayMeanMs: delays.isEmpty ? 0 : delays.reduce(0, +) / Double(delays.count),
            realFrameDelayP95Ms: delays.isEmpty ? 0 : delays[Int(Double(delays.count - 1) * 0.95)],
            mailboxDrops60HzPerSec: Double(m60.drops) / dur, emptyVsyncs60HzPerSec: Double(m60.empty) / dur,
            mailboxDrops75HzPerSec: Double(m75.drops) / dur,
            inputMailboxDrops60HzPerSec: Double(mIn.drops) / inDur,
            statuses: Array(topStatuses)
        )
        Self.writeReport(report, name: "framegen-\(modeName)")
        if let dir = ProcessInfo.processInfo.environment["CASTLIGHT_REPLAY_OUT"] {
            var csv = "t,generated,arrivedAt\n"
            for e in emits { csv += String(format: "%.6f,%d,%.6f\n", e.t, e.generated ? 1 : 0, e.arrivedAt) }
            try? csv.write(toFile: dir + "/emits-\(modeName).csv", atomically: true, encoding: .utf8)
        }
        #expect(report.generated > 0)
    }
}

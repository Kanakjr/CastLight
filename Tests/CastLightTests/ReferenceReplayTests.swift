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
}

import Foundation
import CoreVideo
import CoreImage
import ImageIO
import UniformTypeIdentifiers

struct ImageQualityMetrics: Codable {
    let sharpness: Double
    let contrastStd: Double
    let saturationMean: Double
    let lumaMean: Double
    let lumaMin: Int
    let lumaMax: Int
    let below16Pct: Double
    let above235Pct: Double
}

/// Records bounded per-session telemetry (`metrics.jsonl`), occasional Before/After reference screenshots,
/// quantitative image-quality comparisons, and an end-of-session `summary.json` under
/// `~/Library/Application Support/CastLight/sessions/<timestamp>/`.
final class DiagnosticsRecorder: @unchecked Sendable {
    static let maxSessionsToKeep = 10

    static var sessionsRootURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CastLight", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    let sessionDir: URL
    let metricsFileURL: URL
    let summaryFileURL: URL

    private let queue = DispatchQueue(label: "app.castlight.diagnostics", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let startTime = Date()
    private var fileHandle: FileHandle?
    private var snapshotCount = 0
    private var autoSnapshotCount = 0
    private let maxAutoSnapshots: Int
    private var lastAutoSnapshotAt = Date.distantPast
    private let snapshotIntervalSec: Double

    private var samplesCount = 0
    private var sumInFPS = 0.0
    private var sumOutFPS = 0.0
    private var sumGPUMs = 0.0
    private var sumLatencyMs = 0.0
    private var maxP95LatencyMs = 0.0
    private var lastDropped = 0
    private var lastLuma = "-"
    private var lastSettings: [String: Any] = [:]

    init(sourceTitle: String, snapshotIntervalSec: Double = 30.0, maxAutoSnapshots: Int = 12) {
        self.snapshotIntervalSec = max(5.0, snapshotIntervalSec)
        self.maxAutoSnapshots = max(1, maxAutoSnapshots)
        // First automatic before/after pair 3 s in, not on the capture card's blank or settling first frames.
        self.lastAutoSnapshotAt = Date().addingTimeInterval(-self.snapshotIntervalSec + 3)

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dir = Self.sessionsRootURL.appendingPathComponent(df.string(from: startTime), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        self.sessionDir = dir
        self.metricsFileURL = dir.appendingPathComponent("metrics.jsonl")
        self.summaryFileURL = dir.appendingPathComponent("summary.json")
        FileManager.default.createFile(atPath: metricsFileURL.path, contents: nil)
        self.fileHandle = try? FileHandle(forWritingTo: metricsFileURL)

        Self.pruneOldSessions()
        appendJSONLine([
            "type": "session_start",
            "timestamp": ISO8601DateFormatter().string(from: startTime),
            "source": sourceTitle
        ])
        log("Diagnostics", "Session recording started at \(dir.path)")
    }

    deinit {
        try? fileHandle?.close()
    }

    func shouldTakeAutoSnapshot(now: Date = Date()) -> Bool {
        queue.sync {
            guard autoSnapshotCount < maxAutoSnapshots else { return false }
            return now.timeIntervalSince(lastAutoSnapshotAt) >= snapshotIntervalSec
        }
    }

    var totalSnapshotsSaved: Int {
        queue.sync { snapshotCount }
    }

    func recordTelemetry(
        inputRes: String,
        drawableRes: String,
        pixelFormat: String,
        inputFPS: Double,
        gameFPS: Double,
        outputFPS: Double,
        gpuMs: Double,
        totalRenderMs: Double,
        displayLatencyMs: Double,
        p95LatencyMs: Double,
        droppedFrames: Int,
        frameGenStatus: String,
        upscaleStatus: String,
        audioBufferedMs: Double,
        audioDelayMs: Double,
        lumaSummary: String,
        settings: [String: Any],
        extra: [String: Any] = [:]
    ) {
        queue.async {
            self.samplesCount += 1
            self.sumInFPS += inputFPS
            self.sumOutFPS += outputFPS
            self.sumGPUMs += gpuMs
            if displayLatencyMs > 0 { self.sumLatencyMs += displayLatencyMs }
            self.maxP95LatencyMs = max(self.maxP95LatencyMs, p95LatencyMs)
            self.lastDropped = droppedFrames
            self.lastLuma = lumaSummary
            self.lastSettings = settings

            var line: [String: Any] = [
                "type": "sample",
                "elapsedSec": (Date().timeIntervalSince(self.startTime) * 100).rounded() / 100,
                "inputRes": inputRes,
                "drawableRes": drawableRes,
                "pixelFormat": pixelFormat,
                "inputFPS": (inputFPS * 10).rounded() / 10,
                "gameFPS": (gameFPS * 10).rounded() / 10,
                "outputFPS": (outputFPS * 10).rounded() / 10,
                "gpuMs": (gpuMs * 100).rounded() / 100,
                "renderTotalMs": (totalRenderMs * 100).rounded() / 100,
                "displayLatencyMs": (displayLatencyMs * 100).rounded() / 100,
                "p95LatencyMs": (p95LatencyMs * 100).rounded() / 100,
                "droppedFrames": droppedFrames,
                "frameGen": frameGenStatus,
                "upscale": upscaleStatus,
                "audioBufferedMs": (audioBufferedMs * 10).rounded() / 10,
                "audioDelayMs": audioDelayMs,
                "settings": settings
            ]
            line.merge(extra) { _, new in new }
            self.appendJSONLine(line)
        }
    }

    func saveBeforeAfterPair(
        beforePB: CVPixelBuffer,
        afterPB: CVPixelBuffer,
        isAuto: Bool,
        settings: [String: Any],
        displayLatencyMs: Double,
        completion: (@Sendable (Int, URL, URL, Double) -> Void)? = nil
    ) {
        queue.async {
            if isAuto {
                guard self.autoSnapshotCount < self.maxAutoSnapshots else { return }
                self.autoSnapshotCount += 1
                self.lastAutoSnapshotAt = Date()
            }
            self.snapshotCount += 1
            let idx = self.snapshotCount
            let tag = String(format: "%03d", idx)
            let beforeURL = self.sessionDir.appendingPathComponent("before_\(tag).png")
            let afterURL = self.sessionDir.appendingPathComponent("after_\(tag).png")

            _ = self.writePNG(pixelBuffer: beforePB, to: beforeURL)
            _ = self.writePNG(pixelBuffer: afterPB, to: afterURL)

            let beforeMetrics = Self.analyzeQuality(pixelBuffer: beforePB)
            let afterMetrics = Self.analyzeQuality(pixelBuffer: afterPB)
            let sharpGain = (beforeMetrics.sharpness > 1e-4) ? (afterMetrics.sharpness / beforeMetrics.sharpness) : 1.0
            let contrastGain = (beforeMetrics.contrastStd > 1e-4) ? (afterMetrics.contrastStd / beforeMetrics.contrastStd) : 1.0
            let satGain = (beforeMetrics.saturationMean > 1e-4) ? (afterMetrics.saturationMean / beforeMetrics.saturationMean) : 1.0

            self.appendJSONLine([
                "type": "snapshot",
                "index": idx,
                "trigger": isAuto ? "auto" : "manual",
                "elapsedSec": (Date().timeIntervalSince(self.startTime) * 100).rounded() / 100,
                "beforeFile": beforeURL.lastPathComponent,
                "afterFile": afterURL.lastPathComponent,
                "displayLatencyMs": (displayLatencyMs * 100).rounded() / 100,
                "before": [
                    "sharpness": (beforeMetrics.sharpness * 1000).rounded() / 1000,
                    "contrastStd": (beforeMetrics.contrastStd * 1000).rounded() / 1000,
                    "saturationMean": (beforeMetrics.saturationMean * 1000).rounded() / 1000,
                    "lumaMin": beforeMetrics.lumaMin,
                    "lumaMax": beforeMetrics.lumaMax,
                    "below16Pct": (beforeMetrics.below16Pct * 100).rounded() / 100,
                    "above235Pct": (beforeMetrics.above235Pct * 100).rounded() / 100
                ],
                "after": [
                    "sharpness": (afterMetrics.sharpness * 1000).rounded() / 1000,
                    "contrastStd": (afterMetrics.contrastStd * 1000).rounded() / 1000,
                    "saturationMean": (afterMetrics.saturationMean * 1000).rounded() / 1000,
                    "lumaMin": afterMetrics.lumaMin,
                    "lumaMax": afterMetrics.lumaMax,
                    "below16Pct": (afterMetrics.below16Pct * 100).rounded() / 100,
                    "above235Pct": (afterMetrics.above235Pct * 100).rounded() / 100
                ],
                "gains": [
                    "sharpnessRatio": (sharpGain * 1000).rounded() / 1000,
                    "contrastRatio": (contrastGain * 1000).rounded() / 1000,
                    "saturationRatio": (satGain * 1000).rounded() / 1000
                ],
                "settings": settings
            ])

            log("Diagnostics", String(format: "Saved reference pair #%d (%@): sharpness ×%.2f, contrast ×%.2f, saturation ×%.2f",
                                      idx, isAuto ? "auto" : "manual", sharpGain, contrastGain, satGain))
            completion?(idx, beforeURL, afterURL, sharpGain)
        }
    }

    func finish() {
        queue.sync {
            let n = max(1, samplesCount)
            let summary: [String: Any] = [
                "startedAt": ISO8601DateFormatter().string(from: startTime),
                "durationSeconds": (Date().timeIntervalSince(startTime) * 100).rounded() / 100,
                "samples": samplesCount,
                "snapshots": snapshotCount,
                "avgInputFPS": (sumInFPS / Double(n) * 10).rounded() / 10,
                "avgOutputFPS": (sumOutFPS / Double(n) * 10).rounded() / 10,
                "avgGPUMs": (sumGPUMs / Double(n) * 100).rounded() / 100,
                "avgDisplayLatencyMs": (sumLatencyMs / Double(n) * 100).rounded() / 100,
                "maxP95LatencyMs": (maxP95LatencyMs * 100).rounded() / 100,
                "droppedFrames": lastDropped,
                "lumaRange": lastLuma,
                "lastSettings": lastSettings
            ]
            if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: summaryFileURL, options: .atomic)
            }
            try? fileHandle?.close()
            fileHandle = nil
            log("Diagnostics", "Session summary written to \(summaryFileURL.path)")
        }
    }

    /// Computes strided sharpness (gradient energy), contrast std, saturation mean, and luma stats on a `32BGRA` pixel buffer.
    static func analyzeQuality(pixelBuffer pb: CVPixelBuffer, step: Int = 2) -> ImageQualityMetrics {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
            return ImageQualityMetrics(sharpness: 0, contrastStd: 0, saturationMean: 0, lumaMean: 0, lumaMin: 0, lumaMax: 0, below16Pct: 0, above235Pct: 0)
        }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w >= 4, h >= 4 else {
            return ImageQualityMetrics(sharpness: 0, contrastStd: 0, saturationMean: 0, lumaMean: 0, lumaMin: 0, lumaMax: 0, below16Pct: 0, above235Pct: 0)
        }

        var count = 0.0
        var sumY = 0.0
        var sumY2 = 0.0
        var sumGrad = 0.0
        var sumSat = 0.0
        var minY = 255
        var maxY = 0
        var below16 = 0
        var above235 = 0

        @inline(__always)
        func lumaAt(_ ptr: UnsafePointer<UInt8>) -> Double {
            (Double(ptr[2]) * 0.2126 + Double(ptr[1]) * 0.7152 + Double(ptr[0]) * 0.0722) / 255.0
        }

        for row in stride(from: 1, to: h - 1, by: step) {
            let line = base + row * bpr
            let lineDown = base + (row + 1) * bpr
            for col in stride(from: 1, to: w - 1, by: step) {
                let p = line + col * 4
                let b = Double(p[0]) / 255.0
                let g = Double(p[1]) / 255.0
                let r = Double(p[2]) / 255.0
                let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let yInt = Int((y * 255.0).rounded())

                if yInt < minY { minY = yInt }
                if yInt > maxY { maxY = yInt }
                if yInt < 16 { below16 += 1 }
                if yInt > 235 { above235 += 1 }

                let yR = lumaAt(p + 4)
                let yD = lumaAt(lineDown + col * 4)
                sumGrad += abs(yR - y) + abs(yD - y)
                sumSat += max(r, max(g, b)) - min(r, min(g, b))
                sumY += y
                sumY2 += y * y
                count += 1
            }
        }

        let mean = sumY / max(1, count)
        let variance = max(0, sumY2 / max(1, count) - mean * mean)
        return ImageQualityMetrics(
            sharpness: sumGrad / max(1, count),
            contrastStd: variance.squareRoot(),
            saturationMean: sumSat / max(1, count),
            lumaMean: mean,
            lumaMin: minY,
            lumaMax: maxY,
            below16Pct: 100.0 * Double(below16) / max(1, count),
            above235Pct: 100.0 * Double(above235) / max(1, count)
        )
    }

    private func writePNG(pixelBuffer pb: CVPixelBuffer, to url: URL) -> Bool {
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return false }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest)
    }

    private func appendJSONLine(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let fh = fileHandle else { return }
        var line = data
        line.append(0x0A)
        fh.write(line)
    }

    private static func pruneOldSessions() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: sessionsRootURL, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles) else { return }
        let dirs = items.filter(\.hasDirectoryPath).sorted { $0.lastPathComponent > $1.lastPathComponent }
        if dirs.count > maxSessionsToKeep {
            for old in dirs.dropFirst(maxSessionsToKeep) {
                try? fm.removeItem(at: old)
            }
        }
    }
}

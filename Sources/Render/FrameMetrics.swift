import Foundation
import CoreVideo
import QuartzCore

/// Luma range diagnostic meter: samples a sparse grid every 120 frames to detect whether the
/// HDMI capture source is Limited (16–235) or Full (0–255) range.
final class LumaMeter: @unchecked Sendable {
    static let every = 120
    private var frames = 0
    private var session = [Int](repeating: 0, count: 256)
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.castlight.lumameter", qos: .utility)
    private var lastSummary = "pending"

    var currentSummary: String {
        lock.lock(); defer { lock.unlock() }
        return lastSummary
    }

    func sample(_ pb: CVPixelBuffer) {
        frames += 1
        guard frames % Self.every == 1 else { return }
        // Run histogram off the high-priority capture thread.
        queue.async { [weak self] in
            guard let self, let h = Self.histogram(pb) else { return }
            self.lock.lock()
            for i in 0..<256 { self.session[i] += h[i] }
            let desc = Self.describe(self.session)
            let guessed = Self.rangeGuess(self.session)
            self.lastSummary = "\(guessed) (\(desc))"
            self.lock.unlock()
        }
    }

    static func rangeGuess(_ h: [Int]) -> String {
        let total = h.reduce(0, +)
        guard total > 0 else { return "unknown" }
        let below = Double(h[0..<16].reduce(0, +)) / Double(total)
        let above = Double(h[236...].reduce(0, +)) / Double(total)
        return (below > 0.005 || above > 0.005) ? "Full 0–255" : "Limited 16–235"
    }

    static func histogram(_ pb: CVPixelBuffer, step: Int = 4) -> [Int]? {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        var bins = [Int](repeating: 0, count: 256)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)

        if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            for row in stride(from: 0, to: h, by: step) {
                let line = base + row * bpr
                for col in stride(from: 0, to: w, by: step) { bins[Int(line[col])] += 1 }
            }
            return bins
        }

        if fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8 {
            guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let yOffset = (fmt == kCVPixelFormatType_422YpCbCr8) ? 1 : 0
            for row in stride(from: 0, to: h, by: step) {
                let line = base + row * bpr
                for col in stride(from: 0, to: w, by: step) {
                    bins[Int(line[col * 2 + yOffset])] += 1
                }
            }
            return bins
        }

        if fmt == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for row in stride(from: 0, to: h, by: step) {
                let line = base + row * bpr
                for col in stride(from: 0, to: w, by: step) {
                    let p = line + col * 4
                    let y = (Int(p[2]) * 54 + Int(p[1]) * 183 + Int(p[0]) * 18) >> 8
                    bins[min(255, max(0, y))] += 1
                }
            }
            return bins
        }
        return nil
    }

    static func describe(_ h: [Int]) -> String {
        let n = h.reduce(0, +)
        guard n > 0 else { return "-" }
        let mn = h.firstIndex { $0 > 0 } ?? 0
        let mx = h.lastIndex { $0 > 0 } ?? 255
        let below = 100.0 * Double(h[0..<16].reduce(0, +)) / Double(n)
        let above = 100.0 * Double(h[236...].reduce(0, +)) / Double(n)
        return String(format: "min %d max %d <16 %.1f%% >235 %.1f%%", mn, mx, below, above)
    }
}

struct IntervalStats: Equatable {
    var count = 0
    var mean = 0.0, sd = 0.0, p95 = 0.0, max = 0.0

    init() {}
    init(_ values: [Double]) {
        guard !values.isEmpty else { return }
        count = values.count
        mean = values.reduce(0, +) / Double(count)
        sd = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(count)).squareRoot()
        let sorted = values.sorted()
        p95 = sorted[Swift.max(0, Int((Double(count) * 0.95).rounded(.up)) - 1)]
        max = sorted[count - 1]
    }
}

struct PacingWindow {
    var seconds = 0.0
    var received = 0, dropped = 0
    var ticks = 0, repeats = 0
    var shownFPS: Double = 0
    var inputFPS: Double = 0
    var shown = IntervalStats()

    var summary: String {
        guard received > 0 || ticks > 0 else { return "-" }
        return String(format: "%.1f fps in → %.1f fps out (%.1f ±%.1f ms), %d dropped",
                      inputFPS, shownFPS, shown.mean, shown.sd, dropped)
    }
}

final class PacingMeter: @unchecked Sendable {
    static let windowSeconds = 2.0
    private let lock = NSLock()
    private var window = PacingWindow()
    private var windowStart: Double?
    private var shown: [Double] = []
    private var lastShownTime: Double?
    private var summary = "-"
    private var lastShownFPS: Double = 0
    private var lastInputFPS: Double = 0
    private var lastShown = IntervalStats()
    private var totalDroppedCount = 0

    /// Intervals between actual on-screen presents over the last window (mean, sd = judder, p95, max).
    var shownIntervals: IntervalStats { lock.lock(); defer { lock.unlock() }; return lastShown }

    var current: String { lock.lock(); defer { lock.unlock() }; return summary }
    var fpsIn: Double { lock.lock(); defer { lock.unlock() }; return lastInputFPS }
    var fpsOut: Double { lock.lock(); defer { lock.unlock() }; return lastShownFPS }
    var totalDropped: Int { lock.lock(); defer { lock.unlock() }; return totalDroppedCount }

    func arrived(at now: Double, dropped: Int) {
        lock.lock(); defer { lock.unlock() }
        if windowStart == nil { windowStart = now }
        window.received += 1
        window.dropped += dropped
        totalDroppedCount += dropped
    }

    func presented(at presented: Double, drawn: Double) {
        lock.lock(); defer { lock.unlock() }
        let t = presented > 0 ? presented : drawn
        if let last = lastShownTime, t > last {
            shown.append((t - last) * 1000)
        }
        lastShownTime = t
    }

    @discardableResult
    func tick(at now: Double, newFrame: Bool, dropped: Int) -> PacingWindow? {
        lock.lock(); defer { lock.unlock() }
        guard let start = windowStart else { return nil }
        window.ticks += 1
        window.dropped += dropped
        totalDroppedCount += dropped
        if !newFrame { window.repeats += 1 }
        let elapsed = now - start
        guard elapsed >= Self.windowSeconds else { return nil }

        var w = window
        w.seconds = elapsed
        w.shown = IntervalStats(shown)
        w.inputFPS = Double(w.received) / elapsed
        w.shownFPS = w.shown.mean > 0 ? 1000.0 / w.shown.mean : Double(w.received - w.dropped) / elapsed

        lastInputFPS = w.inputFPS
        lastShownFPS = w.shownFPS
        lastShown = w.shown
        summary = w.summary

        window = PacingWindow()
        windowStart = now
        shown.removeAll(keepingCapacity: true)
        return w
    }
}

final class FrameTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var gpu: [Double] = [], total: [Double] = [], displayLag: [Double] = []
    private(set) var summary = "-"
    private(set) var latencySummary = "-"
    private var _avgGPUMs: Double = 0
    private var _avgTotalMs: Double = 0
    private var _avgLatencyMs: Double = 0
    private var _p95LatencyMs: Double = 0
    private var contentLag: [Double] = []
    private var _avgContentLatencyMs: Double = 0

    func add(gpu g: Double, total t: Double) {
        lock.lock(); defer { lock.unlock() }
        gpu.append(g); total.append(t)
        guard gpu.count >= 60 else { return }
        _avgGPUMs = gpu.reduce(0, +) / Double(gpu.count)
        _avgTotalMs = total.reduce(0, +) / Double(total.count)
        let sorted = total.sorted()
        let p95 = sorted[Int(Double(sorted.count) * 0.95)]
        summary = String(format: "GPU %.2f ms · encode→done %.2f ms (p95 %.2f)", _avgGPUMs, _avgTotalMs, p95)
        gpu.removeAll(keepingCapacity: true)
        total.removeAll(keepingCapacity: true)
    }

    func addDisplayLatency(_ ms: Double) {
        guard ms > 0 && ms < 500 else { return }
        lock.lock(); defer { lock.unlock() }
        displayLag.append(ms)
        guard displayLag.count >= 30 else { return }
        _avgLatencyMs = displayLag.reduce(0, +) / Double(displayLag.count)
        let sorted = displayLag.sorted()
        _p95LatencyMs = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        latencySummary = String(format: "%.1f ms (p95 %.1f ms)", _avgLatencyMs, _p95LatencyMs)
        displayLag.removeAll(keepingCapacity: true)
    }

    var current: String { lock.lock(); defer { lock.unlock() }; return summary }
    /// Arrival → on screen for real (not generated) frames: how long the picture trails the incoming signal, which is
    /// what audio has to be delayed by for lip-sync. Generated midpoints are shown earlier relative to their trigger
    /// frame and would bias the plain display-latency average low.
    func addContentLatency(_ ms: Double) {
        guard ms > 0 && ms < 500 else { return }
        lock.lock(); defer { lock.unlock() }
        contentLag.append(ms)
        guard contentLag.count >= 30 else { return }
        _avgContentLatencyMs = contentLag.reduce(0, +) / Double(contentLag.count)
        contentLag.removeAll(keepingCapacity: true)
    }

    var avgContentLatencyMs: Double { lock.lock(); defer { lock.unlock() }; return _avgContentLatencyMs }

    var currentLatency: String { lock.lock(); defer { lock.unlock() }; return latencySummary }
    var avgGPUMs: Double { lock.lock(); defer { lock.unlock() }; return _avgGPUMs }
    var avgTotalMs: Double { lock.lock(); defer { lock.unlock() }; return _avgTotalMs }
    var avgLatencyMs: Double { lock.lock(); defer { lock.unlock() }; return _avgLatencyMs }
    var p95LatencyMs: Double { lock.lock(); defer { lock.unlock() }; return _p95LatencyMs }
}

/// Smooth frame pacer using steady nanosecond media timestamps.
struct FramePacer<Frame> {
    static var capacity: Int { 3 }
    static var gain: Double { 0.05 }
    static var stall: Double { 0.25 }

    private var queue: [(frame: Frame, due: Double)] = []
    private var lastPtsNs: Int64?
    private var lastArrival = -Double.infinity
    private var media = 0.0
    private var offset: Double?
    private var synced = 0
    private var mediaSteps: [Double] = []
    private var lastTick: Double?
    private var tickSteps: [Double] = []
    private var lastRelease = -Double.infinity
    private(set) var interval = 0.0
    private(set) var refresh = 0.0
    private(set) var dropped = 0

    mutating func enqueue(_ frame: Frame, ptsNs: Int64, at now: Double) {
        let step = lastPtsNs.map { Double(ptsNs - $0) / 1_000_000_000.0 }
        let stalled = now - lastArrival > Self.stall
        lastPtsNs = ptsNs; lastArrival = now

        if let step, step > 0, step < Self.stall {
            media += step
            mediaSteps.append(step)
            if mediaSteps.count > 15 { mediaSteps.removeFirst() }
            interval = mediaSteps.sorted()[mediaSteps.count / 2]
        } else {
            offset = nil
            if step != nil { mediaSteps.removeAll(); interval = 0 }
        }

        let raw = now - media
        if !stalled, let o = offset, abs(raw - o) <= 2 * max(interval, 0.016) {
            synced += 1
            offset = o + (raw - o) * max(Self.gain, 1 / Double(synced))
        } else {
            offset = raw; synced = 1
        }
        queue.append((frame, media + (offset ?? raw) + interval / 2))
        if queue.count > Self.capacity { queue.removeFirst(); dropped += 1 }
    }

    mutating func dequeue(at now: Double) -> Frame? {
        if let last = lastTick, now > last {
            tickSteps.append(now - last)
            if tickSteps.count > 9 { tickSteps.removeFirst() }
            refresh = tickSteps.sorted()[tickSteps.count / 2]
        }
        lastTick = now
        guard let head = queue.first else { return nil }
        let onCadence = now - lastRelease >= interval - refresh / 2
        guard head.due <= now + (onCadence ? min(refresh / 2, interval / 4) : 0) else { return nil }
        while queue.count > 1, queue[1].due <= now { queue.removeFirst(); dropped += 1 }
        lastRelease = now
        return queue.removeFirst().frame
    }

    mutating func reset() { self = FramePacer() }
}

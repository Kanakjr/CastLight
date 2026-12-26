import Foundation

/// Per-frame timeline of the last ~2 minutes: when each frame reached the renderer, whether it was generated, when it
/// was drawn and when it actually appeared on screen, or that it was overwritten before being drawn. Written to
/// `frames.csv` in the session folder when the viewer closes, to diagnose pacing problems the averages hide.
final class FrameTrace: @unchecked Sendable {
    struct Record {
        var id: Int = -1
        var generated = false
        var ptsNs: Int64 = 0
        var sourceAt: CFTimeInterval = 0
        var enqueuedAt: CFTimeInterval = 0
        var drawnAt: CFTimeInterval = 0
        var presentedAt: CFTimeInterval = 0
        var committedAt: CFTimeInterval = 0
        var gpuStart: CFTimeInterval = 0
        var gpuEnd: CFTimeInterval = 0
        var inFlight = 0
        var dueAt: CFTimeInterval = 0
        var dropped = false
    }

    static let capacity = 8192
    private var records = [Record](repeating: Record(), count: capacity)
    private var nextID = 0
    private let lock = NSLock()

    /// Registers a frame arriving at the renderer and returns its trace id.
    func arrived(generated: Bool, ptsNs: Int64, sourceAt: CFTimeInterval, at t: CFTimeInterval) -> Int {
        lock.lock(); defer { lock.unlock() }
        let id = nextID
        nextID += 1
        records[id % Self.capacity] = Record(id: id, generated: generated, ptsNs: ptsNs, sourceAt: sourceAt, enqueuedAt: t)
        return id
    }

    func dropped(_ id: Int) { update(id) { $0.dropped = true } }
    func drawn(_ id: Int, at t: CFTimeInterval) { update(id) { $0.drawnAt = t } }
    func presented(_ id: Int, at t: CFTimeInterval) { update(id) { $0.presentedAt = t } }
    func committed(_ id: Int, at t: CFTimeInterval) { update(id) { $0.committedAt = t } }
    /// Presents waiting for the display once this frame's present started (itself included).
    func inFlight(_ id: Int, _ count: Int) { update(id) { $0.inFlight = count } }
    /// When the frame was asked to appear (exact presentation only).
    func due(_ id: Int, at t: CFTimeInterval) { update(id) { $0.dueAt = t } }
    func gpu(_ id: Int, start: CFTimeInterval, end: CFTimeInterval) { update(id) { $0.gpuStart = start; $0.gpuEnd = end } }

    private func update(_ id: Int, _ body: (inout Record) -> Void) {
        guard id >= 0 else { return }
        lock.lock(); defer { lock.unlock() }
        let i = id % Self.capacity
        guard records[i].id == id else { return }
        body(&records[i])
    }

    func snapshot() -> [Record] {
        lock.lock(); defer { lock.unlock() }
        return records.filter { $0.id >= 0 }.sorted { $0.id < $1.id }
    }

    /// CSV with times in milliseconds relative to the first recorded frame.
    func csv() -> String {
        let rows = snapshot()
        guard let t0 = rows.first?.enqueuedAt else { return "" }
        func ms(_ t: CFTimeInterval) -> String { t > 0 ? String(format: "%.3f", (t - t0) * 1000) : "" }
        var out = "id,kind,pts_ms,source_ms,enqueued_ms,drawn_ms,presented_ms,dropped,committed_ms,gpu_start_ms,gpu_end_ms,in_flight,due_ms\n"
        for r in rows {
            out += "\(r.id),\(r.generated ? "gen" : "real"),\(String(format: "%.3f", Double(r.ptsNs) / 1e6)),"
                + "\(ms(r.sourceAt)),\(ms(r.enqueuedAt)),\(ms(r.drawnAt)),\(ms(r.presentedAt)),\(r.dropped ? 1 : 0),"
                + "\(ms(r.committedAt)),\(ms(r.gpuStart)),\(ms(r.gpuEnd)),\(r.inFlight > 0 ? String(r.inFlight) : ""),\(ms(r.dueAt))\n"
        }
        return out
    }

    func write(to url: URL) {
        let text = csv()
        guard !text.isEmpty else { return }
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}

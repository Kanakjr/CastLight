import Foundation
import Testing
@testable import CastLight

struct FrameTraceTests {
    @Test func recordsArrivalDrawPresentAndDrops() {
        let trace = FrameTrace()
        let a = trace.arrived(generated: false, ptsNs: 0, sourceAt: 1.000, at: 1.001)
        let b = trace.arrived(generated: true, ptsNs: 8_333_333, sourceAt: 1.000, at: 1.009)
        let c = trace.arrived(generated: false, ptsNs: 16_666_667, sourceAt: 1.017, at: 1.018)
        trace.drawn(a, at: 1.002); trace.presented(a, at: 1.010)
        trace.dropped(b)
        trace.drawn(c, at: 1.019); trace.presented(c, at: 1.027)

        let rows = trace.snapshot()
        #expect(rows.map(\.id) == [a, b, c])
        #expect(rows[1].dropped && rows[1].generated && rows[1].presentedAt == 0)
        let lines = trace.csv().split(separator: "\n")
        #expect(lines.first == "id,kind,pts_ms,source_ms,enqueued_ms,drawn_ms,presented_ms,dropped,committed_ms,gpu_start_ms,gpu_end_ms,in_flight,due_ms")
        #expect(lines[1] == "0,real,0.000,-1.000,0.000,1.000,9.000,0,,,,,")
        #expect(lines[2] == "1,gen,8.333,-1.000,8.000,,,1,,,,,")
    }

    @Test func keepsOnlyTheLastCapacityFrames() {
        let trace = FrameTrace()
        for i in 0..<(FrameTrace.capacity + 10) {
            _ = trace.arrived(generated: false, ptsNs: Int64(i), sourceAt: 0, at: Double(i))
        }
        let rows = trace.snapshot()
        #expect(rows.count == FrameTrace.capacity)
        #expect(rows.first?.id == 10)
        trace.presented(3, at: 99) // overwritten slot: ignored, no crash
    }
}

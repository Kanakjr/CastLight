import QuartzCore

/// How many presents the arrival-driven renderer lets wait for the display at once.
///
/// With a limit of one, a single present that takes two refreshes (the window server composited it instead of
/// flipping it straight to the display) holds the gate for two refreshes. The next frame is then drawn right after
/// that present lands, misses the following refresh the same way, and output locks at half the refresh rate: clip
/// playback sat at 30 fps on a 60 Hz display, with every present exactly 33.4 ms apart. Allowing two in flight lets
/// the next frame start while a slow present is still queued, so a slow present costs latency but not frames.
/// A present that never reports back is forgotten after `timeout`.
struct PresentGate {
    let limit: Int
    let timeout: CFTimeInterval
    private var started: [Int: CFTimeInterval] = [:]
    private var nextToken = 0

    init(limit: Int = 2, timeout: CFTimeInterval = 0.05) {
        self.limit = limit
        self.timeout = timeout
    }

    /// Presents still waiting for the display.
    var inFlight: Int { started.count }

    /// Whether another present may start now. Presents older than `timeout` are dropped first.
    mutating func canBegin(at now: CFTimeInterval) -> Bool {
        started = started.filter { now - $0.value < timeout }
        return started.count < limit
    }

    /// Records a present that has started; pass the token to `end` when it lands or is abandoned.
    mutating func begin(at now: CFTimeInterval) -> Int {
        let token = nextToken
        nextToken += 1
        started[token] = now
        return token
    }

    mutating func end(_ token: Int) {
        started[token] = nil
    }

    mutating func reset() {
        started.removeAll()
    }
}

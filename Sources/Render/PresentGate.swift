import QuartzCore

/// How many presents the arrival-driven renderer lets wait for the display at once: one, or two when that helps.
///
/// With one, a present that takes two refreshes (the window server composited it instead of flipping it straight to
/// the display) holds the gate for two refreshes. The next frame is then drawn right after that present lands, misses
/// the following refresh the same way, and output locks at half the refresh rate: clip playback sat at 30 fps on a
/// 60 Hz display, every present exactly 33.4 ms apart. Two waiting presents fix that, but on live capture without
/// frame gen they also queue each frame behind the previous one in the display queue, which cost about 4 ms of
/// latency (median 26 → 30 ms). So two are allowed only when they buy something:
/// - while generated frames are flowing (frame gen paces output; drops fell from 2.1/s to 0.1/s),
/// - for file playback (`deepQueue`), which presents through the compositor,
/// - once output is seen locked at half rate: `lockDropCount` frames replaced while waiting within one second.
/// A present that never reports back is forgotten after `timeout`.
struct PresentGate {
    let timeout: CFTimeInterval
    /// Always allow two (file playback).
    var deepQueue = false
    private(set) var lockDetected = false
    private var started: [Int: CFTimeInterval] = [:]
    private var nextToken = 0
    private var lastGeneratedAt = -CFTimeInterval.infinity
    private var dropTimes: [CFTimeInterval] = []

    static let generatedHold: CFTimeInterval = 1.0
    static let lockDropCount = 12

    init(timeout: CFTimeInterval = 0.05, deepQueue: Bool = false) {
        self.timeout = timeout
        self.deepQueue = deepQueue
    }

    /// Presents still waiting for the display.
    var inFlight: Int { started.count }

    func limit(at now: CFTimeInterval) -> Int {
        deepQueue || lockDetected || now - lastGeneratedAt < Self.generatedHold ? 2 : 1
    }

    /// Notes a frame handed to the renderer.
    mutating func arrived(generated: Bool, at now: CFTimeInterval) {
        if generated { lastGeneratedAt = now }
    }

    /// Notes a waiting frame replaced by a newer one before it could be drawn. Returns true when this drop is the one
    /// that reveals the half-rate lock (log it once).
    mutating func droppedWaiting(at now: CFTimeInterval) -> Bool {
        guard !lockDetected, limit(at: now) == 1 else { return false }
        dropTimes.append(now)
        dropTimes.removeAll { now - $0 > 1.0 }
        if dropTimes.count >= Self.lockDropCount {
            lockDetected = true
            dropTimes.removeAll()
            return true
        }
        return false
    }

    /// Forgets a detected lock, e.g. when the drawable changes size and presentation may take a different path.
    mutating func resetLockDetection() {
        lockDetected = false
        dropTimes.removeAll()
    }

    /// Whether another present may start now. Presents older than `timeout` are dropped first.
    mutating func canBegin(at now: CFTimeInterval) -> Bool {
        started = started.filter { now - $0.value < timeout }
        return started.count < limit(at: now)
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
}

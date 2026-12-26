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
/// - once output is seen locked at half rate: for `lockSeconds` seconds in a row, frames arrived at least 40 times a
///   second but only 25–60% of presents reached the screen. A hidden window (nothing reaches the screen) or a
///   fullscreen animation (a second or two of drops) does not look like that; counting drops alone mistook a
///   fullscreen transition for the lock.
/// A present that never reports back is forgotten after `timeout`.
struct PresentGate {
    let timeout: CFTimeInterval
    /// Always allow two (file playback).
    var deepQueue = false
    /// Presents are given a time to appear, so one is normally still waiting when the next frame comes. With room for
    /// one only, each frame was drawn late, and that made the next one later still: 27 of 480 dropped on an iPad.
    var timedPresents = false
    private(set) var lockDetected = false
    private var started: [Int: CFTimeInterval] = [:]
    private var nextToken = 0
    private var lastGeneratedAt = -CFTimeInterval.infinity
    private var windowStart: CFTimeInterval?
    private var windowArrivals = 0
    private var windowLanded = 0
    private var halfRateSeconds = 0

    static let generatedHold: CFTimeInterval = 1.0
    static let lockSeconds = 3

    init(timeout: CFTimeInterval = 0.05, deepQueue: Bool = false) {
        self.timeout = timeout
        self.deepQueue = deepQueue
    }

    /// Presents still waiting for the display.
    var inFlight: Int { started.count }

    /// Whether frame generation is adding frames.
    func isGenerating(at now: CFTimeInterval) -> Bool { now - lastGeneratedAt < Self.generatedHold }

    func limit(at now: CFTimeInterval) -> Int {
        deepQueue || timedPresents || lockDetected || isGenerating(at: now) ? 2 : 1
    }

    /// Notes a frame handed to the renderer. Returns true when this call detects the half-rate lock (log it once).
    mutating func arrived(generated: Bool, at now: CFTimeInterval) -> Bool {
        if generated { lastGeneratedAt = now }
        let found = closeWindow(at: now)
        windowArrivals += 1
        return found
    }

    /// Notes a present that reached the screen. A hidden window reports presented time 0; don't call this for those.
    /// Returns true when this call detects the half-rate lock.
    mutating func landed(at now: CFTimeInterval) -> Bool {
        let found = closeWindow(at: now)
        windowLanded += 1
        return found
    }

    /// Judges each one-second window of arrivals and landed presents.
    private mutating func closeWindow(at now: CFTimeInterval) -> Bool {
        guard let start = windowStart else { windowStart = now; return false }
        let elapsed = now - start
        guard elapsed >= 1 else { return false }
        let halfRate = elapsed < 2 && windowArrivals >= 40
            && windowLanded * 4 >= windowArrivals && windowLanded * 5 <= windowArrivals * 3
        halfRateSeconds = halfRate && limit(at: now) == 1 ? halfRateSeconds + 1 : 0
        windowStart = now
        windowArrivals = 0
        windowLanded = 0
        guard !lockDetected, halfRateSeconds >= Self.lockSeconds else { return false }
        lockDetected = true
        return true
    }

    /// Forgets a detected lock, e.g. when the drawable changes size and presentation may take a different path.
    mutating func resetLockDetection() {
        lockDetected = false
        halfRateSeconds = 0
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

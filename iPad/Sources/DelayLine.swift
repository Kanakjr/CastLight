import Foundation
import os.lock

/// Stereo delay line between a sound source and the speakers.
///
/// Playback reads a fixed distance behind the newest sample. When that distance has to change (the lip-sync delay moved,
/// or the source's clock drifted) the read position jumps with a short crossfade, so there's no click, and the sound is
/// otherwise passed through bit for bit.
///
/// A clip's sound arrives in large pieces ahead of time, so its position is worked out from the clock instead: `push` says
/// when a piece is due, and `pull` what time it is.
///
/// `slack` is how far playback may wander before it's corrected.
final class DelayLine: @unchecked Sendable {
    static let fadeFrames = 256
    static let sampleRate = 48_000.0
    private let capacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private var written = 0
    private var readAt: Int?
    /// The sample that's due at a given time (clips only).
    private var due: (sample: Int, at: Double)?
    private var delayFrames = 0
    private var slack = 96
    private(set) var jumps = 0
    private var lock = os_unfair_lock_s()

    init(capacityFrames: Int = 48_000) {
        capacity = capacityFrames
        samples = .allocate(capacity: capacityFrames * 2)
        samples.initialize(repeating: 0, count: capacityFrames * 2)
    }

    deinit { samples.deallocate() }

    func configure(delayFrames: Int, slack: Int) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        self.delayFrames = max(0, min(capacity / 2, delayFrames))
        self.slack = max(1, slack)
    }

    func reset() {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        samples.update(repeating: 0, count: capacity * 2)
        written = 0
        readAt = nil
        due = nil
    }

    /// How far playback is behind the newest sample.
    var bufferedFrames: Int {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return readAt.map { max(0, written - $0) } ?? 0
    }

    func push(_ input: UnsafePointer<Float>, frames: Int, dueAt: Double? = nil) {
        guard frames > 0, frames <= capacity else { return }
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        if let dueAt { due = (written, dueAt) }
        let at = written % capacity
        let head = min(frames, capacity - at)
        (samples + at * 2).update(from: input, count: head * 2)
        if frames > head { samples.update(from: input + head * 2, count: (frames - head) * 2) }
        written += frames
    }

    func pull(into out: UnsafeMutablePointer<Float>, frames: Int, gain: Float, now: Double = 0) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        let wanted: Int
        if let due {
            wanted = due.sample + Int((now - due.at) * Self.sampleRate) - delayFrames
        } else {
            wanted = written - delayFrames - frames
        }
        guard let current = readAt else {
            // Wait until the whole delay is filled, so playback starts at the right distance.
            guard wanted >= 0 else {
                out.update(repeating: 0, count: frames * 2)
                return
            }
            copy(from: wanted, into: out, frames: frames, gain: gain)
            fade(out, frames: min(frames, Self.fadeFrames))
            readAt = wanted + frames
            return
        }
        guard abs(current - wanted) > slack, wanted >= 0 else {
            copy(from: current, into: out, frames: frames, gain: gain)
            readAt = current + frames
            return
        }
        jumps += 1
        copy(from: wanted, into: out, frames: frames, gain: gain)
        let n = min(frames, Self.fadeFrames)
        for i in 0..<n {
            let t = Float(i) / Float(n)
            out[i * 2] = out[i * 2] * t + sample(current + i, 0) * gain * (1 - t)
            out[i * 2 + 1] = out[i * 2 + 1] * t + sample(current + i, 1) * gain * (1 - t)
        }
        readAt = wanted + frames
    }

    private func sample(_ frame: Int, _ channel: Int) -> Float {
        guard frame >= 0, frame < written, frame >= written - capacity else { return 0 }
        return samples[(frame % capacity) * 2 + channel]
    }

    private func copy(from start: Int, into out: UnsafeMutablePointer<Float>, frames: Int, gain: Float) {
        for i in 0..<frames {
            out[i * 2] = sample(start + i, 0) * gain
            out[i * 2 + 1] = sample(start + i, 1) * gain
        }
    }

    private func fade(_ out: UnsafeMutablePointer<Float>, frames: Int) {
        for i in 0..<frames {
            let t = Float(i) / Float(frames)
            out[i * 2] *= t
            out[i * 2 + 1] *= t
        }
    }
}

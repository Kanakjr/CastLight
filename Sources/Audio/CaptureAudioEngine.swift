import Foundation
import AudioToolbox
import os.lock

/// Lock-free / ultra-low-lock stereo 48 kHz ring buffer with configurable lip-sync delay.
final class AudioRingBuffer: @unchecked Sendable {
    let capacityFrames: Int
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var availableFrames = 0
    private var lock = os_unfair_lock_s()

    /// Desired fill depth in frames before starting/maintaining playback (`delayMs` + small jitter margin).
    private var targetFillFrames: Int = 48 * 16

    init(capacitySeconds: Double = 1.0, sampleRate: Double = 48_000) {
        self.capacityFrames = max(4800, Int(capacitySeconds * sampleRate))
        self.storage = [Float](repeating: 0, count: self.capacityFrames * 2)
    }

    func setTargetDelayMs(_ ms: Double) {
        let clamped = max(0, min(300, ms))
        let cushion = clamped < 1 ? 8.0 : 12.0
        let target = Int(((clamped + cushion) * 48.0).rounded())
        os_unfair_lock_lock(&lock)
        targetFillFrames = min(capacityFrames - 1024, target)
        os_unfair_lock_unlock(&lock)
    }

    var currentBufferedMs: Double {
        os_unfair_lock_lock(&lock)
        let f = availableFrames
        os_unfair_lock_unlock(&lock)
        return Double(f) / 48.0
    }

    func reset() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        availableFrames = 0
        os_unfair_lock_unlock(&lock)
    }

    func push(interleavedStereo samples: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        // If buffer grows well beyond the target delay (e.g. USB clock drift or stall), trim oldest frames cleanly.
        let maxAllowed = min(capacityFrames - 512, targetFillFrames + 48 * 24)
        if availableFrames + frameCount > maxAllowed {
            let drop = (availableFrames + frameCount) - targetFillFrames
            let actualDrop = min(availableFrames, max(0, drop))
            readIndex = (readIndex + actualDrop) % capacityFrames
            availableFrames -= actualDrop
        }

        let toWrite = min(frameCount, capacityFrames - availableFrames)
        let firstPart = min(toWrite, capacityFrames - writeIndex)
        if firstPart > 0 {
            storage.withUnsafeMutableBufferPointer { dst in
                let d = dst.baseAddress! + writeIndex * 2
                d.update(from: samples, count: firstPart * 2)
            }
        }
        let secondPart = toWrite - firstPart
        if secondPart > 0 {
            storage.withUnsafeMutableBufferPointer { dst in
                let d = dst.baseAddress!
                d.update(from: samples + firstPart * 2, count: secondPart * 2)
            }
        }
        writeIndex = (writeIndex + toWrite) % capacityFrames
        availableFrames += toWrite
    }

    /// Reads `frameCount` frames into `out` (scaled by `gain`), padding any shortfall with silence.
    func pop(into out: UnsafeMutablePointer<Float>, frameCount: Int, gain: Float) -> Bool {
        os_unfair_lock_lock(&lock)
        // Wait until we've accumulated enough frames to absorb target lip-sync delay without underrun.
        if availableFrames < min(frameCount, targetFillFrames) && availableFrames < targetFillFrames {
            // If we have fewer than frameCount frames, output silence so lip-sync cushion builds cleanly.
            if availableFrames < frameCount {
                os_unfair_lock_unlock(&lock)
                memset(out, 0, frameCount * 2 * MemoryLayout<Float>.size)
                return false
            }
        }

        let toRead = min(frameCount, availableFrames)
        let firstPart = min(toRead, capacityFrames - readIndex)
        if firstPart > 0 {
            storage.withUnsafeBufferPointer { src in
                let s = src.baseAddress! + readIndex * 2
                for i in 0..<(firstPart * 2) { out[i] = s[i] * gain }
            }
        }
        let secondPart = toRead - firstPart
        if secondPart > 0 {
            storage.withUnsafeBufferPointer { src in
                let s = src.baseAddress!
                let offset = firstPart * 2
                for i in 0..<(secondPart * 2) { out[offset + i] = s[i] * gain }
            }
        }
        readIndex = (readIndex + toRead) % capacityFrames
        availableFrames -= toRead
        os_unfair_lock_unlock(&lock)

        if toRead < frameCount {
            memset(out + toRead * 2, 0, (frameCount - toRead) * 2 * MemoryLayout<Float>.size)
            return false
        }
        return true
    }
}

/// Plays captured 48 kHz stereo audio through macOS `kAudioUnitSubType_DefaultOutput`
/// (automatically follows AirPods / external speakers mid-stream) with live volume, mute, and lip-sync delay.
final class CaptureAudioEngine: @unchecked Sendable {
    static let sampleRate: Double = 48_000
    let ring = AudioRingBuffer(capacitySeconds: 1.0, sampleRate: sampleRate)

    private var unit: AudioUnit?
    private var playing = false
    private var lock = os_unfair_lock_s()
    private var _enabled = true
    private var _muted = false
    private var _volume: Float = 1.0

    var enabled: Bool {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _enabled }
        set { os_unfair_lock_lock(&lock); _enabled = newValue; os_unfair_lock_unlock(&lock) }
    }

    var muted: Bool {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _muted }
        set { os_unfair_lock_lock(&lock); _muted = newValue; os_unfair_lock_unlock(&lock) }
    }

    var volume: Float {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _volume }
        set { os_unfair_lock_lock(&lock); _volume = max(0, min(2, newValue)); os_unfair_lock_unlock(&lock) }
    }

    func setDelayMs(_ ms: Double) {
        ring.setTargetDelayMs(ms)
    }

    var bufferedMs: Double { ring.currentBufferedMs }

    func start() {
        guard unit == nil else {
            if let u = unit, !playing {
                playing = AudioOutputUnitStart(u) == noErr
            }
            return
        }
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            log("Audio", "DefaultOutput AudioComponent not found")
            return
        }
        var u: AudioUnit?
        guard AudioComponentInstanceNew(comp, &u) == noErr, let u else {
            log("Audio", "Failed to create AudioUnit")
            return
        }
        let bytesPerFrame = UInt32(2 * MemoryLayout<Float>.size)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var cb = AURenderCallbackStruct(
            inputProc: captureAudioRenderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var st = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        if st == noErr {
            st = AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }
        if st == noErr { st = AudioUnitInitialize(u) }
        guard st == noErr else {
            log("Audio", "AudioUnit setup failed: \(st)")
            AudioComponentInstanceDispose(u)
            return
        }
        unit = u
        playing = AudioOutputUnitStart(u) == noErr
        log("Audio", "DefaultOutput started (48 kHz Float32 stereo, AirPods/route auto-follow)")
    }

    func stop() {
        if let u = unit {
            if playing { AudioOutputUnitStop(u) }
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
            unit = nil
        }
        playing = false
        ring.reset()
    }

    func enqueue(samples: UnsafePointer<Float>, frameCount: Int, sampleRate: Double) {
        guard enabled else { return }
        // Fast path: 48 kHz stereo directly into ring buffer.
        if abs(sampleRate - Self.sampleRate) < 1.0 {
            ring.push(interleavedStereo: samples, frameCount: frameCount)
            return
        }
        // Simple linear resampler fallback if an unusual source sends 44.1 kHz.
        let ratio = sampleRate / Self.sampleRate
        let outFrames = max(1, Int((Double(frameCount) / ratio).rounded()))
        var temp = [Float](repeating: 0, count: outFrames * 2)
        for i in 0..<outFrames {
            let pos = Double(i) * ratio
            let idx = min(frameCount - 1, Int(pos))
            let next = min(frameCount - 1, idx + 1)
            let frac = Float(pos - Double(idx))
            temp[i * 2] = samples[idx * 2] * (1 - frac) + samples[next * 2] * frac
            temp[i * 2 + 1] = samples[idx * 2 + 1] * (1 - frac) + samples[next * 2 + 1] * frac
        }
        temp.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress { ring.push(interleavedStereo: base, frameCount: outFrames) }
        }
    }

    fileprivate func render(frames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>?, flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>) {
        guard let ioData else { return }
        let list = UnsafeMutableAudioBufferListPointer(ioData)
        guard let buf = list.first?.mData else { return }
        let out = buf.assumingMemoryBound(to: Float.self)
        let count = Int(frames)

        os_unfair_lock_lock(&lock)
        let active = _enabled && !_muted
        let g = active ? _volume : 0
        os_unfair_lock_unlock(&lock)

        if g <= 0.0001 {
            memset(out, 0, count * 2 * MemoryLayout<Float>.size)
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
            return
        }
        if !ring.pop(into: out, frameCount: count, gain: g) {
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
        }
    }
}

private func captureAudioRenderCallback(
    _ refCon: UnsafeMutableRawPointer,
    _ ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ inTimeStamp: UnsafePointer<AudioTimeStamp>,
    _ inBusNumber: UInt32,
    _ inNumberFrames: UInt32,
    _ ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let engine = Unmanaged<CaptureAudioEngine>.fromOpaque(refCon).takeUnretainedValue()
    engine.render(frames: inNumberFrames, ioData: ioData, flags: ioActionFlags)
    return noErr
}

import Foundation
import CoreAudio

/// Automatic lip-sync: delays captured audio so it leaves the speakers when the matching video frame is on screen.
///
/// Video reaches the screen `videoLatencyMs` after it arrives (measured on real, not generated, frames: 20 ms with frame
/// generation off, ~40–50 ms with it on). Audio reaches the ears after the ring buffer (`delay` + cushion) plus the
/// output device's own latency. Without compensation audio runs ahead of the picture by the difference.
enum LipSync {
    /// `AudioRingBuffer` keeps `delay + 12 ms` buffered (`+ 8 ms` when the delay is ~0).
    static let ringCushionMs = 12.0
    /// Ignore changes smaller than this: each change briefly pads or trims the audio stream.
    static let hysteresisMs = 4.0

    static func autoDelayMs(videoLatencyMs: Double, outputLatencyMs: Double, trimMs: Double) -> Double {
        guard videoLatencyMs > 0 else { return max(0, trimMs) }
        return max(0, min(300, videoLatencyMs - outputLatencyMs - ringCushionMs + trimMs))
    }

    struct OutputDevice: Sendable {
        let name: String
        let latencyMs: Double
        let isBluetooth: Bool
    }

    /// Presentation latency of the current default output device (device + stream latency, safety offset and IO
    /// buffer), as reported by Core Audio.
    static func defaultOutputDevice() -> OutputDevice? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else { return nil }

        func u32(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, object: AudioObjectID? = nil) -> UInt32 {
            var value: UInt32 = 0
            var sz = UInt32(MemoryLayout<UInt32>.size)
            var a = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            return AudioObjectGetPropertyData(object ?? deviceID, &a, 0, nil, &sz, &value) == noErr ? value : 0
        }
        var rate: Float64 = 48_000
        var rsz = UInt32(MemoryLayout<Float64>.size)
        var ra = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                            mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(deviceID, &ra, 0, nil, &rsz, &rate)

        var streamLatency: UInt32 = 0
        var ssz: UInt32 = 0
        var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
                                            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyDataSize(deviceID, &sa, 0, nil, &ssz) == noErr, ssz >= UInt32(MemoryLayout<AudioStreamID>.size) {
            var streams = [AudioStreamID](repeating: 0, count: Int(ssz) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(deviceID, &sa, 0, nil, &ssz, &streams) == noErr, let first = streams.first {
                streamLatency = u32(kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, object: first)
            }
        }
        let frames = Double(u32(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput))
            + Double(u32(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput))
            + Double(u32(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal))
            + Double(streamLatency)
        let transport = u32(kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal)

        var name: CFString = "" as CFString
        var nsz = UInt32(MemoryLayout<CFString>.size)
        var na = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                            mElement: kAudioObjectPropertyElementMain)
        _ = withUnsafeMutablePointer(to: &name) { AudioObjectGetPropertyData(deviceID, &na, 0, nil, &nsz, $0) }

        return OutputDevice(
            name: name as String,
            latencyMs: rate > 0 ? frames / rate * 1000 : 0,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        )
    }
}

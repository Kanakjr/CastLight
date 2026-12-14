import Foundation
import CoreVideo
import CoreMedia
import QuartzCore

/// A single video frame delivered by any input source (UVC capture card, simulator, or video file).
struct CapturedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    /// Presentation time in nanoseconds on the source's steady media clock.
    let ptsNs: Int64
    /// Wall-clock arrival time (`CACurrentMediaTime()`).
    let arrivedAt: CFTimeInterval
    /// Nominal capture cadence in fps (e.g. 60.0 or 30.0).
    let nominalFPS: Double
    /// Human-readable input label for diagnostics.
    let sourceLabel: String
}

enum CaptureSourceState: Equatable {
    case idle
    case requestingPermissions
    case starting(String)
    case running(width: Int, height: Int, fps: Double, format: String)
    case failed(String)
    case stopped
}

protocol CaptureSource: AnyObject {
    var onVideoFrame: ((CapturedFrame) -> Void)? { get set }
    /// Interleaved Float32 PCM. `ptsNs` is the presentation time of the first sample on the SAME media clock as
    /// `CapturedFrame.ptsNs`, so recordings and A/V sync can line audio up against video exactly.
    var onAudioPCM: ((_ data: UnsafePointer<Float>, _ frames: Int, _ sampleRate: Double, _ channels: Int, _ ptsNs: Int64) -> Void)? { get set }
    var onStateChange: ((CaptureSourceState) -> Void)? { get set }
    func start()
    func stop()
}

func fourCCString(_ code: OSType) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xff),
        UInt8((code >> 16) & 0xff),
        UInt8((code >> 8) & 0xff),
        UInt8(code & 0xff)
    ]
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }), let s = String(bytes: bytes, encoding: .ascii) {
        return s
    }
    return String(format: "0x%08x", code)
}

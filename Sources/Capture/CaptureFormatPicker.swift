import AVFoundation
import CoreMedia

/// Picks the capture mode closest to what was asked for (size first, then colour format and frame rate).
enum CaptureFormatPicker {
    struct ChosenFormat {
        let format: AVCaptureDevice.Format
        let fps: Double
        let frameDuration: CMTime
    }

    static func pickFormat(device: AVCaptureDevice, width: Int, height: Int, fps: Double, pref: PixelFormatPreference) -> ChosenFormat? {
        let wantSubTypes: [OSType] = {
            switch pref {
            case .autoBestChroma, .yuv422:
                return [kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            case .yuv420:
                return [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_422YpCbCr8_yuvs]
            }
        }()

        var bestScore = -Double.infinity
        var best: ChosenFormat?

        for fmt in device.formats {
            let desc = fmt.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            let subRank = wantSubTypes.firstIndex(of: sub).map { Double(wantSubTypes.count - $0) * 100.0 } ?? 0.0

            let resPenalty = abs(Double(Int(dims.width) - width)) + abs(Double(Int(dims.height) - height)) * 2.0
            let exactResBonus = (Int(dims.width) == width && Int(dims.height) == height) ? 5000.0 : 0.0

            for range in fmt.videoSupportedFrameRateRanges {
                let candidateFPS = min(max(fps, range.minFrameRate), range.maxFrameRate)
                let fpsPenalty = abs(candidateFPS - fps) * 40.0
                let score = exactResBonus + subRank - resPenalty - fpsPenalty + candidateFPS * 0.5
                if score > bestScore {
                    bestScore = score
                    // Use the exact supported duration from the range when near min/max bounds to avoid UVC driver rounding mismatches.
                    let dur: CMTime
                    if abs(candidateFPS - range.maxFrameRate) < 0.05 {
                        dur = range.minFrameDuration
                    } else if abs(candidateFPS - range.minFrameRate) < 0.05 {
                        dur = range.maxFrameDuration
                    } else {
                        dur = CMTimeClampToRange(
                            CMTime(value: 1, timescale: Int32(max(1, candidateFPS.rounded()))),
                            range: CMTimeRange(start: range.minFrameDuration, duration: CMTimeSubtract(range.maxFrameDuration, range.minFrameDuration))
                        )
                    }
                    best = ChosenFormat(format: fmt, fps: candidateFPS, frameDuration: dur)
                }
            }
        }
        return best
    }
}

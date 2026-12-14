import Foundation
import AVFoundation
import CoreVideo
import CoreMedia
import QuartzCore

/// Plays a local `.mp4` / `.mov` gameplay clip in a continuous loop through the exact same
/// CastLight render, upscaling, LUT, frame-generation, and audio pipeline.
final class VideoFileSource: CaptureSource, @unchecked Sendable {
    var onVideoFrame: ((CapturedFrame) -> Void)?
    var onAudioPCM: ((UnsafePointer<Float>, Int, Double, Int, Int64) -> Void)?
    var onStateChange: ((CaptureSourceState) -> Void)?

    private let url: URL
    private let queue = DispatchQueue(label: "app.castlight.videofile", qos: .userInteractive)
    private var reader: AVAssetReader?
    private var videoOutput: AVAssetReaderTrackOutput?
    private var audioOutput: AVAssetReaderTrackOutput?
    private var timer: DispatchSourceTimer?
    private var cancelled = false
    private var loopEpoch: CFTimeInterval = 0
    private var totalPtsOffsetNs: Int64 = 0
    private var lastLoopDurationNs: Int64 = 0
    private var nominalFPS: Double = 60
    private var videoDims: (Int, Int) = (1920, 1080)
    private var nextVideoSample: CMSampleBuffer?
    private var nextAudioSample: CMSampleBuffer?
    /// Decoder output format: `yuvs` (4:2:2, same as the live UVC card) for 4:2:2 sources such as ProRes 422 reference
    /// captures, `420v` for everything else (H.264/HEVC gameplay clips are 4:2:0 anyway).
    private(set) var outputPixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    /// ProRes 422 family (Proxy, LT, 422, HQ) and uncompressed 4:2:2 store full-width-half chroma: decode them to 4:2:2.
    static func preferredOutputFormat(codec: FourCharCode) -> OSType {
        let fourCC: [FourCharCode] = [
            kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422LT,
            kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_422YpCbCr8, kCMPixelFormat_422YpCbCr8_yuvs
        ]
        return fourCC.contains(codec) ? kCVPixelFormatType_422YpCbCr8_yuvs : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    static func formatLabel(_ f: OSType) -> String {
        f == kCVPixelFormatType_422YpCbCr8_yuvs ? "yuvs" : "420v"
    }

    init(url: URL) {
        self.url = url
    }

    func start() {
        cancelled = false
        onStateChange?(.starting("Loading \(url.lastPathComponent)…"))
        Task {
            do {
                try await setupAndLoop()
            } catch {
                if !cancelled {
                    onStateChange?(.failed("Couldn't open video: \(error.localizedDescription)"))
                }
            }
        }
    }

    func stop() {
        cancelled = true
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
            self?.reader?.cancelReading()
            self?.reader = nil
            self?.nextVideoSample = nil
            self?.nextAudioSample = nil
            self?.onStateChange?(.stopped)
        }
    }

    private func setupAndLoop() async throws {
        let asset = AVURLAsset(url: url)
        let vTracks = try await asset.loadTracks(withMediaType: .video)
        guard let vTrack = vTracks.first else {
            onStateChange?(.failed("Selected file has no video track."))
            return
        }
        let naturalSize = try await vTrack.load(.naturalSize)
        let rate = try await vTrack.load(.nominalFrameRate)
        let duration = try await asset.load(.duration)
        let aTracks = try await asset.loadTracks(withMediaType: .audio)
        let formats = try await vTrack.load(.formatDescriptions)
        if let codec = formats.first.map(CMFormatDescriptionGetMediaSubType) {
            outputPixelFormat = Self.preferredOutputFormat(codec: codec)
        }

        let fps = rate > 1 ? Double(rate) : 60.0
        nominalFPS = fps
        videoDims = (Int(abs(naturalSize.width)), Int(abs(naturalSize.height)))
        lastLoopDurationNs = max(16_666_667, Int64((CMTimeGetSeconds(duration) * 1_000_000_000.0).rounded()))

        try openReader(asset: asset, vTrack: vTrack, aTrack: aTracks.first)
        log("Capture", "Clip \(url.lastPathComponent): \(videoDims.0)×\(videoDims.1) @ \(String(format: "%.2f", fps)) fps, decoding to \(Self.formatLabel(outputPixelFormat))")
        onStateChange?(.running(width: videoDims.0, height: videoDims.1, fps: fps, format: "\(Self.formatLabel(outputPixelFormat)) (Clip)"))

        queue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            self.loopEpoch = CACurrentMediaTime()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            let stepNs = max(2_000_000, Int(1_000_000_000.0 / (fps * 2.0)))
            t.schedule(deadline: .now(), repeating: .nanoseconds(stepNs), leeway: .microseconds(400))
            t.setEventHandler { [weak self] in
                self?.pump(asset: asset, vTrack: vTrack, aTrack: aTracks.first)
            }
            self.timer = t
            t.resume()
        }
    }

    private func openReader(asset: AVAsset, vTrack: AVAssetTrack, aTrack: AVAssetTrack?) throws {
        reader?.cancelReading()
        let r = try AVAssetReader(asset: asset)
        let vSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: outputPixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        let vo = AVAssetReaderTrackOutput(track: vTrack, outputSettings: vSettings)
        vo.alwaysCopiesSampleData = false
        r.add(vo)

        var ao: AVAssetReaderTrackOutput?
        if let aTrack {
            let aSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false
            ]
            let out = AVAssetReaderTrackOutput(track: aTrack, outputSettings: aSettings)
            out.alwaysCopiesSampleData = false
            if r.canAdd(out) {
                r.add(out)
                ao = out
            }
        }
        guard r.startReading() else {
            throw r.error ?? NSError(domain: "VideoFileSource", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to start AVAssetReader"])
        }
        reader = r
        videoOutput = vo
        audioOutput = ao
        nextVideoSample = vo.copyNextSampleBuffer()
        nextAudioSample = ao?.copyNextSampleBuffer()
    }

    private func pump(asset: AVAsset, vTrack: AVAssetTrack, aTrack: AVAssetTrack?) {
        guard !cancelled else { return }
        let elapsed = CACurrentMediaTime() - loopEpoch

        while let sb = nextVideoSample {
            let ptsSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            if ptsSec > elapsed + 0.002 { break }
            if let pb = CMSampleBufferGetImageBuffer(sb) {
                let ptsNs = totalPtsOffsetNs + Int64((ptsSec * 1_000_000_000.0).rounded())
                onVideoFrame?(CapturedFrame(
                    pixelBuffer: pb,
                    ptsNs: ptsNs,
                    arrivedAt: CACurrentMediaTime(),
                    nominalFPS: nominalFPS,
                    sourceLabel: url.lastPathComponent
                ))
            }
            nextVideoSample = videoOutput?.copyNextSampleBuffer()
        }

        while let asb = nextAudioSample {
            let ptsSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(asb))
            if ptsSec > elapsed + 0.025 { break }
            emitFloatPCM(asb)
            nextAudioSample = audioOutput?.copyNextSampleBuffer()
        }

        if nextVideoSample == nil {
            totalPtsOffsetNs += lastLoopDurationNs
            loopEpoch = CACurrentMediaTime()
            try? openReader(asset: asset, vTrack: vTrack, aTrack: aTrack)
        }
    }

    private func emitFloatPCM(_ sb: CMSampleBuffer) {
        guard let onAudioPCM else { return }
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0, let block = CMSampleBufferGetDataBuffer(sb) else { return }
        var len = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == noErr,
              let ptr else { return }
        let floats = UnsafeRawPointer(ptr).assumingMemoryBound(to: Float.self)
        let ptsSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
        let ptsNs = totalPtsOffsetNs + Int64((ptsSec * 1_000_000_000.0).rounded())
        onAudioPCM(floats, frames, 48_000, 2, ptsNs)
    }
}

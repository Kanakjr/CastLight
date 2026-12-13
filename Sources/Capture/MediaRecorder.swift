import Foundation
import AVFoundation
import CoreVideo
import CoreImage
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Saves high-resolution PNG screenshots and hardware-accelerated HEVC/H.264/ProRes gameplay recordings.
final class MediaRecorder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.castlight.recorder", qos: .utility)
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var startPTS: CMTime?
    private var isRecording = false
    private var outputURL: URL?
    private var width = 0
    private var height = 0

    static var screenshotsDir: URL {
        let dir = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CastLight", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var recordingsDir: URL {
        let dir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CastLight", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func saveScreenshot(pixelBuffer: CVPixelBuffer) -> URL? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return saveCGImage(cg)
    }

    static func saveScreenshot(texture: MTLTexture) -> URL? {
        guard let ci = CIImage(mtlTexture: texture, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!]) else { return nil }
        let flipped = ci.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -ci.extent.height))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(flipped, from: flipped.extent) else { return nil }
        return saveCGImage(cg)
    }

    private static func saveCGImage(_ cg: CGImage) -> URL? {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let url = screenshotsDir.appendingPathComponent("CastLight_\(df.string(from: Date())).png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        log("Recorder", "Saved screenshot: \(url.path)")
        return url
    }

    func startRecording(width: Int, height: Int, codec: RecordingCodec, completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        queue.async {
            guard !self.isRecording else { return }
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let ext = codec == .proRes422 ? "mov" : "mp4"
            let url = Self.recordingsDir.appendingPathComponent("CastLight_\(df.string(from: Date())).\(ext)")
            do {
                let fileType: AVFileType = codec == .proRes422 ? .mov : .mp4
                let w = try AVAssetWriter(outputURL: url, fileType: fileType)

                let avCodec: AVVideoCodecType = {
                    switch codec {
                    case .hevc: .hevc
                    case .h264: .h264
                    case .proRes422: .proRes422
                    }
                }()
                var videoSettings: [String: Any] = [
                    AVVideoCodecKey: avCodec,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height
                ]
                if codec != .proRes422 {
                    videoSettings[AVVideoCompressionPropertiesKey] = [
                        AVVideoAverageBitRateKey: width * height > 2_200_000 ? 45_000_000 : 28_000_000,
                        AVVideoExpectedSourceFrameRateKey: 60
                    ]
                }
                let vi = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                vi.expectsMediaDataInRealTime = true
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: vi,
                    sourcePixelBufferAttributes: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        kCVPixelBufferWidthKey as String: width,
                        kCVPixelBufferHeightKey as String: height
                    ]
                )
                guard w.canAdd(vi) else {
                    throw NSError(domain: "MediaRecorder", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video writer input"])
                }
                w.add(vi)

                let audioSettings: [String: Any] = codec == .proRes422
                    ? [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 2,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false
                    ]
                    : [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 2,
                        AVEncoderBitRateKey: 256_000
                    ]
                let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                ai.expectsMediaDataInRealTime = true
                if w.canAdd(ai) { w.add(ai) }

                guard w.startWriting() else {
                    throw w.error ?? NSError(domain: "MediaRecorder", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to start writing"])
                }
                self.writer = w
                self.videoInput = vi
                self.adaptor = adaptor
                self.audioInput = ai
                self.width = width
                self.height = height
                self.startPTS = nil
                self.outputURL = url
                self.isRecording = true
                log("Recorder", "Recording started (\(width)x\(height), \(codec.rawValue)): \(url.path)")
                completion(.success(url))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func appendVideo(pixelBuffer: CVPixelBuffer, ptsSeconds: Double) {
        queue.async {
            guard self.isRecording, let w = self.writer, let vi = self.videoInput, let adaptor = self.adaptor else { return }
            let pts = CMTime(seconds: ptsSeconds, preferredTimescale: 90_000)
            if self.startPTS == nil {
                self.startPTS = pts
                w.startSession(atSourceTime: pts)
            }
            if vi.isReadyForMoreMediaData {
                adaptor.append(pixelBuffer, withPresentationTime: pts)
            }
        }
    }

    func appendAudio(interleavedStereo: [Float], sampleRate: Double, ptsSeconds: Double) {
        queue.async {
            guard self.isRecording, self.startPTS != nil, let ai = self.audioInput, ai.isReadyForMoreMediaData else { return }
            let frames = interleavedStereo.count / 2
            guard frames > 0 else { return }

            var asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8,
                mFramesPerPacket: 1,
                mBytesPerFrame: 8,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var fmt: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt) == noErr,
                  let fmt else { return }

            let byteCount = interleavedStereo.count * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &block) == noErr,
                  let block else { return }
            let copied = interleavedStereo.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
            }
            guard copied == noErr else { return }

            var sb: CMSampleBuffer?
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                presentationTimeStamp: CMTime(seconds: ptsSeconds, preferredTimescale: CMTimeScale(sampleRate)),
                decodeTimeStamp: .invalid
            )
            guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb) == noErr,
                  let sb else { return }
            ai.append(sb)
        }
    }

    func stopRecording(completion: @escaping @Sendable (URL?) -> Void) {
        queue.async {
            guard self.isRecording, let w = self.writer else {
                completion(nil)
                return
            }
            self.isRecording = false
            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            let url = self.outputURL
            w.finishWriting {
                log("Recorder", "Recording finished: \(url?.path ?? "-")")
                self.writer = nil
                self.videoInput = nil
                self.adaptor = nil
                self.audioInput = nil
                completion(url)
            }
        }
    }
}

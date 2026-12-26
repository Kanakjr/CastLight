import Foundation
import AVFoundation
import CoreVideo
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Integrity counters for a finished recording (also written next to the movie as a `.json` sidecar).
struct RecordingResult: Sendable {
    let url: URL
    let framesWritten: Int
    let droppedNotReady: Int
    let droppedNonMonotonic: Int
    let droppedSizeMismatch: Int
    let audioBuffersWritten: Int
    let durationSeconds: Double

    var droppedTotal: Int { droppedNotReady + droppedNonMonotonic + droppedSizeMismatch }
}

struct RecorderError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Saves high-resolution PNG screenshots and hardware-accelerated HEVC/H.264/ProRes gameplay recordings.
///
/// Recording invariants:
/// - Video and audio timestamps must come from the SAME media clock (`CapturedFrame.ptsNs` / `onAudioPCM` `ptsNs`).
/// - Every append result and the writer status are checked; the first failure is reported through `onFailure`
///   instead of silently producing an unplayable file.
/// - Movie fragments are flushed every 2 s, so even a failed or interrupted recording stays playable.
final class MediaRecorder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.castlight.recorder", qos: .userInitiated)
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var startPTS: CMTime?
    private var lastVideoPTS: CMTime?
    private var lastAudioPTS: CMTime?
    private var isRecording = false
    private var failure: String?
    private var outputURL: URL?
    private var width = 0
    private var height = 0
    private var codec: RecordingCodec = .hevc
    private var metadata: [String: String] = [:]
    private var startedAt = Date()

    private var framesWritten = 0
    private var droppedNotReady = 0
    private var droppedNonMonotonic = 0
    private var droppedSizeMismatch = 0
    private var audioBuffersWritten = 0

    /// Called once (on the recorder queue) when the writer fails mid-recording.
    var onFailure: (@Sendable (String) -> Void)?

    static var screenshotsDir: URL {
        #if os(iOS)
        // Documents is what the Files app shows under On My iPad → CastLight.
        let dir = URL.documentsDirectory.appendingPathComponent("Screenshots", isDirectory: true)
        #else
        let dir = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CastLight", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var recordingsDir: URL {
        #if os(iOS)
        let dir = URL.documentsDirectory.appendingPathComponent("Recordings", isDirectory: true)
        #else
        let dir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CastLight", isDirectory: true)
        #endif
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


    // MARK: Recording

    func startRecording(width: Int, height: Int, codec: RecordingCodec, directory: URL? = nil,
                        metadata: [String: String] = [:],
                        completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        queue.async {
            guard !self.isRecording else { return }
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let ext = codec.isProRes ? "mov" : "mp4"
            let dir = directory ?? Self.recordingsDir
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("CastLight_\(df.string(from: Date())).\(ext)")
            do {
                let fileType: AVFileType = codec.isProRes ? .mov : .mp4
                let w = try AVAssetWriter(outputURL: url, fileType: fileType)
                // Fragmented movie: a crash or writer failure still leaves everything up to the last fragment playable.
                w.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)

                var videoSettings: [String: Any] = [
                    AVVideoCodecKey: codec.avCodec,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoColorPropertiesKey: [
                        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                    ]
                ]
                if !codec.isProRes {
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
                guard w.canAdd(vi) else { throw RecorderError("Cannot add video writer input") }
                w.add(vi)

                let audioSettings: [String: Any] = codec.isProRes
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
                    throw w.error ?? RecorderError("Failed to start writing")
                }
                self.writer = w
                self.videoInput = vi
                self.adaptor = adaptor
                self.audioInput = ai
                self.width = width
                self.height = height
                self.codec = codec
                self.metadata = metadata
                self.startedAt = Date()
                self.startPTS = nil
                self.lastVideoPTS = nil
                self.lastAudioPTS = nil
                self.failure = nil
                self.framesWritten = 0
                self.droppedNotReady = 0
                self.droppedNonMonotonic = 0
                self.droppedSizeMismatch = 0
                self.audioBuffersWritten = 0
                self.outputURL = url
                self.isRecording = true
                log("Recorder", "Recording started (\(width)x\(height), \(codec.rawValue)): \(url.path)")
                completion(.success(url))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Appends one video frame. `ptsSeconds` must be on the same media clock as the audio passed to `appendAudio`.
    func appendVideo(pixelBuffer: CVPixelBuffer, ptsSeconds: Double) {
        queue.async {
            guard self.isRecording, self.failure == nil, let w = self.writer,
                  let vi = self.videoInput, let adaptor = self.adaptor else { return }
            let pw = CVPixelBufferGetWidth(pixelBuffer), ph = CVPixelBufferGetHeight(pixelBuffer)
            guard pw == self.width, ph == self.height else {
                self.droppedSizeMismatch += 1
                if self.droppedSizeMismatch == 1 {
                    log("Recorder", "Skipping \(pw)×\(ph) frames: recording is locked to \(self.width)×\(self.height)")
                }
                return
            }
            let pts = CMTime(seconds: ptsSeconds, preferredTimescale: 90_000)
            if let last = self.lastVideoPTS, CMTimeCompare(pts, last) <= 0 {
                self.droppedNonMonotonic += 1
                return
            }
            if self.startPTS == nil {
                self.startPTS = pts
                w.startSession(atSourceTime: pts)
            }
            guard vi.isReadyForMoreMediaData else {
                self.droppedNotReady += 1
                return
            }
            if adaptor.append(pixelBuffer, withPresentationTime: pts) {
                self.lastVideoPTS = pts
                self.framesWritten += 1
            } else {
                self.markFailed(w, context: "video append")
            }
        }
    }

    /// Appends interleaved Float32 stereo audio whose first sample is presented at `ptsSeconds` (same clock as video).
    func appendAudio(interleavedStereo: [Float], sampleRate: Double, ptsSeconds: Double) {
        queue.async {
            guard self.isRecording, self.failure == nil, self.startPTS != nil, let w = self.writer,
                  let ai = self.audioInput else { return }
            let frames = interleavedStereo.count / 2
            guard frames > 0 else { return }
            let pts = CMTime(seconds: ptsSeconds, preferredTimescale: CMTimeScale(sampleRate.rounded()))
            if let last = self.lastAudioPTS, CMTimeCompare(pts, last) <= 0 { return }
            guard ai.isReadyForMoreMediaData else { return }
            guard let sb = Self.makeAudioSampleBuffer(interleavedStereo, frames: frames, sampleRate: sampleRate, pts: pts) else { return }
            if ai.append(sb) {
                self.lastAudioPTS = pts
                self.audioBuffersWritten += 1
            } else {
                self.markFailed(w, context: "audio append")
            }
        }
    }

    /// Finishes the movie and reports integrity counters, or the writer's real error if it failed.
    func stopRecording(completion: @escaping @Sendable (Result<RecordingResult, Error>) -> Void) {
        queue.async {
            guard self.isRecording, let w = self.writer, let url = self.outputURL else {
                completion(.failure(RecorderError("Not recording")))
                return
            }
            self.isRecording = false
            let finalize: @Sendable () -> Void = {
                self.queue.async {
                    let result = self.makeResult(url: url)
                    let ok = w.status == .completed && self.failure == nil
                    let reason = self.failure ?? w.error?.localizedDescription ?? "writer status \(w.status.rawValue)"
                    self.writeSidecar(result: result, status: ok ? "completed" : "failed: \(reason)")
                    if ok {
                        log("Recorder", "Recording finished: \(url.path) — \(result.framesWritten) frames, " +
                            "\(result.droppedTotal) dropped (notReady \(result.droppedNotReady), " +
                            "nonMonotonic \(result.droppedNonMonotonic), size \(result.droppedSizeMismatch)), " +
                            "\(result.audioBuffersWritten) audio buffers, \(String(format: "%.2f", result.durationSeconds)) s")
                    } else {
                        log("Recorder", "Recording FAILED (\(reason)): \(url.path) — \(result.framesWritten) frames written before failure")
                    }
                    self.writer = nil
                    self.videoInput = nil
                    self.adaptor = nil
                    self.audioInput = nil
                    completion(ok ? .success(result) : .failure(RecorderError("Recording failed: \(reason)")))
                }
            }
            if w.status == .writing {
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                w.finishWriting(completionHandler: finalize)
            } else {
                finalize()
            }
        }
    }

    // MARK: Private

    private func markFailed(_ w: AVAssetWriter, context: String) {
        guard failure == nil else { return }
        let msg = "\(context): \(w.error?.localizedDescription ?? "writer status \(w.status.rawValue)")"
        failure = msg
        log("Recorder", "Writer failed during \(msg)")
        onFailure?(msg)
    }

    private func makeResult(url: URL) -> RecordingResult {
        let duration: Double = {
            guard let s = startPTS, let e = lastVideoPTS else { return 0 }
            return CMTimeGetSeconds(CMTimeSubtract(e, s))
        }()
        return RecordingResult(
            url: url,
            framesWritten: framesWritten,
            droppedNotReady: droppedNotReady,
            droppedNonMonotonic: droppedNonMonotonic,
            droppedSizeMismatch: droppedSizeMismatch,
            audioBuffersWritten: audioBuffersWritten,
            durationSeconds: duration
        )
    }

    private func writeSidecar(result: RecordingResult, status: String) {
        let iso = ISO8601DateFormatter()
        var info: [String: Any] = [
            "file": result.url.lastPathComponent,
            "status": status,
            "codec": codec.rawValue,
            "width": width,
            "height": height,
            "startedAt": iso.string(from: startedAt),
            "durationSeconds": (result.durationSeconds * 1000).rounded() / 1000,
            "framesWritten": result.framesWritten,
            "droppedNotReady": result.droppedNotReady,
            "droppedNonMonotonic": result.droppedNonMonotonic,
            "droppedSizeMismatch": result.droppedSizeMismatch,
            "audioBuffersWritten": result.audioBuffersWritten
        ]
        if !metadata.isEmpty { info["metadata"] = metadata }
        let sidecar = result.url.deletingPathExtension().appendingPathExtension("json")
        if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: sidecar)
        }
    }

    private static func makeAudioSampleBuffer(_ samples: [Float], frames: Int, sampleRate: Double, pts: CMTime) -> CMSampleBuffer? {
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
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &fmt) == noErr, let fmt else { return nil }
        let byteCount = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: byteCount, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = samples.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copied == noErr else { return nil }
        var sb: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate.rounded())),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt,
                                        sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }
}

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore

/// Zero-buffer UVC capture source using `AVCaptureSession` with `alwaysDiscardsLateVideoFrames = true`.
final class UVCCaptureSource: NSObject, CaptureSource, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    var onVideoFrame: ((CapturedFrame) -> Void)?
    var onAudioPCM: ((UnsafePointer<Float>, Int, Double, Int, Int64) -> Void)?
    var onStateChange: ((CaptureSourceState) -> Void)?

    private let videoDeviceID: String
    private let audioDeviceID: String?
    private let preferredWidth: Int
    private let preferredHeight: Int
    private let preferredFPS: Double
    private let pixelFormatPref: PixelFormatPreference

    private let sessionQueue = DispatchQueue(label: "app.castlight.uvc.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "app.castlight.uvc.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "app.castlight.uvc.audio", qos: .userInteractive)

    private var session: AVCaptureSession?
    private var activeFPS: Double = 60
    private var activeLabel: String = "UVC"
    /// First host-clock timestamp seen on EITHER the video or audio output. Video and audio PTS are both reported
    /// relative to it so they share one media clock (AVCaptureSession stamps both outputs with the host clock).
    private var startHostTimeNs: Int64?
    private let clockLock = NSLock()
    private var loggedFirstFrame = false
    private var cancelled = false

    // Scratch buffer for converting non-float audio samples into interleaved Float32 48kHz stereo.
    private var audioConverter: AVAudioConverter?
    private var converterSrcDesc: AudioStreamBasicDescription?
    private var floatScratch: [Float] = []

    init(videoDeviceID: String, audioDeviceID: String?, preferredWidth: Int, preferredHeight: Int, preferredFPS: Double, pixelFormatPref: PixelFormatPreference) {
        self.videoDeviceID = videoDeviceID
        self.audioDeviceID = audioDeviceID
        self.preferredWidth = preferredWidth
        self.preferredHeight = preferredHeight
        self.preferredFPS = preferredFPS
        self.pixelFormatPref = pixelFormatPref
    }

    func start() {
        cancelled = false
        loggedFirstFrame = false
        clockLock.withLock { startHostTimeNs = nil }
        onStateChange?(.requestingPermissions)
        Task {
            let vAuth = await requestAccess(for: .video)
            guard vAuth else {
                onStateChange?(.failed("Camera permission denied. Enable CastLight in System Settings → Privacy & Security → Camera."))
                return
            }
            if audioDeviceID != nil {
                let aAuth = await requestAccess(for: .audio)
                if !aAuth {
                    log("Capture", "Microphone permission denied; starting video without USB audio.")
                }
            }
            sessionQueue.async { [weak self] in
                self?.configureAndStart()
            }
        }
    }

    func stop() {
        cancelled = true
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let s = self.session, s.isRunning {
                s.stopRunning()
            }
            self.session = nil
            self.onStateChange?(.stopped)
        }
    }

    private func requestAccess(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: mediaType)
        default:
            return false
        }
    }

    private func configureAndStart() {
        guard !cancelled else { return }
        let types: [AVCaptureDevice.DeviceType] = [.external, .builtInWideAngleCamera, .continuityCamera]
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        guard let videoDevice = discovery.devices.first(where: { $0.uniqueID == videoDeviceID }) ?? discovery.devices.first(where: { $0.deviceType == .external }) ?? discovery.devices.first else {
            onStateChange?(.failed("No video capture device found. Plug in your HDMI capture card and try again."))
            return
        }
        onStateChange?(.starting("Configuring \(videoDevice.localizedName)…"))

        let session = AVCaptureSession()
        session.beginConfiguration()

        do {
            let vInput = try AVCaptureDeviceInput(device: videoDevice)
            guard session.canAddInput(vInput) else {
                session.commitConfiguration()
                onStateChange?(.failed("Cannot add video input for \(videoDevice.localizedName)."))
                return
            }
            session.addInput(vInput)

            let chosen = Self.pickFormat(
                device: videoDevice,
                width: preferredWidth,
                height: preferredHeight,
                fps: preferredFPS,
                pref: pixelFormatPref
            )

            let vOutput = AVCaptureVideoDataOutput()
            vOutput.alwaysDiscardsLateVideoFrames = true
            let selectedSub = chosen.map { CMFormatDescriptionGetMediaSubType($0.format.formatDescription) } ?? kCVPixelFormatType_422YpCbCr8_yuvs
            vOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: selectedSub
            ]
            vOutput.setSampleBufferDelegate(self, queue: videoQueue)
            guard session.canAddOutput(vOutput) else {
                session.commitConfiguration()
                onStateChange?(.failed("Cannot attach video output for \(videoDevice.localizedName)."))
                return
            }
            session.addOutput(vOutput)

            if let chosen {
                applyFormat(chosen, to: videoDevice, connection: vOutput.connection(with: .video))
            }

            // Attach USB capture audio if requested & authorized.
            if let audioDeviceID, !audioDeviceID.isEmpty, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                let aDiscovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
                if let aDev = aDiscovery.devices.first(where: { $0.uniqueID == audioDeviceID }),
                   let aInput = try? AVCaptureDeviceInput(device: aDev),
                   session.canAddInput(aInput) {
                    session.addInput(aInput)
                    let aOutput = AVCaptureAudioDataOutput()
                    aOutput.setSampleBufferDelegate(self, queue: audioQueue)
                    if session.canAddOutput(aOutput) {
                        session.addOutput(aOutput)
                        log("Audio", "Capture audio attached: \(aDev.localizedName)")
                    }
                }
            }

            session.commitConfiguration()
            self.session = session

            session.startRunning()

            // Re-apply format and frame duration after startRunning(): macOS CMIO resets UVC devices to
            // their default 20/30 fps mode during startRunning() unless locked post-start as well.
            if let chosen {
                let vConn = vOutput.connection(with: .video)
                applyFormat(chosen, to: videoDevice, connection: vConn)
                sessionQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, !self.cancelled, self.session === session else { return }
                    self.applyFormat(chosen, to: videoDevice, connection: vConn)
                    let confirmed = videoDevice.activeVideoMinFrameDuration.seconds
                    let confirmedFPS = confirmed > 0 ? (1.0 / confirmed) : self.activeFPS
                    log("Capture", String(format: "Confirmed UVC format: %@ (%.2f fps)", self.describeFormat(videoDevice.activeFormat), confirmedFPS))
                }
            }

            let activeDesc = videoDevice.activeFormat.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(activeDesc)
            let sub = CMFormatDescriptionGetMediaSubType(activeDesc)
            let fmtStr = fourCCString(sub)
            activeLabel = "\(videoDevice.localizedName) (\(dims.width)×\(dims.height) \(fmtStr))"
            log("Capture", "Starting AVCaptureSession: \(activeLabel) @ \(activeFPS) fps")
            onStateChange?(.running(width: Int(dims.width), height: Int(dims.height), fps: activeFPS, format: fmtStr))
        } catch {
            session.commitConfiguration()
            onStateChange?(.failed("Capture setup error: \(error.localizedDescription)"))
        }
    }

    private func applyFormat(_ chosen: ChosenFormat, to device: AVCaptureDevice, connection: AVCaptureConnection?) {
        do {
            try device.lockForConfiguration()
            device.activeFormat = chosen.format
            device.activeVideoMinFrameDuration = chosen.frameDuration
            device.activeVideoMaxFrameDuration = chosen.frameDuration
            device.unlockForConfiguration()
            activeFPS = chosen.fps
        } catch {
            log("Capture", "Format lock skipped: \(error.localizedDescription)")
        }
        if let connection, connection.isVideoMinFrameDurationSupported {
            connection.videoMinFrameDuration = chosen.frameDuration
            if connection.isVideoMaxFrameDurationSupported {
                connection.videoMaxFrameDuration = chosen.frameDuration
            }
        }
    }

    private func describeFormat(_ format: AVCaptureDevice.Format) -> String {
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let fcc = fourCCString(CMFormatDescriptionGetMediaSubType(format.formatDescription))
        return "\(dims.width)×\(dims.height) \(fcc)"
    }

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

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate / AVCaptureAudioDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            if !loggedFirstFrame {
                loggedFirstFrame = true
                let pw = CVPixelBufferGetWidth(pb), ph = CVPixelBufferGetHeight(pb)
                let pfmt = fourCCString(CVPixelBufferGetPixelFormatType(pb))
                log("Capture", "First delivered frame: \(pw)×\(ph) \(pfmt)")
            }
            let now = CACurrentMediaTime()
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let relNs = mediaClockNs(pts)
            onVideoFrame?(CapturedFrame(
                pixelBuffer: pb,
                ptsNs: relNs,
                arrivedAt: now,
                nominalFPS: activeFPS,
                sourceLabel: activeLabel
            ))
        } else if output is AVCaptureAudioDataOutput {
            handleAudioSampleBuffer(sampleBuffer)
        }
    }

    /// Converts a host-clock `CMTime` into nanoseconds relative to the session's shared start time.
    private func mediaClockNs(_ t: CMTime) -> Int64 {
        let ns = Int64((CMTimeGetSeconds(t) * 1_000_000_000.0).rounded())
        return clockLock.withLock {
            if startHostTimeNs == nil { startHostTimeNs = ns }
            return ns - (startHostTimeNs ?? ns)
        }
    }

    private func handleAudioSampleBuffer(_ sb: CMSampleBuffer) {
        guard let onAudioPCM else { return }
        let ptsNs = mediaClockNs(CMSampleBufferGetPresentationTimeStamp(sb))
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var abl = AudioBufferList()
        let size = MemoryLayout<AudioBufferList>.size
        // Support up to 2 buffers cleanly via stack allocation of AudioBufferList + 1 extra AudioBuffer.
        let ablMemory = UnsafeMutableRawPointer.allocate(byteCount: size + MemoryLayout<AudioBuffer>.size, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablMemory.deallocate() }
        let ablPtr = ablMemory.assumingMemoryBound(to: AudioBufferList.self)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: size + MemoryLayout<AudioBuffer>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        _ = abl
        guard status == noErr else { return }

        let ch = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000

        let outCount = frames * 2
        if floatScratch.count < outCount { floatScratch = [Float](repeating: 0, count: outCount) }

        let list = UnsafeMutableAudioBufferListPointer(ablPtr)
        if isFloat && !isNonInterleaved, let data = list[0].mData {
            let src = data.assumingMemoryBound(to: Float.self)
            if ch == 2 {
                onAudioPCM(src, frames, sampleRate, 2, ptsNs)
                return
            } else {
                for i in 0..<frames {
                    let s = src[i * ch]
                    floatScratch[i * 2] = s
                    floatScratch[i * 2 + 1] = ch > 1 ? src[i * ch + 1] : s
                }
                floatScratch.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress { onAudioPCM(base, frames, sampleRate, 2, ptsNs) }
                }
                return
            }
        } else if isFloat && isNonInterleaved && list.count >= 2,
                  let lData = list[0].mData, let rData = list[1].mData {
            let l = lData.assumingMemoryBound(to: Float.self)
            let r = rData.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                floatScratch[i * 2] = l[i]
                floatScratch[i * 2 + 1] = r[i]
            }
            floatScratch.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { onAudioPCM(base, frames, sampleRate, 2, ptsNs) }
            }
            return
        } else if !isFloat && asbd.mBitsPerChannel == 16 && !isNonInterleaved, let data = list[0].mData {
            let src = data.assumingMemoryBound(to: Int16.self)
            let inv: Float = 1.0 / 32768.0
            for i in 0..<frames {
                let s0 = Float(src[i * ch]) * inv
                let s1 = ch > 1 ? Float(src[i * ch + 1]) * inv : s0
                floatScratch[i * 2] = s0
                floatScratch[i * 2 + 1] = s1
            }
            floatScratch.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { onAudioPCM(base, frames, sampleRate, 2, ptsNs) }
            }
            return
        } else if !isFloat && asbd.mBitsPerChannel == 32 && !isNonInterleaved, let data = list[0].mData {
            let src = data.assumingMemoryBound(to: Int32.self)
            let inv: Float = 1.0 / 2147483648.0
            for i in 0..<frames {
                let s0 = Float(src[i * ch]) * inv
                let s1 = ch > 1 ? Float(src[i * ch + 1]) * inv : s0
                floatScratch[i * 2] = s0
                floatScratch[i * 2 + 1] = s1
            }
            floatScratch.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { onAudioPCM(base, frames, sampleRate, 2, ptsNs) }
            }
        }
    }
}

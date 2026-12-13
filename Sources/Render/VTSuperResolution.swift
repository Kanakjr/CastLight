import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
import Metal

/// ML super-resolution using VideoToolbox's `VTLowLatencySuperResolutionScaler` (macOS 26+).
/// Works for sources up to 1280px wide (e.g., 720p -> 1080p) before MetalFX Spatial scales to 1440p/4K.
@available(macOS 26.0, *)
final class VTSuperResolution: @unchecked Sendable {
    struct Key: Hashable { let width: Int; let height: Int; let scale: Float }

    private final class Session {
        let key: Key
        let processor = VTFrameProcessor()
        var srcPool: CVPixelBufferPool?
        var dstPool: CVPixelBufferPool?
        var transfer: VTPixelTransferSession?
        var ready = false
        init(key: Key) { self.key = key }
    }

    static var isSupported: Bool { VTLowLatencySuperResolutionScalerConfiguration.isSupported }

    private let lock = NSLock()
    private var session: Session?
    private var pendingKey: Key?
    private var failedKeys = Set<Key>()
    private let setupQueue = DispatchQueue(label: "app.castlight.vtsr", qos: .userInitiated)
    private(set) var lastStatus = "off"

    static func scaleFactor(width: Int, height: Int, targetWidth: Int, targetHeight: Int) -> Float? {
        let factors = VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: width, frameHeight: height)
        let need = max(Float(targetWidth) / Float(width), Float(targetHeight) / Float(height))
        guard need > 1.05 else { return nil }
        return factors.filter { $0 <= need + 0.01 }.max() ?? factors.min()
    }

    func process(_ source: CVPixelBuffer, pts: CMTime, targetWidth: Int, targetHeight: Int, cmd: MTLCommandBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard let scale = Self.scaleFactor(width: w, height: h, targetWidth: targetWidth, targetHeight: targetHeight) else {
            lastStatus = "n/a for \(w)×\(h) (max 1280px)"
            return nil
        }
        let key = Key(width: w, height: h, scale: scale)

        lock.lock()
        let s = session
        let isReady = s?.key == key && s?.ready == true
        let failed = failedKeys.contains(key)
        if !isReady && pendingKey != key && !failed {
            pendingKey = key
            setupQueue.async { [weak self] in self?.startSession(key) }
        }
        lock.unlock()

        guard isReady, let s else {
            lastStatus = failed ? "failed for \(w)×\(h)" : "loading \(w)×\(h) ×\(scale)…"
            return nil
        }
        guard let src = convert(source, s), let dst = buffer(from: s.dstPool) else { return nil }
        guard let srcFrame = VTFrameProcessorFrame(buffer: src, presentationTimeStamp: pts),
              let dstFrame = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: pts) else { return nil }
        let params = VTLowLatencySuperResolutionScalerParameters(sourceFrame: srcFrame, destinationFrame: dstFrame)
        s.processor.process(with: cmd, parameters: params)
        CVBufferPropagateAttachments(source, dst)
        lastStatus = "\(w)×\(h) → \(CVPixelBufferGetWidth(dst))×\(CVPixelBufferGetHeight(dst)) (×\(scale))"
        return dst
    }

    private func startSession(_ key: Key) {
        let t0 = Date()
        let s = Session(key: key)
        let cfg = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: key.width, frameHeight: key.height, scaleFactor: key.scale)
        do {
            try s.processor.startSession(configuration: cfg)
            s.srcPool = Self.pool(cfg.sourcePixelBufferAttributes)
            s.dstPool = Self.pool(cfg.destinationPixelBufferAttributes)
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s.transfer)
            s.ready = s.srcPool != nil && s.dstPool != nil && s.transfer != nil
            log("Render", "VT ML Super-Res ready for \(key.width)×\(key.height) ×\(key.scale) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        } catch {
            log("Render", "VT ML Super-Res failed for \(key): \(error.localizedDescription)")
        }
        lock.lock()
        if pendingKey == key { pendingKey = nil }
        if s.ready {
            let old = session
            session = s
            lock.unlock()
            old?.processor.endSession()
        } else {
            failedKeys.insert(key)
            lock.unlock()
        }
    }

    private static func pool(_ attrs: [String: Any]) -> CVPixelBufferPool? {
        var a = attrs
        a[kCVPixelBufferMetalCompatibilityKey as String] = true
        a[kCVPixelBufferIOSurfacePropertiesKey as String] = [:]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, a as CFDictionary, &pool)
        return pool
    }

    private func buffer(from pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    private func convert(_ source: CVPixelBuffer, _ s: Session) -> CVPixelBuffer? {
        guard let out = buffer(from: s.srcPool), let transfer = s.transfer else { return nil }
        return VTPixelTransferSessionTransferImage(transfer, from: source, to: out) == noErr ? out : nil
    }

    func reset() {
        lock.lock()
        let s = session
        session = nil
        failedKeys.removeAll()
        lock.unlock()
        s?.processor.endSession()
        lastStatus = "off"
    }
}

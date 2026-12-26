import Foundation
import CoreVideo
import CoreGraphics
import CoreText
import QuartzCore
#if canImport(AppKit)
import AppKit
private typealias PlatformFont = NSFont
private typealias PlatformColor = NSColor
#else
import UIKit
private typealias PlatformFont = UIFont
private typealias PlatformColor = UIColor
#endif

/// Real-time synthetic HDMI capture simulator for developing and testing upscaling, debanding,
/// 4:2:2 vs 4:2:0 chroma, 30-in-60 repeat frame generation, LUTs, and audio lip-sync without a console.
final class SyntheticSource: CaptureSource, @unchecked Sendable {
    var onVideoFrame: ((CapturedFrame) -> Void)?
    var onAudioPCM: ((UnsafePointer<Float>, Int, Double, Int, Int64) -> Void)?
    var onStateChange: ((CaptureSourceState) -> Void)?

    private let profile: SimulatorProfile
    private let queue = DispatchQueue(label: "app.castlight.simulator", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var frameIndex = 0
    private var startTime = CACurrentMediaTime()
    private var lastGamePB: CVPixelBuffer?
    private var audioScratch = [Float](repeating: 0, count: 48_000 * 2 / 10)
    private var audioPhase: Double = 0

    init(profile: SimulatorProfile) {
        self.profile = profile
    }

    func start() {
        let (w, h) = profile.resolution
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attrs as CFDictionary, &pool)
        frameIndex = 0
        startTime = CACurrentMediaTime()

        let fps = profile.captureFPS
        onStateChange?(.running(width: w, height: h, fps: fps, format: "BGRA (Sim)"))

        let t = DispatchSource.makeTimerSource(queue: queue)
        let intervalNs = Int(1_000_000_000.0 / fps)
        t.schedule(deadline: .now(), repeating: .nanoseconds(intervalNs), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        lastGamePB = nil
        onStateChange?(.stopped)
    }

    private func tick() {
        let (w, h) = profile.resolution
        let captureFPS = profile.captureFPS
        let gameFPS = profile.gameFPS
        let repeats = captureFPS > gameFPS * 1.5
        let isRepeat = repeats && (frameIndex % 2 == 1)
        let gameStep = repeats ? frameIndex / 2 : frameIndex

        let pb: CVPixelBuffer
        if isRepeat, let prev = lastGamePB {
            pb = prev
        } else if let fresh = makeSimulatedFrame(width: w, height: h, gameStep: gameStep, gameFPS: gameFPS) {
            lastGamePB = fresh
            pb = fresh
        } else {
            return
        }

        let now = CACurrentMediaTime()
        let ptsNs = Int64(Double(frameIndex) * (1_000_000_000.0 / captureFPS))
        onVideoFrame?(CapturedFrame(
            pixelBuffer: pb,
            ptsNs: ptsNs,
            arrivedAt: now,
            nominalFPS: captureFPS,
            sourceLabel: profile.label
        ))

        // Emit synchronized audio tick every 1 second (on beat) + subtle low pad for lip-sync verification.
        emitAudio(captureFPS: captureFPS, gameStep: gameStep, gameFPS: gameFPS, isRepeat: isRepeat, ptsNs: ptsNs)
        frameIndex += 1
    }

    private func emitAudio(captureFPS: Double, gameStep: Int, gameFPS: Double, isRepeat: Bool, ptsNs: Int64) {
        guard let onAudioPCM else { return }
        let sampleRate = 48_000.0
        let samples = Int((sampleRate / captureFPS).rounded())
        let isBeat = !isRepeat && (gameStep % Int(max(1, gameFPS)) == 0)
        let freq: Double = isBeat ? 880.0 : 220.0
        let amp: Float = isBeat ? 0.28 : 0.015
        let phaseInc = 2.0 * Double.pi * freq / sampleRate
        for i in 0..<samples {
            let env: Float = isBeat ? max(0, 1.0 - Float(i) / Float(samples)) : 1.0
            let v = Float(sin(audioPhase)) * amp * env
            audioScratch[i * 2] = v
            audioScratch[i * 2 + 1] = v
            audioPhase += phaseInc
            if audioPhase > 2.0 * Double.pi { audioPhase -= 2.0 * Double.pi }
        }
        audioScratch.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                onAudioPCM(base, samples, sampleRate, 2, ptsNs)
            }
        }
    }

    private func makeSimulatedFrame(width w: Int, height h: Int, gameStep: Int, gameFPS: Double) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ptr = CVPixelBufferGetBaseAddress(pb) else { return pb }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let t = Double(gameStep) / gameFPS
        let flash = (gameStep % Int(max(1, gameFPS))) == 0
        drawScene(into: ptr, bytesPerRow: bpr, width: w, height: h, time: t, step: gameStep, beatFlash: flash)
        return pb
    }

    private func drawScene(into ptr: UnsafeMutableRawPointer, bytesPerRow bpr: Int, width w: Int, height h: Int, time t: Double, step: Int, beatFlash: Bool) {
        guard let ctx = CGContext(
            data: ptr,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return }

            // Smooth dusk sky gradient (stresses debanding + LUT grading)
            let colors = [
                CGColor(red: 0.08, green: 0.04, blue: 0.18, alpha: 1),
                CGColor(red: 0.36, green: 0.14, blue: 0.34, alpha: 1),
                CGColor(red: 0.85, green: 0.42, blue: 0.25, alpha: 1)
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.65, 1.0]) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(h)), end: CGPoint(x: 0, y: CGFloat(h) * 0.42), options: [.drawsBeforeStartLocation])
            }

            // Road / horizon
            ctx.setFillColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: Int(Double(h) * 0.42)))

            // Scrolling neon palm/skyline silhouettes (tests motion vectors & optical flow!)
            let panX = (t * 280.0).truncatingRemainder(dividingBy: 320.0)
            ctx.setFillColor(red: 0.10, green: 0.06, blue: 0.16, alpha: 1)
            for i in -1..<(w / 160 + 2) {
                let bx = CGFloat(i * 160) - CGFloat(panX * 0.5)
                let bh = CGFloat(80 + ((i * 53) & 127))
                ctx.fill(CGRect(x: bx, y: CGFloat(h) * 0.42, width: 96, height: bh))
                ctx.setFillColor(red: 0.95, green: 0.35, blue: 0.65, alpha: 0.65)
                ctx.fill(CGRect(x: bx + 14, y: CGFloat(h) * 0.42 + bh - 18, width: 68, height: 6))
                ctx.setFillColor(red: 0.10, green: 0.06, blue: 0.16, alpha: 1)
            }

            // Scrolling road markers (fast horizontal & perspective motion)
            ctx.setFillColor(red: 0.96, green: 0.78, blue: 0.25, alpha: 0.9)
            for i in -1..<(w / 140 + 2) {
                let mx = CGFloat(i * 140) - CGFloat(panX * 1.4)
                ctx.fill(CGRect(x: mx, y: CGFloat(h) * 0.20, width: 72, height: 10))
            }

            // Moving car / sports-coupe proxy (large coherent object for optical flow check)
            let carX = CGFloat((sin(t * 1.35) * 0.36 + 0.5) * Double(w)) - 130
            let carY = CGFloat(h) * 0.14
            ctx.setFillColor(red: 0.90, green: 0.14, blue: 0.22, alpha: 1)
            ctx.fill(CGRect(x: carX, y: carY + 24, width: 260, height: 64))
            ctx.setFillColor(red: 0.16, green: 0.85, blue: 0.96, alpha: 1)
            ctx.fill(CGRect(x: carX + 48, y: carY + 86, width: 140, height: 34))
            ctx.setFillColor(red: 0.98, green: 0.95, blue: 0.75, alpha: 1)
            ctx.fillEllipse(in: CGRect(x: carX + 236, y: carY + 42, width: 22, height: 22))
            ctx.setFillColor(red: 0.15, green: 0.15, blue: 0.18, alpha: 1)
            ctx.fillEllipse(in: CGRect(x: carX + 34, y: carY, width: 48, height: 48))
            ctx.fillEllipse(in: CGRect(x: carX + 180, y: carY, width: 48, height: 48))

            // Fine static/slow HUD crosshair & sharp red text (tests CAS + luma-guided chroma!)
            ctx.setStrokeColor(red: 0.2, green: 1.0, blue: 0.55, alpha: 0.9)
            ctx.setLineWidth(2)
            let cx = CGFloat(w) * 0.5, cy = CGFloat(h) * 0.5
            ctx.strokeEllipse(in: CGRect(x: cx - 28, y: cy - 28, width: 56, height: 56))
            ctx.stroke(CGRect(x: cx - 44, y: cy, width: 88, height: 1))
            ctx.stroke(CGRect(x: cx, y: cy - 44, width: 1, height: 88))

            // Lip-sync beat flash square in bottom-right corner
            if beatFlash {
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                ctx.fill(CGRect(x: w - 96, y: 28, width: 64, height: 64))
            }

            // Crisp HUD overlay text
            let label = String(format: "CASTLIGHT SIM  %dx%d  GAME %.0f FPS  FRAME #%d", w, h, profile.gameFPS, step)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: PlatformFont.monospacedSystemFont(ofSize: max(18, CGFloat(h) / 36), weight: .bold),
                .foregroundColor: PlatformColor(red: 1.0, green: 0.25, blue: 0.25, alpha: 1)
            ]
            let attrStr = NSAttributedString(string: label, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: 36, y: CGFloat(h) - 60)
            CTLineDraw(line, ctx)
    }
}

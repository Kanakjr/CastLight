import Foundation
import Testing
import CoreVideo
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import CastLight

/// Opt-in GPU upscaler comparison suite. Activated when `CASTLIGHT_BENCH_DIR` is set.
struct UpscalerBenchmarkTests {
    struct BenchRecord: Codable {
        let scene: String
        let mode: String
        let label: String
        let gpuMs: Double
        let metrics: ImageQualityMetrics
        let outputFile: String
    }

    @Test func runUpscalerBenchmarksIfRequested() throws {
        guard let rootPath = ProcessInfo.processInfo.environment["CASTLIGHT_BENCH_DIR"],
              !rootPath.isEmpty else {
            return
        }
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        let inputsURL = rootURL.appendingPathComponent("inputs", isDirectory: true)
        let outURL = rootURL.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let files = try FileManager.default.contentsOfDirectory(at: inputsURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "png" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(!files.isEmpty)

        let renderer = try MetalVideoRenderer()

        let profiles: [(key: String, mode: UpscalerMode, sharpness: Int, deband: Bool)] = [
            ("01_raw_bilinear", .off, 0, false),
            ("02_metalfx_rcas0", .metalFXSpatial, 0, false),
            ("03_fsr1_rcas0", .fsr1, 0, false),
            ("04_metalfx_rcas5", .metalFXSpatial, 5, true),
            ("05_fsr1_rcas5", .fsr1, 5, true),
            ("06_fsr1_rcas9", .fsr1, 9, true),
            ("07_nis_sharp0", .nvidiaNIS, 0, false),
            ("08_nis_sharp5", .nvidiaNIS, 5, true),
            ("09_nis_sharp8", .nvidiaNIS, 8, true),
            ("10_temporal_rcas0", .metalFXTemporal, 0, false),
            ("11_temporal_rcas5", .metalFXTemporal, 5, true)
        ]

        let filter = ProcessInfo.processInfo.environment["CASTLIGHT_BENCH_ONLY"] ?? "all"
        let runStills = filter == "all" || filter == "stills"
        let runSeq = filter == "all" || filter == "seq_moto"

        var records: [BenchRecord] = []

        if runStills {
            for fileURL in files {
                let sceneName = fileURL.deletingPathExtension().lastPathComponent
                let pb = try loadPNGAsBGRA(url: fileURL)

                for p in profiles {
                    var cfg = MetalVideoRenderer.Config()
                    cfg.upscaler = p.mode
                    cfg.sharpness = p.sharpness
                    cfg.deband = p.deband
                    cfg.ambient = false
                    cfg.chromaUpsampling = true
                    cfg.videoRange = .auto

                    let result = try #require(
                        renderer.benchmarkRender(pb, width: 2560, height: 1440, config: cfg, iterations: 6)
                    )
                    let outName = "\(sceneName)__\(p.key).png"
                    let destURL = outURL.appendingPathComponent(outName)
                    try saveBGRAAsPNG(result.pixelBuffer, to: destURL)

                    records.append(BenchRecord(
                        scene: sceneName,
                        mode: p.key,
                        label: result.label,
                        gpuMs: (result.gpuMs * 1000).rounded() / 1000,
                        metrics: result.metrics,
                        outputFile: outName
                    ))
                }
            }
        }

        // Sequential moving video clip benchmark (16 real 1080p frames from motorcycle capture)
        let seqURL = rootURL.appendingPathComponent("seq_moto", isDirectory: true)
        if runSeq && FileManager.default.fileExists(atPath: seqURL.path) {
            let seqFiles = try FileManager.default.contentsOfDirectory(at: seqURL, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "png" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            let seqBuffers = try seqFiles.map { try loadPNGAsBGRA(url: $0) }
            let seqProfiles: [(key: String, mode: UpscalerMode, sharpness: Int, deband: Bool)] = [
                ("01_raw_bilinear", .off, 0, false),
                ("02_metalfx_spatial_rcas0", .metalFXSpatial, 0, false),
                ("03_metalfx_spatial_rcas5", .metalFXSpatial, 5, true),
                ("04_fsr1_rcas9", .fsr1, 9, true),
                ("05_nis_sharp5", .nvidiaNIS, 5, true),
                ("06_metalfx_temporal_rcas0", .metalFXTemporal, 0, false),
                ("07_metalfx_temporal_rcas5", .metalFXTemporal, 5, true)
            ]
            for p in seqProfiles {
                var cfg = MetalVideoRenderer.Config()
                cfg.upscaler = p.mode
                cfg.sharpness = p.sharpness
                cfg.deband = p.deband
                cfg.ambient = false
                cfg.chromaUpsampling = true
                cfg.videoRange = .auto

                let resList = renderer.benchmarkSequence(seqBuffers, width: 2560, height: 1440, config: cfg, warmupCount: 2)
                let tail = resList.dropFirst(2)
                let avgMs = tail.isEmpty ? (resList.last?.gpuMs ?? 0) : tail.map(\.gpuMs).reduce(0, +) / Double(tail.count)
                for idx in [7, max(0, resList.count - 1)] where idx < resList.count {
                    let r = resList[idx]
                    let sceneKey = String(format: "seq_moto_f%03d", idx + 1)
                    let outName = "\(sceneKey)__\(p.key).png"
                    try saveBGRAAsPNG(r.pixelBuffer, to: outURL.appendingPathComponent(outName))
                    records.append(BenchRecord(
                        scene: sceneKey,
                        mode: p.key,
                        label: r.label,
                        gpuMs: (avgMs * 1000).rounded() / 1000,
                        metrics: r.metrics,
                        outputFile: outName
                    ))
                }
            }
        }

        let jsonURL = outURL.appendingPathComponent("results.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(records).write(to: jsonURL, options: .atomic)
    }

    private func loadPNGAsBGRA(url: URL) throws -> CVPixelBuffer {
        guard let nsImage = NSImage(contentsOf: url),
              let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw NSError(domain: "Bench", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to load \(url.path)"])
        }
        let w = cgImage.width
        let h = cgImage.height
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, w, h, kCVPixelFormatType_32BGRA,
            [
                kCVPixelBufferIOSurfacePropertiesKey: [:],
                kCVPixelBufferMetalCompatibilityKey: true
            ] as CFDictionary,
            &pb
        )
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw NSError(domain: "Bench", code: 2)
        }
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: bitmapInfo) else {
            throw NSError(domain: "Bench", code: 3)
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return buffer
    }

    private func saveBGRAAsPNG(_ pb: CVPixelBuffer, to url: URL) throws {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw NSError(domain: "Bench", code: 4)
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: bitmapInfo),
              let cg = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Bench", code: 5)
        }
        CGImageDestinationAddImage(dest, cg, nil)
        if !CGImageDestinationFinalize(dest) {
            throw NSError(domain: "Bench", code: 6)
        }
    }
}

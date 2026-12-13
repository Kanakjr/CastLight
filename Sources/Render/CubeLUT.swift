import Foundation
import Metal
import simd

/// Parses standard `.cube` 3D LUT files and generates curated built-in 3D LUT textures for Metal.
enum CubeLUT {
    static func loadTexture(preset: LUTPreset, customPath: String, device: MTLDevice) -> MTLTexture? {
        switch preset {
        case .none:
            return nil
        case .viceWarmth:
            return makeProceduralLUT(size: 33, device: device) { r, g, b in
                // Warm golden highlights + subtle twilight shadow cool tint + balanced saturation pop
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let shadowW = pow(max(0, 1.0 - luma), 1.6)
                let highW = pow(max(0, luma), 1.4)
                var rr = r + 0.045 * highW - 0.015 * shadowW
                var gg = g + 0.020 * highW
                var bb = b - 0.025 * highW + 0.030 * shadowW
                // Gentle S-curve contrast
                rr = sCurve(rr, strength: 0.22)
                gg = sCurve(gg, strength: 0.22)
                bb = sCurve(bb, strength: 0.22)
                // Slight vibrancy boost
                let nl = 0.2126 * rr + 0.7152 * gg + 0.0722 * bb
                return (
                    clamp01(nl + (rr - nl) * 1.14),
                    clamp01(nl + (gg - nl) * 1.12),
                    clamp01(nl + (bb - nl) * 1.10)
                )
            }
        case .filmicContrast:
            return makeProceduralLUT(size: 33, device: device) { r, g, b in
                (
                    clamp01(sCurve(r, strength: 0.35)),
                    clamp01(sCurve(g, strength: 0.35)),
                    clamp01(sCurve(b, strength: 0.35))
                )
            }
        case .vividHDR:
            return makeProceduralLUT(size: 33, device: device) { r, g, b in
                let rr = sCurve(r, strength: 0.18)
                let gg = sCurve(g, strength: 0.18)
                let bb = sCurve(b, strength: 0.18)
                let l = 0.2126 * rr + 0.7152 * gg + 0.0722 * bb
                return (
                    clamp01(l + (rr - l) * 1.28),
                    clamp01(l + (gg - l) * 1.28),
                    clamp01(l + (bb - l) * 1.28)
                )
            }
        case .deepOLED:
            return makeProceduralLUT(size: 33, device: device) { r, g, b in
                // Subtly deepens near-black shadow floor while preserving highlight headroom
                let toe: (Float) -> Float = { x in
                    let t = max(0, (x - 0.015) / 0.985)
                    return pow(t, 1.08)
                }
                return (clamp01(toe(r)), clamp01(toe(g)), clamp01(toe(b)))
            }
        case .customFile:
            guard !customPath.isEmpty else { return nil }
            let url = URL(fileURLWithPath: customPath)
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  let parsed = parseCube(text: text) else {
                log("LUT", "Failed to parse .cube LUT at \(customPath)")
                return nil
            }
            return build3DTexture(size: parsed.size, rgba16Data: parsed.data, device: device)
        }
    }

    struct ParsedCube {
        let size: Int
        /// Flat array of `size * size * size * 4` floats (RGBA) in Metal 3D layout (`r` fastest, then `g`, then `b`).
        let data: [Float]
    }

    static func parseCube(text: String) -> ParsedCube? {
        var size = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var entries: [SIMD3<Float>] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let head = parts.first else { continue }
            if head == "TITLE" || head == "LUT_1D_SIZE" { continue }
            if head == "LUT_3D_SIZE", parts.count >= 2, let n = Int(parts[1]) {
                size = n
                entries.reserveCapacity(n * n * n)
                continue
            }
            if head == "DOMAIN_MIN", parts.count >= 4,
               let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                domainMin = SIMD3(x, y, z)
                continue
            }
            if head == "DOMAIN_MAX", parts.count >= 4,
               let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                domainMax = SIMD3(x, y, z)
                continue
            }
            if parts.count >= 3,
               let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) {
                let span = max(domainMax - domainMin, SIMD3<Float>(repeating: 1e-5))
                let norm = (SIMD3(r, g, b) - domainMin) / span
                entries.append(norm)
            }
        }

        guard size >= 2, entries.count == size * size * size else { return nil }
        var out = [Float](repeating: 1, count: entries.count * 4)
        for i in 0..<entries.count {
            let e = entries[i]
            out[i * 4 + 0] = clamp01(e.x)
            out[i * 4 + 1] = clamp01(e.y)
            out[i * 4 + 2] = clamp01(e.z)
            out[i * 4 + 3] = 1.0
        }
        return ParsedCube(size: size, data: out)
    }

    private static func makeProceduralLUT(size: Int, device: MTLDevice, transform: (Float, Float, Float) -> (Float, Float, Float)) -> MTLTexture? {
        var data = [Float](repeating: 1, count: size * size * size * 4)
        let denom = Float(size - 1)
        var idx = 0
        for bIdx in 0..<size {
            let b = Float(bIdx) / denom
            for gIdx in 0..<size {
                let g = Float(gIdx) / denom
                for rIdx in 0..<size {
                    let r = Float(rIdx) / denom
                    let (or, og, ob) = transform(r, g, b)
                    data[idx + 0] = or
                    data[idx + 1] = og
                    data[idx + 2] = ob
                    data[idx + 3] = 1.0
                    idx += 4
                }
            }
        }
        return build3DTexture(size: size, rgba16Data: data, device: device)
    }

    private static func build3DTexture(size: Int, rgba16Data: [Float], device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba32Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let bytesPerRow = size * 4 * MemoryLayout<Float>.size
        let bytesPerImage = bytesPerRow * size
        rgba16Data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: ptr,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return tex
    }

    private static func sCurve(_ x: Float, strength: Float) -> Float {
        let c = clamp01(x)
        let smooth = c * c * (3.0 - 2.0 * c)
        return c * (1.0 - strength) + smooth * strength
    }

    private static func clamp01(_ x: Float) -> Float {
        min(max(x, 0), 1)
    }
}

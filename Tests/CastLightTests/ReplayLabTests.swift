import Foundation
import Testing
import AVFoundation
import CoreText
import CoreVideo
import ImageIO
import Metal
import QuartzCore
import UniformTypeIdentifiers
import VideoToolbox
@testable import CastLight

/// Replay lab (docs/PLAN.md item 10): runs the reference recording through every upscaler and frame-gen engine,
/// frame-exact, and scores each against ground truth taken from the recording itself.
///
/// - Frames: the reference is decoded in order (AVAssetReader, `yuvs` like live capture); repeats are skipped, and
///   `samples` runs of 3 consecutive unique game frames are kept, every `stride` unique frames after `skip`. The same
///   file gives the same frames on every run.
/// - Upscalers: each unique middle frame is downscaled 1080p → 720p (VideoToolbox, area average), then every profile
///   upscales it back to 1080p through the app's own offscreen render path. Score: luma PSNR and SSIM against the
///   original 1080p frame rendered with no scaling, sharpening or debanding.
/// - Frame gen: each engine builds the middle frame from the frames either side of it (66 ms apart, harder than the
///   33 ms gap live, but the same for every engine) and is scored against the real middle frame. "Repeat" (show the
///   earlier frame) and "Blend" (average the two) are the baselines any engine has to beat.
/// - Calibration: Metal optical flow at phase 0 against the earlier frame shows the two colour paths agree.
///
/// Opt-in: runs only when `CASTLIGHT_LAB_OUT` and `CASTLIGHT_REFERENCE` are set (see scripts/replay-lab.sh). Writes
/// report.json, report.md and side-by-side PNG crops into `CASTLIGHT_LAB_OUT`; never writes next to the reference.
/// GPU and engine times are measured too, but they depend on what else the Mac is doing; the scores do not.
struct ReplayLabTests {
    // MARK: Report

    struct SampleInfo: Codable {
        let sample: Int
        let decodedIndex: [Int]
        let uniqueIndex: [Int]
        let ptsMs: [Double]
        /// Mean absolute luma change between the outer two frames (0–255): how much the scene moves.
        let motion: Double
    }

    struct Score: Codable {
        let name: String
        let detail: String
        let psnr: Double
        let ssim: Double
        let psnrPerSample: [Double]
        let ssimPerSample: [Double]
        let msMedian: Double
        /// Gradient energy of the output relative to ground truth (1 = as sharp; above 1 is sharpening or ringing).
        let sharpnessVsTruth: Double?
        /// Checks that a low score is about detail, not a colour or alignment slip in that path:
        /// mean signed luma error (output − truth, 0–255), PSNR after averaging both down 8×, and the ±1 px shift
        /// that scores best ("0,0" when the output is aligned) with its gain over no shift.
        var biasLuma: Double? = nil
        var lowFrequencyPSNR: Double? = nil
        var bestShift: String? = nil
        var bestShiftGainDB: Double? = nil
        /// Which samples the per-sample arrays belong to (an engine can fail on some).
        var samples: [Int]? = nil
    }

    struct Report: Codable {
        let reference: String
        let created: String
        let samples: [SampleInfo]
        let upscalers: [Score]
        let frameGen: [Score]
        let calibrationPhase0PSNR: Double?
        let notes: [String]
        /// Earlier frame through VideoToolbox yuvs → 64-bit RGBA half → yuvs and the app's renderer, against the same
        /// frame rendered directly: the colour cost of the path the item 13 engines go through.
        var colourRoundTripPSNR: Double? = nil
    }

    // MARK: Test

    @Test func replayLab() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let outPath = env["CASTLIGHT_LAB_OUT"], !outPath.isEmpty,
              let refPath = env["CASTLIGHT_REFERENCE"], !refPath.isEmpty else { return }
        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let samples = Int(env["CASTLIGHT_LAB_SAMPLES"] ?? "") ?? 12
        let stride = Int(env["CASTLIGHT_LAB_STRIDE"] ?? "") ?? 240
        let skip = Int(env["CASTLIGHT_LAB_SKIP"] ?? "") ?? 90
        let imageCount = Int(env["CASTLIGHT_LAB_IMAGES"] ?? "") ?? 3
        // "upscalers", "framegen" or both (default), to rerun one half quickly.
        let parts = env["CASTLIGHT_LAB_PARTS"].map { $0.lowercased() } ?? "upscalers,framegen"

        let runs = try await LabFrames.uniqueRuns(url: URL(fileURLWithPath: refPath), run: 3, count: samples,
                                                  stride: stride, skip: skip)
        try #require(runs.count == samples, "found \(runs.count) of \(samples) samples; lower CASTLIGHT_LAB_STRIDE")
        let renderer = try MetalVideoRenderer()
        let w = CVPixelBufferGetWidth(runs[0][1].pixelBuffer), h = CVPixelBufferGetHeight(runs[0][1].pixelBuffer)

        // Ground truth: every kept frame rendered at its own size with nothing but the colour conversion.
        let plain = Self.config(.off, sharpness: 0, deband: false)
        let allFrames = runs.flatMap { $0.map(\.pixelBuffer) }
        let rendered = Self.render(renderer, allFrames, w, h, plain).map { LabImage(bgra: $0.pixelBuffer) }
        try #require(rendered.count == allFrames.count)
        let before = (0..<runs.count).map { rendered[$0 * 3] }
        let truth = (0..<runs.count).map { rendered[$0 * 3 + 1] }
        let after = (0..<runs.count).map { rendered[$0 * 3 + 2] }
        let truthLuma = truth.map(\.luma)
        let truthSharpness = (0..<runs.count).map { Double(LabImage.gradientEnergy(truthLuma[$0], w, h)) }

        let infos = runs.enumerated().map { i, run in
            SampleInfo(sample: i, decodedIndex: run.map(\.decodedIndex), uniqueIndex: run.map(\.uniqueIndex),
                       ptsMs: run.map { Double($0.ptsNs) / 1e6 },
                       motion: LabImage.meanAbsDiff(before[i].luma, after[i].luma))
        }
        // Images for the samples with the most motion: they show the differences best.
        let imageSamples = Array(infos.sorted { $0.motion > $1.motion }.prefix(imageCount).map(\.sample))

        var notes: [String] = []
        var upscalers: [Score] = [], frameGen: [Score] = []
        var calibration: Double?, roundTrip: Double?
        if parts.contains("upscalers") {
            upscalers = try upscalerScores(renderer, runs: runs, truth: truth, truthLuma: truthLuma,
                                           truthSharpness: truthSharpness, imageSamples: imageSamples, out: out,
                                           notes: &notes)
        }
        if parts.contains("framegen") {
            (frameGen, calibration, roundTrip) = try await frameGenScores(renderer, runs: runs, before: before,
                                                                          truth: truth, after: after,
                                                                          truthLuma: truthLuma,
                                                                          imageSamples: imageSamples, out: out,
                                                                          notes: &notes)
        }

        let stamp = ISO8601DateFormatter().string(from: Date())
        var report = Report(reference: refPath, created: stamp, samples: infos, upscalers: upscalers,
                            frameGen: frameGen, calibrationPhase0PSNR: calibration, notes: notes)
        report.colourRoundTripPSNR = roundTrip
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(report).write(to: out.appendingPathComponent("report.json"))
        try Self.markdown(report, width: w, height: h).write(to: out.appendingPathComponent("report.md"),
                                                             atomically: true, encoding: .utf8)
        print("REPLAY LAB: \(out.path)")
        #expect(parts.contains("upscalers") == !upscalers.isEmpty && parts.contains("framegen") == !frameGen.isEmpty)
    }

    // MARK: Upscalers

    struct Profile {
        let name: String
        let mode: UpscalerMode
        let sharpness: Int
        let deband: Bool
    }

    static let profiles: [Profile] = [
        Profile(name: "Bilinear", mode: .off, sharpness: 0, deband: false),
        Profile(name: "MetalFX", mode: .metalFXSpatial, sharpness: 0, deband: false),
        Profile(name: "MetalFX + CAS 5", mode: .metalFXSpatial, sharpness: 5, deband: false),
        Profile(name: "FSR 1", mode: .fsr1, sharpness: 0, deband: false),
        Profile(name: "FSR 1 + CAS 5", mode: .fsr1, sharpness: 5, deband: false),
        Profile(name: "NIS", mode: .nvidiaNIS, sharpness: 0, deband: false),
        Profile(name: "NIS sharp 5", mode: .nvidiaNIS, sharpness: 5, deband: false),
        Profile(name: "VT ML + MetalFX", mode: .videoToolboxPlusMetalFX, sharpness: 0, deband: false),
        Profile(name: "VT ML + MetalFX + CAS 5", mode: .videoToolboxPlusMetalFX, sharpness: 5, deband: false),
        Profile(name: "App default (NIS 5, deband)", mode: .nvidiaNIS, sharpness: 5, deband: true),
    ]

    private func upscalerScores(_ renderer: MetalVideoRenderer, runs: [[LabFrames.Frame]], truth: [LabImage],
                                truthLuma: [[Float]], truthSharpness: [Double], imageSamples: [Int], out: URL,
                                notes: inout [String]) throws -> [Score] {
        let w = truth[0].width, h = truth[0].height
        let lowW = w * 2 / 3, lowH = h * 2 / 3
        let low = try runs.map { try #require(LabFrames.downscale($0[1].pixelBuffer, width: lowW, height: lowH)) }
        var scores: [Score] = []
        var crops: [Int: [(String, LabImage)]] = [:]
        let cropRects = Dictionary(uniqueKeysWithValues: imageSamples.map {
            ($0, LabImage.busiestCrop(truthLuma[$0], nil, w, h, cropW: 320, cropH: 180))
        })
        for s in imageSamples { crops[s] = [("Ground truth 1080p", truth[s].cropped(cropRects[s]!))] }

        for p in Self.profiles {
            let cfg = Self.config(p.mode, sharpness: p.sharpness, deband: p.deband)
            if p.mode == .videoToolboxPlusMetalFX, !Self.warmUpVT(renderer, low[0], w, h, cfg) {
                notes.append("\(p.name): VideoToolbox super-resolution never became ready; skipped")
                continue
            }
            let results = Self.render(renderer, low, w, h, cfg)
            guard results.count == low.count else {
                notes.append("\(p.name): render failed")
                continue
            }
            var psnr: [Double] = [], ssim: [Double] = [], sharp: [Double] = []
            var checks = Checks()
            for (i, r) in results.enumerated() {
                let img = LabImage(bgra: r.pixelBuffer)
                let luma = img.luma
                psnr.append(LabImage.psnr(luma, truthLuma[i]))
                ssim.append(LabImage.ssim(luma, truthLuma[i], w, h))
                sharp.append(Double(LabImage.gradientEnergy(luma, w, h)) / max(truthSharpness[i], 1e-9))
                checks.add(luma, truthLuma[i], w, h)
                if let rect = cropRects[i] { crops[i]?.append((p.name, img.cropped(rect))) }
            }
            var score = Score(name: p.name, detail: results.last?.label ?? "",
                              psnr: Self.mean(psnr), ssim: Self.mean(ssim),
                              psnrPerSample: psnr, ssimPerSample: ssim,
                              msMedian: Self.median(results.map(\.gpuMs)),
                              sharpnessVsTruth: Self.mean(sharp))
            checks.apply(to: &score)
            score.samples = Array(0..<results.count)
            scores.append(score)
        }
        for s in imageSamples {
            try LabImage.writeGrid(crops[s] ?? [], columns: 4, scale: 2,
                                   to: out.appendingPathComponent(String(format: "upscalers_sample%02d.png", s)))
        }
        notes.append("Upscalers: \(lowW)×\(lowH) → \(w)×\(h); crops are the most detailed 320×180 region, shown 2×")
        return scores
    }

    private static func warmUpVT(_ renderer: MetalVideoRenderer, _ pb: CVPixelBuffer, _ w: Int, _ h: Int,
                                 _ cfg: MetalVideoRenderer.Config) -> Bool {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if let r = render(renderer, [pb], w, h, cfg).first, r.label.contains("VT ML"), !r.label.contains("loading") {
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    // MARK: Frame generation

    private func frameGenScores(_ renderer: MetalVideoRenderer, runs: [[LabFrames.Frame]], before: [LabImage],
                                truth: [LabImage], after: [LabImage], truthLuma: [[Float]], imageSamples: [Int],
                                out: URL, notes: inout [String]) async throws -> ([Score], Double?, Double?) {
        let w = truth[0].width, h = truth[0].height
        let plain = Self.config(.off, sharpness: 0, deband: false)
        let flow = try OpticalFlowEngine(device: renderer.device, library: renderer.shaderLibrary)
        let queue = try #require(renderer.device.makeCommandQueue())

        var outputs: [String: (detail: String, images: [LabImage?], ms: [Double])] = [:]
        var order: [String] = []
        func add(_ name: String, _ detail: String, _ i: Int, _ img: LabImage?, _ ms: Double) {
            if outputs[name] == nil {
                outputs[name] = (detail, Array(repeating: nil, count: runs.count), [])
                order.append(name)
            }
            outputs[name]!.images[i] = img
            if img != nil { outputs[name]!.ms.append(ms) }
        }

        var calibration: [Double] = []
        for (i, run) in runs.enumerated() {
            add("Repeat", "show the earlier frame (no frame gen)", i, before[i], 0)
            add("Blend", "average of the two frames", i, LabImage.average(before[i], after[i]), 0)
            for hq in [true, false] {
                let t0 = CACurrentMediaTime()
                let tex = flow.interpolate(previous: run[0].pixelBuffer, current: run[2].pixelBuffer,
                                           videoRange: .auto, highQuality: hq, phase: 0.5)
                let ms = (CACurrentMediaTime() - t0) * 1000
                let img = tex.flatMap { LabImage(rgb10a2: $0, device: renderer.device, queue: queue) }
                add(hq ? "Metal optical flow (quality)" : "Metal optical flow (fast)", "GPU, this app", i, img, ms)
            }
            if let zero = flow.interpolate(previous: run[0].pixelBuffer, current: run[2].pixelBuffer,
                                           videoRange: .auto, highQuality: true, phase: 0),
               let img = LabImage(rgb10a2: zero, device: renderer.device, queue: queue) {
                calibration.append(LabImage.psnr(img.luma, before[i].luma))
            }
        }

        if #available(macOS 26.0, *) {
            let vt = VTFrameInterpolatorSession(width: w, height: h)
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline, case .loading = vt.state { try await Task.sleep(nanoseconds: 100_000_000) }
            if case .ready = vt.state {
                for (i, run) in runs.enumerated() {
                    let t0 = CACurrentMediaTime()
                    let pb = vt.interpolate(run[0].pixelBuffer, run[2].pixelBuffer,
                                            prevPTS: run[0].ptsNs, pts: run[2].ptsNs)
                    let ms = (CACurrentMediaTime() - t0) * 1000
                    let img = pb.flatMap { Self.render(renderer, [$0], w, h, plain).first }.map { LabImage(bgra: $0.pixelBuffer) }
                    add("Apple ML (VideoToolbox)", "VTLowLatencyFrameInterpolation", i, img, ms)
                }
            } else {
                notes.append("Apple ML frame interpolation not available: \(vt.state)")
            }
        }

        var roundTrip: Double?
        if #available(macOS 26.0, *) {
            let next = try nextGenOutputs(renderer, runs: runs, before: before, truthLuma: truthLuma, notes: &notes)
            roundTrip = next.roundTrip
            for row in next.rows {
                for i in 0..<runs.count { add(row.name, row.detail, i, row.images[i], row.ms[i] ?? 0) }
            }
        }

        var scores: [Score] = []
        var crops: [Int: [(String, LabImage)]] = [:]
        var diffs: [Int: [(String, LabImage)]] = [:]
        let cropRects = Dictionary(uniqueKeysWithValues: imageSamples.map {
            ($0, LabImage.busiestCrop(before[$0].luma, after[$0].luma, w, h, cropW: 320, cropH: 180))
        })
        for s in imageSamples {
            let r = cropRects[s]!
            crops[s] = [("Earlier frame", before[s].cropped(r)), ("Real middle frame", truth[s].cropped(r)),
                        ("Later frame", after[s].cropped(r))]
            diffs[s] = []
        }
        for name in order {
            guard let o = outputs[name] else { continue }
            var psnr: [Double] = [], ssim: [Double] = [], scored: [Int] = []
            var checks = Checks()
            for i in 0..<runs.count {
                guard let img = o.images[i] else { continue }
                let luma = img.luma
                psnr.append(LabImage.psnr(luma, truthLuma[i]))
                ssim.append(LabImage.ssim(luma, truthLuma[i], w, h))
                checks.add(luma, truthLuma[i], w, h)
                scored.append(i)
                if let r = cropRects[i] {
                    if name != "Repeat" { crops[i]?.append((name, img.cropped(r))) }
                    diffs[i]?.append(("Error: \(name)", LabImage.difference(img.cropped(r), truth[i].cropped(r), gain: 4)))
                }
            }
            if psnr.count < runs.count { notes.append("\(name): produced \(psnr.count) of \(runs.count) frames") }
            guard !psnr.isEmpty else { continue }
            var score = Score(name: name, detail: o.detail, psnr: Self.mean(psnr), ssim: Self.mean(ssim),
                              psnrPerSample: psnr, ssimPerSample: ssim, msMedian: Self.median(o.ms),
                              sharpnessVsTruth: nil)
            checks.apply(to: &score)
            score.samples = scored
            scores.append(score)
        }
        for s in imageSamples {
            try LabImage.writeGrid((crops[s] ?? []) + (diffs[s] ?? []), columns: 4, scale: 2,
                                   to: out.appendingPathComponent(String(format: "framegen_sample%02d.png", s)))
        }
        notes.append("Frame gen: crops are the 320×180 region with the most motion, shown 2×; error tiles are |output − real middle| × 4")
        return (scores, calibration.isEmpty ? nil : Self.mean(calibration), roundTrip)
    }

    // MARK: Item 13 engines (ReplayLabEngines.swift)

    struct NextGenRow {
        let name: String
        let detail: String
        var images: [LabImage?]
        var ms: [Double?]
    }

    /// VideoToolbox frame rate conversion, VideoToolbox optical flow + the app's synthesis, and MetalFX frame
    /// interpolation. VideoToolbox's flow units and direction, and MetalFX's motion convention, are found here from
    /// the data (the right one wins by a wide margin) and written to the notes.
    @available(macOS 26.0, *)
    private func nextGenOutputs(_ renderer: MetalVideoRenderer, runs: [[LabFrames.Frame]], before: [LabImage],
                                truthLuma: [[Float]], notes: inout [String]) throws -> (rows: [NextGenRow], roundTrip: Double?) {
        let w = before[0].width, h = before[0].height, n = runs.count
        let plain = Self.config(.off, sharpness: 0, deband: false)
        guard let colour = LabColour(width: w, height: h) else {
            notes.append("Item 13 engines skipped: no VideoToolbox pixel transfer")
            return ([], nil)
        }
        func show(_ rgb: CVPixelBuffer?, like: CVPixelBuffer) -> LabImage? {
            guard let rgb, let yuv = colour.yuv(rgb, like: like),
                  let r = Self.render(renderer, [yuv], w, h, plain).first else { return nil }
            return LabImage(bgra: r.pixelBuffer)
        }
        var rows: [NextGenRow] = []
        func put(_ name: String, _ detail: String, _ i: Int, _ img: LabImage?, _ ms: Double) {
            if !rows.contains(where: { $0.name == name }) {
                rows.append(NextGenRow(name: name, detail: detail, images: Array(repeating: nil, count: n),
                                       ms: Array(repeating: nil, count: n)))
            }
            let k = rows.firstIndex { $0.name == name }!
            rows[k].images[i] = img
            rows[k].ms[i] = img == nil ? nil : ms
        }

        let frc = [(LabFrameRateConversion(width: w, height: h, quality: false), "normal"),
                   (LabFrameRateConversion(width: w, height: h, quality: true), "quality")]
        let vtFlow = [(LabVTOpticalFlow(width: w, height: h, quality: false), "normal"),
                      (LabVTOpticalFlow(width: w, height: h, quality: true), "quality")]
        for (e, q) in frc where e == nil { notes.append("VT frame rate conversion (\(q)) not available") }
        for (e, q) in vtFlow where e == nil { notes.append("VT optical flow (\(q)) not available") }
        let warp = try LabFlowWarp(device: renderer.device, library: renderer.shaderLibrary, width: w, height: h)
        let metalFX = LabMetalFXInterpolator(warp: warp)
        if metalFX == nil { notes.append("MetalFX frame interpolator could not be created") }
        if let f = vtFlow[0].0 { notes.append("VT optical flow size: \(f.flowWidth)×\(f.flowHeight) for \(w)×\(h)") }

        // First requests load models; give them time once so the timed runs don't include it.
        if let a = colour.rgb(runs[0][0].pixelBuffer), let b = colour.rgb(runs[0][2].pixelBuffer) {
            let (ta, tb) = (runs[0][0].ptsNs, runs[0][2].ptsNs)
            for (e, _) in frc { _ = e?.interpolate(a, b, earlierPTS: ta, laterPTS: tb, timeout: 30) }
            for (f, _) in vtFlow { _ = f?.flow(a, b, earlierPTS: ta, laterPTS: tb, timeout: 30) }
        }

        // Pass 1: frame rate conversion, flows, colour round trip, and the flow convention search.
        var roundTrip: [Double] = []
        var flows: [[(forward: CVPixelBuffer, backward: CVPixelBuffer, ms: Double)?]] = []
        var conventionPSNR: [LabFlowWarp.Convention: [Double]] = [:]
        // Candidate units: full-resolution pixels, or pixels of the flow buffer (frame width / flow width).
        let ratio = Float(w) / Float(vtFlow[0].0?.flowWidth ?? w / 8)
        let conventions = [1, -1, ratio, -ratio].flatMap { s in
            [false, true].map { LabFlowWarp.Convention(scale: s, swapped: $0) }
        }
        var frcErrors: [String: String] = [:]
        var conversionMs: [Double] = []
        for (i, run) in runs.enumerated() {
            let like = run[0].pixelBuffer
            let t0 = CACurrentMediaTime()
            let a = colour.rgb(run[0].pixelBuffer)
            conversionMs.append((CACurrentMediaTime() - t0) * 1000)
            guard let a, let b = colour.rgb(run[2].pixelBuffer) else {
                notes.append("Sample \(i): VideoToolbox colour conversion failed")
                flows.append([nil, nil])
                continue
            }
            if let img = show(a, like: like) { roundTrip.append(LabImage.psnr(img.luma, before[i].luma)) }
            for (e, q) in frc {
                guard let e else { continue }
                let r = e.interpolate(a, b, earlierPTS: run[0].ptsNs, laterPTS: run[2].ptsNs)
                if let err = r.error { frcErrors[q] = err.localizedDescription }
                put("VT frame rate conversion (\(q))", "VTFrameRateConversion, \(q) priority", i,
                    show(r.output, like: like), r.ms)
            }
            let f = vtFlow.map { $0.0?.flow(a, b, earlierPTS: run[0].ptsNs, laterPTS: run[2].ptsNs) }
            flows.append(f)
            guard let fn = f[0] else { continue }
            for c in conventions {
                guard warp.loadFlow(earlierRGB: a, laterRGB: b, forward: fn.forward, backward: fn.backward,
                                    convention: c) != nil,
                      let s = warp.synthesize(earlierRGB: a, laterRGB: b, phase: 0.5),
                      let img = show(s.0, like: like) else { continue }
                conventionPSNR[c, default: []].append(LabImage.psnr(img.luma, truthLuma[i]))
            }
        }
        notes.append(String(format: "Times for the VideoToolbox engines are the processor alone; each frame also has to be converted to 64-bit RGBA half (%.1f ms median here). The Apple ML time includes converting both frames to 420v.", Self.median(conversionMs)))
        for (q, e) in frcErrors.sorted(by: { $0.key < $1.key }) { notes.append("VT frame rate conversion (\(q)) error: \(e)") }
        let ranked = conventionPSNR.filter { $0.value.count == flows.compactMap { $0[0] }.count }
            .map { ($0.key, Self.mean($0.value)) }.sorted { $0.1 > $1.1 }
        if !ranked.isEmpty {
            notes.append("VT optical flow convention (mean PSNR through the app's synthesis): "
                + ranked.map { String(format: "%@ %.2f dB", $0.0.description, $0.1) }.joined(separator: ", ")
                + "; using \(ranked[0].0)")
        }

        // Pass 2: the app's synthesis on VideoToolbox flow, and the MetalFX motion convention search.
        let deltaTime = Float(runs[0][2].ptsNs - runs[0][0].ptsNs) / 1e9
        let motionScales: [(String, SIMD2<Float>)] = [
            ("pixels", SIMD2(1, 1)), ("pixels, negated", SIMD2(-1, -1)),
            ("normalised", SIMD2(1 / Float(w), 1 / Float(h))), ("normalised, negated", SIMD2(-1 / Float(w), -1 / Float(h))),
        ]
        var motionPSNR: [String: [Double]] = [:]
        let primed = ", history primed"
        if let best = ranked.first?.0 {
            for (i, run) in runs.enumerated() {
                let like = run[0].pixelBuffer
                guard let a = colour.rgb(run[0].pixelBuffer), let b = colour.rgb(run[2].pixelBuffer) else { continue }
                for (k, (_, q)) in vtFlow.enumerated() {
                    guard let f = flows[i][k],
                          let load = warp.loadFlow(earlierRGB: a, laterRGB: b, forward: f.forward, backward: f.backward,
                                                   convention: best),
                          let s = warp.synthesize(earlierRGB: a, laterRGB: b, phase: 0.5) else { continue }
                    put("VT optical flow (\(q)) + app synthesis", "VTOpticalFlow \(q) → this app's kernels", i,
                        show(s.0, like: like), f.ms + load + s.1)
                }
                guard let metalFX, let f = flows[i][0],
                      warp.loadFlow(earlierRGB: a, laterRGB: b, forward: f.forward, backward: f.backward,
                                    convention: best) != nil else { continue }
                for (label, scale) in motionScales {
                    for prime in [false, true] {
                        guard let r = metalFX.interpolate(earlierRGB: a, laterRGB: b, motionScale: scale,
                                                          deltaTime: deltaTime, primeHistory: prime),
                              let img = show(r.0, like: like) else { continue }
                        let key = label + (prime ? primed : "")
                        motionPSNR[key, default: []].append(LabImage.psnr(img.luma, truthLuma[i]))
                        if i == 0, label == "pixels", let later = show(b, like: like) {
                            notes.append(String(format: "MetalFX output on sample 0%@: %.1f dB against the earlier frame, %.1f dB against the later one",
                                                prime ? primed : "", LabImage.psnr(img.luma, before[i].luma),
                                                LabImage.psnr(img.luma, later.luma)))
                        }
                    }
                }
            }
        }
        let motionRanked = motionPSNR.map { ($0.key, Self.mean($0.value), $0.value.count) }.sorted { $0.1 > $1.1 }
        if !motionRanked.isEmpty {
            notes.append("MetalFX motion convention (mean PSNR): "
                + motionRanked.map { String(format: "%@ %.2f dB (%d)", $0.0, $0.1, $0.2) }.joined(separator: ", "))
        }

        // Pass 3: MetalFX with the best motion convention, kept for scoring and images.
        if let metalFX, let best = ranked.first?.0, let key = motionRanked.first?.0,
           let scale = motionScales.first(where: { $0.0 == (key.hasSuffix(primed) ? String(key.dropLast(primed.count)) : key) })?.1 {
            let prime = key.hasSuffix(primed)
            for (i, run) in runs.enumerated() {
                guard let a = colour.rgb(run[0].pixelBuffer), let b = colour.rgb(run[2].pixelBuffer),
                      let f = flows[i][0],
                      let load = warp.loadFlow(earlierRGB: a, laterRGB: b, forward: f.forward, backward: f.backward,
                                               convention: best),
                      let r = metalFX.interpolate(earlierRGB: a, laterRGB: b, motionScale: scale, deltaTime: deltaTime,
                                                  primeHistory: prime)
                else { continue }
                put("MetalFX frame interpolation", "MTLFXFrameInterpolator, VT flow as motion (\(key)), flat depth", i,
                    show(r.0, like: run[0].pixelBuffer), f.ms + load + r.1)
            }
        }
        return (rows, roundTrip.isEmpty ? nil : Self.mean(roundTrip))
    }

    // MARK: Helpers

    /// Colour bias, low-frequency PSNR and best ±1 px shift (see `Score`).
    struct Checks {
        var bias: [Double] = [], low: [Double] = []
        var shifts: [String: [Double]] = [:]

        mutating func add(_ luma: [Float], _ truth: [Float], _ w: Int, _ h: Int) {
            bias.append(LabImage.meanSigned(luma, truth))
            low.append(LabImage.psnr(LabImage.boxDown(luma, w, h, 8), LabImage.boxDown(truth, w, h, 8)))
            for (dx, dy) in [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)] {
                shifts["\(dx),\(dy)", default: []].append(LabImage.shiftedPSNR(luma, truth, w, h, dx: dx, dy: dy))
            }
        }

        func apply(to score: inout Score) {
            guard !bias.isEmpty else { return }
            let means = shifts.mapValues { ReplayLabTests.mean($0) }
            let best = means.max { $0.value < $1.value }!
            score.biasLuma = ReplayLabTests.mean(bias)
            score.lowFrequencyPSNR = ReplayLabTests.mean(low)
            score.bestShift = best.key
            score.bestShiftGainDB = best.value - means["0,0"]!
        }
    }

    static func config(_ mode: UpscalerMode, sharpness: Int, deband: Bool) -> MetalVideoRenderer.Config {
        var cfg = MetalVideoRenderer.Config()
        cfg.upscaler = mode
        cfg.sharpness = sharpness
        cfg.deband = deband
        cfg.ambient = false
        cfg.chromaUpsampling = true
        cfg.videoRange = .auto
        return cfg
    }

    static func render(_ renderer: MetalVideoRenderer, _ frames: [CVPixelBuffer], _ w: Int, _ h: Int,
                       _ cfg: MetalVideoRenderer.Config) -> [MetalVideoRenderer.OffscreenRenderResult] {
        renderer.benchmarkSequence(frames, width: w, height: h, config: cfg, warmupCount: 0)
    }

    static func mean(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    static func markdown(_ r: Report, width: Int, height: Int) -> String {
        func row(_ s: Score, sharp: Bool) -> String {
            let checks = String(format: " %+.2f | %.2f | %@ (%+.2f dB) |", s.biasLuma ?? 0, s.lowFrequencyPSNR ?? 0,
                                s.bestShift ?? "", s.bestShiftGainDB ?? 0)
            let sh = (sharp ? String(format: " %.2f |", s.sharpnessVsTruth ?? 0) : "") + checks
            return String(format: "| %@ | %.2f | %.4f |%@ %.1f | %@ |", s.name, s.psnr, s.ssim, sh, s.msMedian, s.detail)
        }
        var md = "# Replay lab\n\nReference: `\(r.reference)`  \nRun: \(r.created)  \n"
        md += "Samples: \(r.samples.count) runs of 3 unique frames at \(width)×\(height) "
        md += "(unique frames \(r.samples.map { String($0.uniqueIndex[1]) }.joined(separator: ", ")))\n\n"
        md += "## Upscalers (720p → 1080p, scored against the real 1080p frame)\n\n"
        md += "| Profile | PSNR dB | SSIM | Sharpness vs truth | Bias | Low-freq PSNR | Best shift | GPU ms | Renderer |\n"
        md += "|---|---|---|---|---|---|---|---|---|\n"
        md += r.upscalers.sorted { $0.psnr > $1.psnr }.map { row($0, sharp: true) }.joined(separator: "\n")
        md += "\n\n## Frame generation (middle frame from its neighbours, scored against the real one)\n\n"
        md += "| Engine | PSNR dB | SSIM | Bias | Low-freq PSNR | Best shift | ms | |\n|---|---|---|---|---|---|---|---|\n"
        md += r.frameGen.sorted { $0.psnr > $1.psnr }.map { row($0, sharp: false) }.joined(separator: "\n")
        let byMotion = r.samples.sorted { $0.motion < $1.motion }
        md += "\n\nPer sample, least motion first (PSNR dB):\n\n| Sample | Motion | "
        md += r.frameGen.map(\.name).joined(separator: " | ") + " |\n|---|---|" + r.frameGen.map { _ in "---|" }.joined() + "\n"
        for s in byMotion {
            md += String(format: "| %d | %.1f |", s.sample, s.motion)
            for e in r.frameGen {
                let k = (e.samples ?? Array(0..<e.psnrPerSample.count)).firstIndex(of: s.sample)
                md += k.map { String(format: " %.1f |", e.psnrPerSample[$0]) } ?? " – |"
            }
            md += "\n"
        }
        if let c = r.calibrationPhase0PSNR {
            md += String(format: "\n\nCalibration: Metal optical flow at phase 0 vs the earlier frame: %.1f dB ", c)
            md += "(the two colour paths agree when this is high; scores above that level can't be told apart).\n"
        }
        if let c = r.colourRoundTripPSNR {
            md += String(format: "\nColour round trip for the VideoToolbox and MetalFX engines (yuvs → 64-bit RGBA half → yuvs): %.1f dB.\n", c)
        }
        md += "\nTimes depend on what else the Mac is doing; the scores don't.\n\n"
        md += r.notes.map { "- \($0)" }.joined(separator: "\n") + "\n"
        return md
    }
}

// MARK: - Frame-exact reader

enum LabFrames {
    struct Frame {
        let pixelBuffer: CVPixelBuffer
        let ptsNs: Int64
        let decodedIndex: Int
        let uniqueIndex: Int
    }

    /// Decodes `url` in order and returns `count` runs of `run` consecutive unique frames, the i-th starting at unique
    /// frame `skip + i * stride`. Frames are copied out of the decoder's pool.
    static func uniqueRuns(url: URL, run: Int, count: Int, stride: Int, skip: Int) async throws -> [[Frame]] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr8_yuvs,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        defer { reader.cancelReading() }

        var runs: [[Frame]] = Array(repeating: [], count: count)
        var lastSig: [UInt8]?
        var unique = -1, decoded = -1
        let lastWanted = skip + (count - 1) * stride + run - 1
        while unique < lastWanted, let sample = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            decoded += 1
            let sig = FrameGenerator.lumaSignature(pb)
            if let last = lastSig, FrameGenerator.isSameFrame(last, sig) { continue }
            lastSig = sig
            unique += 1
            let offset = unique - skip
            guard offset >= 0, offset % stride < run, offset / stride < count, let copy = copyBuffer(pb) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            runs[offset / stride].append(Frame(pixelBuffer: copy, ptsNs: Int64(pts.seconds * 1e9),
                                               decodedIndex: decoded, uniqueIndex: unique))
        }
        return runs.filter { $0.count == run }
    }

    static func makeBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        CVPixelBufferCreate(nil, width, height, format, attrs as CFDictionary, &pb)
        return pb
    }

    /// Deep copy of a packed (non-planar) pixel buffer, attachments included.
    static func copyBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        guard !CVPixelBufferIsPlanar(src),
              let dst = makeBuffer(width: w, height: h, format: CVPixelBufferGetPixelFormatType(src)) else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let sb = CVPixelBufferGetBytesPerRow(src), db = CVPixelBufferGetBytesPerRow(dst)
        for y in 0..<h { memcpy(d + y * db, s + y * sb, min(sb, db)) }
        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    /// Area-average downscale in the same pixel format (VideoToolbox), attachments kept.
    static func downscale(_ src: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session,
              let dst = makeBuffer(width: width, height: height, format: CVPixelBufferGetPixelFormatType(src)) else { return nil }
        defer { VTPixelTransferSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DownsamplingMode, value: kVTDownsamplingMode_Average)
        guard VTPixelTransferSessionTransferImage(session, from: src, to: dst) == noErr else { return nil }
        CVBufferPropagateAttachments(src, dst)
        return dst
    }
}

// MARK: - Images and scores

struct LabImage {
    let width: Int, height: Int
    var bgra: [UInt8]

    init(width: Int, height: Int, bgra: [UInt8]) {
        self.width = width; self.height = height; self.bgra = bgra
    }

    /// Copies a `32BGRA` pixel buffer.
    init(bgra pb: CVPixelBuffer) {
        width = CVPixelBufferGetWidth(pb); height = CVPixelBufferGetHeight(pb)
        bgra = [UInt8](repeating: 0, count: width * height * 4)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(pb), row = width * 4, h = height
        bgra.withUnsafeMutableBytes { dst in
            for y in 0..<h { memcpy(dst.baseAddress! + y * row, base + y * bpr, row) }
        }
    }

    /// Reads back an `rgb10a2Unorm` texture (the optical-flow output) as 8-bit BGRA.
    init?(rgb10a2 tex: MTLTexture, device: MTLDevice, queue: MTLCommandQueue) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: tex.pixelFormat, width: tex.width,
                                                         height: tex.height, mipmapped: false)
        d.storageMode = .shared
        d.usage = [.shaderRead]
        guard tex.pixelFormat == .rgb10a2Unorm, let shared = device.makeTexture(descriptor: d),
              let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: tex, to: shared)
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        let n = tex.width * tex.height
        var words = [UInt32](repeating: 0, count: n)
        words.withUnsafeMutableBytes {
            shared.getBytes($0.baseAddress!, bytesPerRow: tex.width * 4,
                            from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
        }
        var out = [UInt8](repeating: 255, count: n * 4)
        func to8(_ v: UInt32) -> UInt8 { UInt8((Float(v & 0x3FF) * 255 / 1023).rounded()) }
        for i in 0..<n {
            let v = words[i]
            out[i * 4] = to8(v >> 20)
            out[i * 4 + 1] = to8(v >> 10)
            out[i * 4 + 2] = to8(v)
        }
        self.init(width: tex.width, height: tex.height, bgra: out)
    }

    /// BT.709 luma on a 0–255 scale.
    var luma: [Float] {
        let n = width * height
        var y = [Float](repeating: 0, count: n)
        bgra.withUnsafeBufferPointer { p in
            y.withUnsafeMutableBufferPointer { o in
                for i in 0..<n {
                    o[i] = 0.0722 * Float(p[i * 4]) + 0.7152 * Float(p[i * 4 + 1]) + 0.2126 * Float(p[i * 4 + 2])
                }
            }
        }
        return y
    }

    func cropped(_ r: (x: Int, y: Int, w: Int, h: Int)) -> LabImage {
        var out = [UInt8](repeating: 0, count: r.w * r.h * 4)
        for y in 0..<r.h {
            let src = ((r.y + y) * width + r.x) * 4
            out.replaceSubrange(y * r.w * 4..<(y + 1) * r.w * 4, with: bgra[src..<src + r.w * 4])
        }
        return LabImage(width: r.w, height: r.h, bgra: out)
    }

    static func average(_ a: LabImage, _ b: LabImage) -> LabImage {
        LabImage(width: a.width, height: a.height,
                 bgra: zip(a.bgra, b.bgra).map { UInt8((UInt16($0) + UInt16($1) + 1) / 2) })
    }

    /// Grey image of |luma(a) − luma(b)| × gain.
    static func difference(_ a: LabImage, _ b: LabImage, gain: Float) -> LabImage {
        let la = a.luma, lb = b.luma
        var out = [UInt8](repeating: 255, count: la.count * 4)
        for i in 0..<la.count {
            let v = UInt8(min(255, abs(la[i] - lb[i]) * gain))
            out[i * 4] = v; out[i * 4 + 1] = v; out[i * 4 + 2] = v
        }
        return LabImage(width: a.width, height: a.height, bgra: out)
    }

    static func psnr(_ a: [Float], _ b: [Float]) -> Double {
        var sum = 0.0
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                for i in 0..<pa.count { let d = Double(pa[i] - pb[i]); sum += d * d }
            }
        }
        let mse = sum / Double(a.count)
        return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
    }

    static func meanSigned(_ a: [Float], _ b: [Float]) -> Double {
        var sum = 0.0
        for i in 0..<a.count { sum += Double(a[i] - b[i]) }
        return sum / Double(a.count)
    }

    /// Averages `k`×`k` blocks: only the coarse picture (brightness, colour, position) is left.
    static func boxDown(_ l: [Float], _ w: Int, _ h: Int, _ k: Int) -> [Float] {
        let ow = w / k, oh = h / k
        var out = [Float](repeating: 0, count: ow * oh)
        for oy in 0..<oh {
            for ox in 0..<ow {
                var s: Float = 0
                for y in oy * k..<(oy + 1) * k { for x in ox * k..<(ox + 1) * k { s += l[y * w + x] } }
                out[oy * ow + ox] = s / Float(k * k)
            }
        }
        return out
    }

    /// PSNR of `a` moved by (dx, dy) pixels against `b`, over the interior both cover (a 2 px border is left out,
    /// so every shift is scored on the same pixels).
    static func shiftedPSNR(_ a: [Float], _ b: [Float], _ w: Int, _ h: Int, dx: Int, dy: Int) -> Double {
        var sum = 0.0, n = 0
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                let d = Double(a[(y - dy) * w + (x - dx)] - b[y * w + x])
                sum += d * d
                n += 1
            }
        }
        let mse = sum / Double(n)
        return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
    }

    static func meanAbsDiff(_ a: [Float], _ b: [Float]) -> Double {
        var sum = 0.0
        for i in 0..<a.count { sum += Double(abs(a[i] - b[i])) }
        return sum / Double(a.count)
    }

    /// Mean SSIM over 8×8 windows every 4 pixels (summed-area tables, constants for a 0–255 range).
    static func ssim(_ a: [Float], _ b: [Float], _ w: Int, _ h: Int, window: Int = 8, step: Int = 4) -> Double {
        let W = w + 1, size = W * (h + 1)
        var sa = [Double](repeating: 0, count: size), sb = sa, saa = sa, sbb = sa, sab = sa
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in
            sa.withUnsafeMutableBufferPointer { ta in sb.withUnsafeMutableBufferPointer { tb in
                saa.withUnsafeMutableBufferPointer { taa in sbb.withUnsafeMutableBufferPointer { tbb in
                    sab.withUnsafeMutableBufferPointer { tab in
                        for y in 0..<h {
                            var ra = 0.0, rb = 0.0, raa = 0.0, rbb = 0.0, rab = 0.0
                            for x in 0..<w {
                                let va = Double(pa[y * w + x]), vb = Double(pb[y * w + x])
                                ra += va; rb += vb; raa += va * va; rbb += vb * vb; rab += va * vb
                                let i = (y + 1) * W + x + 1
                                ta[i] = ta[i - W] + ra; tb[i] = tb[i - W] + rb
                                taa[i] = taa[i - W] + raa; tbb[i] = tbb[i - W] + rbb; tab[i] = tab[i - W] + rab
                            }
                        }
                    }
                }}
            }}
        }}
        let n = Double(window * window), c1: Double = 6.5025, c2: Double = 58.5225   // (0.01·255)², (0.03·255)²
        var total = 0.0, count = 0
        for y in Swift.stride(from: 0, through: h - window, by: step) {
            for x in Swift.stride(from: 0, through: w - window, by: step) {
                let i00 = y * W + x, i01 = y * W + x + window, i10 = (y + window) * W + x, i11 = (y + window) * W + x + window
                func box(_ t: [Double]) -> Double { t[i11] - t[i01] - t[i10] + t[i00] }
                let ma = box(sa) / n, mb = box(sb) / n
                let va = box(saa) / n - ma * ma, vb = box(sbb) / n - mb * mb, cov = box(sab) / n - ma * mb
                total += ((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2))
                count += 1
            }
        }
        return count == 0 ? 0 : total / Double(count)
    }

    /// Mean absolute horizontal plus vertical luma gradient.
    static func gradientEnergy(_ l: [Float], _ w: Int, _ h: Int) -> Float {
        var sum: Float = 0
        for y in 0..<(h - 1) {
            for x in 0..<(w - 1) {
                let i = y * w + x
                sum += abs(l[i + 1] - l[i]) + abs(l[i + w] - l[i])
            }
        }
        return sum / Float((w - 1) * (h - 1))
    }

    /// The crop (on a half-crop grid) with the most detail in `a`, or the most change between `a` and `b`.
    static func busiestCrop(_ a: [Float], _ b: [Float]?, _ w: Int, _ h: Int, cropW: Int, cropH: Int)
        -> (x: Int, y: Int, w: Int, h: Int) {
        var best = (x: 0, y: 0, w: cropW, h: cropH), bestScore: Float = -1
        for y0 in Swift.stride(from: 0, through: h - cropH, by: cropH / 2) {
            for x0 in Swift.stride(from: 0, through: w - cropW, by: cropW / 2) {
                var s: Float = 0
                for y in Swift.stride(from: y0, to: y0 + cropH - 1, by: 2) {
                    for x in Swift.stride(from: x0, to: x0 + cropW - 1, by: 2) {
                        let i = y * w + x
                        s += b.map { abs(a[i] - $0[i]) } ?? (abs(a[i + 1] - a[i]) + abs(a[i + w] - a[i]))
                    }
                }
                if s > bestScore { bestScore = s; best = (x0, y0, cropW, cropH) }
            }
        }
        return best
    }

    func cgImage() -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bgra) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                                | CGImageAlphaInfo.noneSkipFirst.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Labelled tiles, `columns` across, each scaled `scale`× without smoothing.
    static func writeGrid(_ tiles: [(String, LabImage)], columns: Int, scale: Int, to url: URL) throws {
        guard let first = tiles.first?.1 else { return }
        let tw = first.width * scale, th = first.height * scale, label = 30, gap = 6
        let rows = (tiles.count + columns - 1) / columns
        let W = columns * tw + (columns + 1) * gap, H = rows * (th + label) + (rows + 1) * gap
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.interpolationQuality = .none
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 18, nil)
        for (n, (title, img)) in tiles.enumerated() {
            let col = n % columns, row = n / columns
            let x = gap + col * (tw + gap)
            let top = H - gap - row * (th + label + gap)          // CoreGraphics y grows upward
            if let cg = img.cgImage() {
                ctx.draw(cg, in: CGRect(x: x, y: top - label - th, width: tw, height: th))
            }
            let text = NSAttributedString(string: title, attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 1, alpha: 1),
            ])
            ctx.textPosition = CGPoint(x: x + 4, y: top - label + 8)
            CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
        }
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
}

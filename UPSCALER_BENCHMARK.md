# CastLight Upscaler Benchmarks & Visual Comparisons (`1080p → 1440p`)

Systematic evaluation of real-time and hardware upscaling pipelines integrated into **CastLight** for live wired console HDMI capture (**Xbox Series S** `1920×1080` → Apple Silicon **M4** `2560×1440` display).

All measurements, GPU timings, and Before/After images below were rendered through CastLight's real off-screen Metal pipeline (`convert → upscale → RCAS / Deband → 32BGRA` via [`MetalVideoRenderer`](Sources/Render/MetalVideoRenderer.swift)) against captured GTA VI Xbox Series S frames and sequential gameplay motion.

> **Naming note:** "RCAS" in this report is CastLight's own sharpening pass. It uses AMD CAS's contrast-adaptive
> amplitude on a 5-tap cross; it is not a port of FidelityFX RCAS. The app now calls it **CAS**. The numbers are unchanged.

---

## Executive Summary & Verdicts

| Upscaler (`UpscalerMode`) | Pipeline Architecture | License | Avg GPU Time (`1080p→1440p`) | Static Scene Edge Steepness (`grad²`) | Moving Clip Edge Steepness (`seq_moto`) | Grain / Halo Discipline | Best Use Case & Verdict |
|---|---|---|---|---|---|---|---|
| **Raw Bilinear** (`.off`) | Hardware linear sampler | Built-in | `0.60 ms` | `0.49` | `0.18` | Baseline soft | Zero-overhead baseline (`BEFORE` reference). |
| **Apple MetalFX Spatial + RCAS 5** (`.metalFXSpatial`) | `MTLFXSpatialScaler` (`.perceptual`) + 5-tap FidelityFX RCAS | Apple SDK | `2.08–3.22 ms` | `1.29` | **`0.58`** | Amplifies film grain / stucco speckles | **Best for maximum gritty micro-detail pop** on outdoor environments & textures. |
| **NVIDIA NIS v1.0.3** (`.nvidiaNIS`) | 6-tap 64-phase directional scaler (`0°/45°/90°/135°`) + LTI directional USM (`nvidia_nis_scaler`) | **MIT** | **`2.12–2.70 ms`** | **`1.24` (Sharp 5)** / **`1.70` (Sharp 8)** | **`0.54`** | **`31%` lower Laplacian noise** on flat surfaces | **🏆 Best overall balance** — matches/beats MetalFX edge crispness (`+32%` at Sharp 8) with clean flat walls & razor-sharp HUD/sign typography. |
| **AMD FSR 1.0 EASU + RCAS** (`.fsr1`) | 12-tap elliptical Lanczos2 `[min4, max4]` clamp (`fsr1_easu`) + FidelityFX RCAS | **MIT** | `2.10–2.70 ms` | `0.74` (RCAS 5) / `0.96` (RCAS 9) | `0.41` | Zero edge ringing; softest grain | **Best ringing-free clean image** when tuned to **RCAS `8–9`** (recommended when scenes have heavy film grain). |
| **Apple MetalFX Temporal** *(Benchmarked & removed)* | 4-level GPU Pyramidal Optical Flow + `MTLFXTemporalScaler` | Apple SDK | `10.58 ms` | `0.65` | `0.17` | Blurs unjittered HDMI frames | **Removed from live picker.** Requires game-engine subpixel jitter; compressed unjittered HDMI blurs below bilinear while costing `4×` GPU time. |
| **Apple VideoToolbox 8K ML SR** *(Probed only)* | `VTSuperResolutionScalerConfiguration` (`scaleFactor = 4`, `.video`, `64RGBAHalf`) | Apple SDK (macOS 26+) | `1671.5–2127.2 ms` (`~0.6 FPS`) | — | — | Offline video model | **Unsuitable for live play.** On M4, only `4×` (`1080p→8K`) is exposed (whereas `VTLowLatencySuperResolutionScalerConfiguration` is capped at `≤1280px`). |

---

## Test Setup, Inputs & Quantitative Metrics

- **Hardware & OS:** Apple Silicon **M4** (24 GB unified memory), macOS `26.5`, built with Xcode / Swift `6.0`.
- **Execution Path:** [`MetalVideoRenderer.benchmarkSequence`](Sources/Render/MetalVideoRenderer.swift) executes the complete GPU pass (`convert → upscale → RCAS/deband → present`) inside a single `MTLCommandBuffer` per frame, warmed up before timing (`cmd.gpuEndTime - cmd.gpuStartTime`).
- **Captured Xbox Series S Test Inputs (`1920×1080` → `2560×1440`):**
  1. `01_store_native1080p`: Native untouched `1920×1080` interior capture ([`before-1080p-raw.jpg`](.github/images/before-1080p-raw.jpg)) — small HUD digits (`$806`), UI prompt (`CHANGING ROOM`), fabric weaves, hair, glossy sunglasses rack (`STAY COOL`).
  2. `02_liquor_daylight`: Daylight storefront & corrugated metal roof (downsampled cleanly to `1080p` from raw session pair `2026-12-13_18-56-39/before_003.png`).
  3. `03_convenience_text`: High-frequency convenience store interior (`Redwood Special Edition`, `VAPEAMIN` shelf labels, painted wall, denim seams — from `before_005.png`).
  4. `04_highway_night`: Low-light highway driving with dark shadows, taillights, sky gradient (`before_011.png`).
  5. `seq_moto` (**16 consecutive moving frames**): Extracted at `30 fps`, `1920×1080` from `CastLight_2026-12-13_18-00-00.mp4` (`DIRT MERCHANTS` neon sign, license plate `FMG 840`, oncoming truck headlights, foliage against dusk sky).
- **Quality & Correctness Metrics:**
  - **L1 Sharpness** (`DiagnosticsRecorder.analyzeQuality`): mean `|I(x+1,y) - I(x,y)| + |I(x,y+1) - I(x,y)|`.
  - **Edge Steepness (`grad²`):** `1000 × (mean(dx²) + mean(dy²))` — directly measures how tightly a filter reconstructs step/diagonal edges compared to blurry linear transitions.
  - **Laplacian Noise Energy (`Laplacian`):** `mean(|-4·I + N + S + E + W|)` — exposes high-frequency grain amplification and halo overshoot on flat regions.
  - **Sub-pixel Alignment Check:** Comparing unshifted `MAE` vs `±1 px` pixel shifts against raw Bilinear confirmed **0.00 px spatial drift** (`MAE = 0.406` vs `±1 px = 1.70` for FSR 1.0; `MAE = 0.294` vs `±1 px = 1.69` for NIS).

---

## Technology Deep Dives & Visual Comparisons

### Technology #1 — AMD FidelityFX FSR 1.0 (`EASU + RCAS`, MIT License)

**How It Works in CastLight:**
- Implemented clean-room from AMD GPUOpen's MIT-licensed FidelityFX FSR 1.0 specification (`FsrEasuF`) inside [`fsr1_easu`](Resources/Shaders.metal) and wired via [`upscaleFSR1`](Sources/Render/MetalVideoRenderer.swift).
- **12-Tap Edge-Adaptive Spatial Upsampling (EASU):** Samples a `12`-tap neighborhood (`b, c, e, f, g, h, i, j, k, l, n, o`) using exact integer `inTex.read(clamp(...))` reads (eliminating floating-point `gather` quad boundary drift). Computes approximate luma gradients and length, stretches an elliptical Lanczos2 kernel along the dominant edge orientation, and **strictly clamps** the interpolated pixel to `[min4, max4]` of the 4 nearest input texels (`f, g, j, k`) for **zero ringing**.
- **RCAS Synergy:** Per AMD's spec, EASU is intentionally non-overshooting and expects a contrast-adaptive sharpening pass afterward. CastLight's existing `present_fragment` FidelityFX RCAS pass naturally chains right after `fsr1_easu`. Note that `MetalFX Spatial` pre-sharpens internally (so CastLight defaults `RCAS = 5`, lobe `0.09`), whereas **FSR 1.0 benefits noticeably from `RCAS = 8–9`** (lobe `0.144–0.162`, near AMD's `0.1875` spec).

**Observations:**
- Compared to `Raw 1080p Bilinear`, `FSR 1.0 EASU` increases edge steepness (`grad²`) by **`+28% to +32%` even with `RCAS 0`**, visibly smoothing staircase aliasing on diagonal edges (`CHANGING ROOM` hanger icon, `$806` HUD outline).
- With `RCAS 9`, typography (`$806`, `Redwood`, `VAPEAMIN`) is clean and natural, avoiding the painted-wall speckling seen on `MetalFX + RCAS 5`, though micro-detail pop stays slightly softer (`grad² 0.96` vs `1.29` on Scene 1).

![Tech 1 Store Comparison: Raw 1080p vs MetalFX + RCAS 5 vs AMD FSR 1.0 + RCAS 9](.github/images/benchmarks/tech1_fsr1_store_comparison.png)

![Tech 1 Detail Audit: Redwood counter, Vapeamin shelf, and Liquor store sign across RCAS 5 and RCAS 9](.github/images/benchmarks/tech1_fsr1_detail_audit.png)

**Verdict:** Solid `~2.1–2.7 ms` option for players who want **ringing-free, clean anti-aliased edges** on grainy 1080p games; pair with `RCAS 8–9`.

---

### Technology #2 — NVIDIA Image Scaling v1.0.3 (`NVIDIA NIS`, MIT License)

**How It Works in CastLight:**
- Implemented clean-room from NVIDIA's MIT-licensed Image Scaling SDK v1.0.3 (`NVScaler` / `NIS_Config.h`) inside [`nvidia_nis_scaler`](Resources/Shaders.metal) and wired via [`upscaleNIS`](Sources/Render/MetalVideoRenderer.swift).
- **Tiled Directional Classification:** Loads a `32×24` output tile (`40×32` padded input luminance patch in `threadgroup` shared memory) and computes a `4`-way edge map classifying every `2×2` neighborhood along **`0°` (horizontal), `45°`, `90°`, and `135°`**.
- **6-Tap Directional Polynomial Filtering + Fused Anisotropic USM:** Evaluates 64-phase cubic/Lanczos interpolation tables (`nis_coef_scale[64][6]`) and unsharp masking weights (`nis_coef_usm[64][6]`) perpendicular to the detected edge angle, modulated by **LTI (`nis_calc_lti`) contrast-ratio anti-ringing** and midtone/luma attenuation (`kSharpStartY = 0.45`).
- **No Double-Sharpening:** CastLight's `Sharpening` slider (`0–10`) maps `0.0–1.0` directly into `NISParams` (`NVScalerUpdateConfig`), while `present_fragment` automatically skips redundant isotropic RCAS (`skipRCAS = true`).

**Observations:**
- **`NVIDIA NIS (Sharp 5)`** achieved nearly identical edge steepness to `MetalFX + RCAS 5` (`grad² 1.24` vs `1.29` on Scene 1; `3.45` vs `3.59` on Scene 3) while reducing high-frequency Laplacian noise by **`31%`** (`0.0184` vs `0.0266` on Scene 1; `0.0326` vs `0.0471` on Scene 3). Visually, painted walls and cardboard backgrounds stay clean while `Redwood`, `VAPEAMIN`, and `$806` snap cleanly.
- **`NVIDIA NIS (Sharp 8)`** pushed edge steepness to **`1.70`** on Scene 1 and **`4.74`** on Scene 3 (**`+32%` steeper than `MetalFX + RCAS 5`**) while **still** staying lower in Laplacian noise than `MetalFX + RCAS 5` (`0.0214` vs `0.0266`).

![Tech 2 Store Comparison: Raw 1080p vs MetalFX Spatial vs NVIDIA NIS Sharp 5](.github/images/benchmarks/tech2_nis_store_comparison.png)

![Tech 2 Head-to-Head Matrix: MetalFX + RCAS 5 vs FSR 1.0 + RCAS 9 vs NVIDIA NIS Sharp 5 and Sharp 8](.github/images/benchmarks/tech2_nis_head_to_head.png)

**Verdict:** 🏆 **Winner for overall picture quality & sharpness-to-noise ratio** at **`2.1–2.7 ms` GPU**. Recommended default for crisp HUDs, signs, and balanced textures (`Sharpness 5–7`).

---

### Technology #3 — Apple `MetalFX Temporal` + GPU Optical Flow (`MTLFXTemporalScaler`)

**How It Works in CastLight:**
- Uses Apple's [`MTLFXTemporalScaler`](Sources/Render/MetalVideoRenderer.swift) fed by a single-pass, unidirectional (`curr → prev`) 4-level GPU pyramidal optical flow estimator reusing CastLight's existing Compute kernels (`rgb_to_luma`, `luma_downsample_2x`, `optical_flow_match`, `optical_flow_smooth_upscale`, `fill_uniform_depth`) inside the same `MTLCommandBuffer`.
- Motion vectors match MetalFX's exact coordinate convention (`(-dx, -dy)` displacement from `curr` back to `prev` at `motionVectorScaleX/Y = 1.0`), with `reset` triggered automatically on mode switch or resolution change.

**Observations (16-Frame Moving Sequence `seq_moto` + Static Scenes):**
- **Static frames:** With `0` camera motion and `jitterOffset = (0, 0)`, `MTLFXTemporalScaler` acts as a soft temporal filter (`grad² 0.65` with RCAS 5 vs `1.29` MetalFX Spatial and `1.24` NIS Sharp 5).
- **Real moving motorcycle sequence (`seq_moto`, Frame 16):** Even after 16 frames of smooth camera pan/forward travel, **`MetalFX Temporal + RCAS 5`** dropped to **`grad² 0.1749`** — **softer than Raw Bilinear (`0.1829`)**, softening neon signage (`DIRT MERCHANTS`), license plate (`FMG 840`), and headlights while taking **`10.58 ms` GPU** (`4×` slower than Spatial/NIS).
- **Root Cause:** Temporal upscalers like `MTLFXTemporalScaler` (DLSS/FSR2 class) require **sub-pixel camera jitter matrices (`jitterOffsetX/Y`)**, exact engine velocity buffers, and per-pixel depth buffers from inside a 3D game engine to resolve sub-pixel detail across frames. Over an HDMI capture link, frames arrive post-rasterization, compressed, and unjittered — so reprojecting history with estimated optical flow smears fine details.

![Tech 3 Motion Comparison: Raw 1080p vs NVIDIA NIS Sharp 5 vs MetalFX Temporal on Frame 16](.github/images/benchmarks/tech3_temporal_motion_comparison.png)

![Tech 3 Motion Head-to-Head: MetalFX Spatial vs FSR 1.0 vs NVIDIA NIS vs MetalFX Temporal](.github/images/benchmarks/tech3_temporal_head_to_head.png)

**Verdict:** **Removed from the live CastLight picker** after benchmarking; spatial reconstruction (`NVIDIA NIS` / `MetalFX Spatial` / `AMD FSR 1.0`) is dramatically sharper and `4×` faster for HDMI capture cards.

---

### Hardware Probe — Apple VideoToolbox ML Super-Resolution (`VTSuperResolution`)

Tested both macOS 26 VideoToolbox Super-Resolution APIs directly on the Apple M4:

1. **`VTLowLatencySuperResolutionScalerConfiguration`** *(existing `videoToolboxPlusMetalFX` stage)*:
   - `supportedScaleFactors(frameWidth: 1280, frameHeight: 720)` → **`[1.5]`** (`720p → 1080p`, real-time fast).
   - `supportedScaleFactors(frameWidth: 1920, frameHeight: 1080)` → **`[]` (unsupported above `1280px` width)**.
2. **`VTSuperResolutionScalerConfiguration`** *(macOS 26 Temporal ML SR, supports up to `1920×1080` `.video`)*:
   - `VTSuperResolutionScalerConfiguration.isSupported` → `true`, model asset status `Ready` (`pct: 1.0`).
   - Only supported scale factor on M4: **`[4]`** (`1920×1080 → 7680×4320`, `64RGBAHalf`). `scaleFactor: 2` returns `nil` (`unsupported scaleFactor`).
   - Direct timing benchmark (`1080p → 8K`, sequential `.normal` quality):
     - Frame 0: **`2127.18 ms`**
     - Frame 1: **`1684.50 ms`**
     - Frame 2: **`1671.51 ms`** (`~0.6 FPS`)

**Verdict:** Strictly an offline export processor at `1080p` due to mandatory `4×` (`8K`) tensor execution; **not viable for 60 fps live HDMI gameplay**. (Use `videoToolboxPlusMetalFX` only when capturing `720p` inputs such as Switch / retro consoles.)

---

## Complete Quantitative Results (`1920×1080 → 2560×1440`)

### 1. Static Xbox Series S GTA VI Captures (Averaged over 6 runs post-warmup)

| Scene | Mode | GPU Time (`ms`) | L1 Sharpness | Edge Steepness (`grad²`) | Laplacian Noise | Mean Luma |
|---|---|---:|---:|---:|---:|---:|
| **`01_store_native1080p`** | Raw 1080p Bilinear | `0.60 ms` | `0.01155` | `0.4928` | `0.00834` | `0.2092` |
| **`01_store_native1080p`** | MetalFX Spatial (`RCAS 0`) | `1.59 ms` | `0.01755` | `0.9867` | `0.01829` | `0.2089` |
| **`01_store_native1080p`** | AMD FSR 1.0 EASU (`RCAS 0`) | `2.02 ms` | `0.01234` | `0.6318` | `0.01007` | `0.2091` |
| **`01_store_native1080p`** | NVIDIA NIS (`Sharp 0`) | `2.09 ms` | `0.01241` | `0.5764` | `0.00942` | `0.2091` |
| **`01_store_native1080p`** | MetalFX Spatial + `RCAS 5` | `2.08 ms` | `0.02241` | `1.2909` | `0.02662` | `0.2089` |
| **`01_store_native1080p`** | AMD FSR 1.0 + `RCAS 5` | `2.63 ms` | `0.01507` | `0.7436` | `0.01479` | `0.2091` |
| **`01_store_native1080p`** | AMD FSR 1.0 + `RCAS 9` | `2.10 ms` | `0.01768` | `0.9550` | `0.01878` | `0.2091` |
| **`01_store_native1080p`** | **NVIDIA NIS (`Sharp 5`)** | `2.12 ms` | `0.01750` | `1.2362` | `0.01835` | `0.2091` |
| **`01_store_native1080p`** | **NVIDIA NIS (`Sharp 8`)** | `2.38 ms` | `0.01956` | **`1.6976`** | `0.02141` | `0.2091` |
| **`01_store_native1080p`** | MetalFX Temporal + `RCAS 5` | — | — | `0.6515` | `0.01345` | — |
| **`02_liquor_daylight`** | Raw 1080p Bilinear | `0.71 ms` | `0.01811` | `0.8256` | `0.01352` | `0.3167` |
| **`02_liquor_daylight`** | MetalFX Spatial + `RCAS 5` | `2.67 ms` | `0.03573` | `2.3541` | `0.04216` | `0.3163` |
| **`02_liquor_daylight`** | AMD FSR 1.0 + `RCAS 9` | `2.03 ms` | `0.02655` | `1.6368` | `0.02747` | `0.3166` |
| **`02_liquor_daylight`** | **NVIDIA NIS (`Sharp 5`)** | `2.68 ms` | `0.02687` | `2.1382` | `0.02781` | `0.3165` |
| **`02_liquor_daylight`** | **NVIDIA NIS (`Sharp 8`)** | `2.08 ms` | `0.03095` | **`2.9784`** | `0.03376` | `0.3165` |
| **`02_liquor_daylight`** | MetalFX Temporal + `RCAS 5` | — | — | `1.1521` | `0.01803` | — |
| **`03_convenience_text`** | Raw 1080p Bilinear | `0.71 ms` | `0.02303` | `1.4041` | `0.01625` | `0.4326` |
| **`03_convenience_text`** | MetalFX Spatial + `RCAS 5` | `2.65 ms` | `0.04176` | `3.5937` | `0.04712` | `0.4319` |
| **`03_convenience_text`** | AMD FSR 1.0 + `RCAS 9` | `2.69 ms` | `0.03167` | `2.6791` | `0.03147` | `0.4322` |
| **`03_convenience_text`** | **NVIDIA NIS (`Sharp 5`)** | `2.70 ms` | `0.03222` | `3.4544` | `0.03260` | `0.4318` |
| **`03_convenience_text`** | **NVIDIA NIS (`Sharp 8`)** | `2.12 ms` | `0.03663` | **`4.7355`** | `0.03939` | `0.4317` |
| **`03_convenience_text`** | MetalFX Temporal + `RCAS 5` | — | — | `1.9190` | `0.02224` | — |
| **`04_highway_night`** | Raw 1080p Bilinear | `0.74 ms` | `0.00754` | `0.2122` | `0.00814` | `0.0883` |
| **`04_highway_night`** | MetalFX Spatial + `RCAS 5` | `2.53 ms` | `0.01524` | `0.5787` | `0.01944` | `0.0884` |
| **`04_highway_night`** | AMD FSR 1.0 + `RCAS 9` | `2.25 ms` | `0.01110` | `0.4319` | `0.01391` | `0.0883` |
| **`04_highway_night`** | **NVIDIA NIS (`Sharp 5`)** | `2.47 ms` | `0.01069` | `0.5733` | `0.01371` | `0.0884` |
| **`04_highway_night`** | **NVIDIA NIS (`Sharp 8`)** | `3.00 ms` | `0.01162` | **`0.7870`** | `0.01522` | `0.0884` |

### 2. Moving Gameplay Sequence (`seq_moto`: 16 Consecutive `1080p` Frames)

| Mode | Avg GPU Time (Frames 3–16) | Frame 8 `grad²` / `Lap` | Frame 16 `grad²` / `Lap` |
|---|---:|---|---|
| Raw 1080p Bilinear | `1.06 ms` | `0.1748` / `0.00566` | `0.1829` / `0.00552` |
| MetalFX Spatial (`RCAS 0`) | `2.02 ms` | `0.4302` / `0.01306` | `0.4229` / `0.01218` |
| **MetalFX Spatial + `RCAS 5`** | `3.22 ms` | **`0.6053`** / `0.01985` | **`0.5831`** / `0.01830` |
| AMD FSR 1.0 + `RCAS 9` | `2.52 ms` | `0.4076` / `0.01388` | `0.4085` / `0.01307` |
| **NVIDIA NIS (`Sharp 5`)** | `2.52 ms` | `0.5377` / `0.01342` | `0.5438` / `0.01284` |
| MetalFX Temporal (`RCAS 0`) | `11.50 ms` | `0.1392` / `0.00449` | `0.1425` / `0.00444` |
| MetalFX Temporal + `RCAS 5` | `10.58 ms` | `0.1733` / `0.00896` | `0.1749` / `0.00859` |

---

## Reproducing the Benchmarks

The opt-in test suite [`UpscalerBenchmarkTests`](Tests/CastLightTests/UpscalerBenchmarkTests.swift) executes against any folder containing `inputs/*.png` (and optional `seq_moto/*.png`):

```bash
TEST_RUNNER_CASTLIGHT_BENCH_DIR=/path/to/bench \
  xcodebuild test -project CastLight.xcodeproj -scheme CastLight -derivedDataPath build
```

Set `TEST_RUNNER_CASTLIGHT_BENCH_ONLY=seq_moto` or `stills` to run either subset cleanly. Standard unit tests run automatically in `< 2 s` (`17` tests across `7` suites) without `CASTLIGHT_BENCH_DIR`.

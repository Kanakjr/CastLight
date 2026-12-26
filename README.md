<div align="center">

<img src=".github/images/icon.png" width="128" alt="CastLight app icon: a play button casting a beam of light">

# CastLight

### Native macOS HDMI capture viewer with NVIDIA NIS, AMD FSR 1.0, MetalFX upscaling, CAS-style contrast-adaptive sharpening, and 2× ML / Optical-Flow frame generation for Apple Silicon.

Built for playing an **Xbox Series S** (or any console/HDMI source) on a Mac via a USB 3.0 UVC capture card — zero Electron, zero OBS overhead, pure Swift + Metal.

[![Download](https://img.shields.io/badge/Download-macOS%20DMG-2ee68d.svg?logo=apple&logoColor=white)](https://github.com/Kanakjr/CastLight/releases/latest)
[![CI](https://github.com/Kanakjr/CastLight/actions/workflows/ci.yml/badge.svg)](https://github.com/Kanakjr/CastLight/actions/workflows/ci.yml)
![Platform: macOS 15+](https://img.shields.io/badge/platform-macOS%2015%2B-lightgrey.svg)
![Swift 6](https://img.shields.io/badge/Swift-6.0-orange.svg)
![MetalFX & VideoToolbox](https://img.shields.io/badge/GPU-MetalFX%20%2B%20VideoToolbox-2ee68d.svg)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![YouTube Demo](https://img.shields.io/badge/YouTube-5--min%20Demo-FF0000.svg?logo=youtube&logoColor=white)](https://youtu.be/diSAizLyk08)
[![Blog Story](https://img.shields.io/badge/blog-Read%20the%20build%20story-FFD700.svg)](https://kanakjr.in/blog/castlight-xbox-series-s-mac)
[![Part 2](https://img.shields.io/badge/blog-Part%202%3A%20the%20frame--gen%20shootout-FFD700.svg)](https://kanakjr.in/blog/castlight-part-2-frame-generation)

<br>

<img src=".github/images/viewer.webp" width="900" alt="The CastLight viewer playing a raw Xbox Series S recording of GTA 6 on Delphino Cir, with the control bar and the stats pill showing">

<sub>The viewer playing a raw Xbox Series S recording of GTA 6. The window is 1280×720, so the stats read 720p; full screen on a 1440p monitor it outputs 1440p. The controls fade after 2 seconds.</sub>

**▶ [Watch the 5-minute demo on YouTube](https://youtu.be/diSAizLyk08)**: the app, the benchmarks, and a live split-screen of the raw Xbox picture against CastLight.

**⬇ [Download CastLight](https://github.com/Kanakjr/CastLight/releases/latest)** for Apple Silicon Macs ([first-open steps](#download)).

</div>

---

## The app

Plug in the capture card, press **Play**, and pick how it should feel. Everything else stays out of the way.

<div align="center">

| Home | In-game panel (`⌘O`) |
|:---:|:---:|
| <img src=".github/images/home.png" width="420" alt="Home window: the UGREEN 15389 capture card at 1080p 60 fps with sound, a Play button, and the Fastest, Balanced and Smoothest modes"> | <img src=".github/images/viewer-panel.webp" width="480" alt="The viewer with the Picture, Motion and Sound panel open over GTA 6 gameplay"> |
| **Settings → Picture** (`⌘,`) | **Settings → Motion** |
| <img src=".github/images/settings-picture.png" width="420" alt="Settings window, Picture tab: upscaler, sharpness, look, fit, and fine-tuning options"> | <img src=".github/images/settings-motion.png" width="420" alt="Settings window, Motion tab: mode, frame generation engine and target, frame pacing and refresh matching"> |

</div>

---

## Why CastLight

Budget consoles like the **Xbox Series S** look remarkably good in Quality Mode, but they often lock heavy games to **1080p at 30 fps** — leaving foliage, hair, clothing textures, and distant geometry soft when stretched onto a 1440p or 4K desktop monitor. **CastLight** captures the uncompressed HDMI feed via a USB 3.0 UVC card (`UGREEN 15389`, 5 Gbps `yuvs` 4:2:2) and turns your Apple Silicon Mac into a real-time console upscaler and low-latency display:

- **1080p → 1440p / 4K in `~2.1–2.7 ms` GPU time**: Switch live from the in-game panel (`⌘O`) between **NVIDIA NIS v1.0.3 (Directional Scaling + USM)**, **MetalFX Spatial** (`MTLFXSpatialScaler`), **AMD FSR 1.0 EASU (12-tap) + CAS sharpening**, or **VideoToolbox ML** (`≤720p`) — paired with **Luma-Guided Chroma Reconstruction** (`×2.01+` measured sharpness gain without blowing out contrast or color; see [Upscaler Benchmarks & Comparisons](UPSCALER_BENCHMARK.md))
- **30 fps Quality Mode → Smooth 60 fps**: Detect repeated console frames carried inside a `60 Hz` HDMI signal and synthesize midpoint frames cleanly with **Apple ML (`VTLowLatencyFrameInterpolation`)** or **GPU Pyramidal Optical Flow**
- **Direct low-latency scanout**: `framebufferOnly = true`, `maximumDrawableCount` 2 or 3 (one present waiting on live capture; two with frame gen or clip playback), draw-on-arrival Metal rendering, `.latencyCritical` App Nap opt-out, and a post-start CMIO `60 fps` lock — zero Electron, zero OBS overhead
- **Measure every tweak**: Interactive split-screen slider (`⌘\`), quantitative session logs (`metrics.jsonl`), and matched Before/After PNG pairs (`⌘⇧S`)

---

## Before vs. After (Xbox Series S → Mac 1440p)

> **[Watch the live 1440p60 Before vs. After demo on YouTube](https://youtu.be/qHu6ERZQTXI)**

<div align="center">

![Interactive Before / After Split-Screen comparing Raw 1080p Input vs CastLight MetalFX + CAS at 2560x1440](.github/images/split-comparison.jpg)

*Live interactive split-screen (`⌘\`): unprocessed `1920×1080` HDMI capture on the left vs. `MetalFX Spatial 1920×1080→2560×1440 + CAS + Deband` on the right.*

<br>

![Side-by-side detail crop comparing 1080p raw capture to MetalFX 1440p + CAS](.github/images/before-vs-after-detail.jpg)

*Frame-exact detail crop captured via CastLight's Diagnostics Recorder (`×2.01` measured sharpness gain while keeping contrast `×1.01` and saturation `×1.00` neutral).*

<br>

| Raw 1080p Input | CastLight MetalFX 1440p + CAS | Split Close-up (`⌘\`) |
|---|---|---|
| ![Raw 1080p HDMI input before upscaling](.github/images/before-1080p-raw.jpg) | ![MetalFX 1440p plus CAS enhanced output](.github/images/after-1440p-metalfx.jpg) | ![Close-up split slider comparison](.github/images/split-closeup.jpg) |

</div>

### Live Session Captures: 1:1 Before vs. After (`1920×1080` → `2560×1440`)

Matched frame pairs saved automatically by CastLight's Diagnostics Recorder during Xbox Series S gameplay (`MetalFX Spatial + CAS + Deband`, zero contrast/color clipping):

| Scene & Focus | Measured Gain | Session Snapshot |
|---|---|---|
| **Store Standoff** (shelves, glass, hair) | Sharpness `×2.59` (`0.019 → 0.050`), Contrast `×1.01`, Sat `×1.01` | `2026-12-13_18-56-39 #008` |
| **Outside Mart** (paisley bandanas, denim, sign) | Sharpness `×2.84` (`0.016 → 0.045`), Contrast `×1.00`, Sat `×1.00` | `2026-12-13_18-56-39 #007` |
| **Store Counter + HUD** (`$3,008` HUD, labels, flowers) | Sharpness `×2.32` (`0.030 → 0.069`), Contrast `×1.02`, Sat `×1.01` | `2026-12-13_18-56-39 #005` |
| **Uncle Jack's Mall** (brickwork, car, asphalt) | Sharpness `×2.51` (`0.025 → 0.064`), Contrast `×1.02`, Sat `×1.01` | `2026-12-13_18-56-39 #003` |
| **Motel Parking Lot** (van typography, railings) | Sharpness `×2.84` (`0.017 → 0.050`), Contrast `×1.00`, Sat `×1.01` | `2026-12-13_13-16-58 #006` |
| **Railroad Golden Hour** (overhead wires, grass, ballast) | Sharpness `×2.50` (`0.024 → 0.059`), Contrast `×1.01`, Sat `×1.00` | `2026-12-13_13-16-58 #004` |

![Store Standoff 1:1 Before vs After comparison](.github/images/comparisons/01-store-standoff.jpg)
![Outside Mart Bandanas 1:1 Before vs After comparison](.github/images/comparisons/02-bandanas-exterior.jpg)
![Convenience Store Counter and HUD 1:1 Before vs After comparison](.github/images/comparisons/03-store-counter-hud.jpg)
![Uncle Jack's Strip Mall 1:1 Before vs After comparison](.github/images/comparisons/04-uncle-jacks-mall.jpg)
![Motel Locksmith Van Dusk 1:1 Before vs After comparison](.github/images/comparisons/05-motel-locksmith.jpg)
![Railroad Tracks Golden Hour 1:1 Before vs After comparison](.github/images/comparisons/06-railroad-dusk.jpg)

---

## Render & Audio Pipeline

<div align="center">

![Series S 1080p30 to MetalFX 1440p60 upscaling pipeline diagram](.github/images/series-s-pipeline.jpg)

</div>

```
HDMI Console (Xbox Series S / PS5 / Switch)
   │  USB 3.0 UVC (1920×1080 yuvs / 420v @ 60 Hz, post-start CMIO rate lock)
   ▼
UVCCaptureSource (AVCaptureSession, alwaysDiscardsLateVideoFrames = true)
   ├──▶ Video ──▶ FrameGenerator (Off for min lag │ or 30-in-60 Repeat Detector + Apple ML / GPU Flow)
   │                   │
   │                   ▼
   │               MetalVideoRenderer (`CVMetalTextureCache`, zero CPU readback)
   │                   ├─ Luma-guided 4:2:2 YUY2 / 4:2:0 NV12 → 10-bit `rgb10a2Unorm`
   │                   ├─ Optional VideoToolbox ML Super-Resolution (≤1280px sources)
   │                   ├─ MetalFX Spatial Scaler (`MTLFXSpatialScaler`, perceptual mode)
   │                   ├─ CAS sharpening + 8-bit Gradient Debanding + 3D `.cube` LUT + EDR
   │                   └─ Direct scanout (`framebufferOnly = true`, 2–3 drawables)
   │
   └──▶ Audio ──▶ CaptureAudioEngine (48 kHz Float32 ring buffer → CoreAudio DefaultOutput)
                       └─ Automatic lip-sync: delay = measured video latency − speaker latency (+ trim slider)
```

---

## Key Features

### Picture & Upscaling
- **Zero-copy UVC capture** supporting `4:2:2` uncompressed (`yuvs` / `2vuy`), `4:2:0` (`420v` / `420f` / 10-bit `x420`), and `BGRA`.
- **macOS 60 fps hardware rate lock**: re-applies `activeFormat` and `activeVideoMinFrameDuration` inside `commitConfiguration()`, immediately after `session.startRunning()`, and `0.25s` later so macOS CMIO does not revert UVC cards back to 20/30 fps defaults.
- **10-bit `rgb10a2Unorm` intermediate** between YUV conversion, **Luma-Guided Chroma Reconstruction** (crisp red/colored HUD text), **live-switchable upscalers** (**NVIDIA NIS v1.0.3**, **MetalFX Spatial**, **AMD FSR 1.0 EASU**, plus **VideoToolbox ML** for `≤720p`), **CAS-style sharpening (0–10)**, and **Debanding**.
- **Built-in 3D `.cube` LUTs** (*Vice Warmth*, *Filmic S-Curve*, *Vivid Pop*, *Deep Blacks*) plus custom `.cube` file loading, rotation (`0°`/`90°`/`180°`/`270°`), overscan crop, ambient letterbox glow, and optional HDR/EDR expansion.

### Low Latency & 2× Frame Generation
- **Draw-on-arrival scanout** with `framebufferOnly = true`, one drawable on screen plus one per waiting present (one present waits on live capture without frame gen, the lowest-latency path; two with frame gen running, for clip playback, or once output stays at half rate for 3 seconds, so one slow present can't halve the frame rate), and `ProcessInfo.beginActivity([.userInteractive, .latencyCritical])` to prevent App Nap throttling.
- **Measured latency** (capture arrival → on screen, inside the app, live Xbox in fullscreen at 60 Hz; HDMI, USB and the panel add to this): **19–32 ms** with frame generation off and **45–65 ms** with it on (the real frame is held back so the generated midpoint can be shown first).
- **Display refresh matching**: in fullscreen, a 75 Hz monitor is switched to 60 Hz for this app only (reverts on exit), so 60 fps video isn't shown with an uneven 1-1-1-2 refresh cadence. Toggle in Settings.
- **2× Frame Generation (`⌘G`)**:
  - **Cadence detection**: classifies the last 12 unique-frame gaps as native 60, 30-in-60 game, irregular or still picture, so native 60 fps content and menus are bypassed instead of "doubled" and the status line says why.
  - **Apple ML (`VTLowLatencyFrameInterpolation`)**: Neural Engine interpolation at `≤1080p` on macOS 26+.
  - **GPU Pyramidal Optical Flow (`OpticalFlowEngine`)**: 4-level Metal compute bidirectional occlusion-aware synthesis for `1440p` or high-FPS modes.
  - **Even output clock**: midpoint and real frames are released on strict timers locked to the capture clock (latency budget from the measured p90 generation time). In an offline replay of the reference clip this gives interval sd 1.9 ms and 0.5 missed refreshes/s at 60 Hz; live on the Xbox at 60 Hz fullscreen with frame generation on it delivers a median 59.5 fps (p10 57) with 0.12 dropped frames/s.

### Controls, Simulation & Diagnostics

- **Home window**: the connected capture card, one **Play** button (Return), and three modes:
  - **Fastest**: frame generation off, about 20–30 ms from capture to screen.
  - **Balanced** (default): 30 fps games get an extra frame between each pair, so they play at 60; menus and 60 fps games pass straight through.
  - **Smoothest**: Balanced plus even frame pacing, for up to a frame more delay.
- **Viewer**: the control bar (mode, mute, screenshot, record, compare, settings, full screen) fades after 2 seconds without mouse movement; while hidden it's removed from the window, so in full screen only the video is drawn. ⌘O opens the everyday picture, motion and sound settings; everything else is in **Settings (⌘,)**.
- **No-Hardware Testing**: **File → Test Pattern** (`1080p60 30-in-60`, `1440p30`, `1080p60`, `720p30`) and **File → Open Recording…** (`.mp4` / `.mov`) feed the identical GPU pipeline.
- **Diagnostics Recorder (`~/Library/Application Support/CastLight/sessions/`)**: Keeps the latest 10 sessions, writing `metrics.jsonl` every 2s (FPS, GPU ms, capture-to-display latency avg/p95, dropped frames), `summary.json`, and automatic/manual Before vs. After PNG pairs with sharpness, contrast, and saturation analysis.
- **Screenshots (`⌘S`) & Recordings (`⌘R`)**: Off-screen PNG screenshots to `~/Pictures/CastLight/` and hardware HEVC / H.264 / Apple ProRes 422 recordings to `~/Movies/CastLight/`.

---

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `Return` | Play (home window) |
| `⌘1` / `⌘2` / `⌘3` | Fastest / Balanced / Smoothest |
| `⌘\` | Toggle Before / After Split-Screen |
| `⌘G` | Toggle 2× Frame Generation (`Off` ↔ `Auto`) |
| `⌘S` | Save processed PNG screenshot |
| `⌘⇧S` | Capture matched Before/After PNG pair + metrics |
| `⌘R` | Start / Stop recording (`HEVC` / `H.264` / `ProRes 422`) |
| `⌘M` | Mute / Unmute USB capture audio |
| `⌘I` | Show or hide stats (Settings → Advanced → Detailed stats for the full overlay) |
| `⌘O` | Open the picture, motion and sound panel |
| `⌘,` | Settings |
| `⇧⌘O` | Play a recording |
| `⌃⌘F` | Toggle Full Screen |
| `Esc` | Close the panel, or stop and close the viewer |

All of these are in the **Playback** and **File** menus too, so they work while the on-screen controls are hidden.

---

## Requirements, Build & Install

- **An Apple Silicon Mac** (arm64 only) on **macOS 15.0+**. `VTLowLatencyFrameInterpolation` and `VTLowLatencySuperResolutionScaler` (Apple ML frame generation and ML upscaling) need macOS 26+.
- **A USB HDMI capture card** that shows up as a camera (UVC); see [Hardware Tested](#hardware-tested).
- To build from source: **Xcode 26+** (the code uses macOS 26 SDK APIs) with its Metal toolchain (`xcodebuild -downloadComponent MetalToolchain` if `xcrun -f metal` finds nothing), and [`xcodegen`](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

### Download

1. Download the DMG from the [latest release](https://github.com/Kanakjr/CastLight/releases/latest), open it and drag **CastLight** into **Applications**.
2. Open CastLight. The release isn't notarized by Apple (there's no Apple developer account behind it), so macOS stops it the first time: click **Done**.
3. In **System Settings → Privacy & Security**, scroll to **Security** and click **Open Anyway** next to the CastLight message, then **Open**. The button is there for about an hour after step 2.
4. Allow **camera and microphone** access: macOS treats the capture card as both.

If macOS says the app "is damaged" or **Open Anyway** doesn't appear, run `xattr -dr com.apple.quarantine /Applications/CastLight.app` in Terminal (only for a DMG from this repo's releases) and open it again. The release is signed ad hoc, so macOS asks for camera and microphone access again after each update.

### Build from source and install to `/Applications/CastLight.app`

```bash
git clone https://github.com/Kanakjr/CastLight.git
cd CastLight
./scripts/install.sh
```

`./scripts/install.sh` generates the Xcode project from `project.yml`, builds the `Release` configuration, installs `/Applications/CastLight.app`, signs it, and registers it with LaunchServices.

macOS remembers the camera and microphone permission by the app's code signature, not its path. With no signing certificate the app is signed ad hoc, whose signature changes with every build, so macOS asks again after each install (`install.sh` warns when this happens). Any stable identity fixes it: a Developer ID or Apple Development certificate if you have one (picked automatically, or set `CASTLIGHT_SIGN_IDENTITY`), or a local self-signed one:

```bash
./scripts/make-signing-identity.sh   # once: "CastLight Local Signing" in your login keychain, for this Mac only
```

The first install that signs with it shows a keychain dialog asking to let `codesign` use the key; Always Allow stops that dialog coming back. After that, macOS asks for camera and microphone access once more and then remembers.

### iPad

The iPad app is the same engine with its own capture, sound and touch interface. Plug the capture card into the iPad's USB-C port and the game starts by itself.

```bash
./scripts/install-ipad.sh
```

It builds the app and installs it on a paired iPad over USB or Wi-Fi. You need Xcode signed in with an Apple ID, Developer Mode on the iPad (Settings → Privacy & Security), and an iPad with USB-C on **iPadOS 26+**. A free Apple ID works, with Apple's limits: the app stops opening after 7 days until you run the script again, and the iPad can hold three such apps. Your settings and recordings are kept.

- iPadOS treats the card as a camera and a microphone, so allow both. The iPad's own microphone is never played or recorded.
- Tap the picture for the controls. Pinch or double-tap to switch between the whole picture and filling the screen.
- The card runs off the iPad's battery. To charge while you play, use a USB-C hub with power input.
- Recordings and screenshots are in the Files app, under On My iPad → CastLight.

### Release DMG

```bash
./scripts/release.sh --local          # DMG for this Mac (not notarized): dist/CastLight-<version>-local.dmg
./scripts/release.sh --version 1.0.0  # signed with Developer ID, notarized and stapled: dist/CastLight-1.0.0.dmg
```

The notarized build needs an Apple Developer Program membership: its Developer ID Application certificate in your keychain and notarization credentials (`xcrun notarytool store-credentials castlight-notary …`, or an App Store Connect API key). The `--local` DMG opens on this Mac; other Macs block it until it's allowed in System Settings → Privacy & Security.

### CI and releases

GitHub Actions builds and runs the tests on every push and pull request (`.github/workflows/ci.yml`, `macos-26` runner, the same commands as above). Pushing a `v*` tag builds the DMG with `release.sh` and attaches it, with its `.sha256` file, to a draft release for you to check and publish (`.github/workflows/release.yml`). The release notes come from `docs/releases/<tag>.md`. It's signed and notarized when the Developer ID secrets listed in that file are set; otherwise it's the `--local` build, named `CastLight-<version>.dmg`. Running the workflow by hand (Actions → Release → Run workflow) builds the DMG as a downloadable artifact without making a release.

### Manual Build & Unit Tests

```bash
xcodegen generate
xcodebuild -project CastLight.xcodeproj -scheme CastLight -configuration Debug -derivedDataPath build build
xcodebuild test -project CastLight.xcodeproj -scheme CastLight -derivedDataPath build
```

`81` tests across `23` suites. Three are opt-in and skip themselves in a normal run: `ReferenceReplayTests` (`CASTLIGHT_REFERENCE`), `UpscalerBenchmarkTests` (`CASTLIGHT_BENCH_DIR`) and the replay lab below.

The app icon is drawn in code (`scripts/icon/draw-icon.swift`); `./scripts/make-app-icon.sh` renders it into every size the asset catalog needs.

### Replay lab

```bash
scripts/replay-lab.sh [reference.mov]
```

Decodes a raw reference recording frame by frame (the same frames on every run) and scores every upscaler and frame-gen engine against ground truth taken from the recording itself:

- **Upscalers:** each frame is downscaled 1080p → 720p, upscaled back through the app's own render path, and compared with the real 1080p frame.
- **Frame generation:** each engine builds a frame from the frames either side of it and is compared with the real frame in between. "Repeat" and "Blend" are the baselines to beat. Besides the app's own engines, the lab also scores Apple engines the app doesn't use: VideoToolbox frame rate conversion, VideoToolbox optical flow fed to the app's own synthesis kernel, and the MetalFX frame interpolator.

Scores are luma PSNR and SSIM. The output folder (default `~/Movies/CastLight/ReplayLab/<date>`) holds `report.md`, `report.json`, and side-by-side crops with error maps. Each row is also checked for colour bias and ±1 px misalignment, so a low score reflects detail. A run takes about 10 minutes. To rerun one half: `CASTLIGHT_LAB_PARTS=framegen` or `upscalers`.

---

## Upscaling Technologies & Benchmarks

Compare **NVIDIA NIS (Directional)**, **Apple MetalFX Spatial**, **AMD FSR 1.0 (EASU + CAS)**, **Apple MetalFX Temporal** *(benchmarked and excluded from the live picker)*, and **Apple VideoToolbox ML** head-to-head on captured Xbox Series S GTA VI `1080p → 1440p` stills and moving gameplay sequences in **[`UPSCALER_BENCHMARK.md`](UPSCALER_BENCHMARK.md)** (complete metrics tables + 2×/3× pixel zoom comparison images).

---

## Hardware Tested

- **Console:** Xbox Series S (`1080p` @ `60 Hz` HDMI output; `30 fps` Quality Mode games)
- **Capture Card:** UGREEN 15389 (`MACROSILICON`, USB 3.0 `5 Gbps`, `yuvs` / `420v`)
- **iPad:** iPad Pro 11" (4th generation, M2, 120 Hz), iPadOS `27.3`
- **Mac:** Apple M4, 24 GB unified memory, macOS `26+` / BenQ GW2790QT (`2560×1440`, `75 Hz`)

---

## Acknowledgments

Architecture and the 10-bit Metal / MetalFX / VideoToolbox picture pipeline were directly inspired by [**iGreenLight**](https://github.com/andreencar/iGreenLight) (`AVCaptureSession` HDMI/UVC adaptation for wired consoles). Directional compute upscalers implement clean-room Metal ports of **AMD FidelityFX FSR 1.0** (`MIT`) and **NVIDIA Image Scaling v1.0.3** (`MIT`).

## License

[MIT](LICENSE)

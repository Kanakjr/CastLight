# CastLight fix and improvement plan

Work through this one item at a time: fix, test, check on the reference clip or the live console, commit, then tick it off.
The test input is `~/Movies/CastLight/Reference/2026-12-14_SeriesS_GTA6_1080p60_raw-yuy2_prores422hq.mov` (see the README
next to it). Setup: Xbox Series S → UGREEN 15389 → Mac mini M4 → BenQ GW2790QT (2560×1440 @ 75 Hz, no Adaptive-Sync).

## Done

- [x] **0. Recorder** — 4 of 5 old recordings were unplayable, and audio was stamped on the wrong clock (about 17 days
  off). Fixed: audio and video share one clock, errors are checked and reported, files are written in 2 s fragments, and
  there's a new ProRes 422 HQ reference mode plus a sidecar JSON. Verified with 2 new tests and a live 100 s take
  (0 dropped frames, A/V offset 18 ms). Commit `dc3e73a`.

## Part 1 — Bug fixes (in order)

| # | Bug | Evidence | Fix | How we verify | Size |
|---|---|---|---|---|---|
| 1 | **Reference playback isn't faithful** | `VideoFileSource` decodes to `420v`, so the 4:2:2 reference plays as 4:2:0 through a different conversion path than the live card | Decode to `yuvs` (4:2:2) and keep the original timing | Load the reference in Clip Loop: 60 fps in, ~51% repeats detected, same colours as live | S |
| 2 | **Stutter on the 75 Hz monitor** | 60 fps video on a 75 Hz panel holds frames for 1-1-1-2 refreshes (13/13/13/27 ms), so there's judder 15 times a second, with or without frame gen | While the viewer is fullscreen, switch the display to 2560×1440 @ 60 Hz (an app-only mode change that reverts when the viewer closes); add a setting to turn it off | Frame-interval stats in the overlay: even 16.7 ms presents, 0 drops | S–M |
| 3 | **Frame gen misjudges and misreports** | For 8.6 h it reported "Apple ML 46→93 fps" on what looks like native-60 content (still screens count as "repeats", so the 30 fps bypass never triggers). Real 30→60 averaged only 51.5 fps out, 8.4 drops/s, 47 ms latency. The status freezes on "paused" for up to 2 h on still screens | Separate "the screen is still" from "the game is 30 fps" (look at cadence over time, not single repeats); update status on every path; re-measure drops after fix 2 | Reference clip: steady 60 out, near 0 drops; dashboard: shows "bypassed" | M |
| 4 | **Audio plays ahead of video** | `audioDelayMs` is always 0, but video takes 20 ms (frame gen off) to 47 ms (on) to reach the screen | Auto mode: delay audio by the measured video latency, updated live; keep the manual slider as an offset | Overlay shows the audio delay tracking the latency; clap or gunshot test on the reference | S |
| 5 | **Brightness meter is wrong** | Shows "Full 0–255, min 0 / max 255, 50% below 16" on a limited-range signal whose real range is 12.5–238. Cause: the very first captured frame is blank and the histogram keeps it for the whole session | Skip warm-up frames, use a rolling window, and judge range by values below 8 or above 245 (normal overshoot is 12–238) | Unit test with 16–235 `yuvs` frames plus one blank frame → "Limited" | S |
| 6 | **Possible texture overwrite (suspected)** | The renderer can reuse the optical-flow output texture as the next conversion target while it's still on screen, and `OpticalFlowEngine` shares one output texture | Write a test that would catch it first; if it shows up, give each frame its own texture from a small pool | New test plus the reference clip with optical flow on: no tearing or flashes | M |
| 7 | **Device-list spam and a flapping audio device** | 8,555 of 8,613 log lines are "Refreshed devices"; the audio-input count flips between 2 and 3 every 1–7 s | Log which device connects and disconnects; debounce refreshes; log only when the list changes; make sure the UGREEN audio isn't the one dropping | Log stays quiet for 10 min; no audio dropouts | S |
| 8 | **Two viewers for one card** | Two clicks open two windows on the same capture card (each launch gets a random ID) | Key the viewer window to the device or file, so a second click brings the existing window forward | Double-click Launch → one window | S |
| 9 | **Outdated docs and dead code** | The README says "Zero-latency" (measured 20–47 ms); the frame-gen docs still mention the removed MetalFX interpolator; "RCAS" is really a simpler CAS-style filter; the `fill_uniform_depth` kernel is unused | Correct the wording, delete the dead code, and publish the measured numbers | Review | S |

### Part 1 status

| # | Status | Commit | What was checked |
|---|---|---|---|
| 1 | Done | `db489a0` | Reference clip plays as `yuvs` at 59.8 fps with 50.1% repeats (live card: ~51%); unit test checks format, luma within ±1 and 16.67 ms deltas |
| 2 | Done | `417258b` | Mode picker chooses 2560×1440 @ 60 Hz (mode 39) from the BenQ list; app-only switch on entering fullscreen, restored on exit/close; `presentJitterMs` and `displayHz` now in metrics |
| 3 | Done | `a929f4c` | Cadence classifier (native / 30-in-60 / irregular / still). Reference replay, Apple ML: emit sd 3.3 → 1.9 ms, missed refreshes at 60 Hz 5.8 → 0.5 /s, real-frame delay p95 49 → 45 ms; native 60 and still menus bypassed |
| 4 | Done | `531c18b` | Delay = real-frame video latency − output latency (BenQ speakers report 19.2 ms) − 12 ms cushion + trim; Bluetooth never pushed negative |
| 5 | Done | `6837cae` | Blank first frame + limited video → "Limited 16–235, min 13"; rolling window forgets old content; reference overshoot (0.3% below 16) stays Limited |
| 6 | Done (bug confirmed) | `4887898` | New test fails on the old code (generated texture overwritten by the next capture) and passes now; optical flow uses a 3-texture ring |
| 7 | Done | `5672e18` | 12 notifications in 240 ms → 1 rescan; log names what changed. No device flapped in a 90 s watch today (audio: UGREEN 15389, Audio Array AM-C28, BenQ GW2790QT); the new log line will name it if it returns |
| 8 | Done | `bba9637` | Viewer identity = source (`uvc:<id>`, `file:<path>`, `sim:<profile>`), plus a one-viewer-per-source registry |
| 9 | Done | this commit | "Zero-latency" → measured numbers; "RCAS" → CAS (benchmark report keeps its labels with a note); unused `fill_uniform_depth` kernel removed |

## Part 2 — Improvements (after the bugs, in order)

| # | Improvement | Why it matters | Size |
|---|---|---|---|
| 10 | **Replay lab** — run the reference through any upscaler or frame-gen setting offline, frame-exact, and export metrics plus side-by-side images | Every later change gets an objective before/after on the same frames instead of "looks better live" | M |
| 11 | **Fullscreen direct-to-display** — opaque layer, hidden cursor, and the toolbar and stats auto-hide | macOS can skip the compositor, which saves about a frame of latency, and gives a clean picture | S–M |
| 12 | **Ground-truth upscaler test** — capture the same scenes at native 1440p30 and at 1080p, then score each upscaler against real 1440p | Settles "which upscaler is best" with numbers, not opinion; the card supports 2K@30 | M |
| 13 | **Next-gen frame generation** — try `VTFrameRateConversion` / `VTOpticalFlow` and macOS 26 `MTLFXFrameInterpolator` against the current engines on the reference | Potentially cleaner motion at lower latency; the replay lab makes the comparison fair | M–L |
| 14 | **Real latency measurement** — glass-to-glass with iPhone 240 fps slow-mo (controller press → screen change), 10 presses per mode | Today's figures measure only inside the app; this gives the real number for the README | S |
| 15 | **Game-trained super-resolution model** — train a small Core ML upscaler on paired 1080p/1440p frames from item 12 | A model trained on this console's output could beat generic upscalers | L |
| 16 | **CI and releases** — GitHub Actions build plus tests on every push; a signed, notarized DMG | Nobody else can install it today without Xcode | M |
| 17 | **iPad version** — iPadOS 17+ supports USB capture cards | Plug the card into an iPad and play anywhere | L |

Sizes: S ≈ under an hour, M ≈ a few hours, L ≈ a day or more.

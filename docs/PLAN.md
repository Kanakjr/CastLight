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

Unit tests: 53 pass. Live check on 2026-12-15 (installed build, Xbox Series S live and the reference clip, fullscreen on the BenQ).

| # | Status | Commit | What was checked |
|---|---|---|---|
| 1 | Done | `db489a0` | Reference clip plays as `yuvs`, detected as a 30 fps game (HUD and log); 59.8 fps with 50.1% repeats in the replay test |
| 2 | Done | `417258b` | Live, fullscreen: log "75 Hz → 60 Hz … app-only", restored to 75 Hz on close. Live Xbox, frame gen off at 60 Hz: 60 in → 60 out, presents every 16.68 ms, ~0.5 drops/s, 19–32 ms latency. No same-session 75 Hz live baseline yet |
| 3 | Partial | `a929f4c` | Cadence detection works live (menu and gameplay → "30 game", Apple ML 30→60). Offline replay: emit sd 3.3 → 1.9 ms, 60 Hz misses 5.8 → 0.5/s. Live at 60 Hz fullscreen: 51–59 fps out, ~5 drops/s, present jitter 2–6 ms, real-frame latency 45–65 ms. Better than before (48–58 at 75 Hz) but not the "steady 60" target |
| 4 | Done, sync not yet heard | `531c18b` | Live delay follows the formula: e.g. video 62 − output 19 − 12 = 30 ms applied (BenQ speakers report 19.2 ms). A clap/gunshot check by ear is still to do |
| 5 | Partial | `6837cae`, `5b0c01c` | Clip: "Limited 16–235 (min 14 max 236)". `5b0c01c` stops sampling ML-generated frames and fixes the "420v" label. Live console still reads "Full 0–255 (min 0 max 255, <16 0.3%)" from real frames: open — measure where the 0–7/247–255 pixels come from before changing the threshold |
| 6 | Done (bug confirmed) | `4887898` | Test fails on the old code and passes now; no visual check beyond normal play |
| 7 | Done | `5672e18` | Live: 37 log lines in 6 min, one device line. No flapping seen in a 90 s watch |
| 8 | Done | `bba9637` | Live: two rapid clicks on Launch → one viewer window, one capture session |
| 9 | Done | `cd85315` | Lobby says "Low-latency"; HUD says "CAS 5"; dead kernel removed; README latency now uses the live numbers |

New issue found in the live check:

- **Clip playback runs at half rate in fullscreen.** The reference clip shows 30 fps at 60 Hz (40 at 75 Hz), with presents exactly two refreshes apart, with frame gen on *or off*. Live capture on the same build is 60/60, so this is the clip source (likely its 8 ms polling pump delivering bunched frames against an exact 60 Hz refresh), not the renderer. Until fixed, in-app clip playback can't be used to judge pacing.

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

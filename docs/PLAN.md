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

Unit tests: 65 pass. Live check on 2026-12-15 (installed build, Xbox Series S live and the reference clip, fullscreen on the BenQ), then a second round after the present-gate fix below.

| # | Status | Commit | What was checked |
|---|---|---|---|
| 1 | Done | `db489a0` | Reference clip plays as `yuvs`, detected as a 30 fps game (HUD and log); 59.8 fps with 50.1% repeats in the replay test |
| 2 | Done | `417258b` | Live, fullscreen: log "75 Hz → 60 Hz … app-only", restored to 75 Hz on close. Live Xbox, frame gen off at 60 Hz: 60 in → 60 out, presents every 16.68 ms, ~0.5 drops/s, 19–32 ms latency. No same-session 75 Hz live baseline yet |
| 3 | Done | `a929f4c` + present gate | Cadence detection works live (menu and gameplay → "30 game", Apple ML 30→60). Offline replay: emit sd 3.3 → 1.9 ms, 60 Hz misses 5.8 → 0.5/s. Live at 60 Hz fullscreen, same game and mode: before the present gate 58.5 fps median (p10 54), 2.1 drops/s, jitter 2.6 ms, real-frame latency median 61 ms; after it 59.5 fps median (p10 57), 0.12 drops/s, jitter 1.5 ms, latency median 58 ms (52–67) |
| 4 | Done, sync not yet heard | `531c18b` | Live delay follows the formula: e.g. video 62 − output 19 − 12 = 30 ms applied (BenQ speakers report 19.2 ms). A clap/gunshot check by ear is still to do |
| 5 | Done | `6837cae`, `5b0c01c`, `f59d7a6` | Clip: "Limited 16–235 (min 14 max 236)". `5b0c01c` stops sampling ML-generated frames and fixes the "420v" label. An 11 s raw recording of the live console spans luma 11–239 with no pixel at 0–7 or 247–255, so the signal is limited range; the meter's 0/255 pixels came from a few odd frames that the pooled window counted. "Full" now needs pixels at 0–7 or 247–255 (≥0.5%) in most of the 15 samples, and the HUD shows "extremes in k/15 samples". Live on the new build: "Limited 16–235 (… ≥247 0.16%, extremes in 0/15 samples)"; the old pooled 0.1% rule would have read that window as Full (part of it was the "Controller disconnected" screen; a HUD reading during gameplay was Limited too) |
| 6 | Done (bug confirmed) | `4887898` | Test fails on the old code and passes now; no visual check beyond normal play |
| 7 | Done | `5672e18` | Live: 37 log lines in 6 min, one device line. No flapping seen in a 90 s watch |
| 8 | Done | `bba9637` | Live: two rapid clicks on Launch → one viewer window, one capture session |
| 9 | Done | `cd85315` | Lobby says "Low-latency"; HUD says "CAS 5"; dead kernel removed; README latency now uses the live numbers |

Found in the live check and fixed after it:

- **Clip playback locked at half rate (fixed: present gate).** A per-frame trace (`frames.csv` in each session folder: arrival, draw, commit, GPU start/end, on-screen time, drops, presents waiting) showed the clip source was fine: frames arrived every 16.7 ms. The renderer let only one present wait for the display. Clip presents take two refreshes to land; the next frame was then drawn just after that, landed two refreshes later too, and output locked at 30 fps (every present 33.4 ms apart) until the viewer closed. Two presents may now wait when that helps (`PresentGate`, with one drawable on screen plus one per waiting present): while generated frames are flowing, for file playback, and once output stays at half rate (3 seconds in a row where frames arrived at least 40 times but only 25–60% of presents reached the screen; reset when the drawable changes size). Clip, 60 s fullscreen with frame gen on: 56–60 fps tracking the input through its dips, 1 drop in the last 40 s (was 840), real-frame latency median 31 ms (was 35). Clip with frame gen off: 60 presents/s in every stretch it was on screen. Live with frame gen on: see fix 3
  - The first version (`f59d7a6`) allowed two everywhere. On live without frame gen every frame then queued behind the previous one in the display queue: latency median 26 → 30.5 ms (p10 19 → 24, p90 31 → 39) for 0.5 → 0.15 drops/s. That path is back to one waiting present.
  - Live recheck of `e228bfa`: its lock detector (a dozen frames replaced in a second) fired on the fullscreen animation and kept two waiting presents for the whole session (latency median 32.6 ms). The detector now looks for 3 seconds of half-rate output instead; unit tests cover the fullscreen animation and a hidden window.
  - Live recheck of that detector (session `2026-12-15_02-07-20`): it fired once, correctly, after 3 seconds at 30 fps. But with one waiting present, output fell to 30 fps for 1–3 s at a time, every 3–20 s (seconds 11, 14, 17, 27–28, 37, 43–45), every present taking two refreshes while GPU work finished 4 ms after vsync. The first live check (`2026-12-15_00-53`, two drawables, one waiting present) ran a steady 60/60. The only presentation change since was a third drawable, so the drawable count now follows the gate: two with one waiting present, three with two. **Live recheck still to do** (console off): pass = no second under 45 presents after fullscreen settles, no "half the frame rate" log line, one present waiting on ≥95% of draws, median enqueue→present near 26 ms. Then a live run with frame gen on: the drawable count now switches between two and three whenever generated frames start or stop (autoSmart bypasses on menus, generates in gameplay), and the live frame-gen-on numbers above were taken with three fixed; pass = no worse than median 59.5 fps, p10 57, 0.12 drops/s. If the bursts remain with two drawables, they predate this work; then ship one waiting present with the detector as a guard and look at item 11. Note the trade: once the detector fires, the +4 ms stays for the rest of the session.
  - Clip with frame gen on, after the drawable change (clip settings unchanged: two waiting presents, three drawables): median 59 presents/s, p10 52, real-frame enqueue→present median 27 ms. The 01:28 run had median 60, p10 57. The dips came with render GPU time rising from ~2 to 6–8 ms while other programs were busy (a local server at 138% CPU, Chrome's GPU process), so this is most likely load, not the change
- **Mouse cursor stutter while streaming (fixed in `5162d18`; you confirmed it's gone, 2026-12-15).** The viewer hid the cursor on every mouse-move event. It now hides it once, after 2 s without movement, only while the viewer is the key window and the pointer is inside it
- **Defaults** (`5162d18`): the stats overlay starts hidden; new installs start with NIS upscaling and automatic frame gen

Still open:

- **Why clip presents take two refreshes and live presents take one**, on the same window and settings. The gate fix makes it harmless for smoothness, but it costs the clip a refresh of latency. Look at it with item 11 (direct-to-display)
- **Every reinstall asks for camera and microphone access again** because `install.sh` signs ad hoc, so macOS treats each build as a new app; the viewer waits on "Requesting capture access…" until the prompt is answered. A stable signing identity (item 16) fixes it. Confirmed: an ad-hoc build's designated requirement is `cdhash H"…"`, a hash of that build, and it differed between the installed app and every new build checked

## Part 2 — Improvements (after the bugs, in order)

| # | Improvement | Why it matters | Size |
|---|---|---|---|
| 10 | **Replay lab** — run the reference through any upscaler or frame-gen setting offline, frame-exact, and export metrics plus side-by-side images | Every later change gets an objective before/after on the same frames instead of "looks better live" | M |
| 11 | **Fullscreen direct-to-display** (partly done in 18: the controls auto-hide and leave the view; the opaque layer and direct-to-display aren't checked) — opaque layer, hidden cursor, and the toolbar and stats auto-hide | macOS can skip the compositor, which saves about a frame of latency, and gives a clean picture | S–M |
| 12 | **Ground-truth upscaler test** (the 4K route fails: the card drops pixels; see status) — capture the same scenes at native 1440p30 and at 1080p, then score each upscaler against real 1440p | Settles "which upscaler is best" with numbers, not opinion; the card supports 2K@30 | M |
| 13 | **Next-gen frame generation** (tested: keep Apple ML; see status) — try `VTFrameRateConversion` / `VTOpticalFlow` and macOS 26 `MTLFXFrameInterpolator` against the current engines on the reference | Potentially cleaner motion at lower latency; the replay lab makes the comparison fair | M–L |
| 14 | **Real latency measurement** — glass-to-glass with iPhone 240 fps slow-mo (controller press → screen change), 10 presses per mode | Today's figures measure only inside the app; this gives the real number for the README | S |
| 15 | **Game-trained super-resolution model** — train a small Core ML upscaler on paired 1080p/1440p frames from item 12 | A model trained on this console's output could beat generic upscalers | L |
| 16 | **CI and releases** (built; see status) — GitHub Actions build plus tests on every push; a signed, notarized DMG | Nobody else can install it today without Xcode | M |
| 17 | **iPad version** (built and running; see status) — iPadOS 17+ supports USB capture cards | Plug the card into an iPad and play anywhere | L |
| 18 | **UI redesign and app icon** (done; see status) — a real icon; a home window with one Play button and three plain modes (Fastest, Balanced, Smoothest); advanced options in a ⌘, Settings window; test tools (simulator, clip loop) moved to a menu; viewer controls grouped, labelled and auto-hiding, and removed from the view in full screen | Today there's no icon, the home screen is a form of capture-format jargon, an orange warning argues against the default setting, and 10 unlabelled icons sit over the game | M–L |

| 19 | **Keep the display awake while playing** (done; see status) — the viewer held "Live HDMI Capture" against system sleep but nothing against display sleep (`pmset -g assertions`, 2026-12-15), and this Mac turns the display off after 30 idle minutes | A game played only on the console's controller gives the Mac no input, so the screen could go dark mid-game | S |

Sizes: S ≈ under an hour, M ≈ a few hours, L ≈ a day or more.

### Part 2 status

**10. Replay lab — done.** `scripts/replay-lab.sh` (test `ReplayLabTests`, opt-in) decodes the reference in order and keeps 12 runs of 3 consecutive unique game frames spread over the 100 s. It scores every upscaler and frame-gen engine against ground truth from the recording, using the app's own render path and engines. Two full runs gave identical scores to the last digit, Apple ML engines included. Phase-0 calibration: 66 dB, so the optical-flow and renderer colour paths agree. A run takes about 6 minutes (about 10 with the item 13 engines) and writes `report.md`, `report.json` and side-by-side crops with error maps to `~/Movies/CastLight/ReplayLab/<date>`. First results (`2026-12-15_05-58-39`, same scores as `05-39-20`):

- **Frame gen** (build the middle frame from the frames either side of it, 66 ms apart, and compare with the real one; luma PSNR / SSIM):

  | Engine | PSNR | SSIM | Time |
  |---|---|---|---|
  | Apple ML | 30.2 dB | 0.84 | — |
  | Metal optical flow, fast | 26.2 dB | 0.75 | 12 ms |
  | Metal optical flow, quality | 26.1 dB | 0.75 | 37 ms |
  | Blend | 23.6 dB | 0.66 | — |
  | Repeat | 21.4 dB | 0.62 | — |

  - Apple ML wins on all 12 samples. The 66 ms gap is twice what the live path sees, and a fixed search radius suffers more from large motion than an ML model does, so the margin depends on motion: 3.6 dB on the six calmest samples (0.4–5.6) and 4.2 dB on the six busiest (2.1–6.7).
  - Metal "quality" scores within 0.5 dB of "fast" on every sample, at about 3× the GPU time (times were taken under heavy background load).
  - autoSmart falls back to "quality" whenever Apple ML can't run (input above 1080p, or a failed session).
  - **Proposed:** fall back to "fast" instead.
- **Upscalers** (720p → 1080p, compare with the real 1080p frame):
  - Best fidelity: NIS without sharpening (35.7 dB, SSIM 0.934), FSR 1 (35.6) and FSR 1 + CAS 5 (35.6).
  - The app default (NIS, sharpness 5, deband) scores 33.6. VT ML is last (33.6 alone, 32.8 with CAS).
  - Checked to be about detail, not a slip in a colour or alignment path:
    - every profile scores best unshifted (±1 px shifts tested);
    - mean luma bias stays within 0.08 of 255;
    - low-frequency PSNR (both images averaged 8× down) is 46–50 dB for all.
    - VT's path goes through the app's own `VTSuperResolution`, so this also clears the live path.
  - Every output is softer than the real frame (gradient energy 0.42–1.02 of it).
  - PSNR penalises sharpening that people may still prefer. The numbers rank fidelity, not taste: judge the crops by eye, and use item 12 (real 1440p ground truth) for the live 1080p → 1440p case.

**12. Ground-truth upscaler test: the free route doesn't work with this card (2026-12-16).** The Xbox offers only 1080p and 4K because the card tells it nothing about 1440p (its EDID), and the Xbox has no setting to force a resolution. The card offers the Mac 2560×1440 at 30 fps whatever comes in (it lists it with no signal at all), so from a 1080p signal that mode is the card's own upscale. Tried: Xbox at 4K, CastLight capturing 2560×1440 at 30 fps, raw ProRes 422 HQ recordings of the dashboard (`CastLight_2026-12-16_22-19-40.mov`) and GTA VI gameplay (`CastLight_2026-12-16_22-21-28.mov`) in `~/Movies/CastLight`.

- The card shrinks 4K to 1440p by dropping every third row and column. The luma step between neighbouring pixels alternates: every second step is 1.5–1.9× the other, across and down, in every frame checked (dashboard and gameplay). A filtered resize shows no such pattern.
- The energy above the 1080p limit (0.75–0.98 of Nyquist) is 0.9× the energy just below it (0.5–0.75) in gameplay and 1.04× on the dashboard; the same frames shrunk to 1080p and enlarged back give 0.09. The "extra detail" is aliasing: text and edges are stair-stepped, and live it looked worse than 1080p to you.
- So neither card mode gives a real 1440p picture. What's left is an HDMI EDID emulator between the Xbox and the card that reports a 1440p display (for example a copy of the BenQ's EDID). The Xbox would then send 1440p, and the card should pass it through unscaled; the same pixel-step test checks that. Item 12 waits on that (not bought).
- The Settings line "The card can also send 1440p at 30 fps for more detail" is wrong with this card unless the Xbox sends 1440p.
- **Xbox at 4K, card at 1080p: works, but softer than the Xbox at 1080p.** Same GTA VI lobby view, raw 1080p recordings: `CastLight_2026-12-16_22-28-24.mov` (Xbox 4K) and `…22-34-47.mov` (Xbox 1080p; the camera sat 3% farther back and the characters had moved, so only the wall was compared, after matching position and scale). The card takes the 4K signal at a full 60 fps and shrinks it without stair-stepping (it filters at 2:1, unlike its 3:2 pixel dropping), but edge detail on the poster, wall notices and sconce is 0.76–0.85× the Xbox's own 1080p output, and the poster text looks softer. Keep the Xbox at 1080p.

**13. Next-gen frame generation: tested in the replay lab; nothing beats Apple ML enough to switch.** Three Apple engines the app doesn't use were added to the lab (test code only; the app is unchanged). They take 64-bit half-float RGBA, so frames go yuvs → RGBA → engine → yuvs through VideoToolbox and then the app's own renderer, like ground truth; that round trip alone scores 68.9 dB, so it doesn't affect the results. Results (`2026-12-15_10-21-33`, same 12 samples, middle frame from the frames either side of it, 66 ms apart):

| Engine | PSNR | SSIM | Time |
|---|---|---|---|
| VideoToolbox frame rate conversion, normal | 30.4 dB | 0.849 | 26 ms + ~5 ms colour conversion |
| VideoToolbox frame rate conversion, quality | 30.4 dB | 0.849 | 42 ms + ~5 ms |
| Apple ML (`VTLowLatencyFrameInterpolation`, the app's engine) | 30.2 dB | 0.843 | 16 ms, conversions included |
| VideoToolbox optical flow + the app's synthesis kernel | 28.7 dB | 0.838 | 14 ms + ~5 ms |
| Metal optical flow, fast (the app's fallback engine) | 26.2 dB | 0.754 | 9 ms |
| MetalFX frame interpolation | 21.3 dB | 0.622 | 14 ms (outputs the later frame) |

- **Frame rate conversion** scores best, but only 0.26 dB above Apple ML (it wins 8 of 12 samples and loses 4), at about twice the time. That's ~15 ms more latency on every generated frame for a difference you won't see. Its time is a little pessimistic: unrelated samples are submitted in "random" mode, which clears its caches, and live frames would be "sequential". The verdict doesn't change. Quality priority adds nothing (within 0.05 dB) at 1.6× the time. **Keep Apple ML.**
- **VideoToolbox optical flow into the app's own synthesis kernel** beats the Metal engine by 2.4 dB and wins 11 of 12 samples. It loses the calmest sample by 3 dB: VideoToolbox's flow is only 1/8 resolution (240×135 for 1080p), so small motions blur, and it streaks at the right edge. So about 2.4 dB of the Metal engine's 3.9 dB gap to Apple ML is its motion search; the other ~1.5 dB is synthesis and flow resolution. Flow units and direction were found from the data: values are in pixels of the flow buffer (×8 for 1080p), forward = earlier → later, by a 4.6 dB margin over the next distinct convention.
- **MetalFX frame interpolation** wrote back the later frame unchanged (99 dB against it; checked by filling its output with a test colour first) in all 8 setups tried: motion in pixels or normalised, either sign, history reset or primed with the earlier frame. It's built around a game's own depth, motion vectors and camera data; the lab can't tell whether it needs those or something else about how it was called. Dropped.
- Checks: every row scores best unshifted, bias within 0.3 of 255, and the upscaler scores are identical to the earlier runs.
- **Options, not done.** Each changes the app, so it needs a reinstall, the camera prompt and a live check:
  1. When Apple ML can't run, fall back to VideoToolbox optical flow + the app's synthesis instead of Metal optical flow "quality": +2.4 dB at 1080p, ~19 ms with conversions. **Probably not worth it.** Apple ML refuses input above 1080p (the session starts, then every request fails with "Processor is not initialized"; checked at 1440p and 4K), so above 1080p is where the fallback matters. There VideoToolbox's flow takes 37 ms at 1440p and 39 ms at 4K (flow 480×270; timed on test patterns: at 1080p the same probe took 16 ms, where real frames took under 14 ms including synthesis): over the 33 ms a 30 fps game allows before conversion and synthesis. At 1080p the fallback only runs if an Apple ML session fails. The simpler change is the "fast" fallback proposed under item 10.
  2. Seed the Metal engine's fine search with VideoToolbox's coarse flow. That could fix both weaknesses (large motions for Metal, small ones for VideoToolbox). Needs shader work; the lab can score it.

**16. CI and releases: done. CI green on GitHub; local signing checked; notarization parked.**

- **CI** (`.github/workflows/ci.yml`): every push and pull request, on GitHub's `macos-26` runner (its default Xcode 26; the workflow prints the exact version, and `XCODE_APP` pins another). Fetches the Metal toolchain if missing, generates the project with xcodegen, runs `xcodebuild test`, and uploads the results on failure. Its exact steps pass in a fresh clone on this Mac (68 tests). First run on GitHub (run 49564195657): the build and 65 of 68 tests passed, renderer and optical flow included (the runner VM has a Metal GPU). The 3 failures need hardware a VM doesn't have: Apple ML frame interpolation, real-time ProRes decoding, and a GPU fast enough for the 28 ms frame-gen budget. A later run also failed the real-time 120 Hz generation test (17 generated frames, 20 needed), which had passed the first time. Those 4 now skip, with the reason shown, only inside a virtual machine (`TestHardware.isVirtualMachine`, from `kern.hv_vmm_present`); on a Mac they still run. GitHub's macOS arm64 runners were short of capacity that day: one run was cancelled after 15 minutes without getting a runner. **Green since run 49572709882** (2 minutes; 64 pass, 4 skipped with their reasons in the log).
- **Camera prompt on every reinstall:** `install.sh` now always re-signs (hardened runtime, entitlements). It signs a staged copy first and replaces the installed app only once that verifies, so a failed signing leaves the working app in place. It uses a Developer ID or Apple Development identity if there is one, else "CastLight Local Signing" (`scripts/make-signing-identity.sh`: self-signed, this Mac only, nothing sent anywhere), else ad hoc with a warning that names the fix. "CastLight Local Signing" was created (with your OK). **Checked:** two separate builds, which started with different ad-hoc requirements (`cdhash H"c2a2…"`, `cdhash H"1cab…"`), both sign to `identifier "app.castlight.CastLight" and certificate leaf = H"9f20551a…"`, so macOS sees every build as the same app. After the first keychain dialog, signing runs without asking (2–5 s). Still to see: the first signed install asks for camera and microphone access once more (new requirement), and the next one doesn't; do it right before the live recheck.
- **Release DMG** (`scripts/release.sh`):
  - `--local` checked: the DMG verifies and mounts; the app inside has a valid signature, is arm64 only, carries the version and build number (commit count), and keeps the camera and microphone entitlements. Gatekeeper rejects it, as expected without a Developer ID.
  - The Developer ID + notarization path is untested: it needs an Apple Developer Program membership. **Parked:** no Apple developer account for now (your choice, 2026-12-15), so local installs use the self-signed certificate and release DMGs stay un-notarized.
  - `.github/workflows/release.yml`: pushing a `v*` tag builds the DMG and attaches it to a **draft** release. It is signed and notarized when the Developer ID secrets exist, otherwise it's the `--local` build.
- **First release, [v0.1.0](https://github.com/Kanakjr/CastLight/releases/tag/v0.1.0), published 2026-12-16:**
  - The notes are in `docs/releases/v0.1.0.md`; the workflow attaches them to the draft. They cover requirements, install, the first-open steps for an un-notarized app, what's in it, and limits.
  - The README has a Download link and the same steps.
  - Fixed on the way:
    - the `.sha256` file held the build machine's full path, so `shasum -c` failed next to a download;
    - the GitHub DMG was going to be called `CastLight-<version>-local.dmg` (now `--plain-name`).
  - **Run by hand on GitHub** (run 49730670834, no tag, about 2 minutes): `CastLight-0.1.0.dmg`, ad hoc, arm64, 0.1.0 build 42, Xcode 26.6 with the macOS 26.5 SDK.
    - Downloaded, its checksum verified.
    - The app's signature and entitlements are intact.
    - A copy started and ran with no errors.
  - **The tag build** (run 49739527251) made the draft with the notes, `CastLight-0.1.0.dmg` (build 43) and its `.sha256`.
    The draft's files were downloaded and checked before publishing: checksum OK, signature valid, arm64.
    The public download works without signing in, and `releases/latest` points to v0.1.0.
  - Not tested: Gatekeeper's first-open dialog on a Mac that downloaded it. `spctl` rejects the app, as expected. Apple documents Privacy & Security → Open Anyway for this case; some developers report "damaged" instead, so the notes also give the `xattr` command.

**18. UI redesign and app icon: done.** You approved the mockup and icon A ("light beam") on 2026-12-15.

- **Icon:** drawn in code (`scripts/icon/draw-icon.swift`); `scripts/make-app-icon.sh` writes all 10 sizes into the asset catalog. Checked: the built app has `CFBundleIconName`, and macOS masks it into its rounded square with no legacy-icon frame.
- **Home window:** the capture card with one Play button (Return), three modes (Fastest, Balanced, Smoothest) with the delay each costs, and "Play a recording…" (with the last recording one click away).
- **Settings window (⌘,):** Capture, Picture, Motion, Sound, Recording and Advanced, in plain words. The app's teal accent replaces system blue (`AccentColor`).
- **Viewer:** a control bar (mode, mute, screenshot, record, compare, panel, full screen) that fades after 2 s without mouse movement and is then removed from the view. The window buttons fade with it. The ⌘O panel has Picture, Motion and Sound pages, each sized to its rows. A stats pill (⌘I) shows fps, output height and latency; the detailed overlay is an Advanced setting. Esc closes the panel first, then the viewer.
- **Menus:** the test patterns and clip loop moved to File; Playback has every shortcut, so they work while the controls are hidden.
- **Tests:** 71 in 20 suites pass (new: `PlayModeTests`).
- **Frame timing, before and after** (the same 63 s of the reference clip, Release build, 1280×720 window, Balanced, sound muted):

  | | Shown per second (median / p10 / min) | Real frame, queued → on screen (median / p90) | Dropped |
  |---|---|---|---|
  | Before | 60 / 57 / 55 | 20.8 / 26.8 ms | 1 |
  | After | 60 / 57 / 55 | 21.1 / 26.6 ms | 0 |

  In two runs while screenshots were being taken, frames stopped being shown for 3 s and for 101 s, though they were still drawn. There was no display sleep at those times. The likely cause is the window being fully covered by another app, since macOS doesn't show frames for a window no one can see. A later 139 s run, past the same scene and the clip's loop, showed every frame but one.

**19. Keep the display awake while playing: done** (`20b47fe`). A game played on the console's controller gives the Mac no keyboard or mouse input, so the display used to go dark after the idle time in System Settings (30 minutes on this Mac). The viewer's activity was against idle system sleep only.

- **Fix:** from `start()` to `stop()` the viewer now holds `ViewerSession.playbackActivityOptions`: `.userInteractive`, `.latencyCritical` and `.idleDisplaySleepDisabled`. The activity is named for its source ("Live HDMI Capture", "Playing a recording", "Playing a test pattern").
- **Test:** `PlaybackActivityTests` asks the power manager (`IOPMCopyAssertionsByProcess`) which assertions the activity creates. It finds `PreventUserIdleDisplaySleep` and `PreventUserIdleSystemSleep` while the activity is held and neither after it ends. Without the new option the test fails on the display check. 73 tests in 21 suites pass.
- **Checked in the installed Release build (2026-12-16):** with File → Test Pattern → 1080p60 HDMI open, `pmset -g assertions` listed CastLight holding `PreventUserIdleSystemSleep` and `PreventUserIdleDisplaySleep`, both named "Playing a test pattern", and the system-wide display-sleep count was 1. After the viewer closed, CastLight held none and the count was 0. The monitor was back at 75 Hz after the full-screen 60 Hz switch.
- **Not tested:** minimizing. The session stops only when its window closes (`onDisappear`, Esc, Close), so a minimized viewer most likely keeps the display awake too.

**17. iPad version — built, running with the real card (2026-12-26).** Target `CastLightPad`: the Mac's engine with its own capture, sound and touch interface in `iPad/`. Installed by `scripts/install-ipad.sh`. Checked on an iPad Pro 11" (M2, 120 Hz, iPadOS 27.3) with the UGREEN card and the Xbox running GTA VI:

- **Picture:** iPadOS offers the card at 1080p60 in 4:2:0 only (4:2:2 isn't listed, unlike on the Mac) and 1440p30. 60 fps in, 60 fps out, 5–6 ms of GPU time per frame with NIS at 2388×1343.
- **Delay, card timestamp to screen:** about 14 ms with nothing added; 48–54 ms while frames are being added, depending on the mode. The card's own delay isn't included (item 14).
- **Frame generation:** Apple ML takes 20 ms per frame while playing, inside the 28 ms a 30 fps game allows. At 60 frames a second it takes 17 ms, more than there is, so 60 → 120 isn't offered on the iPad. Optical flow: 8 ms fast, 10 ms quality.
- **Even motion:** the Mac's pacer did badly on this display (16% of frames on screen for exactly 16.7 ms). The iPad's display can be told when to show a frame instead:

| Timing, frame generation on | Frames lasting exactly 16.7 ms | Delay | Used by |
|---|---|---|---|
| As soon as drawn (trial build) | 50% | 44 ms | |
| Fixed lead (`PresentClock`, 4 ms handover) | 85% and 96% (two runs) | 48–49 ms | Balanced |
| Held for 1/60 s | 100% | 54 ms | Smoothest |

  Each run is 8 seconds of GTA VI from the card, with 0 or 1 frames dropped. Locking frames to the display's own refreshes (1/240 or 1/120 s) was tried and was no better than the fixed lead. Without added frames, Smoothest drops none and takes 18 ms (one present waiting at a time had dropped 27 of about 480 and taken 30 ms); Fastest takes 14 ms.
- **What's drawn over the picture matters:** a message with a glass background upset the timing for the 2.8 s it showed (16% to 0% even), most likely because the system has to blur the moving picture behind it. With a plain background the same test went from 31% to 62% overall (one run each). The control bar and the settings panel are still glass and probably have the same effect while they're open; that wasn't measured by itself. With the stats shown, 77% of frames are even.
- **Footage with an uneven frame rate:** a 20-second clip where the game itself skips and repeats frames makes frame generation switch on and off, and about 50 of 530 frames were dropped. Live play had none of this in these runs. The detection is shared with the Mac.
- **Recording and screenshots:** work, with the card's sound in the file and at most 1 of 418 frames left out of a recording from the card. In Balanced, 62–70% of frames are even on screen while recording.
- **Leaving and returning:** a recording is finished and saved on the way out, and picture and sound come back by themselves.
- **Sound:** the card's USB audio, read and played in one callback, no input errors. It's only read while the route says the input is USB, so the iPad's own microphone can't be heard.
- **Heat:** normal through about 3.5 minutes of play with frame generation. Frame generation pauses by itself if the iPad reports it's hot; that hasn't happened yet, so it's untested.
- **Limits:** a free Apple ID signs it for 7 days at a time.
- **Not checked on the iPad yet:** plugging the card in while the app is open, Bluetooth sound, Split View, and sessions longer than about 3.5 minutes.

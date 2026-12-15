#!/bin/bash
# Replay lab (docs/PLAN.md item 10): scores every upscaler and frame-gen engine on the reference recording,
# frame-exact, against ground truth from the recording itself. Writes report.md, report.json and side-by-side
# PNG crops to a new folder and prints the report.
#
#   scripts/replay-lab.sh [reference.mov]
#
# Optional environment: CASTLIGHT_LAB_OUT (output folder), CASTLIGHT_LAB_SAMPLES (12), CASTLIGHT_LAB_STRIDE (240
# unique frames between samples), CASTLIGHT_LAB_SKIP (90), CASTLIGHT_LAB_IMAGES (3), CASTLIGHT_LAB_PARTS
# ("upscalers", "framegen" or both, the default).
# The tests run inside a test copy of the app, so a running CastLight is quit first.
set -euo pipefail
cd "$(dirname "$0")/.."
REF="${1:-$HOME/Movies/CastLight/Reference/2026-12-14_SeriesS_GTA6_1080p60_raw-yuy2_prores422hq.mov}"
OUT="${CASTLIGHT_LAB_OUT:-$HOME/Movies/CastLight/ReplayLab/$(date +%Y-%m-%d_%H-%M-%S)}"
[ -f "$REF" ] || { echo "Reference not found: $REF" >&2; exit 1; }
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p "$OUT"
osascript -e 'tell application id "app.castlight.CastLight" to quit' >/dev/null 2>&1 || true

export TEST_RUNNER_CASTLIGHT_REFERENCE="$REF" TEST_RUNNER_CASTLIGHT_LAB_OUT="$OUT"
for v in SAMPLES STRIDE SKIP IMAGES PARTS; do
  name="CASTLIGHT_LAB_$v"
  [ -n "${!name:-}" ] && export "TEST_RUNNER_$name=${!name}"
done
if ! xcodebuild test -project CastLight.xcodeproj -scheme CastLight -derivedDataPath build \
     -only-testing:CastLightTests/ReplayLabTests > "$OUT/xcodebuild.log" 2>&1; then
  grep -E "error:|✘" "$OUT/xcodebuild.log" | head -20 >&2
  echo "Replay lab failed; full log: $OUT/xcodebuild.log" >&2
  exit 1
fi
cat "$OUT/report.md"
echo
echo "Replay lab: $OUT"

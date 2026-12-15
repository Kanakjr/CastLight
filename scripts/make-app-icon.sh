#!/bin/zsh
# Renders the app icon from scripts/icon/draw-icon.swift into every size Resources/Assets.xcassets/AppIcon.appiconset
# needs. Re-run after changing the drawing.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SET="$ROOT_DIR/Resources/Assets.xcassets/AppIcon.appiconset"
MASTER="$ROOT_DIR/build/icon-1024.png"
mkdir -p "$ROOT_DIR/build"
swift "$ROOT_DIR/scripts/icon/draw-icon.swift" "$MASTER"
images=()
for pt in 16 32 128 256 512; do
  for scale in 1 2; do
    px=$(( pt * scale ))
    suffix=""; [[ $scale == 2 ]] && suffix="@2x"
    name="icon_${pt}x${pt}${suffix}.png"
    sips -z $px $px "$MASTER" --out "$SET/$name" >/dev/null
    images+=("    { \"idiom\" : \"mac\", \"size\" : \"${pt}x${pt}\", \"scale\" : \"${scale}x\", \"filename\" : \"$name\" }")
  done
done
{
  echo '{'
  echo '  "images" : ['
  print -l -- "${(j:,\n:)images}"
  echo '  ],'
  echo '  "info" : { "author" : "xcode", "version" : 1 }'
  echo '}'
} > "$SET/Contents.json"
echo "Icon written to $SET"

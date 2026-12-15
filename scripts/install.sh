#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="CastLight.app"
BUILD_APP="$ROOT_DIR/build/Build/Products/Release/$APP_NAME"
DEST_APP="/Applications/$APP_NAME"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
source "$ROOT_DIR/scripts/lib-signing.sh"

echo "==> Regenerating Xcode project via xcodegen..."
cd "$ROOT_DIR"
xcodegen generate

echo "==> Building CastLight (Release)..."
xcodebuild -project CastLight.xcodeproj \
  -scheme CastLight \
  -configuration Release \
  -derivedDataPath "$ROOT_DIR/build" \
  build | tail -n 25

if [[ ! -d "$BUILD_APP" ]]; then
  echo "ERROR: Built app not found at $BUILD_APP" >&2
  exit 1
fi

if pgrep -x "CastLight" >/dev/null 2>&1; then
  echo "==> Quitting running CastLight instance..."
  osascript -e 'tell application "CastLight" to quit' >/dev/null 2>&1 || true
  sleep 1
  pkill -x "CastLight" >/dev/null 2>&1 || true
fi

echo "==> Installing to $DEST_APP..."
rm -rf "$DEST_APP"
ditto "$BUILD_APP" "$DEST_APP"
xattr -cr "$DEST_APP" >/dev/null 2>&1 || true

# Always re-sign: with a stable identity macOS keeps the camera and microphone permission across installs
# (see scripts/lib-signing.sh); ad hoc only when there is none.
castlight_pick_identity
echo "==> Signing ($CASTLIGHT_SIGN_NAME)..."
codesign --force --options runtime --entitlements "$ROOT_DIR/Resources/CastLight.entitlements" \
  --sign "$CASTLIGHT_SIGN_ID" "$DEST_APP"
codesign --verify --strict "$DEST_APP"

if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$DEST_APP" >/dev/null 2>&1 || true
fi

echo "==> Verifying bundle contents..."
codesign -dvv "$DEST_APP" 2>&1 | grep -E "Identifier=|Signature=|Authority=" || true
castlight_report_requirement "$DEST_APP"
ls -la "$DEST_APP/Contents/Resources/default.metallib" "$DEST_APP/Contents/Info.plist"
echo "Done: $DEST_APP installed."

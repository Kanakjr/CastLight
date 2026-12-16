#!/bin/zsh
# Builds a release DMG in dist/ (docs/PLAN.md item 16).
#
#   scripts/release.sh [--version 1.2.3] [--local] [--plain-name]
#
# Default: signs with your "Developer ID Application" identity (hardened runtime, secure timestamp), notarizes with
# Apple and staples the ticket, so the DMG opens on any Mac without warnings. Needs:
#   - an Apple Developer Program membership and its Developer ID Application certificate in your keychain;
#   - notarization credentials, either a keychain profile you store once with
#       xcrun notarytool store-credentials castlight-notary --apple-id <you> --team-id <TEAM>
#     (it asks for an app-specific password; set CASTLIGHT_NOTARY_PROFILE to use another name), or an App Store
#     Connect API key in NOTARY_KEY_PATH, NOTARY_KEY_ID and NOTARY_ISSUER_ID (what the GitHub release workflow uses).
#
# --local: no Developer ID needed and nothing is sent to Apple. Signs with the identity install.sh would use (ad hoc
# if there is none) and skips notarization. Fine for this Mac; on another Mac, Gatekeeper blocks it until the user
# allows it in System Settings → Privacy & Security.
#
# --plain-name: call the DMG CastLight-<version>.dmg even with --local (the GitHub release does this; its notes say
# it isn't notarized). Without it, a --local DMG is CastLight-<version>-local.dmg.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
source "$ROOT_DIR/scripts/lib-signing.sh"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

VERSION=""
LOCAL=0
PLAIN_NAME=0
while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --local) LOCAL=1; shift ;;
    --plain-name) PLAIN_NAME=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ "$LOCAL" = 1 ]; then
  castlight_pick_identity
else
  if ! castlight_pick_identity developer-id; then
    echo "No \"Developer ID Application\" identity in your keychain." >&2
    echo "A notarized DMG needs an Apple Developer Program membership and that certificate (Xcode → Settings →" >&2
    echo "Accounts → Manage Certificates). For a DMG for this Mac only, run: scripts/release.sh --local" >&2
    exit 1
  fi
fi

DERIVED="$ROOT_DIR/build/release"
APP_BUILT="$DERIVED/Build/Products/Release/CastLight.app"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

echo "==> Building (Release)..."
mkdir -p "$DERIVED"
xcodegen generate >/dev/null
xcodebuild -project CastLight.xcodeproj -scheme CastLight -configuration Release -derivedDataPath "$DERIVED" \
  build > "$DERIVED.log" 2>&1 || { tail -n 30 "$DERIVED.log" >&2; exit 1; }

APP="$STAGE/CastLight.app"
ditto "$APP_BUILT" "$APP"
PLIST="$APP/Contents/Info.plist"
[ -n "$VERSION" ] && /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")"
BUILD_NUMBER="$(git rev-list --count HEAD)"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$PLIST"

echo "==> Signing CastLight $VERSION ($BUILD_NUMBER) with: $CASTLIGHT_SIGN_NAME"
SIGN_ARGS=(--force --options runtime --entitlements "$ROOT_DIR/Resources/CastLight.entitlements" --sign "$CASTLIGHT_SIGN_ID")
[ "$LOCAL" = 0 ] && SIGN_ARGS+=(--timestamp)
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --strict "$APP"
castlight_report_requirement "$APP"

echo "==> Packaging..."
mkdir -p "$ROOT_DIR/dist"
SUFFIX=""
[ "$LOCAL" = 1 ] && [ "$PLAIN_NAME" = 0 ] && SUFFIX="-local"
DMG="$ROOT_DIR/dist/CastLight-$VERSION$SUFFIX.dmg"
ln -s /Applications "$STAGE/Applications"
# hdiutil works on macOS 26 and 27 (27 calls it deprecated in favour of `diskutil image`); hide just that warning.
hdiutil create -volname "CastLight $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" \
  >/dev/null 2> >(grep -v "is deprecated" >&2)

if [ "$LOCAL" = 0 ]; then
  codesign --force --timestamp --sign "$CASTLIGHT_SIGN_ID" "$DMG"
  echo "==> Notarizing (this can take a few minutes)..."
  if [ -n "${NOTARY_KEY_PATH:-}" ]; then
    xcrun notarytool submit "$DMG" --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" --wait
  else
    xcrun notarytool submit "$DMG" --keychain-profile "${CASTLIGHT_NOTARY_PROFILE:-castlight-notary}" --wait
  fi
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature -v "$DMG"
fi

# Bare file name in the checksum file, so `shasum -c CastLight-<version>.dmg.sha256` works next to the download.
(cd "$(dirname "$DMG")" && shasum -a 256 "$(basename "$DMG")") | tee "$DMG.sha256"
echo "Done: $DMG"
[ "$LOCAL" = 1 ] && echo "Not notarized: other Macs will block it until it's allowed in Privacy & Security."
exit 0

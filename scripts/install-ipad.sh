#!/bin/bash
# Builds CastLight for iPad and installs it on a paired iPad, over USB or Wi-Fi.
#
#   scripts/install-ipad.sh            build, install and open
#   scripts/install-ipad.sh --no-open  build and install only
#
# Needs Xcode signed in with an Apple ID (a free one works), and Developer Mode on the iPad. With a free Apple ID the
# app stops opening after 7 days; run this again to renew it. Your settings and recordings stay on the iPad.
#
# TEAM_ID and IPAD_ID override the signing team and the iPad (its name or identifier).
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "error: $*" >&2; exit 1; }

# devicectl and the iOS SDK come with Xcode, not the Command Line Tools.
if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcrun -f devicectl >/dev/null 2>&1; then
  [[ -d /Applications/Xcode.app ]] || fail "Xcode isn't in /Applications. Set DEVELOPER_DIR to its Contents/Developer."
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
command -v xcodegen >/dev/null || fail "xcodegen is missing: brew install xcodegen"

TEAM="${TEAM_ID:-}"
if [[ -z "$TEAM" ]]; then
  # The team is the organisational unit of the Apple Development certificate.
  TEAM=$(security find-certificate -c "Apple Development" -p 2>/dev/null | openssl x509 -noout -subject -nameopt multiline 2>/dev/null \
    | awk -F'= ' '/organizationalUnitName/ {print $2; exit}')
fi
[[ -n "$TEAM" ]] || fail "No Apple Development certificate. In Xcode, open Settings > Accounts, add your Apple ID and create one (Manage Certificates)."

DEVICE="${IPAD_ID:-}"
if [[ -z "$DEVICE" ]]; then
  LIST=$(mktemp)
  trap 'rm -f "$LIST"' EXIT
  xcrun devicectl list devices --json-output "$LIST" >/dev/null
  DEVICE=$(python3 - "$LIST" <<'PY'
import json, sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    if d["hardwareProperties"].get("deviceType") == "iPad" and d["connectionProperties"].get("pairingState") == "paired":
        print(d["hardwareProperties"]["udid"])
        break
PY
)
fi
[[ -n "$DEVICE" ]] || fail "No paired iPad. Connect it with a cable once, tap Trust, and turn on Developer Mode in Settings > Privacy & Security."

mkdir -p build
echo "Building…"
xcodegen generate -q
if ! xcodebuild -project CastLight.xcodeproj -scheme CastLightPad -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build/ios \
  DEVELOPMENT_TEAM="$TEAM" -allowProvisioningUpdates build </dev/null >build/ios.log 2>&1; then
  grep -E "error:" build/ios.log | sort -u >&2 || true
  fail "The build failed; see build/ios.log"
fi

APP=build/ios/Build/Products/Release-iphoneos/CastLight.app
echo "Installing…"
# Over Wi-Fi the first try often fails while the iPad is asleep: it wakes the connection up.
for try in 1 2 3 4; do
  if xcrun devicectl device install app --device "$DEVICE" "$APP" >build/ios-install.log 2>&1; then break; fi
  if [[ $try == 4 ]]; then
    grep -m1 "ERROR" build/ios-install.log >&2 || true
    fail "Couldn't install. Wake and unlock the iPad, check it's on the same Wi-Fi (or plug it in), and run this again."
  fi
  sleep 4
done
EXPIRES=$(security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null | plutil -extract ExpirationDate raw - 2>/dev/null || true)
echo "Installed.${EXPIRES:+ This copy opens until $EXPIRES.}"

if [[ "${1:-}" != "--no-open" ]]; then
  xcrun devicectl device process launch --terminate-existing --device "$DEVICE" app.castlight.ipad >/dev/null \
    && echo "Opened on the iPad." || echo "Couldn't open it: unlock the iPad and tap CastLight."
fi

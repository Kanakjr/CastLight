# Shared by install.sh and release.sh (zsh or bash): picks the code-signing identity.
#
# Why it matters: an ad-hoc signature's designated requirement is the build's own hash (`cdhash H"…"`), so macOS
# treats every build as a new app and asks for camera and microphone access again after each install. Any real
# certificate gives a requirement that stays the same from build to build, and the permission sticks.
#
# Order: $CASTLIGHT_SIGN_IDENTITY (a name or SHA-1), then a valid Developer ID Application or Apple Development
# identity, then the self-signed "CastLight Local Signing" made by make-signing-identity.sh (macOS lists it as not
# trusted, which doesn't matter for signing on this Mac), then ad hoc ("-").
#
# Sets CASTLIGHT_SIGN_ID (what to pass to `codesign -s`) and CASTLIGHT_SIGN_NAME (for messages).

CASTLIGHT_LOCAL_IDENTITY_NAME="CastLight Local Signing"

castlight_pick_identity() {
  local prefer="${1:-}"   # "developer-id" to require a Developer ID Application identity
  CASTLIGHT_SIGN_ID="-"
  CASTLIGHT_SIGN_NAME="ad hoc"
  if [ -n "${CASTLIGHT_SIGN_IDENTITY:-}" ]; then
    CASTLIGHT_SIGN_ID="$CASTLIGHT_SIGN_IDENTITY"
    CASTLIGHT_SIGN_NAME="$CASTLIGHT_SIGN_IDENTITY"
    return 0
  fi
  local valid line
  valid="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  for pattern in "Developer ID Application" "Apple Development"; do
    [ "$prefer" = "developer-id" ] && [ "$pattern" != "Developer ID Application" ] && continue
    line="$(printf '%s\n' "$valid" | grep "\"$pattern" | head -n 1 || true)"
    if [ -n "$line" ]; then
      CASTLIGHT_SIGN_ID="$(printf '%s\n' "$line" | awk '{print $2}')"
      CASTLIGHT_SIGN_NAME="$(printf '%s\n' "$line" | sed -E 's/^[^"]*"([^"]*)".*/\1/')"
      return 0
    fi
  done
  [ "$prefer" = "developer-id" ] && return 1
  line="$(security find-identity -p codesigning 2>/dev/null | grep "\"$CASTLIGHT_LOCAL_IDENTITY_NAME\"" | head -n 1 || true)"
  if [ -n "$line" ]; then
    CASTLIGHT_SIGN_ID="$(printf '%s\n' "$line" | awk '{print $2}')"
    CASTLIGHT_SIGN_NAME="$CASTLIGHT_LOCAL_IDENTITY_NAME"
  fi
  return 0
}

# Prints the designated requirement and warns when it is a build hash (every install will ask for access again).
castlight_report_requirement() {
  local app="$1" req
  req="$(codesign -d -r- "$app" 2>&1 | sed -n 's/^#* *designated => //p')"
  echo "    Signed with: $CASTLIGHT_SIGN_NAME"
  echo "    Requirement: $req"
  case "$req" in
    cdhash*)
      echo "    Note: an ad-hoc signature changes with every build, so macOS asks for camera and microphone access"
      echo "    again after each install. Run scripts/make-signing-identity.sh once to stop that."
      ;;
  esac
}

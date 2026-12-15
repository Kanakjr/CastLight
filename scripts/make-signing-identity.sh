#!/bin/zsh
# Creates a self-signed code-signing certificate, "CastLight Local Signing", in your login keychain. install.sh then
# signs every build with it, so macOS keeps the camera and microphone permission across reinstalls (it asks once
# more, on the first install after this, and then not again).
#
# Only for this Mac: other Macs don't trust it. Sharing the app needs a Developer ID (see scripts/release.sh).
# Nothing leaves this Mac. To undo: Keychain Access → login → My Certificates → delete "CastLight Local Signing".
# The first signing may show a dialog asking to let codesign use the key: choose Always Allow.
set -euo pipefail

NAME="CastLight Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
OPENSSL=/usr/bin/openssl   # LibreSSL: its PKCS#12 files import without extra flags

if security find-identity -p codesigning 2>/dev/null | grep -q "\"$NAME\""; then
  echo "Already in your keychain: $NAME"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS="$("$OPENSSL" rand -hex 16)"
"$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
  -out "$TMP/identity.p12" -passout "pass:$PASS"
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null

echo "Created: $NAME"
security find-identity -p codesigning | grep "\"$NAME\""
echo "Next: scripts/install.sh (macOS asks for camera and microphone access once more, then remembers it)."

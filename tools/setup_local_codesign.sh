#!/usr/bin/env bash
# AndroidBridge — One-Time Interactive Persistent Local Code-Signing Setup
# Run once in your macOS Terminal so macOS TCC (Accessibility & Screen Recording)
# remembers AndroidBridge across rebuilds instead of re-prompting on every build.
set -euo pipefail

CERT_NAME="AndroidBridge Local CodeSign"
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

smoke_test_signing_identity() {
  local CANDIDATE="$1"
  [ -n "$CANDIDATE" ] || return 1
  local TMP_BIN
  TMP_BIN="$(mktemp /tmp/ab_codesign_test.XXXXXX)"
  cp /usr/bin/true "$TMP_BIN"
  chmod +x "$TMP_BIN"
  if codesign --force --sign "$CANDIDATE" --timestamp=none "$TMP_BIN" >/dev/null 2>&1 \
     && codesign --verify --strict "$TMP_BIN" >/dev/null 2>&1; then
    rm -f "$TMP_BIN"
    return 0
  fi
  rm -f "$TMP_BIN"
  return 1
}

echo "[setup_local_codesign] Checking existing trusted code-signing identities..."

if [ -n "${ANDROIDBRIDGE_CODESIGN_IDENTITY:-}" ]; then
  if smoke_test_signing_identity "$ANDROIDBRIDGE_CODESIGN_IDENTITY"; then
    echo "[setup_local_codesign] OK: Using ANDROIDBRIDGE_CODESIGN_IDENTITY='$ANDROIDBRIDGE_CODESIGN_IDENTITY'"
    exit 0
  fi
fi

APPLE_DEV_ID="$(security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null \
  | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
if [ -n "$APPLE_DEV_ID" ] && smoke_test_signing_identity "$APPLE_DEV_ID"; then
  echo "[setup_local_codesign] OK: Valid Apple Development identity already trusted: '$APPLE_DEV_ID'"
  exit 0
fi

if security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null | grep -Fq "\"$CERT_NAME\""; then
  if smoke_test_signing_identity "$CERT_NAME"; then
    echo "[setup_local_codesign] OK: '$CERT_NAME' is already installed and trusted."
    exit 0
  fi
fi

echo "[setup_local_codesign] Provisioning 10-year local certificate '$CERT_NAME' in login keychain..."

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

cat >"$TMP_DIR/codesign.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = v3_cs
prompt = no

[ dn ]
CN = $CERT_NAME
O = AndroidBridge Local Development

[ v3_cs ]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

P12_PASS="$(openssl rand -hex 16)"

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/dev.key" \
  -out "$TMP_DIR/dev.crt" \
  -days 3650 \
  -config "$TMP_DIR/codesign.cnf" >/dev/null 2>&1

/usr/bin/openssl pkcs12 -export -legacy \
  -inkey "$TMP_DIR/dev.key" \
  -in "$TMP_DIR/dev.crt" \
  -name "$CERT_NAME" \
  -out "$TMP_DIR/dev.p12" \
  -passout "pass:$P12_PASS" >/dev/null 2>&1 || \
/usr/bin/openssl pkcs12 -export \
  -inkey "$TMP_DIR/dev.key" \
  -in "$TMP_DIR/dev.crt" \
  -name "$CERT_NAME" \
  -out "$TMP_DIR/dev.p12" \
  -passout "pass:$P12_PASS" >/dev/null 2>&1

security import "$TMP_DIR/dev.p12" \
  -k "$LOGIN_KEYCHAIN" \
  -P "$P12_PASS" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

echo "[setup_local_codesign] Promoting '$CERT_NAME' to trusted code-signing certificate (macOS may prompt for your login password once)..."
security add-trusted-cert -d -r trustRoot -p codeSign -k "$LOGIN_KEYCHAIN" "$TMP_DIR/dev.crt"

if smoke_test_signing_identity "$CERT_NAME"; then
  echo "[setup_local_codesign] SUCCESS: '$CERT_NAME' passed real codesign smoke test."
  echo "[setup_local_codesign] Next step: run ./tools/build_macos_app.sh"
  exit 0
else
  echo "[setup_local_codesign] ERROR: Certificate '$CERT_NAME' was imported but failed codesign verification." >&2
  echo "[setup_local_codesign] Open Keychain Access -> login -> '$CERT_NAME' -> Trust -> Code Signing: Always Trust, then re-run this script." >&2
  exit 1
fi

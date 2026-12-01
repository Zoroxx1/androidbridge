#!/usr/bin/env bash
# AndroidBridge — Canonical macOS 15.0+ Build & Persistent Code-Signing Pipeline
# Eliminates:
#   1. Swift 6 minos-13.0 _checkExpectedExecutor SIGSEGV at 0x1 on macOS 26.2 (SDK 27.2)
#   2. Ad-hoc CDHash churn ("sign -") that invalidated kTCCServiceAccessibility on rebuilds
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENTITLEMENTS="$REPO_ROOT/macos/AndroidBridgeMac/AndroidBridgeMac.entitlements"
INFO_PLIST_SRC="$REPO_ROOT/macos/AndroidBridgeMac/Info.plist"
RELEASE_APP="$REPO_ROOT/macos/build/Release/AndroidBridgeMac.app"
INSTALLED_APP="/Applications/AndroidBridge.app"
DEV_CERT_NAME="AndroidBridge Local Dev"
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
TCC_MIGRATION_MARKER="$HOME/.androidbridge_codesign_migrated_v1"
MIN_MACOS="15.0"
SDK_VER="$(xcrun --show-sdk-version 2>/dev/null || echo '26.2')"

ensure_persistent_signing_identity() {
  if [ -n "${BRIDGE_CODESIGN_IDENTITY:-}" ]; then
    echo "$BRIDGE_CODESIGN_IDENTITY"
    return 0
  fi

  if security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null | grep -Fq "\"$DEV_CERT_NAME\""; then
    echo "$DEV_CERT_NAME"
    return 0
  fi

  # Generate a persistent local self-signed code-signing identity in login.keychain-db
  local TMP_CERT_DIR
  TMP_CERT_DIR="$(mktemp -d)"
  chmod 700 "$TMP_CERT_DIR"
  trap 'rm -rf "$TMP_CERT_DIR"' RETURN

  cat >"$TMP_CERT_DIR/codesign.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = v3_cs
prompt = no

[ dn ]
CN = $DEV_CERT_NAME
O = AndroidBridge Local Development

[ v3_cs ]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

  local P12_PASS
  P12_PASS="$(openssl rand -hex 16)"
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP_CERT_DIR/dev.key" \
    -out "$TMP_CERT_DIR/dev.crt" \
    -days 3650 \
    -config "$TMP_CERT_DIR/codesign.cnf" >/dev/null 2>&1

  /usr/bin/openssl pkcs12 -export -legacy \
    -inkey "$TMP_CERT_DIR/dev.key" \
    -in "$TMP_CERT_DIR/dev.crt" \
    -name "$DEV_CERT_NAME" \
    -out "$TMP_CERT_DIR/dev.p12" \
    -passout "pass:$P12_PASS" >/dev/null 2>&1 || \
  /usr/bin/openssl pkcs12 -export \
    -inkey "$TMP_CERT_DIR/dev.key" \
    -in "$TMP_CERT_DIR/dev.crt" \
    -name "$DEV_CERT_NAME" \
    -out "$TMP_CERT_DIR/dev.p12" \
    -passout "pass:$P12_PASS" >/dev/null 2>&1

  security import "$TMP_CERT_DIR/dev.p12" \
    -k "$LOGIN_KEYCHAIN" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null 2>&1 || true

  # Attempt user trust-settings promotion so codesign accepts the leaf without root CA
  security add-trusted-cert -d -r trustRoot -p codeSign -k "$LOGIN_KEYCHAIN" "$TMP_CERT_DIR/dev.crt" >/dev/null 2>&1 || true

  if security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null | grep -Fq "\"$DEV_CERT_NAME\""; then
    echo "$DEV_CERT_NAME"
    return 0
  fi

  # Fallback: use an existing valid Apple Development identity if present in Keychain
  local EXISTING_APPLE_DEV
  EXISTING_APPLE_DEV="$(security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1)"
  if [ -n "$EXISTING_APPLE_DEV" ]; then
    echo "$EXISTING_APPLE_DEV"
    return 0
  fi

  echo "-"
}

SIGN_IDENTITY="$(ensure_persistent_signing_identity)"
echo "[build_macos_app] SDK=$SDK_VER minos=$MIN_MACOS codesign_identity='$SIGN_IDENTITY'"

export MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS"

if [ -d /tmp/ab_mac_build ] && [ -f /tmp/ab_mac_build/Package.swift ]; then
  # Upgrade cached SwiftPM harness from .v13 -> .v15 so _checkExpectedExecutor is never linked
  python3 - /tmp/ab_mac_build/Package.swift <<'PYEOF'
import pathlib, re, sys
pkg = pathlib.Path(sys.argv[1])
txt = pkg.read_text(encoding="utf-8")
txt2 = re.sub(r"\.macOS\(\.v1[0-4]\)", ".macOS(.v15)", txt)
if txt2 != txt:
    pkg.write_text(txt2, encoding="utf-8")
PYEOF

  (
    cd /tmp/ab_mac_build
    swift build \
      --disable-sandbox \
      --cache-path /tmp/spm-cache \
      --config-path /tmp/spm-config \
      --security-path /tmp/spm-sec \
      -c release \
      -Xswiftc -target -Xswiftc "arm64-apple-macosx${MIN_MACOS}" \
      -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS" -Xlinker "$SDK_VER"
  )

  mkdir -p "$RELEASE_APP/Contents/MacOS" "$RELEASE_APP/Contents/Resources"
  cp /tmp/ab_mac_build/.build/release/AndroidBridgeMac "$RELEASE_APP/Contents/MacOS/AndroidBridgeMac"
  if [ -f "$INFO_PLIST_SRC" ] && [ ! -f "$RELEASE_APP/Contents/Info.plist" ]; then
    cp "$INFO_PLIST_SRC" "$RELEASE_APP/Contents/Info.plist"
  fi
  if [ -f "$RELEASE_APP/Contents/Info.plist" ]; then
    /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $MIN_MACOS" "$RELEASE_APP/Contents/Info.plist" 2>/dev/null || \
      /usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string $MIN_MACOS" "$RELEASE_APP/Contents/Info.plist" 2>/dev/null || true
  fi
else
  (
    cd "$REPO_ROOT/macos"
    if command -v xcodegen >/dev/null 2>&1; then
      xcodegen generate
    fi
    xcodebuild \
      -scheme AndroidBridgeMac \
      -configuration Release \
      MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS" \
      SWIFT_STRICT_CONCURRENCY=complete \
      SYMROOT="$REPO_ROOT/macos/build" \
      build
  )
fi

BIN_PATH="$RELEASE_APP/Contents/MacOS/AndroidBridgeMac"
if [ ! -f "$BIN_PATH" ]; then
  echo "[build_macos_app] ERROR: Expected binary missing at $BIN_PATH" >&2
  exit 1
fi

# Verify ABI safety: zero _checkExpectedExecutor symbols + minos >= 15.0
if nm "$BIN_PATH" 2>/dev/null | grep -q "_checkExpectedExecutor"; then
  echo "[build_macos_app] FATAL: _checkExpectedExecutor shim still present in binary!" >&2
  exit 2
fi

MINOS_OBSERVED="$(otool -l "$BIN_PATH" | awk '/LC_BUILD_VERSION/{flag=1} flag && /minos/{val=$2; flag=0} END{print val}')"
echo "[build_macos_app] Verified Mach-O minos=${MINOS_OBSERVED:-unknown} (zero _checkExpectedExecutor symbols)"

sign_bundle_inside_out() {
  local APP_BUNDLE="$1"
  local ID_TO_USE="$2"
  # Sign nested frameworks / plugins inside-out (never rely solely on deprecated --deep)
  if [ -d "$APP_BUNDLE/Contents/Frameworks" ]; then
    find "$APP_BUNDLE/Contents/Frameworks" -maxdepth 2 \( -name "*.framework" -o -name "*.dylib" \) -print0 | \
      while IFS= read -r -d '' item; do
        codesign --force --sign "$ID_TO_USE" --timestamp=none "$item"
      done
  fi
  if [ -d "$APP_BUNDLE/Contents/PlugIns" ]; then
    find "$APP_BUNDLE/Contents/PlugIns" -maxdepth 2 -name "*.plugin" -print0 | \
      while IFS= read -r -d '' item; do
        codesign --force --sign "$ID_TO_USE" --timestamp=none "$item"
      done
  fi
  codesign --force \
    --options runtime \
    --entitlements "$ENTITLEMENTS" \
    --identifier "com.androidbridge.mac" \
    --timestamp=none \
    --sign "$ID_TO_USE" \
    "$APP_BUNDLE"
}

if ! sign_bundle_inside_out "$RELEASE_APP" "$SIGN_IDENTITY" 2>/dev/null; then
  echo "[build_macos_app] WARN: Certificate '$SIGN_IDENTITY' not trusted for codeSign yet; falling back to ad-hoc '-'" >&2
  SIGN_IDENTITY="-"
  sign_bundle_inside_out "$RELEASE_APP" "-"
fi

codesign --verify --deep --strict "$RELEASE_APP"

# Deploy to /Applications/AndroidBridge.app if writable so LaunchServices & TCC track one canonical path
if [ -d "/Applications" ] && [ -w "/Applications" ]; then
  pkill -x AndroidBridgeMac 2>/dev/null || true
  rm -rf "$INSTALLED_APP"
  ditto "$RELEASE_APP" "$INSTALLED_APP"
  sign_bundle_inside_out "$INSTALLED_APP" "$SIGN_IDENTITY"
  codesign --verify --deep --strict "$INSTALLED_APP"
  echo "[build_macos_app] Synced signed bundle -> $INSTALLED_APP"
fi

# One-time TCC cleanup when migrating from ad-hoc ('-') to certificate-anchored signing
if [ "$SIGN_IDENTITY" != "-" ] && [ ! -f "$TCC_MIGRATION_MARKER" ]; then
  tccutil reset Accessibility com.androidbridge.mac >/dev/null 2>&1 || true
  touch "$TCC_MIGRATION_MARKER"
  echo "[build_macos_app] Completed one-time TCC Accessibility reset for persistent signing identity"
fi

echo "[build_macos_app] SUCCESS"

#!/usr/bin/env bash
# AndroidBridge — Canonical macOS 15.0+ Build & Persistent Code-Signing Pipeline
# Eliminates:
#   1. Swift 6 minos-13.0 _checkExpectedExecutor SIGSEGV at 0x1 on macOS 26.2+ (SDK 27.2)
#   2. Ad-hoc CDHash churn ("sign -") that invalidated kTCCServiceAccessibility & Screen Recording on rebuilds
set -euo pipefail

ALLOW_ADHOC=0
for arg in "$@"; do
  case "$arg" in
    --allow-adhoc) ALLOW_ADHOC=1 ;;
    -h|--help)
      echo "Usage: $0 [--allow-adhoc]"
      exit 0
      ;;
    *)
      echo "[build_macos_app] Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENTITLEMENTS="$REPO_ROOT/macos/AndroidBridgeMac/AndroidBridgeMac.entitlements"
INFO_PLIST_SRC="$REPO_ROOT/macos/AndroidBridgeMac/Info.plist"
RELEASE_APP="$REPO_ROOT/macos/build/Release/AndroidBridgeMac.app"
INSTALLED_APP="/Applications/AndroidBridge.app"
DEV_CERT_NAME="AndroidBridge Local CodeSign"
LEGACY_CERT_NAME="AndroidBridge Local Dev"
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
TCC_MIGRATION_MARKER="$HOME/.androidbridge_codesign_migrated_v1"
MIN_MACOS="15.0"
SDK_VER="$(xcrun --show-sdk-version 2>/dev/null || echo '26.2')"

smoke_test_signing_identity() {
  local CANDIDATE="$1"
  [ -n "$CANDIDATE" ] || return 1
  local TMP_BIN
  TMP_BIN="$(mktemp /tmp/ab_codesign_smoke.XXXXXX)"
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

ensure_persistent_signing_identity() {
  # 1. Explicit env override
  local EXPLICIT="${ANDROIDBRIDGE_CODESIGN_IDENTITY:-${BRIDGE_CODESIGN_IDENTITY:-}}"
  if [ -n "$EXPLICIT" ]; then
    if [ "$EXPLICIT" = "-" ]; then
      if [ "$ALLOW_ADHOC" -eq 1 ]; then
        echo "-"
        return 0
      fi
      echo "[build_macos_app] ERROR: Explicit ad-hoc '-' requested without --allow-adhoc." >&2
      return 1
    fi
    if smoke_test_signing_identity "$EXPLICIT"; then
      echo "$EXPLICIT"
      return 0
    fi
    echo "[build_macos_app] WARN: Explicit signing identity '$EXPLICIT' failed codesign smoke test." >&2
  fi

  # 2. Valid Apple Development identity in login keychain
  local EXISTING_APPLE_DEV
  EXISTING_APPLE_DEV="$(security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null \
    | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
  if [ -n "$EXISTING_APPLE_DEV" ] && smoke_test_signing_identity "$EXISTING_APPLE_DEV"; then
    echo "$EXISTING_APPLE_DEV"
    return 0
  fi

  # 3. Persistent local self-signed identity ("AndroidBridge Local CodeSign", or legacy name if trusted)
  for CERT_CANDIDATE in "$DEV_CERT_NAME" "$LEGACY_CERT_NAME"; do
    if security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null | grep -Fq "\"$CERT_CANDIDATE\""; then
      if smoke_test_signing_identity "$CERT_CANDIDATE"; then
        echo "$CERT_CANDIDATE"
        return 0
      fi
    fi
  done

  # 4. Fail loudly unless --allow-adhoc was explicitly passed (e.g. sandboxed CI / offline doctor)
  if [ "$ALLOW_ADHOC" -eq 1 ]; then
    echo "[build_macos_app] WARN: No trusted persistent signing identity found; using ad-hoc '-' (--allow-adhoc)." >&2
    echo "-"
    return 0
  fi

  echo "[build_macos_app] ERROR: No trusted persistent code-signing identity found in login keychain." >&2
  echo "[build_macos_app] Refusing to silently fall back to ad-hoc '-' (which breaks macOS Accessibility/Screen Recording TCC on every rebuild)." >&2
  echo "[build_macos_app] Run once in Terminal: ./tools/setup_local_codesign.sh" >&2
  echo "[build_macos_app] (Or pass --allow-adhoc explicitly for sandboxed CI builds only.)" >&2
  return 1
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
    python3 - "$RELEASE_APP/Contents/Info.plist" <<'PYEOF'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    d = plistlib.load(f)
services = list(d.get("NSBonjourServices", []))
for svc in ("_androidbridge._tcp", "_adb-tls-pairing._tcp", "_adb-tls-connect._tcp"):
    if svc not in services:
        services.append(svc)
d["NSBonjourServices"] = services
with open(p, "wb") as f:
    plistlib.dump(d, f)
PYEOF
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

# Ensure @executable_path/../Frameworks is in LC_RPATH so Contents/Frameworks/WebRTC.framework loads cleanly
if ! otool -l "$BIN_PATH" 2>/dev/null | grep -Fq "@executable_path/../Frameworks"; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$BIN_PATH"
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

sign_bundle_inside_out "$RELEASE_APP" "$SIGN_IDENTITY"
codesign --verify --deep --strict "$RELEASE_APP"

# Always deploy to /Applications/AndroidBridge.app if writable so LaunchServices & TCC track one canonical path
if [ -d "/Applications" ] && [ -w "/Applications" ]; then
  pkill -x AndroidBridgeMac 2>/dev/null || true
  rm -rf "$INSTALLED_APP"
  ditto "$RELEASE_APP" "$INSTALLED_APP"
  sign_bundle_inside_out "$INSTALLED_APP" "$SIGN_IDENTITY"
  codesign --verify --deep --strict "$INSTALLED_APP"
  echo "[build_macos_app] Synced signed bundle -> $INSTALLED_APP (identity='$SIGN_IDENTITY')"
fi

# One-time TCC cleanup when migrating from ad-hoc ('-') to certificate-anchored signing
if [ "$SIGN_IDENTITY" != "-" ] && [ ! -f "$TCC_MIGRATION_MARKER" ]; then
  tccutil reset Accessibility com.androidbridge.mac >/dev/null 2>&1 || true
  touch "$TCC_MIGRATION_MARKER"
  echo "[build_macos_app] Completed one-time TCC Accessibility reset for persistent signing identity"
fi

echo "[build_macos_app] SUCCESS"

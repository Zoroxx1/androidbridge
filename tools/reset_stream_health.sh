#!/usr/bin/env bash
# AndroidBridge — One-Shot Wireless Stream Health Reset (Zero PII)
# Resets stale ADB transports, starts host ADB with ADB_BURST_MODE=1,
# clears dirty DeX global flag, disables background Wi-Fi scanning, and prunes orphaned scrcpy-server.
set -euo pipefail

ADB_BIN=""
for candidate in \
  "${ADB:-}" \
  "/opt/homebrew/bin/adb" \
  "/usr/local/bin/adb" \
  "$HOME/Library/Android/sdk/platform-tools/adb"; do
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    ADB_BIN="$candidate"
    break
  fi
done

if [ -z "$ADB_BIN" ]; then
  echo "[reset_stream_health] ERROR: adb not found" >&2
  exit 1
fi

export ADB="$ADB_BIN"
export ADB_BURST_MODE=1
export ADB_MDNS=1
export ADB_MDNS_OPENSCREEN=0

launchctl setenv ADB_BURST_MODE 1 2>/dev/null || true
launchctl setenv ADB_MDNS 1 2>/dev/null || true
launchctl setenv ADB_MDNS_OPENSCREEN 0 2>/dev/null || true

echo "[reset_stream_health] Using canonical adb: $ADB_BIN"
pkill -x scrcpy 2>/dev/null || true
"$ADB_BIN" kill-server 2>/dev/null || true
"$ADB_BIN" start-server

# Prefer USB if attached; otherwise reconnect via mDNS or current en0 gateway :5555
USB_SER="$("$ADB_BIN" devices | awk 'NR>1 && $2=="device" && $1 !~ /:/ && $1 !~ /_adb-tls/{print $1; exit}')"
if [ -n "$USB_SER" ]; then
  TARGET="$USB_SER"
else
  MDNS_EP="$("$ADB_BIN" mdns services 2>/dev/null | awk '/_adb-tls-connect\._tcp/{print $NF; exit}')"
  if [ -n "$MDNS_EP" ]; then
    "$ADB_BIN" connect "$MDNS_EP" >/dev/null 2>&1 || true
    TARGET="$MDNS_EP"
  else
    GW="$(ipconfig getoption en0 router 2>/dev/null || true)"
    if [ -n "$GW" ]; then
      "$ADB_BIN" connect "${GW}:5555" >/dev/null 2>&1 || true
      TARGET="${GW}:5555"
    else
      TARGET=""
    fi
  fi
fi

if [ -z "$TARGET" ]; then
  echo "[reset_stream_health] No online device found. Plug in USB or connect to Wi-Fi/Hotspot and re-run."
  exit 0
fi

"$ADB_BIN" -s "$TARGET" shell "pkill -f '[c]om.genymobile.scrcpy.Server' 2>/dev/null || true"
"$ADB_BIN" -s "$TARGET" shell "cmd wifi set-scan-always-available disabled 2>/dev/null || true"
"$ADB_BIN" -s "$TARGET" shell "settings put global force_desktop_mode_on_external_displays 0" 2>/dev/null || true
"$ADB_BIN" -s "$TARGET" shell "settings put global wifi_scan_always_enabled 0; settings put global ble_scan_always_enabled 0; settings put system nearby_scanning_enabled 0" 2>/dev/null || true

ONLINE_COUNT="$("$ADB_BIN" devices | awk 'NR>1 && $2=="device"{c++} END{print c+0}')"
echo "[reset_stream_health] Complete: online_transports=$ONLINE_COUNT burst_mode=1 desktop_flag=0 wifi_scan_always=disabled nearby_scan=0"

#!/usr/bin/env bash
set -uo pipefail

MODE="${1:---offline}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TELEMETRY_DIR="$REPO_ROOT/.bridge_telemetry"
mkdir -p "$TELEMETRY_DIR"

NOW_IST="$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"

find_adb() {
  for p in "${ADB:-}" /opt/homebrew/bin/adb /usr/local/bin/adb "$HOME/Library/Android/sdk/platform-tools/adb" "$(command -v adb 2>/dev/null || true)"; do
    if [ -n "$p" ] && [ -x "$p" ]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

find_scrcpy() {
  for s in "$(command -v scrcpy 2>/dev/null || true)" /opt/homebrew/bin/scrcpy /usr/local/bin/scrcpy; do
    if [ -n "$s" ] && [ -x "$s" ]; then
      echo "$s"
      return 0
    fi
  done
  return 1
}

run_offline() {
  local OUT="$TELEMETRY_DIR/offline_doctor.md"
  local GIT_HEAD="NOT_A_GIT_REPO"
  local GIT_STATUS="(not a git repository)"
  if [ -d "$REPO_ROOT/.git" ]; then
    GIT_HEAD="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo 'UNKNOWN')"
    GIT_STATUS="$(git -C "$REPO_ROOT" status --short 2>/dev/null || echo '(unavailable)')"
    [ -z "$GIT_STATUS" ] && GIT_STATUS="(clean)"
  fi

  # 1. Redacted Apple signing identity check
  local SIGN_RAW=""
  local VALID_APPLE_SIGN="NO"
  SIGN_RAW="$(security find-identity -v -p codesigning 2>&1 || true)"
  if echo "$SIGN_RAW" | grep -E 'Developer ID Application|Apple Development' >/dev/null 2>&1; then
    VALID_APPLE_SIGN="YES"
  fi

  # 2. Android build check
  local AND_START AND_END AND_DUR AND_EC AND_LOG
  AND_LOG="$(mktemp)"
  AND_START="$(date +%s)"
  if [ -x /opt/homebrew/bin/gradle ] && [ -d /tmp/android-sdk ]; then
    (
      cd "$REPO_ROOT/android" && \
      ANDROID_HOME=/tmp/android-sdk \
      ANDROID_USER_HOME=/tmp/android-user-home \
      GRADLE_USER_HOME=/tmp/gradle-home \
      JAVA_HOME=/Library/Java/JavaVirtualMachines/openjdk-17.jdk/Contents/Home \
      /opt/homebrew/bin/gradle -Dorg.gradle.native=false assembleDebug --no-daemon --console=plain
    ) >"$AND_LOG" 2>&1
    AND_EC=$?
  else
    (cd "$REPO_ROOT/android" && ./gradlew assembleDebug --console=plain) >"$AND_LOG" 2>&1
    AND_EC=$?
  fi
  AND_END="$(date +%s)"
  AND_DUR=$((AND_END - AND_START))

  # 3. macOS Swift 6 strict concurrency release build + codesign verify
  local MAC_START MAC_END MAC_DUR MAC_EC SIGN_EC MAC_WARN MAC_LOG SIGN_ID SDK_VER
  MAC_LOG="$(mktemp)"
  MAC_START="$(date +%s)"
  SIGN_EC=1
  SDK_VER="$(xcrun --show-sdk-version 2>/dev/null || echo '26.0')"
  SIGN_ID="-"
  if "$REPO_ROOT/tools/build_macos_app.sh" >"$MAC_LOG" 2>&1; then
    MAC_EC=0
  else
    echo "[bridge_doctor] No trusted persistent signing identity accessible in offline sandbox; retrying with --allow-adhoc" >>"$MAC_LOG"
    "$REPO_ROOT/tools/build_macos_app.sh" --allow-adhoc >>"$MAC_LOG" 2>&1
    MAC_EC=$?
  fi
  if [ $MAC_EC -eq 0 ] && [ -d "$REPO_ROOT/macos/build/Release/AndroidBridgeMac.app" ]; then
    codesign --verify --deep --strict "$REPO_ROOT/macos/build/Release/AndroidBridgeMac.app" >>"$MAC_LOG" 2>&1
    SIGN_EC=$?
  fi
  MAC_END="$(date +%s)"
  MAC_DUR=$((MAC_END - MAC_START))
  MAC_WARN="$(grep -c 'warning:' "$MAC_LOG" 2>/dev/null || true)"
  [ -z "$MAC_WARN" ] && MAC_WARN=0

  # 3b. Cast mapping test suite + BUDGET < 208 guard
  local CAST_TEST_LOG CAST_TEST_EC BUDGET_FAIL OVERFLOW_LINE
  CAST_TEST_LOG="$(mktemp)"
  "$REPO_ROOT/tools/run_cast_mapping_tests.command" >"$CAST_TEST_LOG" 2>&1
  CAST_TEST_EC=$?
  BUDGET_FAIL="$(awk '/^BUDGET /{ if ($NF >= 208) print $0 }' "$CAST_TEST_LOG")"
  OVERFLOW_LINE="$(grep '^OVERFLOW_FALLBACK_COUNT = ' "$CAST_TEST_LOG" || true)"

  # 4. Static Security & Battery Burn-Down Metrics (Python 3 stdlib)
  local STATIC_METRICS
  STATIC_METRICS="$(python3 - "$REPO_ROOT" << 'PYEOF'
import os, re, sys

root = sys.argv[1]
skip_dirs = {'.git', '.gradle', '.idea', '.build', 'build', 'DerivedData', '.bridge_snapshots', '.bridge_telemetry', '__pycache__', 'node_modules'}

def iter_files(sub):
    base = os.path.join(root, sub)
    if not os.path.isdir(base):
        return
    for dp, dns, fns in os.walk(base):
        dns[:] = [d for d in dns if d not in skip_dirs and not d.endswith('.xcodeproj')]
        for fn in sorted(fns):
            if fn.endswith(('.kt', '.java', '.swift', '.xml')):
                yield os.path.join(dp, fn)

def scan(patterns, subdirs):
    hits = []
    rx = re.compile('|'.join(patterns))
    for sub in subdirs:
        for path in iter_files(sub):
            rel = os.path.relpath(path, root)
            try:
                with open(path, 'r', encoding='utf-8', errors='replace') as f:
                    for idx, line in enumerate(f, 1):
                        if rx.search(line):
                            hits.append(f"{rel}:{idx}")
            except OSError:
                pass
    return hits

manifest_exported = []
mpath = os.path.join(root, 'android/app/src/main/AndroidManifest.xml')
if os.path.isfile(mpath):
    with open(mpath, 'r', encoding='utf-8', errors='replace') as f:
        lines = f.readlines()
    for i, line in enumerate(lines, 1):
        if 'android:exported="true"' in line:
            ctx = ''.join(lines[max(0, i-4):min(len(lines), i+1)])
            m = re.search(r'android:name="([^"]+)"', ctx)
            comp = m.group(1) if m else 'unknown'
            manifest_exported.append(f"AndroidManifest.xml:{i} ({comp})")

listeners = scan([r'\bServerSocket\b', r'\bLocalServerSocket\b', r'\bWebSocketServer\b', r'\bNWListener\b', r'\bNWBrowser\b', r'\bNsdManager\b'], ['android', 'macos'])
plaintext_urls = scan([r'ws://', r'http://'], ['android', 'macos'])
server_7788 = scan([r'ServerSocket\(7788'], ['android', 'macos'])
tmp_ab = scan([r'/tmp/AndroidBridge'], ['android', 'macos'])
global_keydown = scan([r'addGlobalMonitorForEvents\(matching:\s*\.keyDown\)'], ['macos'])
extra_sensitive = scan([r'EXTRA_IS_SENSITIVE'], ['android'])
concealed_type = scan([r'ConcealedType'], ['macos'])
debt_unchecked = scan([r'@unchecked\s+Sendable'], ['macos'])
debt_executors = scan([r'Executors\.new'], ['android'])
debt_sched_rate = scan([r'scheduleAtFixedRate'], ['android'])
debt_timers = scan([r'Timer\.scheduledTimer'], ['macos'])
debt_cgwin = scan([r'CGWindowListCopyWindowInfo'], ['macos'])
debt_vtdec = scan([r'VTDecompressionSessionDecodeFrame'], ['macos'])
check_awdl_p2p = scan([r'includePeerToPeer\s*=\s*true'], ['macos'])
check_kill_server = scan([r'kill-server'], ['macos'])
check_hud_legacy = scan([r'CastControlsHUD|CGWindowListCopyWindowInfo'], ['macos/AndroidBridgeMac/Features/ScreenMirrorWindow.swift'])
check_cmdline_guard = scan([r'ScrcpyCommandLine\.enforce'], ['macos'])
check_audio_96k = scan([r'--audio-bit-rate=96K'], ['macos'])

def fmt(name, arr):
    sample = ', '.join(arr[:12]) + (f' (+{len(arr)-12} more)' if len(arr) > 12 else '')
    return f"- **{name}**: `{len(arr)}`" + (f" — {sample}" if arr else "")

print(fmt('Manifest exported="true" components', manifest_exported))
print(fmt('Check: ServerSocket(7788', server_7788))
print(fmt('Check: /tmp/AndroidBridge', tmp_ab))
print(fmt('Check: addGlobalMonitorForEvents(matching: .keyDown)', global_keydown))
print(fmt('Check: EXTRA_IS_SENSITIVE', extra_sensitive))
print(fmt('Check: ConcealedType', concealed_type))
print(fmt('Check: includePeerToPeer=true (must be 0)', check_awdl_p2p))
print(fmt('Check: --audio-bit-rate=96K (must be 0)', check_audio_96k))
print(fmt('Check: adb kill-server in macos/ (must be 0)', check_kill_server))
print(fmt('Check: CastControlsHUD/CGWindowList in ScreenMirrorWindow.swift (must be 0)', check_hud_legacy))
print(fmt('Check: Samsung <215B cmdline guard', check_cmdline_guard))
print(fmt('Network/IPC listeners (ServerSocket/LocalServerSocket/WebSocketServer/NWListener/NWBrowser/NsdManager)', listeners))
print(fmt('Plaintext ws:// or http:// literals', plaintext_urls))
print(fmt('Debt: @unchecked Sendable', debt_unchecked))
print(fmt('Debt: Executors.new*', debt_executors))
print(fmt('Debt: scheduleAtFixedRate', debt_sched_rate))
print(fmt('Debt: Timer.scheduledTimer', debt_timers))
print(fmt('Debt: CGWindowListCopyWindowInfo', debt_cgwin))
print(fmt('Debt: VTDecompressionSessionDecodeFrame', debt_vtdec))
PYEOF
)"

  {
    echo "# Bridge Doctor — Offline Report"
    echo ""
    echo "- **Timestamp:** $NOW_IST"
    echo "- **Git HEAD:** \`$GIT_HEAD\`"
    echo "- **VALID_APPLE_SIGNING_IDENTITY:** \`$VALID_APPLE_SIGN\`"
    echo "- **Android \`assembleDebug\`:** exit=\`$AND_EC\` (${AND_DUR}s)"
    echo "- **macOS Swift 6 Release:** exit=\`$MAC_EC\` (${MAC_DUR}s, warnings=\`$MAC_WARN\`)"
    echo "- **macOS \`codesign --verify --deep --strict\`:** exit=\`$SIGN_EC\`"
    echo "- **Cast Mapping Tests (\`run_cast_mapping_tests.command\`):** exit=\`$CAST_TEST_EC\`"
    echo ""
    echo "## Cast Server Cmdline Budgets"
    echo '```'
    grep '^BUDGET ' "$CAST_TEST_LOG" || echo "NO_BUDGET_LINES"
    echo '```'
    echo ""
    echo "## Git Status"
    echo '```'
    echo "$GIT_STATUS"
    echo '```'
    echo ""
    echo "## Static Security & Battery Burn-Down Metrics"
    echo "$STATIC_METRICS"
    if [ "$AND_EC" -ne 0 ]; then
      echo ""
      echo "## Android Build Error Tail"
      echo '```'
      tail -n 30 "$AND_LOG"
      echo '```'
    fi
    if [ "$MAC_EC" -ne 0 ] || [ "$SIGN_EC" -ne 0 ]; then
      echo ""
      echo "## macOS Build/Codesign Error Tail"
      echo '```'
      tail -n 30 "$MAC_LOG"
      echo '```'
    fi
  } > "$OUT"

  rm -f "$AND_LOG" "$MAC_LOG" "$CAST_TEST_LOG"
  cat "$OUT"
  if [ "$AND_EC" -ne 0 ] || [ "$MAC_EC" -ne 0 ] || [ "$SIGN_EC" -ne 0 ] || [ "$CAST_TEST_EC" -ne 0 ] || [ -n "$BUDGET_FAIL" ] || [ "$OVERFLOW_LINE" != "OVERFLOW_FALLBACK_COUNT = 0" ]; then
    return 1
  fi
  local KILL_CNT
  KILL_CNT="$(grep -c 'kill-server' "$OUT" 2>/dev/null || true)"
  if echo "$STATIC_METRICS" | grep -q 'adb kill-server in macos/.*: `[1-9]'; then
    return 1
  fi
}

run_live() {
  local OUT="$TELEMETRY_DIR/live_doctor.md"
  local ADB_BIN SCRCPY_BIN
  ADB_BIN="$(find_adb || true)"
  SCRCPY_BIN="$(find_scrcpy || true)"

  {
    echo "# Bridge Doctor — Live Device Report"
    echo ""
    echo "- **Timestamp:** $NOW_IST"
    echo "- **ADB_BIN:** \`${ADB_BIN:-NOT_FOUND}\`"
    echo "- **SCRCPY_BIN:** \`${SCRCPY_BIN:-NOT_FOUND}\`"
    echo ""
    if [ -n "$ADB_BIN" ]; then
      echo "## ADB Devices & Forwards"
      echo '```'
      "$ADB_BIN" devices -l 2>&1 || true
      echo "--- forwards ---"
      "$ADB_BIN" forward --list 2>&1 || true
      echo "--- overlay appops ---"
      "$ADB_BIN" shell appops get com.androidbridge SYSTEM_ALERT_WINDOW 2>&1 || true
      echo '```'
      echo ""
      echo "## Radio Topology & Stream Health (Zero PII)"
      echo '```'
      local ONLINE_TRANSPORTS BURST_OK DUAL_RADIO FREQ_MHZ BAND_STATUS DESKTOP_FLAG WIFI_SCAN
      ONLINE_TRANSPORTS="$("$ADB_BIN" devices 2>/dev/null | awk 'NR>1 && $2=="device"{c++} END{print c+0}')"
      BURST_OK="NO"
      if ps eww -p "$(pgrep -x adb 2>/dev/null | tr '\n' ',')" 2>/dev/null | grep -q 'ADB_BURST_MODE=1'; then
        BURST_OK="YES"
      fi
      DUAL_RADIO="$("$ADB_BIN" shell 'W=$(ip -4 addr show wlan0 2>/dev/null | grep -c "inet "); S=$(ip -4 addr show swlan0 2>/dev/null | grep -c "inet "); A=$(ip -4 addr show ap0 2>/dev/null | grep -c "inet "); if [ "$W" -gt 0 ] && [ $((S + A)) -gt 0 ]; then echo true; else echo false; fi' 2>/dev/null | tr -d '\r')"
      FREQ_MHZ="$("$ADB_BIN" shell 'dumpsys wifi 2>/dev/null | sed -n "s/.*frequency= *\([0-9][0-9]*\).*/\1/p" | head -n 1' 2>/dev/null | tr -d '\r')"
      BAND_STATUS="UNKNOWN"
      if [ -n "$FREQ_MHZ" ]; then
        if [ "$FREQ_MHZ" -ge 5000 ] 2>/dev/null; then BAND_STATUS="OK_5GHZ_BAND (${FREQ_MHZ}MHz)"; else BAND_STATUS="WARN_24GHZ_BAND (${FREQ_MHZ}MHz)"; fi
      fi
      DESKTOP_FLAG="$("$ADB_BIN" shell settings get global force_desktop_mode_on_external_displays 2>/dev/null | tr -d '\r')"
      WIFI_SCAN="$("$ADB_BIN" shell settings get global wifi_scan_always_enabled 2>/dev/null | tr -d '\r')"
      NEARBY_SCAN="$("$ADB_BIN" shell settings get system nearby_scanning_enabled 2>/dev/null | tr -d '\r')"
      WIFI_CLI_STATUS="$("$ADB_BIN" shell "cmd wifi status 2>/dev/null | grep -iE 'Wifi is|scanning always' | head -n 3" 2>/dev/null | tr '\r\n' ' ' | sed 's/  */ /g')"
      echo "ONLINE_ADB_TRANSPORTS=$ONLINE_TRANSPORTS"
      echo "HOST_ADB_BURST_MODE=$BURST_OK"
      echo "DUAL_RADIO_STA_SAP=${DUAL_RADIO:-unknown}"
      echo "RADIO_BAND=$BAND_STATUS"
      echo "FORCE_DESKTOP_MODE_GLOBAL=${DESKTOP_FLAG:-unknown}"
      echo "WIFI_SCAN_ALWAYS_ENABLED=${WIFI_SCAN:-unknown}"
      echo "NEARBY_SCANNING_ENABLED=${NEARBY_SCAN:-unknown}"
      echo "CMD_WIFI_STATUS=${WIFI_CLI_STATUS:-unavailable}"
      echo '```'
      echo ""
      echo "## Device Properties"
      echo '```'
      "$ADB_BIN" shell "getprop ro.product.model; getprop ro.build.version.release; getprop ro.build.version.sdk; getprop ro.build.version.oneui" 2>&1 || true
      echo '```'
      echo ""
      echo "## Open Android Sockets (7788 / bridge)"
      echo '```'
      "$ADB_BIN" shell "ss -tlpn 2>/dev/null | grep -E '7788|bridge' || true" 2>&1 || true
      echo "--- unix ---"
      "$ADB_BIN" shell "cat /proc/net/unix 2>/dev/null | grep -i bridge || true" 2>&1 || true
      echo '```'
      echo ""
      echo "## Android Footprint (Threads / Memory / Wakelocks)"
      echo '```'
      "$ADB_BIN" shell 'PID=$(pidof com.androidbridge); if [ -n "$PID" ]; then echo "PID=$PID"; echo -n "THREADS="; ps -T -p "$PID" | wc -l; dumpsys meminfo com.androidbridge | grep -E "TOTAL PSS|TOTAL RSS|Views:|Activities:"; else echo "PROCESS_NOT_RUNNING"; fi' 2>&1 || true
      echo "--- wakelocks ---"
      "$ADB_BIN" shell "dumpsys power | grep -i -E 'wake locks|androidbridge' | head -n 30" 2>&1 || true
      echo '```'
    fi
    echo ""
    echo "## macOS Process Footprint"
    echo '```'
    ps -Ao pid,%cpu,rss,comm 2>&1 | grep -E 'AndroidBridgeMac|scrcpy' | grep -v grep || echo "NO_PROCESSES_FOUND"
    echo '```'
    echo ""
    echo "## Drag Latency Log (last 40 lines)"
    echo '```'
    tail -n 40 "$HOME/Library/Caches/com.androidbridge.mac/Logs/drag-latency.log" 2>/dev/null || echo "NO_LATENCY_LOG"
    echo '```'
  } > "$OUT"

  cat "$OUT"
}

case "$MODE" in
  --offline) run_offline ;;
  --live)    run_live ;;
  *)
    echo "Usage: $0 [--offline|--live]" >&2
    exit 2
    ;;
esac

#!/bin/bash
# AndroidBridge - Step 1 LinkKeepAlive Proof Gate Runner
# Double-clickable on macOS (.command). No sudo, never runs adb kill-server.
set -u

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${HOME:-/Users/Shared}/Library/Android/sdk/platform-tools:${PATH:-}"

SCRIPT_SOURCE="${BASH_SOURCE[0]:-$0}"
while [ -L "$SCRIPT_SOURCE" ]; do
  LINK_DIR="$(cd -P "$(dirname "$SCRIPT_SOURCE")" >/dev/null 2>&1 && pwd)"
  SCRIPT_SOURCE="$(readlink "$SCRIPT_SOURCE")"
  case "$SCRIPT_SOURCE" in
    /*) ;;
    *) SCRIPT_SOURCE="$LINK_DIR/$SCRIPT_SOURCE" ;;
  esac
done
SCRIPT_DIR="$(cd -P "$(dirname "$SCRIPT_SOURCE")" >/dev/null 2>&1 && pwd)"

find_repo_root() {
  local cand
  cand="$(cd "$SCRIPT_DIR/.." >/dev/null 2>&1 && pwd)"
  if [ -d "$cand/android" ] && [ -d "$cand/macos" ]; then
    printf '%s\n' "$cand"
    return 0
  fi
  if [ -d "$SCRIPT_DIR/android" ] && [ -d "$SCRIPT_DIR/macos" ]; then
    printf '%s\n' "$SCRIPT_DIR"
    return 0
  fi
  for d in "${HOME:-}"/Downloads/androidbridge* "${HOME:-}"/Desktop/androidbridge* "${HOME:-}"/Developer/androidbridge* "${HOME:-}"/Projects/androidbridge*; do
    if [ -d "$d/android" ] && [ -d "$d/macos" ]; then
      (cd "$d" && pwd)
      return 0
    fi
  done
  printf '%s\n' "$cand"
}

REPO_ROOT="$(find_repo_root)"
cd "$REPO_ROOT" || exit 1

ARM="on"
DURATION="180"
MODE="mirror"
SCREEN_OFF="0"
CYCLES="1"
SELF_TEST="0"

while [ $# -gt 0 ]; do
  case "$1" in
    --arm)
      ARM="${2:-on}"
      shift 2
      ;;
    --duration)
      DURATION="${2:-180}"
      shift 2
      ;;
    --mode)
      MODE="${2:-mirror}"
      shift 2
      ;;
    --screen-off)
      SCREEN_OFF="1"
      shift
      ;;
    --cycles)
      CYCLES="${2:-1}"
      shift 2
      ;;
    --self-test)
      SELF_TEST="1"
      shift
      ;;
    *)
      echo "Unknown option: $1"
      exit 2
      ;;
  esac
done

case "$ARM" in
  on|ON|true|1) ARM_BOOL="true"; ARM_LABEL="ON" ;;
  off|OFF|false|0) ARM_BOOL="false"; ARM_LABEL="OFF" ;;
  *) echo "Invalid --arm: $ARM (expected on|off)"; exit 2 ;;
esac

PRIOR_FLAG="__UNSET__"
if defaults read com.androidbridge.mac flag_link_keepalive >/dev/null 2>&1; then
  PRIOR_FLAG="$(defaults read com.androidbridge.mac flag_link_keepalive 2>/dev/null || echo "__UNSET__")"
fi

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/ab_keepalive_gate.XXXXXX")"
PING_PID=""
LOG_PID=""

cleanup_and_restore() {
  local rc=$?
  [ -n "$PING_PID" ] && kill "$PING_PID" 2>/dev/null || true
  [ -n "$LOG_PID" ] && kill "$LOG_PID" 2>/dev/null || true
  if [ "$SELF_TEST" = "0" ]; then
    if [ "$PRIOR_FLAG" = "__UNSET__" ]; then
      defaults delete com.androidbridge.mac flag_link_keepalive >/dev/null 2>&1 || true
    elif [ "$PRIOR_FLAG" = "1" ] || [ "$PRIOR_FLAG" = "true" ]; then
      defaults write com.androidbridge.mac flag_link_keepalive -bool true >/dev/null 2>&1 || true
    else
      defaults write com.androidbridge.mac flag_link_keepalive -bool false >/dev/null 2>&1 || true
    fi
  fi
  rm -rf "$TMP_WORK"
  exit $rc
}
trap cleanup_and_restore EXIT INT TERM

if [ "$SELF_TEST" = "1" ]; then
  python3 - <<'PY'
import re

def sanitize_text(text: str) -> str:
    out = re.sub(r'\b\d{1,3}(?:\.\d{1,3}){3}\b', '<ip>', text)
    out = re.sub(r'\b(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b', '<mac>', out)
    out = re.sub(r'ssid\s*=\s*"[^"]+"', 'ssid="<ssid>"', out, flags=re.I)
    return out

sample = 'ssid="MyPhone" 10.193.138.21:5555 aa:bb:cc:dd:ee:ff'
clean = sanitize_text(sample)
assert '<ip>' in clean and '<mac>' in clean and '<ssid>' in clean, clean
print("link_keepalive.command self-test OK")
PY
  exit 0
fi

find_adb() {
  for cand in /opt/homebrew/bin/adb /usr/local/bin/adb "$(command -v adb 2>/dev/null || true)" "${HOME:-}/Library/Android/sdk/platform-tools/adb"; do
    if [ -n "$cand" ] && [ -x "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

ADB_BIN="$(find_adb || true)"
if [ -z "$ADB_BIN" ]; then
  echo "ERROR: adb not found in PATH or Homebrew."
  exit 1
fi

SERIAL=""
for line in $("$ADB_BIN" devices 2>/dev/null | awk 'NR>1 && $2=="device" {print $1}'); do
  if [ "$MODE" = "usb" ]; then
    case "$line" in
      *:*|*._adb-tls*) ;;
      *) SERIAL="$line"; break ;;
    esac
  else
    case "$line" in
      *:*|*._adb-tls*) SERIAL="$line"; break ;;
    esac
  fi
done

if [ -z "$SERIAL" ]; then
  echo "ERROR: No active $MODE ADB device found."
  exit 1
fi

GW_IP=""
case "$SERIAL" in
  *:*)
    CAND_IP="${SERIAL%%:*}"
    case "$CAND_IP" in
      *.*.*.*) GW_IP="$CAND_IP" ;;
    esac
    ;;
esac
if [ -z "$GW_IP" ]; then
  GW_IP="$(route -n get default 2>/dev/null | awk '/gateway:/ {print $2; exit}')"
fi
if [ -z "$GW_IP" ]; then
  GW_IP="127.0.0.1"
fi

defaults write com.androidbridge.mac flag_link_keepalive -bool "$ARM_BOOL"
echo "Set flag_link_keepalive=$ARM_BOOL (prior=$PRIOR_FLAG). Target mode=$MODE duration=${DURATION}s cycles=${CYCLES}."

mkdir -p "$REPO_ROOT/reports"
TS="$(date +%Y%m%d_%H%M%S)"
REPORT_PATH="$REPO_ROOT/reports/link_keepalive_${TS}.md"

LOG_FILE="$TMP_WORK/keepalive_stream.log"
PING_FILE="$TMP_WORK/gateway_ping.log"
SCRCPY_ARGS_FILE="$TMP_WORK/scrcpy_args.log"
CYCLES_FILE="$TMP_WORK/cycles.tsv"
touch "$LOG_FILE" "$PING_FILE" "$SCRCPY_ARGS_FILE" "$CYCLES_FILE"

if [ "$CYCLES" -gt 1 ]; then
  echo "Waiting for $CYCLES start/stop cycles of scrcpy ($MODE)..."
  c=1
  while [ "$c" -le "$CYCLES" ]; do
    echo "[Cycle $c/$CYCLES] Start $MODE cast from AndroidBridge menu bar now..."
    while ! pgrep -x scrcpy >/dev/null 2>&1; do
      sleep 0.25
    done
    CUR_PID="$(pgrep -x scrcpy | head -n 1)"
    CYCLE_LOG="$TMP_WORK/cycle_${c}.log"
    /usr/bin/log stream --style compact --predicate 'process == "AndroidBridgeMac" AND (eventMessage CONTAINS "AndroidBridge/keepalive" OR eventMessage CONTAINS "AndroidBridge/Scrcpy")' >"$CYCLE_LOG" 2>&1 &
    LOG_PID=$!
    sleep 3
    echo "[Cycle $c/$CYCLES] Active (PID=$CUR_PID). Stop cast from AndroidBridge / close scrcpy window now..."
    while pgrep -x scrcpy >/dev/null 2>&1; do
      sleep 0.1
    done
    STOP_WALL="$(python3 -c 'import time; print(time.time())')"
    STOP_SEEN=""
    for _ in $(seq 1 30); do
      if grep -q "AndroidBridge/keepalive STOP" "$CYCLE_LOG" 2>/dev/null; then
        STOP_SEEN="$(python3 -c 'import time; print(time.time())')"
        break
      fi
      sleep 0.1
    done
    kill "$LOG_PID" 2>/dev/null || true
    LOG_PID=""
    sleep 1
    RESIDUAL="$(pgrep -x scrcpy | wc -l | tr -d ' ')"
    SOCK8765="$("$ADB_BIN" -s "$SERIAL" shell 'ss -tn | grep :8765 | grep -c ESTAB' 2>/dev/null || echo 0)"
    MAC_PID="$(pgrep -x AndroidBridgeMac | head -n 1 || true)"
    IDLE_CPU="0"
    [ -n "$MAC_PID" ] && IDLE_CPU="$(ps -p "$MAC_PID" -o %cpu= 2>/dev/null | tr -d ' ' || echo 0)"
    DELTA_STOP="missing"
    if [ -n "$STOP_SEEN" ]; then
      DELTA_STOP="$(python3 -c "print(f'{float($STOP_SEEN)-float($STOP_WALL):.2f}')")"
    fi
    echo "${c}	${DELTA_STOP}	${RESIDUAL}	${SOCK8765}	${IDLE_CPU}" >> "$CYCLES_FILE"
    cat "$CYCLE_LOG" >> "$LOG_FILE"
    c=$((c + 1))
  done
  BAT_START="0"
  BAT_END="0"
  WAKE_HELD="n/a"
  WIFI_LOCK_HELD="n/a"
  ECHO_DROPPED="0"
else
  /usr/bin/log stream --style compact --predicate 'process == "AndroidBridgeMac" AND (eventMessage CONTAINS "AndroidBridge/keepalive" OR eventMessage CONTAINS "AndroidBridge/Scrcpy")' >"$LOG_FILE" 2>&1 &
  LOG_PID=$!
  sleep 1

  if pgrep -x scrcpy >/dev/null 2>&1; then
    echo "Detected running scrcpy — capturing for ${DURATION}s..."
  else
    echo "Start $MODE cast from AndroidBridge menu bar now (waiting for scrcpy)..."
    while ! pgrep -x scrcpy >/dev/null 2>&1; do
      sleep 0.3
    done
    sleep 1.5
  fi

  CUR_PID="$(pgrep -x scrcpy | head -n 1 || true)"
  if [ -n "$CUR_PID" ]; then
    ps -p "$CUR_PID" -o args= > "$SCRCPY_ARGS_FILE" 2>/dev/null || true
  fi

  BAT_START="$("$ADB_BIN" -s "$SERIAL" shell "dumpsys battery | awk '/level:/ {print \$2; exit}'" 2>/dev/null | tr -d '\r' || echo 0)"
  WAKE_HELD="$("$ADB_BIN" -s "$SERIAL" shell "dumpsys power | grep -c 'AndroidBridge:ExternalCast'" 2>/dev/null | tr -d '\r' || echo 0)"
  WIFI_LOCK_HELD="$("$ADB_BIN" -s "$SERIAL" shell "dumpsys wifi | grep -A 30 'Locks held' | grep -ciE 'LOW_LATENCY|full low latency|ExternalCastWifi'" 2>/dev/null | tr -d '\r' || echo 0)"

  if [ "$GW_IP" != "127.0.0.1" ]; then
    ping -i 0.02 "$GW_IP" > "$PING_FILE" 2>&1 &
    PING_PID=$!
  fi

  sleep "$DURATION"

  [ -n "$PING_PID" ] && kill -INT "$PING_PID" 2>/dev/null || true
  wait "$PING_PID" 2>/dev/null || true
  PING_PID=""

  BAT_END="$("$ADB_BIN" -s "$SERIAL" shell "dumpsys battery | awk '/level:/ {print \$2; exit}'" 2>/dev/null | tr -d '\r' || echo 0)"
  ECHO_DROPPED="$("$ADB_BIN" -s "$SERIAL" shell "logcat -d -t 500 | grep -c 'keepalive echo dropped'" 2>/dev/null | tr -d '\r' || echo 0)"

  sleep 1
  kill "$LOG_PID" 2>/dev/null || true
  LOG_PID=""
fi

python3 - "$REPORT_PATH" "$ARM_LABEL" "$MODE" "$DURATION" "$SCREEN_OFF" "$CYCLES" "$BAT_START" "$BAT_END" "$WAKE_HELD" "$WIFI_LOCK_HELD" "$ECHO_DROPPED" "$LOG_FILE" "$PING_FILE" "$SCRCPY_ARGS_FILE" "$CYCLES_FILE" <<'PY'
import os, re, sys

report_path, arm, mode, duration, screen_off, cycles, bat_s, bat_e, wake_c, wifi_c, echo_drop, log_f, ping_f, args_f, cycles_f = sys.argv[1:]

HOME_STR = os.path.expanduser("~")
def sanitize(text: str) -> str:
    if not text:
        return ""
    out = text.replace(HOME_STR, "~")
    out = re.sub(r'\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b', '<ip>', out)
    out = re.sub(r'\b(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b', '<mac>', out)
    out = re.sub(r'ssid\s*=\s*"[^"]+"', 'ssid="<ssid>"', out, flags=re.I)
    return out

log_raw = open(log_f, encoding="utf-8", errors="replace").read()
ping_raw = open(ping_f, encoding="utf-8", errors="replace").read()
args_raw = open(args_f, encoding="utf-8", errors="replace").read().strip()
cycles_raw = open(cycles_f, encoding="utf-8", errors="replace").read().strip()

ping_rtts = [float(m.group(1)) for m in re.finditer(r'time=([0-9]+(?:\.[0-9]+)?)\s*ms', ping_raw)]
ping_timeouts = len(re.findall(r'Request timeout', ping_raw))
ping_stalls = sum(1 for r in ping_rtts if r > 500.0) + ping_timeouts
ping_sorted = sorted(ping_rtts)
def pct(arr, p):
    if not arr:
        return 0.0
    return arr[min(len(arr) - 1, int(len(arr) * p))]

ka_lines = [l for l in log_raw.splitlines() if "AndroidBridge/keepalive" in l or "AndroidBridge/Scrcpy" in l]
ka_only = [l for l in log_raw.splitlines() if "AndroidBridge/keepalive" in l]
ka_reports = [l for l in ka_lines if "AndroidBridge/keepalive " in l and "sent=" in l]
ka_stalls = [l for l in ka_lines if "AndroidBridge/keepalive STALL" in l]
ka_starts = [l for l in ka_lines if "AndroidBridge/keepalive START" in l]
ka_stops = [l for l in ka_lines if "AndroidBridge/keepalive STOP" in l]

last_metrics = {}
if ka_reports:
    last = ka_reports[-1]
    for k in ["sent", "pongs", "miss", "stale", "rx", "stalls", "rtt_p50", "p95", "max", "rtt_max", "gap_max"]:
        m = re.search(rf'\b{k}=([0-9]+(?:\.[0-9]+)?)', last)
        if m:
            last_metrics[k] = float(m.group(1))

bat_delta = 0
try:
    bat_delta = int(bat_s) - int(bat_e)
except Exception:
    bat_delta = 0

sent = int(last_metrics.get("sent", 0))
pongs = int(last_metrics.get("pongs", 0))
miss = int(last_metrics.get("miss", 0))
stale = int(last_metrics.get("stale", 0))
rx = int(last_metrics.get("rx", 0))
ka_stall_count = max(len(ka_stalls), int(last_metrics.get("stalls", 0)))
loss_pct = (100.0 * miss / sent) if sent > 0 else 0.0
p50 = last_metrics.get("rtt_p50", 0.0)
p95 = last_metrics.get("p95", 0.0)
rmax = last_metrics.get("max", last_metrics.get("rtt_max", 0.0))
gmax = last_metrics.get("gap_max", 0.0)

combined_args = "\n".join([l for l in ka_lines if "args=" in l] + ([args_raw] if args_raw else []))
screen_off_ok = (" -S" in combined_args or "--turn-screen-off" in combined_args) and ("--keep-active" not in combined_args)

lines = [
    "# LinkKeepAlive Proof Gate Report",
    "",
    f"- **Arm:** `{arm}` | **Mode:** `{mode}` | **Duration:** `{duration}s` | **Screen-off:** `{screen_off}` | **Cycles:** `{cycles}`",
    f"- **Battery delta:** `{bat_delta}%` (`{bat_s}%` -> `{bat_e}%`)",
    f"- **Locks active:** `ExternalCast` wake count=`{wake_c}`, `LOW_LATENCY` wifi lock count=`{wifi_c}`",
    f"- **Phone `keepalive echo dropped` count:** `{echo_drop}`",
    "",
    "## Gateway Ping Telemetry (50 Hz)",
    f"- Samples: `{len(ping_rtts)}` | Timeouts: `{ping_timeouts}` | Stalls (>500 ms or timeout): `{ping_stalls}`",
    f"- RTT p50 / p95 / max: `{pct(ping_sorted, 0.5):.1f}` / `{pct(ping_sorted, 0.95):.1f}` / `{(ping_sorted[-1] if ping_sorted else 0):.1f} ms`",
    "",
    "## Keep-Alive Telemetry (`AndroidBridge/keepalive`)",
    f"- START count: `{len(ka_starts)}` | STOP count: `{len(ka_stops)}` | STALL events: `{ka_stall_count}`",
]
if last_metrics:
    lines.append(f"- Final sent=`{sent}` pongs=`{pongs}` miss=`{miss}` ({loss_pct:.2f}%) stale=`{stale}` rx=`{rx}` seq-rx=`{max(0, sent - rx)}`")
    lines.append(f"- Gap max=`{gmax:.0f} ms` | RTT p50=`{p50:.1f} ms` p95=`{p95:.1f} ms` max=`{rmax:.1f} ms`")
else:
    lines.append("- No keep-alive REPORT/STOP lines captured.")

lines += ["", "## Gate Check Summary", "| Gate | Result | Observed |", "|---|---|---|"]
if arm == "OFF":
    g1 = "PASS" if ping_stalls >= 1 else "INCONCLUSIVE (0 stalls)"
    lines.append(f"| G1 (Arm OFF stalls >= 1) | **{g1}** | gateway stalls={ping_stalls}, p95={pct(ping_sorted, 0.95):.1f} ms, max={(ping_sorted[-1] if ping_sorted else 0):.1f} ms |")
elif mode == "usb":
    g7 = "PASS" if (len(ka_only) == 0 and sent == 0) else "FAIL"
    lines.append(f"| G7 (USB zero keepalive) | **{g7}** | keepalive_lines={len(ka_only)}, sent={sent}, gw_stalls={ping_stalls} |")
elif int(cycles) > 1:
    lines.append(f"| G8 ({cycles}x start/stop) | **SEE CYCLES** | recorded {len(cycles_raw.splitlines()) if cycles_raw else 0} cycles |")
else:
    g_stall = "PASS" if ka_stall_count == 0 else "FAIL"
    g_lat = "PASS" if (last_metrics and gmax <= 260 and p50 <= 10 and p95 <= 30 and rmax <= 120) else "FAIL"
    g_loss = "PASS" if (last_metrics and loss_pct <= 0.11) else "FAIL"
    g_bat = "PASS" if bat_delta <= 1 else "FAIL"
    g_lock = "PASS" if (int(wake_c) >= 1 and int(wifi_c) >= 1) else "FAIL"
    gate_tag = "G6 (DeX)" if mode == "dex" else ("G5 (--screen-off)" if screen_off == "1" else "G2/G3/G4")
    lines.append(f"| {gate_tag} stalls=0 | **{g_stall}** | stalls={ka_stall_count} (gw_stalls={ping_stalls}) |")
    lines.append(f"| G3 (gap<=260, p50<=10, p95<=30, max<=120) | **{g_lat}** | gap={gmax:.0f} ms, p50={p50:.1f} ms, p95={p95:.1f} ms, max={rmax:.1f} ms |")
    lines.append(f"| G4 (loss<=0.11%) | **{g_loss}** | miss={miss}/{sent} ({loss_pct:.2f}%), seq-rx={max(0, sent - rx)} |")
    if screen_off == "1":
        lines.append(f"| G5 (-S present, no --keep-active) | **{'PASS' if screen_off_ok else 'FAIL'}** | matched={screen_off_ok} |")
    lines.append(f"| G9 (Battery delta <= 1%) | **{g_bat}** | {bat_delta}% ({bat_s}%->{bat_e}%) |")
    lines.append(f"| G11 (WakeLock + LOW_LATENCY lock held) | **{g_lock}** | wake={wake_c}, wifi_lock={wifi_c} |")

if args_raw:
    lines += ["", "## Captured scrcpy Args", "```", sanitize(args_raw), "```"]

if cycles_raw:
    lines += ["", "## Cycles (cycle | stop_delta_s | residual_scrcpy | est_8765 | idle_cpu%)", "```", sanitize(cycles_raw), "```"]

if ka_lines:
    lines += ["", "## Raw Keep-Alive Lines (last 40)", "```"]
    lines += [sanitize(l) for l in ka_lines[-40:]]
    lines += ["```"]

out = "\n".join(lines) + "\n"
with open(report_path, "w", encoding="utf-8") as fh:
    fh.write(out)

print(out)
print(f"Saved report -> {report_path}")
PY

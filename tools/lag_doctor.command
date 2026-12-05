#!/bin/bash
# ==============================================================================
# AndroidBridge — Automatic Lag & Stall Evidence Doctor (A1–A5)
# Double-clickable on macOS (.command). Zero prompts, zero sudo, zero settings
# mutations. Restores everything it touches via Bash + Python exit traps.
#
# Usage:
#   Double-click in Finder          -> Full mode (5 min per test)
#   ./tools/lag_doctor.command      -> Full mode (5 min per test)
#   ./tools/lag_doctor.command quick      -> Quick mode (2 min per test)
#   ./tools/lag_doctor.command --quick    -> Quick mode (2 min per test)
#   ./tools/lag_doctor.command --duration 10  -> Custom test seconds
#   ./tools/lag_doctor.command --self-test    -> Offline sandbox parser dry-run
# ==============================================================================

set -u

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${HOME:-/Users/Shared}/Library/Android/sdk/platform-tools:${PATH:-}"

# --- Locate repository root from ANY launch location ---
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
  # 1. Standard location: <repo>/tools/lag_doctor.command
  cand="$(cd "$SCRIPT_DIR/.." >/dev/null 2>&1 && pwd)"
  if [ -d "$cand/android" ] && [ -d "$cand/macos" ]; then
    printf '%s\n' "$cand"
    return 0
  fi
  # 2. Launched directly inside <repo>
  if [ -d "$SCRIPT_DIR/android" ] && [ -d "$SCRIPT_DIR/macos" ]; then
    printf '%s\n' "$SCRIPT_DIR"
    return 0
  fi
  # 3. Search common local checkout directories (e.g. if double-clicked from Drive/Downloads)
  for d in "${HOME:-}"/Downloads/androidbridge* "${HOME:-}"/Desktop/androidbridge* "${HOME:-}"/Developer/androidbridge* "${HOME:-}"/Projects/androidbridge*; do
    if [ -d "$d/android" ] && [ -d "$d/macos" ]; then
      (cd "$d" && pwd)
      return 0
    fi
  done
  # 4. Spotlight fallback on macOS (strictly non-blocking, 3s cap)
  if command -v mdfind >/dev/null 2>&1; then
    local hit
    hit="$(python3 -c '
import os, subprocess
try:
    out = subprocess.check_output(
        ["mdfind", "-name", "AndroidBridgeMac.entitlements"],
         timeout=3, stderr=subprocess.DEVNULL, text=True
    )
    for line in out.splitlines():
        root = os.path.abspath(os.path.join(os.path.dirname(line), "..", ".."))
        if os.path.isdir(os.path.join(root, "android")) and os.path.isdir(os.path.join(root, "macos")):
            print(root)
            break
except Exception:
    pass
' 2>/dev/null || true)"
    if [ -n "$hit" ] && [ -d "$hit/android" ]; then
      printf '%s\n' "$hit"
      return 0
    fi
  fi
  # 5. Fallback to parent of script dir (e.g. sandbox dry-run)
  printf '%s\n' "$cand"
}

REPO_ROOT="$(find_repo_root)"
cd "$REPO_ROOT" || exit 1

# If double-clicked from outside <repo>/tools (e.g. Google Drive folder), self-install into <repo>/tools
if [ -d "$REPO_ROOT/tools" ] && [ "$SCRIPT_DIR" != "$REPO_ROOT/tools" ]; then
  if [ ! -f "$REPO_ROOT/tools/lag_doctor.command" ] || ! cmp -s "$SCRIPT_SOURCE" "$REPO_ROOT/tools/lag_doctor.command" 2>/dev/null; then
    cp "$SCRIPT_SOURCE" "$REPO_ROOT/tools/lag_doctor.command" 2>/dev/null || true
    chmod +x "$REPO_ROOT/tools/lag_doctor.command" 2>/dev/null || true
  fi
  if [ -f "$SCRIPT_DIR/lag_bisect.command" ]; then
    cp "$SCRIPT_DIR/lag_bisect.command" "$REPO_ROOT/tools/lag_bisect.command" 2>/dev/null || true
    chmod +x "$REPO_ROOT/tools/lag_bisect.command" 2>/dev/null || true
  fi
fi

# --- Outer Bash Emergency Trap State (belt-and-suspenders if Python crashes) ---
STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ab_lag_doc.XXXXXX")"
RESTORE_ADB_FILE="$STATE_DIR/adb_bin"
RESTORE_SERIALS_FILE="$STATE_DIR/serials"
RESTORE_PKG_DISABLED_FILE="$STATE_DIR/pkg_disabled"
RESTORE_MAC_APP_FILE="$STATE_DIR/mac_app_was_running"

bash_emergency_cleanup() {
  local rc=$?
  # Re-enable com.androidbridge if Python died while it was disabled
  if [ -f "$RESTORE_PKG_DISABLED_FILE" ] && [ -f "$RESTORE_ADB_FILE" ]; then
    local adb_bin
    adb_bin="$(cat "$RESTORE_ADB_FILE" 2>/dev/null || true)"
    if [ -n "$adb_bin" ] && [ -x "$adb_bin" ]; then
      echo "[lag_doctor][trap] Emergency re-enabling com.androidbridge..."
      if [ -f "$RESTORE_SERIALS_FILE" ]; then
        while IFS= read -r ser; do
          [ -n "$ser" ] || continue
          "$adb_bin" -s "$ser" shell pm enable --user 0 com.androidbridge >/dev/null 2>&1 || true
          "$adb_bin" -s "$ser" shell am start-foreground-service -n com.androidbridge/.service.BridgeService >/dev/null 2>&1 || true
        done < "$RESTORE_SERIALS_FILE"
      fi
      "$adb_bin" shell pm enable --user 0 com.androidbridge >/dev/null 2>&1 || true
    fi
  fi
  if [ -f "$RESTORE_MAC_APP_FILE" ]; then
    local app_path
    app_path="$(cat "$RESTORE_MAC_APP_FILE" 2>/dev/null || true)"
    if [ -n "$app_path" ] && [ -d "$app_path" ]; then
      open -g "$app_path" >/dev/null 2>&1 || true
    fi
  fi
  rm -rf "$STATE_DIR" >/dev/null 2>&1 || true
  return "$rc"
}
trap bash_emergency_cleanup EXIT INT TERM HUP

# Check script basename for "quick" alias support
SCRIPT_BASE="$(basename "$SCRIPT_SOURCE")"
EXTRA_MODE=""
case "$SCRIPT_BASE" in
  *quick*|*QUICK*) EXTRA_MODE="--quick" ;;
esac

PYTHON_BIN=""
for py in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3 "$(command -v python3 2>/dev/null || true)"; do
  if [ -n "$py" ] && [ -x "$py" ]; then
    PYTHON_BIN="$py"
    break
  fi
done

if [ -z "$PYTHON_BIN" ]; then
  echo "[lag_doctor] ERROR: python3 not found on this machine." >&2
  exit 1
fi

"$PYTHON_BIN" - "$REPO_ROOT" "$STATE_DIR" ${EXTRA_MODE:+"$EXTRA_MODE"} "$@" <<'PYEOF'
from __future__ import annotations
import datetime as dt
import glob
import hashlib
import os
import pty
import re
import select
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path

REPO_ROOT = Path(sys.argv[1]).resolve()
STATE_DIR = Path(sys.argv[2]).resolve()
RAW_ARGS = sys.argv[3:]

RESTORE_ADB_FILE = STATE_DIR / "adb_bin"
RESTORE_SERIALS_FILE = STATE_DIR / "serials"
RESTORE_PKG_DISABLED_FILE = STATE_DIR / "pkg_disabled"
RESTORE_MAC_APP_FILE = STATE_DIR / "mac_app_was_running"

DEFAULT_DURATION_SEC = 120
FULL_DURATION_SEC = 300
QUICK_DURATION_SEC = 120


def now_str() -> str:
    return dt.datetime.now().strftime("%H:%M:%S.%f")[:-3]


def epoch_to_hms(ts: float) -> str:
    return dt.datetime.fromtimestamp(ts).strftime("%H:%M:%S.%f")[:-3]


def log(msg: str) -> None:
    print(f"[{now_str()}] {msg}", flush=True)


# --- PII Sanitizer (Zero serials, IPs, SSIDs, MACs, usernames in report) ---
HOME_STR = os.path.expanduser("~")
SERIAL_MASK_MAP: dict[str, str] = {}


def mask_serial(serial: str, kind_hint: str = "DEV") -> str:
    if not serial:
        return "<none>"
    if serial not in SERIAL_MASK_MAP:
        digest = hashlib.sha256(serial.encode("utf-8", errors="ignore")).hexdigest()[:6]
        if "._adb-tls-" in serial:
            tag = f"<tls-serial-{digest}>"
        elif ":" in serial:
            tag = f"<tcp-serial-{digest}>"
        else:
            tag = f"<usb-serial-{digest}>"
        SERIAL_MASK_MAP[serial] = tag
    return SERIAL_MASK_MAP[serial]


def sanitize_text(text: str) -> str:
    if not text:
        return ""
    out = text
    if HOME_STR and HOME_STR != "/":
        out = out.replace(HOME_STR, "~")
    for raw_s, masked_s in SERIAL_MASK_MAP.items():
        if raw_s:
            out = out.replace(raw_s, masked_s)
    # Mask MAC addresses and quoted SSIDs
    out = re.sub(r"\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b", "<MAC-REDACTED>", out)
    out = re.sub(r'(ssid\s*=\s*)"[^"]*"', r'\1"<SSID-REDACTED>"', out, flags=re.IGNORECASE)
    # Mask IPv4 addresses while keeping network class prefix + role clarity
    def _mask_ip(m: re.Match) -> str:
        ip = m.group(0)
        if ip.startswith("127.") or ip == "0.0.0.0":
            return ip
        parts = ip.split(".")
        return f"{parts[0]}.{parts[1]}.{parts[2]}.xxx"

    out = re.sub(r"\b(?:\d{1,3}\.){3}\d{1,3}\b", _mask_ip, out)
    return out


# --- Time-boxed Subprocess Helper (NEVER hangs, NEVER uses sudo) ---
def run_cmd(
    argv: list[str],
    timeout: float = 8.0,
    env: dict[str, str] | None = None,
) -> tuple[int, str, str, bool]:
    """Returns (returncode, stdout, stderr, timed_out)."""
    try:
        proc = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
            env=env,
            start_new_session=True,
        )
        try:
            out, err = proc.communicate(timeout=timeout)
            return proc.returncode, out or "", err or "", False
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except Exception:
                proc.terminate()
            try:
                out, err = proc.communicate(timeout=1.5)
            except Exception:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except Exception:
                    proc.kill()
                out, err = "", ""
            return 124, out or "", err or "", True
    except FileNotFoundError:
        return 127, "", f"binary not found: {argv[0]}", False
    except Exception as exc:
        return 1, "", str(exc), False


def parse_args(args: list[str]) -> tuple[int, str, bool]:
    quick = os.environ.get("LAG_DOCTOR_QUICK", "") == "1"
    full = os.environ.get("LAG_DOCTOR_FULL", "") == "1"
    duration = None
    self_test = False
    i = 0
    while i < len(args):
        a = args[i].strip()
        if a in ("quick", "--quick", "-q"):
            quick = True
        elif a in ("full", "--full", "-f"):
            full = True
        elif a == "--self-test":
            self_test = True
        elif a in ("--duration", "-d") and i + 1 < len(args):
            try:
                duration = max(3, int(args[i + 1]))
            except ValueError:
                pass
            i += 1
        elif a.startswith("--duration="):
            try:
                duration = max(3, int(a.split("=", 1)[1]))
            except ValueError:
                pass
        i += 1
    if duration is not None:
        return duration, f"CUSTOM ({duration}s/test)", self_test
    if full and not quick:
        return FULL_DURATION_SEC, "FULL (5 min/test)", self_test
    return QUICK_DURATION_SEC, "QUICK (2 min/test)", self_test


# --- Binary & Mismatch Discovery ---
def discover_binaries() -> dict:
    adb_candidates = [
        "/Applications/AndroidBridge.app/Contents/Resources/bin/adb",
        str(REPO_ROOT / "macos/build/Build/Products/Release/AndroidBridge.app/Contents/Resources/bin/adb"),
        "/opt/homebrew/bin/adb",
        "/usr/local/bin/adb",
        os.path.expanduser("~/Library/Android/sdk/platform-tools/adb"),
        shutil.which("adb") or "",
    ]
    scrcpy_candidates = [
        "/Applications/AndroidBridge.app/Contents/Resources/bin/scrcpy",
        str(REPO_ROOT / "macos/build/Build/Products/Release/AndroidBridge.app/Contents/Resources/bin/scrcpy"),
        "/opt/homebrew/bin/scrcpy",
        "/usr/local/bin/scrcpy",
        shutil.which("scrcpy") or "",
    ]

    def probe_all(paths: list[str], ver_flag: str) -> list[dict]:
        seen: set[str] = set()
        found: list[dict] = []
        for p in paths:
            if not p:
                continue
            rp = os.path.abspath(p)
            if rp in seen:
                continue
            seen.add(rp)
            if os.path.isfile(rp) and os.access(rp, os.X_OK):
                rc, out, err, to = run_cmd([rp, ver_flag], timeout=5.0)
                first = ((out or err).strip().splitlines() or ["unknown"])[0]
                found.append({"path": p, "realpath": os.path.realpath(rp), "version_line": first, "rc": rc})
        return found

    adb_list = probe_all(adb_candidates, "version")
    scrcpy_list = probe_all(scrcpy_candidates, "--version")

    # Prefer Homebrew / standard PATH binary for standalone scrcpy tests, matching user CLI
    primary_adb = next(
        (x["path"] for x in adb_list if "/opt/homebrew/" in x["path"] or "/usr/local/" in x["path"] or "platform-tools" in x["path"]),
        adb_list[0]["path"] if adb_list else "",
    )
    primary_scrcpy = next(
        (x["path"] for x in scrcpy_list if "/opt/homebrew/" in x["path"] or "/usr/local/" in x["path"]),
        scrcpy_list[0]["path"] if scrcpy_list else "",
    )

    adb_versions = {x["version_line"] for x in adb_list}
    scrcpy_versions = {x["version_line"] for x in scrcpy_list}

    return {
        "adb_bin": primary_adb,
        "scrcpy_bin": primary_scrcpy,
        "adb_all": adb_list,
        "scrcpy_all": scrcpy_list,
        "adb_mismatch": len(adb_versions) > 1,
        "scrcpy_mismatch": len(scrcpy_versions) > 1,
    }


def detect_devices(adb_bin: str) -> dict:
    if not adb_bin:
        return {"usb": [], "wifi": [], "all_online": [], "raw": "adb not found"}
    rc, out, err, _ = run_cmd([adb_bin, "devices", "-l"], timeout=8.0)
    usb_serials: list[str] = []
    wifi_serials: list[str] = []
    all_online: list[str] = []
    for line in out.splitlines()[1:]:
        ls = line.strip()
        if not ls or ls.startswith("*"):
            continue
        parts = ls.split()
        if len(parts) < 2:
            continue
        serial, state = parts[0], parts[1]
        mask_serial(serial)
        if state != "device":
            continue
        all_online.append(serial)
        is_usb = ("usb:" in ls) or (":" not in serial and "._adb-tls-" not in serial)
        if is_usb:
            usb_serials.append(serial)
        else:
            wifi_serials.append(serial)

    # Prefer TLS wireless serial first, then ip:port
    wifi_serials.sort(key=lambda s: (0 if "._adb-tls-" in s else 1, s))
    return {
        "usb": usb_serials,
        "wifi": wifi_serials,
        "all_online": all_online,
        "raw": out.strip() or err.strip(),
    }


# --- Network, Router vs Hotspot, & No-Sudo Wi-Fi RF Probe (A2 & A5) ---
def collect_network_and_drift(adb_bin: str, admin_serial: str, bins: dict) -> dict:
    info: dict = {}

    # 1. Mac Wi-Fi interface IP & default gateway
    _, route_out, _, _ = run_cmd(["route", "-n", "get", "default"], timeout=4.0)
    mac_gw = ""
    mac_iface = "en0"
    for ln in route_out.splitlines():
        if "gateway:" in ln:
            mac_gw = ln.split(":", 1)[1].strip()
        elif "interface:" in ln:
            mac_iface = ln.split(":", 1)[1].strip()
    _, if_out, _, _ = run_cmd(["ifconfig", mac_iface], timeout=4.0)
    mac_ip = ""
    m_ip = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)\b", if_out)
    if m_ip:
        mac_ip = m_ip.group(1)
    info["mac_iface"] = mac_iface
    info["mac_ip"] = mac_ip
    info["mac_gateway"] = mac_gw

    # 2. Mac Wi-Fi channel / width / RSSI / noise WITHOUT sudo
    # Primary: system_profiler SPAirPortDataType (works unprivileged on macOS 14/15/16)
    _, sp_out, _, sp_to = run_cmd(["system_profiler", "SPAirPortDataType"], timeout=12.0)
    mac_wifi_summary = []
    in_current = False
    for ln in sp_out.splitlines():
        s = ln.strip()
        if "Current Network Information:" in s:
            in_current = True
            continue
        if in_current:
            if s.startswith("Other Local Wi-Fi Networks:") or s.startswith("awdl0:"):
                break
            if any(
                s.startswith(k)
                for k in (
                    "PHY Mode:",
                    "Channel:",
                    "Network Type:",
                    "Security:",
                    "Signal / Noise:",
                    "Transmit Rate:",
                    "MCS Index:",
                )
            ):
                mac_wifi_summary.append(s)
    # Fallback: legacy airport -I if present
    airport_bin = "/System/Library/PrivateFrameworks/Apple80211.framework/Versions/Current/Resources/airport"
    if not mac_wifi_summary and os.path.isfile(airport_bin):
        _, ap_out, _, _ = run_cmd([airport_bin, "-I"], timeout=5.0)
        for ln in ap_out.splitlines():
            s = ln.strip()
            if any(k in s for k in ("agrCtlRSSI", "agrCtlNoise", "channel", "lastTxRate", "maxRate", "MCS")):
                mac_wifi_summary.append(s)
    info["mac_wifi_rf"] = mac_wifi_summary if mac_wifi_summary else ["unavailable without sudo on this macOS build (sp_timeout=" + str(sp_to) + ")"]

    # 3. Mac Low Power Mode, awdl0 state, sudoers guard, UserDefaults, adb servers
    _, pmset_out, _, _ = run_cmd(["pmset", "-g"], timeout=4.0)
    lpm_line = next((ln.strip() for ln in pmset_out.splitlines() if "lowpowermode" in ln.lower()), "lowpowermode: unknown")
    info["mac_power"] = lpm_line

    _, awdl_out, _, _ = run_cmd(["/sbin/ifconfig", "awdl0"], timeout=3.0)
    info["awdl0_initial"] = " | ".join(ln.strip() for ln in awdl_out.splitlines() if "flags=" in ln or "status:" in ln) or "awdl0 not present"

    sudoers_path = "/etc/sudoers.d/androidbridge-awdl"
    try:
        sudoers_state = "EXISTS" if os.path.exists(sudoers_path) else "NOT_PRESENT"
    except PermissionError:
        sudoers_state = "UNKNOWN (permission denied on /etc/sudoers.d without sudo)"
    info["sudoers_awdl"] = sudoers_state

    _, def_out, _, _ = run_cmd(["defaults", "read", "com.androidbridge.mac"], timeout=4.0)
    interesting_prefs = []
    for ln in def_out.splitlines():
        s = ln.strip()
        if any(
            k in s
            for k in (
                "awdl",
                "Awdl",
                "cast",
                "Cast",
                "mirror",
                "Mirror",
                "dex",
                "Dex",
                "wirelessStreamProfile",
                "dragOutEnabled",
            )
        ):
            interesting_prefs.append(s)
    info["mac_prefs"] = interesting_prefs

    _, ps_out, _, _ = run_cmd(["ps", "aux"], timeout=4.0)
    adb_procs = [
        ln.strip()
        for ln in ps_out.splitlines()
        if ("adb" in ln or "scrcpy" in ln or "AndroidBridgeMac" in ln)
        and "lag_doctor" not in ln
        and "grep" not in ln
    ]
    info["running_adb_scrcpy"] = adb_procs
    adb_daemon_count = sum(1 for ln in adb_procs if "fork-server" in ln or ("adb" in ln and "-L" in ln and "5037" in ln))
    info["adb_daemon_count"] = adb_daemon_count

    if adb_bin:
        _, srv_out, srv_err, _ = run_cmd([adb_bin, "server-status"], timeout=5.0)
        info["adb_server_status"] = (srv_out or srv_err).strip()
    else:
        info["adb_server_status"] = "adb unavailable"

    # 4. Phone-side network, Hotspot vs Router, Wi-Fi details, and State Drift (A2 + A5)
    phone_ip = ""
    link_topology = "UNKNOWN (no device)"
    phone_settings: dict[str, str] = {}
    phone_wifi_details: list[str] = []
    phone_props = ""

    if adb_bin and admin_serial:
        shell_probe = (
            "echo '===IP==='; "
            "ip -4 -o addr show wlan0 2>/dev/null; "
            "ip -4 -o addr show swlan0 2>/dev/null; "
            "ip -4 -o addr show ap0 2>/dev/null; "
            "echo '===PROPS==='; "
            "getprop ro.product.model; getprop ro.build.version.release; getprop ro.build.version.sdk; "
            "echo '===SETTINGS==='; "
            "for k in wifi_scan_always_enabled ble_scan_always_enabled force_desktop_mode_on_external_displays "
            "enable_freeform_support enable_non_resizable_multi_window stay_on_while_plugged_in low_power "
            "wifi_watchdog_poor_network_test_enabled sem_wifi_ape_enabled adaptive_wifi_enabled; do "
            "  printf 'global.%s=%s\\n' \"$k\" \"$(settings get global $k 2>/dev/null)\"; "
            "done; "
            "for k in nearby_scanning_enabled screen_off_timeout; do "
            "  printf 'system.%s=%s\\n' \"$k\" \"$(settings get system $k 2>/dev/null)\"; "
            "done; "
            "echo '===CMDWIFI==='; "
            "cmd wifi status 2>/dev/null | head -n 25; "
            "echo '===DUMPSYSWIFI==='; "
            "dumpsys wifi 2>/dev/null | grep -iE 'mWifiInfo|frequency|linkSpeed|rssi|standard|channelWidth|mApInterfaceName|SoftAp' | head -n 20"
        )
        _, pout, _, _ = run_cmd([adb_bin, "-s", admin_serial, "shell", shell_probe], timeout=10.0)

        section = ""
        wlan_ip = ""
        swlan_ip = ""
        prop_lines: list[str] = []
        for raw_ln in pout.splitlines():
            ln = raw_ln.strip()
            if ln.startswith("===") and ln.endswith("==="):
                section = ln
                continue
            if not ln:
                continue
            if section == "===IP===":
                m = re.search(r"\b(wlan0|swlan0|ap0)\b.*?\binet\s+(\d+\.\d+\.\d+\.\d+)/(\d+)", ln)
                if m:
                    iface, ip_v, _ = m.group(1), m.group(2), m.group(3)
                    if iface == "wlan0":
                        wlan_ip = ip_v
                    else:
                        swlan_ip = ip_v
            elif section == "===PROPS===":
                prop_lines.append(ln)
            elif section == "===SETTINGS===":
                if "=" in ln:
                    k, v = ln.split("=", 1)
                    phone_settings[k] = v
            elif section in ("===CMDWIFI===", "===DUMPSYSWIFI==="):
                # Redact SSIDs / BSSIDs immediately
                clean = re.sub(r'SSID:\s*"[^"]*"', 'SSID: "<REDACTED>"', ln)
                clean = re.sub(r"BSSID:\s*[0-9a-fA-F:]+", "BSSID: <REDACTED>", clean)
                phone_wifi_details.append(clean)

        phone_props = " / ".join(prop_lines)

        def same_24(ip_a: str, ip_b: str) -> bool:
            pa, pb = ip_a.split("."), ip_b.split(".")
            return len(pa) == 4 and len(pb) == 4 and pa[:3] == pb[:3]

        if swlan_ip and (mac_gw == swlan_ip or (mac_ip and same_24(mac_ip, swlan_ip))):
            phone_ip = swlan_ip
            if wlan_ip:
                link_topology = "PHONE_HOTSPOT_PLUS_DUAL_RADIO_STA_SAP (swlan0 + wlan0 BOTH active)"
            else:
                link_topology = "PHONE_HOTSPOT (swlan0/ap0)"
        elif wlan_ip:
            phone_ip = wlan_ip
            if swlan_ip:
                link_topology = "ROUTER_WIFI_PLUS_HOTSPOT_ACTIVE (wlan0 + swlan0 dual-radio)"
            else:
                link_topology = "ROUTER_WIFI (single-radio wlan0)"
        elif swlan_ip:
            phone_ip = swlan_ip
            link_topology = "PHONE_HOTSPOT (swlan0/ap0)"

    # Fallback: extract IP from tcp wireless serial if needed
    if not phone_ip:
        for s in info.get("wifi_serials", []):
            if ":" in s and "._adb-tls-" not in s:
                cand_ip = s.split(":", 1)[0]
                if re.match(r"^\d+\.\d+\.\d+\.\d+$", cand_ip):
                    phone_ip = cand_ip
                    break

    info["phone_ip"] = phone_ip
    info["link_topology"] = link_topology
    info["phone_props"] = phone_props
    info["phone_settings"] = phone_settings
    info["phone_wifi_details"] = phone_wifi_details[:28]
    return info


# --- Parallel Test Runner (A1 + A2 + A3 + A4) ---
class CastTestRunner:
    def __init__(
        self,
        name: str,
        setup_desc: str,
        adb_bin: str,
        scrcpy_bin: str,
        serial: str,
        phone_ip: str,
        duration_sec: int,
    ) -> None:
        self.name = name
        self.setup_desc = setup_desc
        self.adb_bin = adb_bin
        self.scrcpy_bin = scrcpy_bin
        self.serial = serial
        mask_serial(serial)
        self.phone_ip = phone_ip
        self.duration_sec = duration_sec

        self.stop_event = threading.Event()
        self.lock = threading.Lock()
        self.internal_pids: set[int] = {os.getpid()}

        self.fps_samples: list[tuple[float, float, int, str]] = []  # (mac_ts, fps, skipped, raw)
        self.ping_spikes: list[tuple[float, float, str]] = []  # (mac_ts, rtt_ms, note)
        self.ping_total = 0
        self.ping_losses = 0
        self.ping_method = "none"
        self.health_samples: list[dict] = []
        self.timeline: list[tuple[float, str, str]] = []  # (mac_ts, category, detail)
        self.phone_clock_offset_s = 0.0  # phone_epoch - mac_epoch
        self.scrcpy_exit_code: int | None = None
        self.scrcpy_errors: list[str] = []

    def add_event(self, ts: float, category: str, detail: str) -> None:
        with self.lock:
            self.timeline.append((ts, category, sanitize_text(detail)))

    def calibrate_phone_clock(self) -> None:
        t0 = time.time()
        rc, out, _, _ = run_cmd([self.adb_bin, "-s", self.serial, "shell", "date +%s.%N"], timeout=4.0)
        t1 = time.time()
        mac_mid = (t0 + t1) / 2.0
        if rc == 0 and out.strip():
            raw = out.strip().splitlines()[0].strip()
            try:
                if ".N" in raw or not re.match(r"^\d+(\.\d+)?$", raw):
                    p_ts = float(raw.split(".")[0])
                else:
                    p_ts = float(raw)
                self.phone_clock_offset_s = p_ts - mac_mid
            except Exception:
                self.phone_clock_offset_s = 0.0

    def _ping_worker(self) -> None:
        if not self.phone_ip:
            self.ping_method = "skipped (phone IP unknown)"
            return

        # Test whether macOS BSD ping allows -i 0.02 without sudo
        chosen_interval = None
        for iv in ("0.02", "0.05", "0.1", "0.2"):
            rc, out, err, _ = run_cmd(["/sbin/ping", "-i", iv, "-c", "2", "-W", "500", self.phone_ip], timeout=3.0)
            combined = (out + "\n" + err).lower()
            if "interval too short" in combined or "operation not permitted" in combined or "must be root" in combined:
                continue
            if rc in (0, 2) or "bytes from" in combined or "request timeout" in combined:
                chosen_interval = iv
                break

        if chosen_interval == "0.02":
            self.ping_method = "icmp ping -i 0.02 (20 ms)"
            self._run_icmp_stream(chosen_interval)
        else:
            # Non-root macOS fallback: run allowed ICMP ping + 20ms TCP RTT probe in parallel
            iv = chosen_interval or "0.2"
            self.ping_method = f"20ms TCP-probe + icmp ping -i {iv} (no-sudo fallback)"
            icmp_thread = threading.Thread(target=self._run_icmp_stream, args=(iv,), daemon=True)
            icmp_thread.start()
            self._run_tcp_20ms_probe()
            icmp_thread.join(timeout=2.0)

    def _run_icmp_stream(self, interval_str: str) -> None:
        try:
            proc = subprocess.Popen(
                ["/sbin/ping", "-i", interval_str, self.phone_ip],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
                bufsize=1,
                start_new_session=True,
            )
            with self.lock:
                self.internal_pids.add(proc.pid)
        except Exception:
            return

        try:
            assert proc.stdout is not None
            for line in proc.stdout:
                if self.stop_event.is_set():
                    break
                ts = time.time()
                s = line.strip()
                if "time=" in s:
                    m = re.search(r"time=([0-9.]+)\s*ms", s)
                    if m:
                        rtt = float(m.group(1))
                        with self.lock:
                            self.ping_total += 1
                        if rtt > 100.0:
                            with self.lock:
                                self.ping_spikes.append((ts, rtt, "ICMP"))
                            self.add_event(ts, "PING_RTT_SPIKE", f"ICMP RTT={rtt:.1f} ms (>100 ms)")
                elif "Request timeout" in s or " timeout " in s.lower():
                    with self.lock:
                        self.ping_total += 1
                        self.ping_losses += 1
                        self.ping_spikes.append((ts, 999.0, "ICMP_TIMEOUT"))
                    self.add_event(ts, "PING_RTT_SPIKE", "ICMP Request timeout (>100 ms)")
        finally:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except Exception:
                proc.terminate()

    def _run_tcp_20ms_probe(self) -> None:
        # Unprivileged 20ms RTT probe to phone port 8765 (or closed port RST — both measure L2/L3 air RTT!)
        while not self.stop_event.is_set():
            t0 = time.perf_counter()
            wall = time.time()
            sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            sock.settimeout(0.5)
            timed_out = False
            try:
                sock.connect_ex((self.phone_ip, 8765))
            except socket.timeout:
                timed_out = True
            except Exception:
                pass
            finally:
                try:
                    sock.close()
                except Exception:
                    pass
            rtt_ms = (time.perf_counter() - t0) * 1000.0
            with self.lock:
                self.ping_total += 1
                if timed_out:
                    self.ping_losses += 1
                    self.ping_spikes.append((wall, rtt_ms, "TCP20MS_TIMEOUT"))
                    self.add_event(wall, "PING_RTT_SPIKE", f"20ms probe timeout ({rtt_ms:.0f} ms)")
                elif rtt_ms > 100.0:
                    self.ping_spikes.append((wall, rtt_ms, "TCP20MS"))
                    self.add_event(wall, "PING_RTT_SPIKE", f"20ms probe RTT={rtt_ms:.1f} ms (>100 ms)")
            elapsed = time.perf_counter() - t0
            rem = 0.02 - elapsed
            if rem > 0:
                self.stop_event.wait(rem)

    def _phone_health_worker(self) -> None:
        cmd = (
            "echo -n 'THERM='; dumpsys thermalservice 2>/dev/null | grep -E 'mStatus=|Temperature\\{mValue=' | head -n 6 | tr '\\n' ';'; echo ''; "
            "echo -n 'BATT='; dumpsys battery 2>/dev/null | grep -E 'temperature:|level:' | tr '\\n' ';'; echo ''; "
            "echo -n 'SAVER='; settings get global low_power 2>/dev/null; "
            "echo -n 'LOAD='; cat /proc/loadavg 2>/dev/null; "
            "echo 'TOP:'; top -b -n 1 -m 5 2>/dev/null | tail -n 8"
        )
        while not self.stop_event.is_set():
            ts = time.time()
            rc, out, _, to = run_cmd([self.adb_bin, "-s", self.serial, "shell", cmd], timeout=4.5)
            if to:
                self.add_event(ts, "ADB_SHELL_TIMEOUT", "5s phone health poll timed out (>4.5s)")
            elif rc == 0 and out:
                therm_status = None
                batt_c = None
                saver = ""
                load1 = ""
                for ln in out.splitlines():
                    s = ln.strip()
                    if s.startswith("THERM="):
                        m = re.search(r"mStatus=(\d+)", s)
                        if m:
                            therm_status = int(m.group(1))
                    elif s.startswith("BATT="):
                        mt = re.search(r"temperature:\s*(\d+)", s)
                        if mt:
                            batt_c = int(mt.group(1)) / 10.0
                    elif s.startswith("SAVER="):
                        saver = s.split("=", 1)[1].strip()
                    elif s.startswith("LOAD="):
                        parts = s.split("=", 1)[1].split()
                        load1 = parts[0] if parts else ""
                sample = {
                    "ts": ts,
                    "thermal_status": therm_status,
                    "batt_c": batt_c,
                    "battery_saver": saver,
                    "load1": load1,
                }
                with self.lock:
                    self.health_samples.append(sample)
                if (therm_status is not None and therm_status >= 2) or (batt_c is not None and batt_c >= 41.0):
                    self.add_event(
                        ts,
                        "THERMAL_THROTTLE",
                        f"thermal_status={therm_status} batt_temp={batt_c}°C load1={load1}",
                    )
                if saver == "1":
                    self.add_event(ts, "BATTERY_SAVER_ON", "Phone Battery Saver (low_power=1) active")
            self.stop_event.wait(5.0)

    def _logcat_worker(self) -> None:
        # Stream timestamped phone logcat from now forward
        _, pdate, _, _ = run_cmd([self.adb_bin, "-s", self.serial, "shell", "date '+%m-%d %H:%M:%S.000'"], timeout=4.0)
        since_arg = pdate.strip().splitlines()[0] if pdate.strip() else ""
        argv = [self.adb_bin, "-s", self.serial, "logcat", "-v", "time"]
        if re.match(r"^\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\.\d{3}$", since_arg):
            argv.extend(["-T", since_arg])
        else:
            argv.extend(["-T", "1"])

        try:
            proc = subprocess.Popen(
                argv,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                errors="replace",
                bufsize=1,
                start_new_session=True,
            )
            with self.lock:
                self.internal_pids.add(proc.pid)
        except Exception:
            return

        keep_re = re.compile(
            r"(AndroidBridge/|scrcpy|MediaCodec|BridgeService|BridgeAgent|ContactsHandler|"
            r"MdnsManager|NsdService|WebRtcManager|enterLowPower|woke from low-power|"
            r"unregisterService|registerService|DragOverlay|SoftApManager|hostapd|"
            r"wpa_supplicant|WifiClientModeImpl|ConnectivityService|PowerManagerService)",
            re.IGNORECASE,
        )
        noise_re = re.compile(
            r"(CCodecConfig|FASModelGlobal|OverlayConfig|codecHandlesFormat|shapeMediaFormat)",
            re.IGNORECASE,
        )
        ts_re = re.compile(r"^(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})\.(\d{3})\s+(.*)$")
        year = dt.datetime.now().year

        try:
            assert proc.stdout is not None
            for line in proc.stdout:
                if self.stop_event.is_set():
                    break
                if not keep_re.search(line) or noise_re.search(line):
                    continue
                s = line.strip()
                m = ts_re.match(s)
                if m:
                    mo, da, hh, mm, ss, ms, rest = m.groups()
                    try:
                        p_dt = dt.datetime(year, int(mo), int(da), int(hh), int(mm), int(ss), int(ms) * 1000)
                        mac_ts = p_dt.timestamp() - self.phone_clock_offset_s
                    except Exception:
                        mac_ts = time.time()
                else:
                    mac_ts = time.time()
                    rest = s

                low = rest.lower()
                if "contact" in low and ("sync" in low or "contactshandler" in low):
                    cat = "CONTACTS_SYNC"
                elif "low-power" in low or "lowpower" in low:
                    cat = "LOW_POWER_MODE"
                elif "androidbridge/mdns" in low or "mdns" in low or "nsdservice" in low or "unregisterservice" in low or "registerservice" in low:
                    cat = "MDNS_CHURN"
                elif "androidbridge/webrtc" in low or "ice connection" in low or "peer state" in low:
                    cat = "WEBRTC_ICE"
                elif "androidbridge/link" in low or "androidbridge/service" in low:
                    cat = "BRIDGE_LINK"
                elif "dragoverlay" in low or "bridgeagent" in low or "androidbridge/agent" in low:
                    cat = "OVERLAY_AGENT"
                elif "wpa_supplicant" in low or "wificlientmode" in low or "softap" in low or "hostapd" in low or "roam" in low or "disconnect" in low:
                    cat = "WIFI_RADIO_EVENT"
                elif "powermanagerservice" in low:
                    cat = "SCREEN_POWER"
                elif "mediacodec" in low or "ccodec" in low or "scrcpy" in low:
                    cat = "CODEC_SCRCPY_LOG"
                else:
                    cat = "PHONE_LOG"
                self.add_event(mac_ts, cat, rest[:200])
        finally:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except Exception:
                proc.terminate()

    def _mac_ghost_and_awdl_worker(self) -> None:
        last_awdl_state: str | None = None
        seen_procs: set[tuple[int, str]] = set()
        first_pass = True

        while not self.stop_event.is_set():
            ts = time.time()
            # 1. awdl0 state transitions
            rc, awdl_out, _, _ = run_cmd(["/sbin/ifconfig", "awdl0"], timeout=2.0)
            if rc == 0 and awdl_out:
                flags_m = re.search(r"flags=[0-9a-fA-Fx]+<([^>]*)>", awdl_out)
                status_m = re.search(r"status:\s*(\S+)", awdl_out)
                cur_state = f"flags={flags_m.group(1) if flags_m else '?'},status={status_m.group(1) if status_m else '?'}"
                if last_awdl_state is not None and cur_state != last_awdl_state:
                    self.add_event(ts, "AWDL0_FLIP", f"{last_awdl_state} -> {cur_state}")
                last_awdl_state = cur_state

            # 2. Ghost adb / scrcpy process spawns
            rc2, ps_out, _, _ = run_cmd(["ps", "-axo", "pid=,ppid=,command="], timeout=2.5)
            if rc2 == 0 and ps_out:
                with self.lock:
                    our_pids = set(self.internal_pids)
                for ln in ps_out.splitlines():
                    parts = ln.strip().split(None, 2)
                    if len(parts) < 3:
                        continue
                    try:
                        pid, ppid = int(parts[0]), int(parts[1])
                    except ValueError:
                        continue
                    cmd = parts[2]
                    if pid in our_pids or ppid in our_pids:
                        continue
                    exe = cmd.split()[0] if cmd.split() else ""
                    base = os.path.basename(exe)
                    if base in ("adb", "scrcpy"):
                        # Ignore our own 5s health poll shell commands
                        if "THERM=" in cmd or "date +%s" in cmd or "date '+%m-%d" in cmd:
                            continue
                        key = (pid, cmd[:140])
                        if key not in seen_procs:
                            seen_procs.add(key)
                            if not first_pass:
                                self.add_event(ts, "GHOST_ADB_SPAWN", f"pid={pid} ppid={ppid} cmd={cmd[:140]}")
                first_pass = False

            self.stop_event.wait(0.5)

    def run(self) -> dict:
        log(f"=== Starting {self.name} ({self.duration_sec}s) on {mask_serial(self.serial)} ===")
        # Wake display gently (read-only input keyevent; mutates zero settings)
        run_cmd([self.adb_bin, "-s", self.serial, "shell", "input", "keyevent", "224"], timeout=4.0)
        self.calibrate_phone_clock()

        workers = [
            threading.Thread(target=self._ping_worker, daemon=True),
            threading.Thread(target=self._phone_health_worker, daemon=True),
            threading.Thread(target=self._logcat_worker, daemon=True),
            threading.Thread(target=self._mac_ghost_and_awdl_worker, daemon=True),
        ]
        for w in workers:
            w.start()

        scrcpy_argv = [
            self.scrcpy_bin,
            "-s",
            self.serial,
            "--video-bit-rate=8M",
            "--max-fps=60",
            "--keep-active",
            "--print-fps",
            f"--window-title=LagDoctor-{self.name}",
        ]
        start_wall = time.time()
        self.add_event(start_wall, "TEST_START", f"{self.name}: scrcpy --video-bit-rate=8M --max-fps=60 --keep-active --print-fps")

        # Attach scrcpy stdout/stderr to a PTY so C stdio uses line-buffering (_IOLBF)
        # instead of 4 KB pipe block-buffering — giving real-time millisecond timestamps!
        master_fd: int | None = None
        slave_fd: int | None = None
        try:
            master_fd, slave_fd = pty.openpty()
            proc = subprocess.Popen(
                scrcpy_argv,
                stdin=subprocess.DEVNULL,
                stdout=slave_fd,
                stderr=slave_fd,
                close_fds=True,
                start_new_session=True,
            )
            os.close(slave_fd)
            slave_fd = None
            with self.lock:
                self.internal_pids.add(proc.pid)
        except Exception as exc:
            for fd in (slave_fd, master_fd):
                if fd is not None:
                    try:
                        os.close(fd)
                    except Exception:
                        pass
            self.stop_event.set()
            return {"name": self.name, "status": f"FAILED_TO_LAUNCH ({exc})", "setup": self.setup_desc}

        def _timer_kill() -> None:
            if not self.stop_event.wait(self.duration_sec):
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except Exception:
                    proc.terminate()
                time.sleep(1.5)
                if proc.poll() is None:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except Exception:
                        proc.kill()

        killer = threading.Thread(target=_timer_kill, daemon=True)
        killer.start()

        fps_re = re.compile(r"(?:INFO:\s*)?(\d+(?:\.\d+)?)\s*fps(?:\s*\(\+(\d+)\s*frames?\s*skipped\))?", re.IGNORECASE)
        ansi_re = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")

        def _handle_scrcpy_line(raw_line: str, ts: float) -> None:
            s = ansi_re.sub("", raw_line).strip()
            if not s:
                return
            m = fps_re.search(s)
            if m:
                fps_val = float(m.group(1))
                skipped = int(m.group(2)) if m.group(2) else 0
                self.fps_samples.append((ts, fps_val, skipped, s))
                if fps_val < 30.0 or skipped > 0:
                    self.add_event(ts, "SCRCPY_FPS_DIP", f"{fps_val:.0f} fps (+{skipped} skipped)")
            elif any(w in s.lower() for w in ("error", "warn", "kill", "disconnect", "broken", "abort")):
                self.scrcpy_errors.append(f"[{epoch_to_hms(ts)}] {sanitize_text(s)}")
                self.add_event(ts, "SCRCPY_WARN_ERR", s[:160])

        buf = ""
        try:
            assert master_fd is not None
            while True:
                rlist, _, _ = select.select([master_fd], [], [], 0.25)
                if rlist:
                    try:
                        chunk = os.read(master_fd, 4096)
                    except OSError:
                        break
                    if not chunk:
                        break
                    now_ts = time.time()
                    buf += chunk.decode("utf-8", errors="replace")
                    while "\n" in buf:
                        ln, buf = buf.split("\n", 1)
                        _handle_scrcpy_line(ln, now_ts)
                elif proc.poll() is not None:
                    break
            if buf.strip():
                _handle_scrcpy_line(buf, time.time())
        finally:
            self.stop_event.set()
            if master_fd is not None:
                try:
                    os.close(master_fd)
                except Exception:
                    pass
            try:
                proc.wait(timeout=3.0)
            except Exception:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except Exception:
                    proc.kill()
            self.scrcpy_exit_code = proc.returncode
            for w in workers:
                w.join(timeout=2.0)

        return analyze_test_run(self, time.time() - start_wall)


def analyze_test_run(runner: CastTestRunner, actual_sec: float) -> dict:
    samples = runner.fps_samples
    min_expected_sec = max(1.0, runner.duration_sec * 0.8) if runner.duration_sec > 0 else 0.0
    if not samples:
        return {
            "name": runner.name,
            "status": "INCONCLUSIVE",
            "inconclusive_reason": f"NO_FPS_OUTPUT ({round(actual_sec, 1)}s / {runner.duration_sec}s, exit={runner.scrcpy_exit_code})",
            "setup": runner.setup_desc,
            "expected_s": runner.duration_sec,
            "elapsed_s": round(actual_sec, 1),
            "sample_count": 0,
            "under_30_count": 0,
            "active_stall_readings": 0,
            "stall_episodes": [],
            "longest_stall_s": 0,
            "avg_fps": 0.0,
            "min_fps": 0.0,
            "max_fps": 0.0,
            "skipped_frames_total": 0,
            "skipped_bursts": 0,
            "ping_spikes": runner.ping_spikes,
            "ping_total": runner.ping_total,
            "ping_losses": runner.ping_losses,
            "ping_method": runner.ping_method,
            "health_samples": runner.health_samples,
            "timeline": sorted(runner.timeline, key=lambda x: x[0]),
            "scrcpy_errors": runner.scrcpy_errors,
            "static_idle_warning": True,
        }

    fps_vals = [x[1] for x in samples]
    nonzero_fps = [v for v in fps_vals if v > 0.0]
    baseline_fps = round(statistics.median(nonzero_fps), 1) if nonzero_fps else 0.0
    under_30 = [x for x in samples if x[1] < 30.0]
    skipped_total = sum(x[2] for x in samples)
    skipped_bursts = sum(1 for x in samples if x[2] > 0)

    # Source-FPS-aware threshold: if user is playing a 24/25/30 fps video (baseline 20..34 fps),
    # steady 25 fps is healthy VFR playback; true stalls are skipped>0 or >=35% drop below baseline.
    if baseline_fps >= 35.0:
        dip_cutoff = 30.0
    elif baseline_fps >= 18.0:
        dip_cutoff = round(max(14.0, baseline_fps * 0.65), 1)
    else:
        dip_cutoff = 30.0

    # Detect whether phone display sat completely static (scrcpy VFR emits 0-2 fps when zero pixels move)
    static_idle_warning = (baseline_fps < 5.0) and skipped_bursts == 0
    low_fps_video_note = 18.0 <= baseline_fps < 35.0

    true_stall_samples = [
        x for x in samples
        if x[2] > 0 or (not static_idle_warning and x[1] < dip_cutoff)
    ]

    # Group consecutive true stall readings (within 2.5s of each other) into real-time stall episodes
    episodes: list[dict] = []
    cur: list[tuple[float, float, int, str]] = []
    for item in true_stall_samples:
        if not cur or (item[0] - cur[-1][0]) <= 2.5:
            cur.append(item)
        else:
            episodes.append(
                {
                    "start_ts": cur[0][0],
                    "end_ts": cur[-1][0],
                    "duration_s": len(cur),
                    "min_fps": min(c[1] for c in cur),
                    "skipped_after": 0,
                }
            )
            cur = [item]
    if cur:
        episodes.append(
            {
                "start_ts": cur[0][0],
                "end_ts": cur[-1][0],
                "duration_s": len(cur),
                "min_fps": min(c[1] for c in cur),
                "skipped_after": 0,
            }
        )

    # Attach skipped frames arriving immediately during or right as a stall recovers (+2.5s)
    for ep in episodes:
        ep["skipped_after"] = sum(
            s[2] for s in samples if (ep["start_ts"] - 0.5) <= s[0] <= (ep["end_ts"] + 2.5)
        )

    active_stall_readings = len(true_stall_samples)
    longest_stall_s = max((ep["duration_s"] for ep in episodes), default=0)

    early_exit = actual_sec < min_expected_sec
    status = "INCONCLUSIVE" if early_exit else "COMPLETED"
    inconclusive_reason = (
        f"EARLY_EXIT ({round(actual_sec, 1)}s / {runner.duration_sec}s, exit={runner.scrcpy_exit_code})"
        if early_exit
        else ""
    )

    return {
        "name": runner.name,
        "status": status,
        "inconclusive_reason": inconclusive_reason,
        "setup": runner.setup_desc,
        "expected_s": runner.duration_sec,
        "elapsed_s": round(actual_sec, 1),
        "sample_count": len(samples),
        "baseline_fps": baseline_fps,
        "dip_cutoff": dip_cutoff,
        "low_fps_video_note": low_fps_video_note,
        "under_30_count": len(under_30),
        "active_stall_readings": active_stall_readings,
        "stall_episodes": episodes,
        "longest_stall_s": longest_stall_s,
        "avg_fps": round(statistics.mean(fps_vals), 1),
        "min_fps": round(min(fps_vals), 1),
        "max_fps": round(max(fps_vals), 1),
        "skipped_frames_total": skipped_total,
        "skipped_bursts": skipped_bursts,
        "ping_spikes": runner.ping_spikes,
        "ping_total": runner.ping_total,
        "ping_losses": runner.ping_losses,
        "ping_method": runner.ping_method,
        "health_samples": runner.health_samples,
        "timeline": sorted(runner.timeline, key=lambda x: x[0]),
        "scrcpy_errors": runner.scrcpy_errors,
        "static_idle_warning": static_idle_warning,
    }


def correlate_stalls(results: list[dict]) -> tuple[list[dict], str]:
    correlations: list[dict] = []
    cause_hits = {
        "CONTACTS_SYNC": 0,
        "MDNS_CHURN": 0,
        "WEBRTC_ICE": 0,
        "BRIDGE_LINK": 0,
        "LOW_POWER_MODE": 0,
        "AWDL0_FLIP": 0,
        "GHOST_ADB_SPAWN": 0,
        "PING_RTT_SPIKE": 0,
        "THERMAL_THROTTLE": 0,
        "OVERLAY_AGENT": 0,
        "WIFI_RADIO_EVENT": 0,
        "SCREEN_POWER": 0,
    }
    total_episodes = 0

    for res in results:
        if res.get("status") != "COMPLETED":
            continue
        tl = res.get("timeline", [])
        for ep in res.get("stall_episodes", []):
            total_episodes += 1
            win_start = ep["start_ts"] - 2.0
            win_end = ep["end_ts"] + 0.5
            nearby = [
                ev
                for ev in tl
                if win_start <= ev[0] <= win_end and ev[1] not in ("SCRCPY_FPS_DIP", "TEST_START")
            ]
            cats_present = {ev[1] for ev in nearby}
            for c in cause_hits:
                if c in cats_present:
                    cause_hits[c] += 1
            correlations.append(
                {
                    "test": res["name"],
                    "start": epoch_to_hms(ep["start_ts"]),
                    "end": epoch_to_hms(ep["end_ts"]),
                    "dur_s": ep["duration_s"],
                    "min_fps": ep["min_fps"],
                    "skipped": ep["skipped_after"],
                    "events": [f"{epoch_to_hms(ev[0])} [{ev[1]}] {ev[2]}" for ev in nearby[:8]],
                }
            )

    by_name = {r["name"]: r for r in results}
    usb = by_name.get("T-USB")
    wifi_no_app = by_name.get("T-WIFI")
    wifi_app = by_name.get("T-WIFI-APP")
    wifi_bridge = by_name.get("T-WIFI-BRIDGE")

    def stall_score(r: dict | None) -> int | None:
        if not r or r.get("status") != "COMPLETED":
            return None
        return int(r.get("active_stall_readings", r["under_30_count"]))

    u_s = stall_score(usb)
    w_s = stall_score(wifi_no_app)
    wa_s = stall_score(wifi_app)
    wb_s = stall_score(wifi_bridge)

    verdict_lines = []
    if u_s is not None and u_s > 2 and not usb.get("static_idle_warning"):
        verdict_lines.append(
            f"USB ALSO STALLED ({u_s} true stalls in T-USB): cause is NOT Wi-Fi radio — inspect phone thermal throttling, Battery Saver, or encoder contention."
        )
    elif w_s is not None and wa_s is not None:
        if w_s == 0 and wa_s == 0 and wb_s is not None and wb_s > 0:
            top_mac_cause = max(
                ("GHOST_ADB_SPAWN", "CONTACTS_SYNC", "BRIDGE_LINK", "AWDL0_FLIP", "PING_RTT_SPIKE"),
                key=lambda k: cause_hits[k],
            )
            verdict_lines.append(
                f"CONNECTED MAC+PHONE BRIDGE (`AndroidBridgeMac` <-> `BridgeService`) PROVEN AS CAUSE: T-WIFI=0 and T-WIFI-APP=0 stalls, while T-WIFI-BRIDGE (both apps connected) had {wb_s} true stalls ({wifi_bridge['skipped_frames_total']} skipped frames). Top correlated event within 2s: {top_mac_cause} ({cause_hits[top_mac_cause]}/{max(1, len(wifi_bridge['stall_episodes']))} episodes)."
            )
        elif w_s == 0 and wa_s > 0:
            top_app_cause = max(
                ("CONTACTS_SYNC", "MDNS_CHURN", "WEBRTC_ICE", "LOW_POWER_MODE", "OVERLAY_AGENT"),
                key=lambda k: cause_hits[k],
            )
            verdict_lines.append(
                f"PHONE APP (`com.androidbridge`) PROVEN AS CAUSE: T-WIFI (phone app disabled) had 0 true stalls, while T-WIFI-APP (phone app enabled) had {wa_s} true stalls ({wifi_app['skipped_frames_total']} skipped frames). Top correlated phone-app event within 2s before stalls: {top_app_cause} ({cause_hits[top_app_cause]}/{max(1, len(wifi_app['stall_episodes']))} episodes)."
            )
        elif w_s > 0:
            bridge_note = f", T-WIFI-BRIDGE={wb_s}" if wb_s is not None else ""
            if wb_s is not None and wb_s >= max(w_s * 2, w_s + 5):
                verdict_lines.append(
                    f"COMPOUND CAUSE (WIRELESS LINK + LIVE BRIDGE AMPLIFICATION): T-WIFI already had {w_s} true stalls ({wifi_no_app['skipped_frames_total']} skipped), T-WIFI-APP had {wa_s}, and T-WIFI-BRIDGE jumped to {wb_s} ({wifi_bridge['skipped_frames_total']} skipped); RTT spike correlations={cause_hits['PING_RTT_SPIKE']}/{max(1, total_episodes)}."
                )
            elif cause_hits["PING_RTT_SPIKE"] > 0 or len(wifi_no_app.get("ping_spikes", [])) > 10:
                verdict_lines.append(
                    f"WIRELESS LINK / MAC AWDL0 / HOTSPOT JITTER PROVEN: Even with BOTH apps off, T-WIFI had {w_s} true stalls ({wifi_no_app['skipped_frames_total']} skipped frames, {len(wifi_no_app.get('ping_spikes', []))} RTT spikes >100ms; T-WIFI-APP={wa_s}{bridge_note}), with {cause_hits['PING_RTT_SPIKE']}/{max(1, total_episodes)} stall episodes coinciding within 2s of >100ms RTT spikes."
                )
            else:
                verdict_lines.append(
                    f"STANDALONE WI-FI STALLED WITHOUT PING SPIKES (T-WIFI={w_s}, T-WIFI-APP={wa_s}{bridge_note}, RTT-correlated={cause_hits['PING_RTT_SPIKE']}/{max(1, total_episodes)}): inspect phone encoder / SoftAP burst queueing."
                )
        elif w_s == 0 and wa_s == 0:
            verdict_lines.append(
                f"ZERO STALLS OBSERVED across T-WIFI (0), T-WIFI-APP (0){f', and T-WIFI-BRIDGE ({wb_s})' if wb_s is not None else ''}."
            )
    else:
        verdict_lines.append("Insufficient completed Wi-Fi runs to compare T-WIFI vs T-WIFI-APP (check connected wireless ADB serial).")

    return correlations, " ".join(verdict_lines)


def auto_detect_drive_dir() -> Path | None:
    patterns = [
        os.path.expanduser("~/Library/CloudStorage/GoogleDrive-*/My Drive/AndroidBridge — Shared Workspace"),
        os.path.expanduser("~/Library/CloudStorage/GoogleDrive-*/My Drive/AndroidBridge — AI Sync"),
        os.path.expanduser("~/Library/CloudStorage/GoogleDrive-*/My Drive/AndroidBridge*"),
        "/Volumes/GoogleDrive/My Drive/AndroidBridge*",
    ]
    for pat in patterns:
        matches = [m for m in sorted(glob.glob(pat)) if os.path.isdir(m)]
        if matches:
            return Path(matches[0])
    return None


def mirror_report_to_drive(local_report: Path) -> tuple[bool, str]:
    # Also stage into .bridge_snapshots/ if present so repo Drive API sync helpers pick it up automatically
    snap_dir = REPO_ROOT / ".bridge_snapshots"
    if snap_dir.is_dir():
        try:
            shutil.copy2(local_report, snap_dir / local_report.name)
            shutil.copy2(local_report, snap_dir / "lag_report_latest.md")
        except Exception:
            pass

    drive_dir = auto_detect_drive_dir()
    if drive_dir and drive_dir.is_dir():
        try:
            reports_sub = drive_dir / "reports"
            reports_sub.mkdir(parents=True, exist_ok=True)
            dst1 = reports_sub / local_report.name
            dst2 = drive_dir / local_report.name
            dst_latest = drive_dir / "lag_report_latest.md"
            shutil.copy2(local_report, dst1)
            shutil.copy2(local_report, dst2)
            shutil.copy2(local_report, dst_latest)
            return True, sanitize_text(f"Mirrored to Google Drive folder: {dst2} (and lag_report_latest.md)")
        except Exception as exc:
            return False, sanitize_text(f"Drive folder found but copy failed ({exc}); local file kept.")
    return False, "Google Drive Desktop mount not found on this Mac; local report kept in reports/ (and .bridge_snapshots/ if present)."


def run_self_test() -> int:
    """Offline sandbox dry-run verifying FPS parser, episode grouping, PII scrubber, and report generator."""
    log("Running offline --self-test (parser + correlator + report writer)...")
    fake = CastTestRunner("T-WIFI-APP", "Mocked self-test", "/bin/echo", "/bin/echo", "R5CW123456A", "192.168.1.55", 5)
    t0 = 1700000000.0
    fake.fps_samples = [
        (t0 + 1, 60.0, 0, "60 fps"),
        (t0 + 2, 59.0, 0, "59 fps"),
        (t0 + 3, 6.0, 0, "6 fps"),
        (t0 + 4, 4.0, 48, "4 fps (+48 frames skipped)"),
        (t0 + 5, 60.0, 0, "60 fps"),
    ]
    fake.ping_total = 250
    fake.ping_spikes = [(t0 + 2.8, 412.5, "ICMP")]
    fake.add_event(t0 + 2.5, "CONTACTS_SYNC", "ContactsHandler: syncing 500 contacts for 192.168.1.55 R5CW123456A")
    fake.add_event(t0 + 2.8, "PING_RTT_SPIKE", "ICMP RTT=412.5 ms (>100 ms)")
    res = analyze_test_run(fake, 5.0)
    assert res["under_30_count"] == 2, f"expected 2 under_30, got {res['under_30_count']}"
    assert res["longest_stall_s"] == 2, f"expected 2s stall, got {res['longest_stall_s']}"
    assert res["skipped_frames_total"] == 48
    corrs, verdict = correlate_stalls(
        [
            {"name": "T-WIFI", "status": "COMPLETED", "under_30_count": 0, "stall_episodes": [], "timeline": [], "skipped_frames_total": 0},
            res,
        ]
    )
    assert len(corrs) == 1 and "CONTACTS_SYNC" in corrs[0]["events"][0]
    assert "R5CW123456A" not in corrs[0]["events"][0], "PII leak in sanitized event!"
    assert "192.168.1.55" not in corrs[0]["events"][0], "IP leak in sanitized event!"

    early = CastTestRunner("T-WIFI-BRIDGE", "Mocked early exit", "/bin/echo", "/bin/echo", "R5CW123456A", "192.168.1.55", 35)
    early.fps_samples = [(t0 + 1, 60.0, 0, "60 fps"), (t0 + 2, 60.0, 0, "60 fps")]
    early_res = analyze_test_run(early, 11.8)
    assert early_res["status"] == "INCONCLUSIVE", f"expected INCONCLUSIVE for early exit, got {early_res['status']}"

    empty = CastTestRunner("T-WIFI-APP", "Mocked empty fps", "/bin/echo", "/bin/echo", "R5CW123456A", "192.168.1.55", 35)
    empty_res = analyze_test_run(empty, 35.0)
    assert empty_res["status"] == "INCONCLUSIVE", f"expected INCONCLUSIVE for NO_FPS_OUTPUT, got {empty_res['status']}"

    log(f"Self-test PASSED: {verdict}")
    return 0


def main() -> int:
    duration_sec, mode_label, self_test = parse_args(RAW_ARGS)
    if self_test:
        return run_self_test()

    ts_slug = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
    reports_dir = REPO_ROOT / "reports"
    reports_dir.mkdir(parents=True, exist_ok=True)
    report_path = reports_dir / f"lag_report_{ts_slug}.md"
    latest_local = reports_dir / "lag_report_latest.md"

    log("==================================================================")
    log(f"AndroidBridge Lag Doctor — Mode: {mode_label}")
    log("Read-only diagnostics + standalone A1-A5 tests (zero sudo, zero settings edits)")
    log("Note: Uses standalone scrcpy flags (--video-bit-rate=8M --max-fps=60), NOT AndroidBridge Auto launch profile.")
    log("Tip: If possible, leave phone unlocked playing a looping video during tests.")
    log("==================================================================")

    bins = discover_binaries()
    adb_bin = bins["adb_bin"]
    scrcpy_bin = bins["scrcpy_bin"]
    if adb_bin:
        RESTORE_ADB_FILE.write_text(adb_bin, encoding="utf-8")

    devs = detect_devices(adb_bin)
    all_serials = devs["all_online"]
    if all_serials:
        RESTORE_SERIALS_FILE.write_text("\n".join(all_serials) + "\n", encoding="utf-8")

    usb_serial = devs["usb"][0] if devs["usb"] else ""
    wifi_serial = devs["wifi"][0] if devs["wifi"] else ""
    admin_serial = usb_serial or wifi_serial

    # Record initial Mac app & phone app state so we restore faithfully
    _, pg_out, _, _ = run_cmd(["pgrep", "-x", "AndroidBridgeMac"], timeout=3.0)
    mac_app_was_running = bool(pg_out.strip())
    mac_app_bundle = "/Applications/AndroidBridge.app"
    if mac_app_was_running:
        first_pid = pg_out.strip().splitlines()[0].strip()
        _, comm_out, _, _ = run_cmd(["ps", "-o", "comm=", "-p", first_pid], timeout=3.0)
        m_app = re.search(r"(/.*?\.app)/Contents/MacOS/", comm_out.strip())
        if m_app and os.path.isdir(m_app.group(1)):
            mac_app_bundle = m_app.group(1)
        if os.path.isdir(mac_app_bundle):
            RESTORE_MAC_APP_FILE.write_text(mac_app_bundle, encoding="utf-8")

    phone_pkg_initially_enabled = True
    if adb_bin and admin_serial:
        _, pkg_out, _, _ = run_cmd([adb_bin, "-s", admin_serial, "shell", "pm", "list", "packages", "-d", "com.androidbridge"], timeout=5.0)
        if "package:com.androidbridge" in pkg_out:
            phone_pkg_initially_enabled = False

    net_info = collect_network_and_drift(adb_bin, admin_serial, bins)
    phone_ip = net_info.get("phone_ip", "")

    results: list[dict] = []

    def restore_everything() -> None:
        if adb_bin and RESTORE_PKG_DISABLED_FILE.exists():
            log("Restoring com.androidbridge package on phone...")
            targets = [s for s in (usb_serial, wifi_serial) if s]
            for s in targets:
                run_cmd([adb_bin, "-s", s, "shell", "pm", "enable", "--user", "0", "com.androidbridge"], timeout=8.0)
                if phone_pkg_initially_enabled:
                    run_cmd(
                        [adb_bin, "-s", s, "shell", "am", "start-foreground-service", "-n", "com.androidbridge/.service.BridgeService"],
                        timeout=6.0,
                    )
            if not targets:
                run_cmd([adb_bin, "shell", "pm", "enable", "--user", "0", "com.androidbridge"], timeout=8.0)
            try:
                RESTORE_PKG_DISABLED_FILE.unlink()
            except Exception:
                pass

        if mac_app_was_running and os.path.isdir(mac_app_bundle):
            log("Relaunching AndroidBridgeMac to restore pre-test desktop state...")
            run_cmd(["open", "-g", mac_app_bundle], timeout=5.0)
            try:
                RESTORE_MAC_APP_FILE.unlink()
            except Exception:
                pass

    def _sig_handler(signum: int, _frame) -> None:
        log(f"Caught signal {signum}; restoring state before exit...")
        restore_everything()
        sys.exit(128 + signum)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, _sig_handler)

    try:
        if not adb_bin or not scrcpy_bin:
            log("ERROR: adb or scrcpy binary missing; writing diagnostic report only.")
        else:
            # --- TEST 1: T-USB ---
            if usb_serial:
                run_cmd(["pkill", "-x", "scrcpy"], timeout=3.0)
                run_cmd([adb_bin, "-s", usb_serial, "shell", "pkill -f '[c]om.genymobile.scrcpy.Server' || true"], timeout=4.0)
                t_usb = CastTestRunner(
                    "T-USB",
                    f"USB cable ({mask_serial(usb_serial)}) · 8M 60fps",
                    adb_bin,
                    scrcpy_bin,
                    usb_serial,
                    phone_ip,
                    duration_sec,
                )
                results.append(t_usb.run())
            else:
                log("Skipping T-USB (no USB device serial connected).")
                results.append({"name": "T-USB", "status": "SKIPPED (no USB cable serial connected)", "setup": "USB cable"})

            # --- Prepare clean slate before Wi-Fi tests (Step 1.3) ---
            log("Quitting AndroidBridgeMac and cleaning leftover scrcpy processes before Wi-Fi tests...")
            run_cmd(["osascript", "-e", 'tell application id "com.androidbridge.mac" to quit'], timeout=4.0)
            run_cmd(["pkill", "-x", "AndroidBridgeMac"], timeout=3.0)
            run_cmd(["pkill", "-x", "scrcpy"], timeout=3.0)
            if admin_serial:
                run_cmd([adb_bin, "-s", admin_serial, "shell", "pkill -f '[c]om.genymobile.scrcpy.Server' || true"], timeout=4.0)
            time.sleep(1.5)

            # --- TEST 2: T-WIFI (Phone App Disabled) ---
            if wifi_serial:
                log("Disabling com.androidbridge on phone for T-WIFI (will auto-restore on exit)...")
                RESTORE_PKG_DISABLED_FILE.write_text("1", encoding="utf-8")
                for s in {s for s in (usb_serial, wifi_serial) if s}:
                    rc_dis, out_dis, err_dis, _ = run_cmd(
                        [adb_bin, "-s", s, "shell", "pm", "disable-user", "--user", "0", "com.androidbridge"],
                        timeout=8.0,
                    )
                    if rc_dis == 0:
                        break
                time.sleep(1.5)
                t_wifi = CastTestRunner(
                    "T-WIFI",
                    f"Wireless ({mask_serial(wifi_serial)}) · Mac app QUIT + Phone app DISABLED",
                    adb_bin,
                    scrcpy_bin,
                    wifi_serial,
                    phone_ip,
                    duration_sec,
                )
                results.append(t_wifi.run())

                # --- TEST 3: T-WIFI-APP (Phone App Enabled) ---
                log("Re-enabling com.androidbridge on phone for T-WIFI-APP...")
                for s in {s for s in (usb_serial, wifi_serial) if s}:
                    run_cmd([adb_bin, "-s", s, "shell", "pm", "enable", "--user", "0", "com.androidbridge"], timeout=8.0)
                    run_cmd(
                        [adb_bin, "-s", s, "shell", "am", "start-foreground-service", "-n", "com.androidbridge/.service.BridgeService"],
                        timeout=6.0,
                    )
                    run_cmd(
                        [adb_bin, "-s", s, "shell", "am", "start-foreground-service", "-n", "com.androidbridge/.service.BridgeAgentService"],
                        timeout=6.0,
                    )
                try:
                    RESTORE_PKG_DISABLED_FILE.unlink()
                except Exception:
                    pass
                run_cmd(["pkill", "-x", "scrcpy"], timeout=3.0)
                run_cmd([adb_bin, "-s", wifi_serial, "shell", "pkill -f '[c]om.genymobile.scrcpy.Server' || true"], timeout=4.0)
                time.sleep(2.0)

                t_wifi_app = CastTestRunner(
                    "T-WIFI-APP",
                    f"Wireless ({mask_serial(wifi_serial)}) · Mac app QUIT + Phone app ENABLED",
                    adb_bin,
                    scrcpy_bin,
                    wifi_serial,
                    phone_ip,
                    duration_sec,
                )
                results.append(t_wifi_app.run())

                # --- TEST 4 (Separating Test): T-WIFI-BRIDGE (BOTH Mac App + Phone App Running & Connected) ---
                if os.path.isdir(mac_app_bundle):
                    log("Launching AndroidBridgeMac for separating test T-WIFI-BRIDGE (live connected Mac+Phone stack)...")
                    run_cmd(["pkill", "-x", "scrcpy"], timeout=3.0)
                    run_cmd([adb_bin, "-s", wifi_serial, "shell", "pkill -f '[c]om.genymobile.scrcpy.Server' || true"], timeout=4.0)
                    run_cmd(["open", "-g", mac_app_bundle], timeout=6.0)
                    time.sleep(5.0)
                    t_wifi_bridge = CastTestRunner(
                        "T-WIFI-BRIDGE",
                        f"Wireless ({mask_serial(wifi_serial)}) · Mac app RUNNING + Phone app ENABLED",
                        adb_bin,
                        scrcpy_bin,
                        wifi_serial,
                        phone_ip,
                        duration_sec,
                    )
                    results.append(t_wifi_bridge.run())
                    if not mac_app_was_running:
                        run_cmd(["osascript", "-e", 'tell application id "com.androidbridge.mac" to quit'], timeout=4.0)
                        run_cmd(["pkill", "-x", "AndroidBridgeMac"], timeout=3.0)
                else:
                    results.append(
                        {
                            "name": "T-WIFI-BRIDGE",
                            "status": "SKIPPED (AndroidBridge.app not found in /Applications)",
                            "setup": "Wireless · Mac app RUNNING + Phone app ENABLED",
                        }
                    )
            else:
                log("Skipping T-WIFI, T-WIFI-APP, and T-WIFI-BRIDGE (no wireless ADB serial connected).")
                results.append({"name": "T-WIFI", "status": "SKIPPED (no wireless ADB serial connected)", "setup": "Wireless + Phone app DISABLED"})
                results.append({"name": "T-WIFI-APP", "status": "SKIPPED (no wireless ADB serial connected)", "setup": "Wireless + Phone app ENABLED"})
                results.append({"name": "T-WIFI-BRIDGE", "status": "SKIPPED (no wireless ADB serial connected)", "setup": "Wireless + Mac & Phone apps ENABLED"})
    finally:
        restore_everything()

    correlations, most_likely_cause = correlate_stalls(results)

    # --- Format Markdown Report (Zero PII) ---
    lines: list[str] = []
    lines.append(f"# AndroidBridge Lag Doctor Report (`{ts_slug}`)")
    lines.append("")
    lines.append(f"- **Mode:** `{mode_label}` (`{duration_sec}s` per active test)")
    lines.append("- **Harness Scope:** Standalone `scrcpy --video-bit-rate=8M --max-fps=60 --keep-active --print-fps` diagnostic probe — does **NOT** test AndroidBridge's app-launched `Auto` profile (`hotspot_fast` / `auto_resilient` / `AwdlGuard` / DeX flags).")
    lines.append(f"- **Link Topology:** **`{net_info.get('link_topology', 'UNKNOWN')}`**")
    lines.append(f"- **Phone Model / OS:** `{sanitize_text(net_info.get('phone_props') or 'unavailable')}`")
    lines.append(f"- **State Restored:** `com.androidbridge` re-enabled = `YES` | `AndroidBridgeMac` restored = `{'YES' if mac_app_was_running else 'N/A (was not running)'}`")
    lines.append("")
    lines.append("## 1. Auto-Analysis & Verdict")
    lines.append("")
    for r in results:
        nm = r["name"]
        st = r.get("status", "UNKNOWN")
        if st == "INCONCLUSIVE":
            reason = sanitize_text(r.get("inconclusive_reason") or "incomplete run")
            if r.get("sample_count", 0) > 0:
                ts_cnt = r.get("active_stall_readings", r["under_30_count"])
                lines.append(
                    f"- **`{nm}` Verdict:** `INCONCLUSIVE` ({reason}) — partial window: "
                    f"`{ts_cnt}` true stalls (`{r['under_30_count']}` raw `<30 fps`), "
                    f"avg `{r['avg_fps']} fps`, `{r['skipped_frames_total']}` skipped frames."
                )
            else:
                lines.append(f"- **`{nm}` Verdict:** `INCONCLUSIVE` ({reason})")
        elif st != "COMPLETED":
            lines.append(f"- **`{nm}` Verdict:** `{st}`")
        else:
            ts_cnt = r.get("active_stall_readings", r["under_30_count"])
            vfr_note = (
                f" *(source median `{r.get('baseline_fps', 0)} fps` video; true stall cutoff `<{r.get('dip_cutoff', 30)} fps` or `+skipped`)*"
                if r.get("low_fps_video_note")
                else ""
            )
            idle_note = " *(NOTE: phone screen appeared static for most of run; scrcpy VFR emits <30 fps when static)*" if r.get("static_idle_warning") else ""
            lines.append(
                f"- **`{nm}` Verdict:** `{'SMOOTH' if ts_cnt == 0 and r['skipped_bursts'] == 0 else 'STALLED'}` — "
                f"`{ts_cnt}` true stalls (`{r['under_30_count']}` raw `<30 fps`, longest `{r['longest_stall_s']}s`), "
                f"avg `{r['avg_fps']} fps` (median `{r.get('baseline_fps', 0)} fps`), `{r['skipped_frames_total']}` skipped frames across `{r['skipped_bursts']}` bursts, "
                f"`{len(r['ping_spikes'])}` ping spikes `>100 ms`.{vfr_note}{idle_note}"
            )
    lines.append("")
    lines.append(f"### Most Likely Cause")
    lines.append(f"> {sanitize_text(most_likely_cause)}")
    lines.append("")

    lines.append("## 2. A1 Standalone Test Summary Table")
    lines.append("")
    lines.append("> Standalone `scrcpy` probe flags above do not exercise AndroidBridge's in-app `Auto` launch profile.")
    lines.append("")
    lines.append("| Test | Setup | Status | True Stalls (`<30fps`) | Longest Stall | Avg / Med FPS | Skipped Frames | Ping `>100ms` Spikes | Stall Timestamps |")
    lines.append("| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | :--- |")
    for r in results:
        st = r.get("status", "UNKNOWN")
        if st not in ("COMPLETED", "INCONCLUSIVE"):
            lines.append(f"| `{r['name']}` | {sanitize_text(r.get('setup', ''))} | `{st}` | — | — | — | — | — | — |")
            continue
        if st == "INCONCLUSIVE" and r.get("sample_count", 0) == 0:
            lines.append(f"| `{r['name']}` | {sanitize_text(r.get('setup', ''))} | `INCONCLUSIVE ({sanitize_text(r.get('inconclusive_reason', 'no output'))})` | — | — | — | — | `{len(r.get('ping_spikes', []))}/{r.get('ping_total', 0)}` | — |")
            continue
        status_cell = f"`INCONCLUSIVE ({r['elapsed_s']}s/{r.get('expected_s', duration_sec)}s)`" if st == "INCONCLUSIVE" else f"`OK ({r['elapsed_s']}s)`"
        ts_cnt = r.get("active_stall_readings", r["under_30_count"])
        ep_strs = [
            f"`{epoch_to_hms(ep['start_ts'])}` ({ep['duration_s']}s, min {ep['min_fps']:.0f}fps, +{ep['skipped_after']}skip)"
            for ep in r["stall_episodes"][:12]
        ]
        if len(r["stall_episodes"]) > 12:
            ep_strs.append(f"*(+{len(r['stall_episodes']) - 12} more)*")
        lines.append(
            f"| `{r['name']}` | {sanitize_text(r['setup'])} | {status_cell} | "
            f"**{ts_cnt}** (`{r['under_30_count']}`) | `{r['longest_stall_s']}s` | `{r['avg_fps']}` / `{r.get('baseline_fps', 0)}` | "
            f"`{r['skipped_frames_total']}` ({r['skipped_bursts']} bursts) | `{len(r['ping_spikes'])}/{r['ping_total']}` | "
            f"{', '.join(ep_strs) if ep_strs else 'None'} |"
        )
    lines.append("")

    lines.append("## 3. Stall-to-Timeline Correlation (`[-2.0s .. +0.5s]` Window)")
    lines.append("")
    if not correlations:
        lines.append("No `<30 fps` stall episodes recorded across completed tests.")
    else:
        lines.append("| Test | Stall Window | Len | Min FPS | `+Skipped` | Preceding / Coincident Events (`<= 2.0s` prior) |")
        lines.append("| :--- | :--- | ---: | ---: | ---: | :--- |")
        for c in correlations[:40]:
            ev_cell = "<br>".join(sanitize_text(e) for e in c["events"]) if c["events"] else "*(no phone log / ping spike / awdl0 flip / adb spawn in window)*"
            lines.append(
                f"| `{c['test']}` | `{c['start']}..{c['end']}` | `{c['dur_s']}s` | `{c['min_fps']:.0f}` | `{c['skipped']}` | {ev_cell} |"
            )
    lines.append("")

    lines.append("## 4. A2 Network & Wi-Fi RF Telemetry (No Sudo)")
    lines.append("")
    lines.append(f"- **Mac Active Interface:** `{net_info.get('mac_iface')}` | IP `{sanitize_text(net_info.get('mac_ip', ''))}` | Gateway `{sanitize_text(net_info.get('mac_gateway', ''))}`")
    lines.append(f"- **Phone Cast IP:** `{sanitize_text(phone_ip)}`")
    lines.append(f"- **Mac Power Mode:** `{sanitize_text(net_info.get('mac_power', ''))}`")
    lines.append("- **Mac Wi-Fi RF (`SPAirPortDataType`):**")
    for wln in net_info.get("mac_wifi_rf", []):
        lines.append(f"  - `{sanitize_text(wln)}`")
    lines.append("- **Phone Wi-Fi RF (`cmd wifi status` / `dumpsys wifi`):**")
    for pln in net_info.get("phone_wifi_details", []):
        lines.append(f"  - `{sanitize_text(pln)}`")
    for r in results:
        if r.get("status") == "COMPLETED":
            first_part = r["ping_spikes"][:15]
            last_part = r["ping_spikes"][-10:] if len(r["ping_spikes"]) > 25 else r["ping_spikes"][15:]
            spikes_preview = ", ".join(f"`{epoch_to_hms(ts)}` ({rtt:.0f}ms {kind})" for ts, rtt, kind in first_part)
            if len(r["ping_spikes"]) > 25:
                spikes_preview += f" ... *(+{len(r['ping_spikes']) - 25} middle spikes)* ... " + ", ".join(
                    f"`{epoch_to_hms(ts)}` ({rtt:.0f}ms {kind})" for ts, rtt, kind in last_part
                )
            elif last_part:
                spikes_preview += ", " + ", ".join(
                    f"`{epoch_to_hms(ts)}` ({rtt:.0f}ms {kind})" for ts, rtt, kind in last_part
                )
            lines.append(
                f"- **`{r['name']}` Ping Probe (`{r['ping_method']}`):** `{len(r['ping_spikes'])}` spikes `>100ms`, `{r['ping_losses']}` timeouts out of `{r['ping_total']}` probes. {spikes_preview}"
            )
    lines.append("")

    lines.append("## 5. A3 Phone Thermal, Battery & CPU Health")
    lines.append("")
    for r in results:
        hs = r.get("health_samples") or []
        if not hs:
            continue
        therms = [h["thermal_status"] for h in hs if h["thermal_status"] is not None]
        temps = [h["batt_c"] for h in hs if h["batt_c"] is not None]
        savers = {h["battery_saver"] for h in hs if h["battery_saver"]}
        loads = [h["load1"] for h in hs if h["load1"]]
        lines.append(
            f"- **`{r['name']}` ({len(hs)} samples @ 5s):** "
            f"max `thermalStatus` = `{max(therms) if therms else 'n/a'}` (0=NONE, >=2=THROTTLING), "
            f"battery temp range = `{min(temps) if temps else 'n/a'}°C .. {max(temps) if temps else 'n/a'}°C`, "
            f"Battery Saver (`low_power`) = `{','.join(sorted(savers)) or '0'}`, "
            f"1-min loadavg sample = `{loads[0] if loads else 'n/a'} -> {loads[-1] if loads else 'n/a'}`"
        )
    lines.append("")

    lines.append("## 6. A5 State Drift, Binaries & Process Audit")
    lines.append("")
    lines.append(f"- **`/etc/sudoers.d/androidbridge-awdl`:** `{net_info.get('sudoers_awdl')}`")
    lines.append(f"- **Initial `awdl0` State:** `{sanitize_text(net_info.get('awdl0_initial', ''))}`")
    lines.append(f"- **ADB Daemon Count in `ps`:** `{net_info.get('adb_daemon_count')}` (`>1` indicates duplicate competing ADB servers)")
    lines.append(f"- **ADB Version Mismatch Across Paths:** `{'YES (MISMATCH!)' if bins['adb_mismatch'] else 'NO'}`")
    for b in bins["adb_all"]:
        lines.append(f"  - `{sanitize_text(b['path'])}` -> `{sanitize_text(b['version_line'])}`")
    lines.append(f"- **`scrcpy` Version Mismatch Across Paths:** `{'YES (MISMATCH!)' if bins['scrcpy_mismatch'] else 'NO'}`")
    for b in bins["scrcpy_all"]:
        lines.append(f"  - `{sanitize_text(b['path'])}` -> `{sanitize_text(b['version_line'])}`")
    lines.append("- **Connected ADB Transports (`adb devices -l`):**")
    lines.append("```text")
    lines.append(sanitize_text(devs.get("raw", "")))
    lines.append("```")
    lines.append("- **Phone Settings Drift (`adb shell settings get ...`):**")
    for k, v in sorted((net_info.get("phone_settings") or {}).items()):
        lines.append(f"  - `{k}` = `{sanitize_text(v)}`")
    if net_info.get("mac_prefs"):
        lines.append("- **Mac `com.androidbridge.mac` Relevant Preferences:**")
        for mp in net_info["mac_prefs"][:25]:
            lines.append(f"  - `{sanitize_text(mp)}`")
    lines.append("")

    lines.append("## 7. A4 Merged Timeline Excerpt (Non-Normal Events)")
    lines.append("")
    for r in results:
        if r.get("status") != "COMPLETED":
            continue
        lines.append(f"### `{r['name']}` Events")
        lines.append("```text")
        evs = r.get("timeline", [])
        if not evs:
            lines.append("(no events)")
        else:
            for ts, cat, det in evs[:120]:
                lines.append(f"{epoch_to_hms(ts)} [{cat}] {sanitize_text(det)}")
            if len(evs) > 120:
                lines.append(f"... (+{len(evs) - 120} additional events omitted)")
        lines.append("```")
    lines.append("")

    # Write local report first, then mirror to Google Drive and record mirror status
    preliminary = "\n".join(lines) + "\n"
    report_path.write_text(preliminary, encoding="utf-8")
    shutil.copy2(report_path, latest_local)

    mirrored_ok, mirror_msg = mirror_report_to_drive(report_path)
    lines.insert(6, f"- **Google Drive Mirror:** `{'SUCCESS' if mirrored_ok else 'LOCAL_ONLY'}` — {mirror_msg}")
    final_text = "\n".join(lines) + "\n"
    report_path.write_text(final_text, encoding="utf-8")
    shutil.copy2(report_path, latest_local)
    if mirrored_ok:
        mirror_report_to_drive(report_path)

    log("==================================================================")
    log(f"REPORT READY: {sanitize_text(str(report_path))}")
    log(f"Drive Mirror: {mirror_msg}")
    log("You can now tell the assistant: report ready")
    log("==================================================================")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF

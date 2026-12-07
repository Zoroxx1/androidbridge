#!/bin/bash
# AndroidBridge - Step 2A/2B Link Matrix Harness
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

STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ab_link_matrix.XXXXXX")"
PRIOR_FLAG="__UNSET__"
if defaults read com.androidbridge.mac flag_link_keepalive >/dev/null 2>&1; then
  PRIOR_FLAG="$(defaults read com.androidbridge.mac flag_link_keepalive 2>/dev/null || echo "__UNSET__")"
fi

bash_cleanup() {
  local rc=$?
  if [ "$PRIOR_FLAG" = "__UNSET__" ]; then
    defaults delete com.androidbridge.mac flag_link_keepalive >/dev/null 2>&1 || true
  elif [ "$PRIOR_FLAG" = "1" ] || [ "$PRIOR_FLAG" = "true" ]; then
    defaults write com.androidbridge.mac flag_link_keepalive -bool true >/dev/null 2>&1 || true
  else
    defaults write com.androidbridge.mac flag_link_keepalive -bool false >/dev/null 2>&1 || true
  fi
  rm -rf "$STATE_DIR" >/dev/null 2>&1 || true
  return "$rc"
}
trap bash_cleanup EXIT INT TERM HUP

PYTHON_BIN=""
for py in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3 "$(command -v python3 2>/dev/null || true)"; do
  if [ -n "$py" ] && [ -x "$py" ]; then
    PYTHON_BIN="$py"
    break
  fi
done
if [ -z "$PYTHON_BIN" ]; then
  echo "[link_matrix] ERROR: python3 not found." >&2
  exit 1
fi

"$PYTHON_BIN" - "$REPO_ROOT" "$STATE_DIR" "$@" <<'PYEOF'
from __future__ import annotations
import datetime as dt
import hashlib
import os
import pty
import re
import select
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

REPO_ROOT = Path(sys.argv[1]).resolve()
STATE_DIR = Path(sys.argv[2]).resolve()
RAW_ARGS = sys.argv[3:]

HOME_STR = os.path.expanduser("~")
SERIAL_MASK_MAP: dict[str, str] = {}

ARM_SPECS = {
    "A": {
        "flags": ["--video-source=display", "--audio-source=output"],
        "desc": "display+output (REMOTE_SUBMIX)",
    },
    "B": {
        "flags": ["--video-source=display", "--no-audio"],
        "desc": "display+no-audio (negative control)",
    },
    "C": {
        "flags": ["--video-source=display", "--audio-source=mic"],
        "desc": "display+mic (MIC capture, camera absent)",
    },
    "D": {
        "flags": ["--video-source=camera", "--no-audio"],
        "desc": "camera+no-audio (camera alone)",
    },
    "E": {
        "flags": ["--video-source=camera", "--audio-source=mic"],
        "desc": "camera+mic",
    },
    "F": {
        "flags": ["--video-source=display", "--audio-source=output"],
        "desc": "display+output + app Webcam lowest preset",
    },
    "G": {
        "flags": ["--video-source=display", "--audio-source=playback", "--video-bit-rate=8M"],
        "desc": "display+playback (AudioPlaybackCapture without REMOTE_SUBMIX sink)",
    },
    "L": {
        "flags": ["--video-source=display", "--audio-source=output", "--video-bit-rate=8M"],
        "muted": True,
        "desc": "A' + muted Chrome A/V (D1: capture client present, DSP idle)",
    },
    "I": {
        "flags": ["--video-source=display", "--audio-source=output", "--video-bit-rate=8M", "--keep-active"],
        "desc": "A' + --keep-active only (PowerManager.userActivity 4s)",
    },
    "H": {
        "flags": ["--video-source=display", "--audio-source=output", "--video-bit-rate=8M"],
        "keepalive_50hz": True,
        "desc": "A' + LinkKeepAlive 50Hz (20ms bidirectional on :8765)",
    },
    "J": {
        "flags": ["--video-source=display", "--audio-source=output", "-b", "4M", "-m", "1600", "--audio-buffer=35", "--audio-output-buffer=15"],
        "desc": "A' reshaped (-b 4M -m 1600 --audio-buffer=35 --audio-output-buffer=15)",
    },
    "M": {
        "flags": ["--video-source=display", "--audio-source=output", "-b", "4M", "-m", "1600", "--audio-buffer=35", "--audio-output-buffer=15", "--keep-active"],
        "keepalive_50hz": True,
        "desc": "A' + J + --keep-active + 50Hz keepalive (app-free live combo)",
    },
    "4A1": {
        "flags": ["--hwdec=videotoolbox", "--keep-active", "--no-audio", "-b", "4M", "-m", "1600", "--mouse-bind=----:++++"],
        "desc": "Step 4A-1: Wireless Mirror (--no-audio, no audio buffers)",
        "require_stimulus_fps": True,
    },
    "4A2": {
        "flags": ["--hwdec=videotoolbox", "--no-audio", "-b", "4M", "-m", "1600", "-S", "--mouse-bind=----:++++"],
        "desc": "Step 4A-2: Wireless Mirror -S (--no-audio, screen off)",
        "screen_off": True,
        "require_stimulus_fps": True,
    },
    "4A3": {
        "flags": ["--hwdec=videotoolbox", "--no-audio", "-b", "4M", "--new-display=1920x1080/160", "--no-vd-destroy-content", "-S", "--mouse-bind=----:++++"],
        "desc": "Step 4A-3: Wireless DeX (--no-audio, 1920x1080/160 -S)",
        "screen_off": True,
        "require_stimulus_fps": False,
    },
}


def mask_serial(serial: str) -> str:
    if not serial:
        return "<none>"
    if serial not in SERIAL_MASK_MAP:
        digest = hashlib.sha256(serial.encode("utf-8", errors="ignore")).hexdigest()[:6]
        if "._adb-tls-" in serial:
            SERIAL_MASK_MAP[serial] = f"<tls-serial-{digest}>"
        elif ":" in serial:
            SERIAL_MASK_MAP[serial] = f"<tcp-serial-{digest}>"
        else:
            SERIAL_MASK_MAP[serial] = f"<usb-serial-{digest}>"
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
    out = re.sub(r"\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b", "<MAC-REDACTED>", out)
    out = re.sub(r'(ssid\s*=\s*)"[^"]*"', r'\1"<SSID-REDACTED>"', out, flags=re.IGNORECASE)

    def _mask_ip(m: re.Match) -> str:
        ip = m.group(0)
        if ip.startswith("127.") or ip == "0.0.0.0":
            return ip
        parts = ip.split(".")
        return f"{parts[0]}.{parts[1]}.{parts[2]}.xxx"

    out = re.sub(r"\b(?:\d{1,3}\.){3}\d{1,3}\b(?::\d+)?", _mask_ip, out)
    return out


def run_cmd(argv: list[str], timeout: float = 8.0) -> tuple[int, str, str, bool]:
    try:
        proc = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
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
    except Exception as exc:
        return 1, "", str(exc), False


def parse_args(args: list[str]) -> dict:
    arm = "A"
    run_num = 1
    duration = 180
    self_test = False
    pin_ac = False
    cool_start = False
    abort_if_wifi = 60.0
    i = 0
    while i < len(args):
        a = args[i].strip()
        if a == "--self-test":
            self_test = True
        elif a == "--pin-ac":
            pin_ac = True
        elif a == "--cool-start":
            cool_start = True
        elif a == "--abort-if-wifi" and i + 1 < len(args):
            abort_if_wifi = float(args[i + 1])
            i += 1
        elif a == "--arm" and i + 1 < len(args):
            arm = args[i + 1].strip().upper()
            i += 1
        elif a == "--run" and i + 1 < len(args):
            run_num = max(1, int(args[i + 1]))
            i += 1
        elif a == "--duration" and i + 1 < len(args):
            duration = max(5, int(args[i + 1]))
            i += 1
        else:
            print(f"Unknown argument: {a}", file=sys.stderr)
            sys.exit(2)
        i += 1
    if arm not in ARM_SPECS:
        print(f"Invalid --arm {arm} (expected {', '.join(ARM_SPECS)})", file=sys.stderr)
        sys.exit(2)
    return {
        "arm": arm,
        "run_num": run_num,
        "duration": duration,
        "self_test": self_test,
        "pin_ac": pin_ac,
        "cool_start": cool_start,
        "abort_if_wifi": abort_if_wifi,
    }


def pct(sorted_vals: list[float], p: float) -> float:
    if not sorted_vals:
        return 0.0
    return sorted_vals[min(len(sorted_vals) - 1, int(len(sorted_vals) * p))]


def cluster_stall_episodes(stall_events: list[tuple[float, float, str]], gap_s: float = 1.5) -> list[dict]:
    if not stall_events:
        return []
    episodes: list[dict] = []
    cur = {
        "start": stall_events[0][0],
        "end": stall_events[0][0],
        "max_rtt": stall_events[0][1],
        "count": 1,
        "timeouts": 1 if "TIMEOUT" in stall_events[0][2] else 0,
    }
    for ts, rtt, kind in stall_events[1:]:
        if ts - cur["end"] <= gap_s:
            cur["end"] = ts
            cur["max_rtt"] = max(cur["max_rtt"], rtt)
            cur["count"] += 1
            if "TIMEOUT" in kind:
                cur["timeouts"] += 1
        else:
            episodes.append(cur)
            cur = {
                "start": ts,
                "end": ts,
                "max_rtt": rtt,
                "count": 1,
                "timeouts": 1 if "TIMEOUT" in kind else 0,
            }
    episodes.append(cur)
    return episodes


def parse_fps_line(line: str) -> tuple[float, int] | None:
    ansi_re = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
    s = ansi_re.sub("", line).strip()
    m = re.search(r"(?:INFO:\s*)?(\d+(?:\.\d+)?)\s*fps(?:\s*\(\+(\d+)\s*frames?\s*skipped\))?", s, re.I)
    if not m:
        return None
    return float(m.group(1)), int(m.group(2)) if m.group(2) else 0


def parse_netstat_w_line(line: str) -> tuple[int, int, int, int] | None:
    parts = line.split()
    if len(parts) < 7:
        return None
    try:
        in_pkts = int(parts[0])
        in_bytes = int(parts[2])
        out_pkts = int(parts[3])
        out_bytes = int(parts[5])
        return in_pkts, in_bytes, out_pkts, out_bytes
    except ValueError:
        return None


def parse_proc_net_dev_swlan(text: str) -> tuple[int, int, int, int] | None:
    for ln in text.splitlines():
        if re.match(r"^\s*(?:swlan0|ap0):", ln):
            body = ln.split(":", 1)[1].split()
            if len(body) >= 10:
                try:
                    rx_bytes, rx_pkts = int(body[0]), int(body[1])
                    tx_bytes, tx_pkts = int(body[8]), int(body[9])
                    return rx_bytes, rx_pkts, tx_bytes, tx_pkts
                except ValueError:
                    return None
    return None


def parse_thermal_snapshot(text: str) -> dict:
    # Parses combined dumpsys thermalservice + optional SDHMS SIOP line
    res = {"ap": None, "pa": None, "bat": None, "skin": None, "skin_status": None, "wifi": None, "therm_lines": []}
    for ln in text.splitlines():
        s = ln.strip()
        if "Temperature{" in s or "mStatus=" in s:
            res["therm_lines"].append(s)
        m_ap = re.search(r"Temperature\{mValue=([0-9.]+),\s*mType=0,\s*mName=AP,\s*mStatus=(\d+)\}", s)
        if m_ap:
            res["ap"] = float(m_ap.group(1))
        m_pa = re.search(r"Temperature\{mValue=([0-9.]+),\s*mType=5,\s*mName=PA,\s*mStatus=(\d+)\}", s)
        if m_pa:
            res["pa"] = float(m_pa.group(1))
        m_bat = re.search(r"Temperature\{mValue=([0-9.]+),\s*mType=2,\s*mName=BAT,\s*mStatus=(\d+)\}", s)
        if m_bat:
            res["bat"] = float(m_bat.group(1))
        m_skin = re.search(r"Temperature\{mValue=([0-9.]+),\s*mType=3,\s*mName=SKIN,\s*mStatus=(\d+)\}", s)
        if m_skin:
            res["skin"] = float(m_skin.group(1))
            res["skin_status"] = int(m_skin.group(2))
        mw = re.search(r"\bWIFI:(\d+)\b", s)
        if mw:
            res["wifi"] = int(mw.group(1)) / 10.0
        ma = re.search(r"\bAP:(\d+)\b", s)
        if ma and res["ap"] is None:
            res["ap"] = int(ma.group(1)) / 10.0
    return res


def parse_audio_flinger_states(text: str) -> dict:
    blocks = re.split(r"(?=(?:Output|Input) thread\s+0x)", text)
    out_standby_no = False
    out_active_tracks = 0
    in_present = False
    in_standby_no = False
    in_frames = 0
    in_active_tracks = 0
    in_blk_keep = ""
    sys_mic_tracks = 0
    sys_mic_frames = 0
    for blk in blocks:
        head = blk.lstrip().splitlines()[0] if blk.strip() else ""
        if head.startswith("Output thread"):
            if "MMAP_PLAYBACK" in head:
                if re.search(r"Standby:\s*no\b", blk, re.I):
                    out_standby_no = True
                    out_active_tracks += 1
            else:
                has_active_track = any(int(m.group(2)) > 0 for m in re.finditer(r"(\d+)\s+Tracks of which\s+(\d+)\s+are active", blk, re.I))
                if has_active_track:
                    out_standby_no = True
                for m in re.finditer(r"(\d+)\s+Tracks of which\s+(\d+)\s+are active", blk, re.I):
                    out_active_tracks += int(m.group(2))
        elif head.startswith("Input thread"):
            standby_no = bool(re.search(r"Standby:\s*no\b", blk, re.I))
            m_frames = re.search(r"Frames read:\s*(\d+)", blk, re.I)
            frames = int(m_frames.group(1)) if m_frames else 0
            m_tracks = re.search(r"(\d+)\s+Tracks of which\s+(\d+)\s+are active", blk, re.I)
            active_t = int(m_tracks.group(2)) if m_tracks else 0
            is_sys_bixby_mic = (
                "AUDIO_DEVICE_IN_BUILTIN_MIC" in blk
                and "REMOTE_SUBMIX" not in blk
                and bool(re.search(r"\d+/\s*1000\b", blk))
            )
            if is_sys_bixby_mic:
                sys_mic_tracks += active_t
                sys_mic_frames = max(sys_mic_frames, frames)
                continue
            in_present = True
            if standby_no:
                in_standby_no = True
            in_frames = max(in_frames, frames)
            in_active_tracks += active_t
            if not in_blk_keep or standby_no:
                in_blk_keep = blk.strip()[:1800]

    return {
        "out_standby": "no" if out_standby_no else "yes",
        "out_active_tracks": out_active_tracks,
        "in_present": in_present,
        "in_standby": ("no" if in_standby_no else "yes") if in_present else "none",
        "in_frames": in_frames,
        "in_active_tracks": in_active_tracks,
        "sys_mic_tracks": sys_mic_tracks,
        "sys_mic_frames": sys_mic_frames,
        "block": in_blk_keep or text.strip()[:1800],
    }


def parse_audio_flinger_active(text: str) -> dict:
    # Looks for active Input thread (Standby: no) with non-zero Frames read or active tracks
    st = parse_audio_flinger_states(text)
    valid = (st["in_standby"] == "no" and st["in_frames"] > 0 and st["in_active_tracks"] >= 1)
    return {
        "valid": valid,
        "frames": st["in_frames"],
        "active_tracks": st["in_active_tracks"],
        "block": st["block"],
    }


def parse_device_awake_unlocked(win_text: str, disp_pwr_text: str, require_display_on: bool = True) -> tuple[bool, str]:
    locked = (
        ("isKeyguardShowing=true" in win_text)
        or ("mDreamingLockscreen=true" in win_text)
        or ("mShowingDream=true" in win_text)
        or ("isKeyguardShowing=false" not in win_text)
    )
    if locked:
        return False, "keyguard_locked"
    if require_display_on:
        disp_on = ("mScreenState=ON" in disp_pwr_text) or ("mWakefulness=Awake" in disp_pwr_text)
        if not disp_on:
            return False, "display_off"
    return True, "ok"


def ensure_device_awake_and_unlocked(adb_bin: str, serial: str, require_display_on: bool = True) -> tuple[bool, str]:
    cmd = (
        "dumpsys window 2>/dev/null | grep -E 'mDreamingLockscreen|isKeyguardShowing|mShowingDream'; "
        "echo '---PWR---'; "
        "dumpsys power 2>/dev/null | grep -E 'mWakefulness=' | head -n 2; "
        "dumpsys display 2>/dev/null | grep -E 'mScreenState=' | head -n 3"
    )
    for attempt in range(7):
        rc, out, _, _ = run_cmd([adb_bin, "-s", serial, "shell", cmd], timeout=5.0)
        if rc == 0 and out:
            win_s, pwr_s = out.split("---PWR---", 1) if "---PWR---" in out else (out, "")
            ok, reason = parse_device_awake_unlocked(win_s, pwr_s, require_display_on=require_display_on)
            if ok:
                return True, "ok"
            if attempt == 0:
                run_cmd([adb_bin, "-s", serial, "shell", "input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard"], timeout=5.0)
        time.sleep(0.5)
    rc, out, _, _ = run_cmd([adb_bin, "-s", serial, "shell", cmd], timeout=5.0)
    win_s, pwr_s = (out.split("---PWR---", 1) if "---PWR---" in out else (out, "")) if rc == 0 else ("", "")
    return parse_device_awake_unlocked(win_s, pwr_s, require_display_on=require_display_on)


def check_chrome_stimulus_alive(adb_bin: str, serial: str, muted: bool, af_info: dict) -> tuple[bool, str]:
    rc, out, _, _ = run_cmd(
        [adb_bin, "-s", serial, "shell", "pidof com.android.chrome; echo '---FOCUS---'; dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp'"],
        timeout=5.0,
    )
    if rc != 0 or not out:
        return False, "chrome_query_failed"
    pid_s, focus_s = out.split("---FOCUS---", 1) if "---FOCUS---" in out else (out, "")
    if not pid_s.strip():
        return False, "chrome_not_running"
    if "com.android.chrome" not in focus_s:
        return False, f"chrome_not_focused({focus_s.strip()[:80]})"
    if not muted and not (af_info.get("out_standby") == "no" and af_info.get("out_active_tracks", 0) >= 1):
        return False, f"audio_out_idle(standby={af_info.get('out_standby')},tracks={af_info.get('out_active_tracks')})"
    return True, "ok"


def compute_window_metrics(
    rtts: list[tuple[float, float]],
    timeouts: list[float],
    stalls: list[tuple[float, float, str]],
    fps_samples: list[tuple[float, float, int]],
    win_start: float,
) -> dict:
    rtts_w = [r for ts, r in rtts if ts >= win_start]
    tmo_w = [ts for ts in timeouts if ts >= win_start]
    stalls_w = [ev for ev in stalls if ev[0] >= win_start]
    fps_w = [s for s in fps_samples if s[0] >= win_start]
    rtts_sorted = sorted(rtts_w)
    total_pings = len(rtts_w) + len(tmo_w)
    loss_pct = (len(tmo_w) / total_pings * 100.0) if total_pings > 0 else 100.0
    zero_fps = sum(1 for _, f, _ in fps_w if f == 0)
    return {
        "rtts_w": rtts_w,
        "rtts_sorted": rtts_sorted,
        "tmo_w": tmo_w,
        "stalls_w": stalls_w,
        "fps_w": fps_w,
        "total_pings": total_pings,
        "loss_pct": loss_pct,
        "zero_fps": zero_fps,
        "p50": pct(rtts_sorted, 0.50),
        "p95": pct(rtts_sorted, 0.95),
        "max_rtt": max(rtts_w + ([1000.0] if tmo_w else [0.0])),
    }


def self_test() -> int:
    s = sanitize_text("dev 10.193.138.21:5555 mac aa:bb:cc:dd:ee:ff ssid=\"HomeWifi\" home=" + HOME_STR)
    assert "10.193.138.xxx" in s and "<MAC-REDACTED>" in s and "<SSID-REDACTED>" in s and "~" in s
    assert parse_fps_line("INFO: 60 fps (+2 frames skipped)") == (60.0, 2)
    assert parse_netstat_w_line("       137     0      39985        136     0      11776     0") == (137, 39985, 136, 11776)
    sw = parse_proc_net_dev_swlan("gretap0: 0 0 0 0 0 0 0 0 0 0\nswlan0: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0")
    assert sw == (1000, 10, 2000, 20)
    eps = cluster_stall_episodes([(10.0, 600.0, "ICMP"), (10.5, 1000.0, "ICMP_TIMEOUT"), (25.0, 750.0, "ICMP")])
    assert len(eps) == 2 and eps[0]["max_rtt"] == 1000.0 and eps[1]["count"] == 1
    parsed = parse_args(["--arm", "G", "--run", "2", "--pin-ac", "--cool-start", "--abort-if-wifi", "59.5"])
    assert parsed["arm"] == "G" and parsed["pin_ac"] and parsed["cool_start"] and parsed["abort_if_wifi"] == 59.5
    th = parse_thermal_snapshot("Temperature{mValue=44.4, mType=0, mName=AP, mStatus=0}\nTemperature{mValue=41.8, mType=3, mName=SKIN, mStatus=2}\nSDHMS:y : SIOP:: AP:446 WIFI:438")
    assert th["ap"] == 44.4 and th["skin"] == 41.8 and th["skin_status"] == 2 and th["wifi"] == 43.8
    af_ok = parse_audio_flinger_active("Input thread 0x1, name AudioIn:\n  Standby: no\n  Frames read: 252928\n  1 Tracks of which 1 are active\n")
    assert af_ok["valid"] and af_ok["frames"] == 252928
    af_bad = parse_audio_flinger_active("Input thread 0x1, name AudioIn:\n  Standby: yes\n  Frames read: 0\n  0 Tracks of which 0 are active\n")
    assert not af_bad["valid"]
    af_both = parse_audio_flinger_states(
        "Output thread 0x1, name AudioOut_D:\n  Standby: yes\n  0 Tracks of which 0 are active\n"
        "Input thread 0x2, name AudioIn:\n  Standby: no\n  Frames read: 48000\n  1 Tracks of which 1 are active\n"
    )
    assert af_both["out_standby"] == "yes" and af_both["in_standby"] == "no" and af_both["in_frames"] == 48000
    af_mmap = parse_audio_flinger_states(
        "Output thread 0x3, name AudioMmapOut_22, type 5 (MMAP_PLAYBACK):\n  Standby: no\n"
    )
    assert af_mmap["out_standby"] == "no" and af_mmap["out_active_tracks"] == 1 and af_mmap["in_standby"] == "none"
    af_bixby = parse_audio_flinger_states(
        "Input thread 0x4, name AudioIn_34E:\n  Standby: no\n  Input device: 0x80000004 (AUDIO_DEVICE_IN_BUILTIN_MIC)\n  Frames read: 560000\n  1 Tracks of which 1 are active\n     yes 486 25189/ 1000\n"
    )
    assert af_bixby["in_standby"] == "none" and af_bixby["sys_mic_tracks"] == 1 and af_bixby["sys_mic_frames"] == 560000
    parsed_h = parse_args(["--arm", "H", "--run", "2"])
    assert parsed_h["arm"] == "H" and parsed_h["run_num"] == 2
    parsed_4a = parse_args(["--arm", "4A1", "--run", "1"])
    assert parsed_4a["arm"] == "4A1"
    ok_u, _ = parse_device_awake_unlocked("isKeyguardShowing=false mDreamingLockscreen=false", "mWakefulness=Awake mScreenState=ON", True)
    bad_k, _ = parse_device_awake_unlocked("isKeyguardShowing=true mDreamingLockscreen=false", "mWakefulness=Awake mScreenState=ON", True)
    bad_d, _ = parse_device_awake_unlocked("isKeyguardShowing=false mDreamingLockscreen=false", "mScreenState=OFF", True)
    ok_s, _ = parse_device_awake_unlocked("isKeyguardShowing=false mDreamingLockscreen=false", "mScreenState=OFF", False)
    assert ok_u and not bad_k and not bad_d and ok_s
    wm = compute_window_metrics(
        [(5.0, 4.0), (20.0, 8.0), (25.0, 12.0)],
        [6.0, 30.0],
        [(6.0, 1000.0, "ICMP_TIMEOUT"), (30.0, 1000.0, "ICMP_TIMEOUT")],
        [(5.0, 0.0, 0), (20.0, 60.0, 0), (25.0, 59.0, 0)],
        15.0,
    )
    assert wm["total_pings"] == 3 and len(wm["tmo_w"]) == 1 and len(wm["stalls_w"]) == 1 and wm["zero_fps"] == 0
    print("link_matrix.command self-test OK")
    return 0


def discover_binaries() -> tuple[str, str]:
    adb_candidates = [
        "/opt/homebrew/bin/adb",
        "/usr/local/bin/adb",
        os.path.expanduser("~/Library/Android/sdk/platform-tools/adb"),
        shutil.which("adb") or "",
    ]
    scrcpy_candidates = [
        "/opt/homebrew/bin/scrcpy",
        "/usr/local/bin/scrcpy",
        shutil.which("scrcpy") or "",
    ]
    adb_bin = next((p for p in adb_candidates if p and os.path.isfile(p) and os.access(p, os.X_OK)), "")
    scrcpy_bin = next((p for p in scrcpy_candidates if p and os.path.isfile(p) and os.access(p, os.X_OK)), "")
    return adb_bin, scrcpy_bin


def detect_wireless_serial(adb_bin: str) -> str:
    rc, out, _, _ = run_cmd([adb_bin, "devices", "-l"], timeout=6.0)
    if rc != 0:
        return ""
    for line in out.splitlines()[1:]:
        parts = line.strip().split()
        if len(parts) >= 2 and parts[1] == "device":
            serial = parts[0]
            if ":" in serial or "._adb-tls-" in serial:
                mask_serial(serial)
                return serial
    return ""


def detect_network_endpoints(serial: str = "") -> tuple[str, str]:
    target = serial.split(":", 1)[0] if ":" in serial else ""
    is_ipv4 = bool(re.match(r"^\d+\.\d+\.\d+\.\d+$", target))
    route_target = target if is_ipv4 else "default"
    _, route_out, _, _ = run_cmd(["route", "-n", "get", route_target], timeout=4.0)
    gw_ip = target if is_ipv4 else ""
    iface = "en0"
    for ln in route_out.splitlines():
        if "gateway:" in ln and not gw_ip:
            gw_ip = ln.split(":", 1)[1].strip()
        elif "interface:" in ln:
            cand = ln.split(":", 1)[1].strip()
            if not cand.startswith("utun"):
                iface = cand
    return iface, gw_ip


def read_phone_ac_and_thermal(adb_bin: str, serial: str) -> tuple[bool, bool, str, dict]:
    cmd = (
        "dumpsys battery 2>/dev/null | grep -E 'AC powered:|USB powered:|level:'; "
        "echo '---THERM---'; "
        "dumpsys thermalservice 2>/dev/null | grep -E 'Temperature\\{|mStatus=' | tail -n 12; "
        "logcat -d -t 25000 2>/dev/null | grep '[S]DHMS:y : SIOP::' | tail -n 1"
    )
    rc, out, _, _ = run_cmd([adb_bin, "-s", serial, "shell", cmd], timeout=6.0)
    if rc != 0 or not out:
        return False, False, "?", {}
    ac = "AC powered: true" in out
    usb = "USB powered: true" in out
    m_lvl = re.search(r"level:\s*(\d+)", out)
    lvl = m_lvl.group(1) if m_lvl else "?"
    th = parse_thermal_snapshot(out)
    return ac, usb, lvl, th


def parse_wifi_policy_summary(wifi_text: str) -> str:
    acq = re.search(r"Locks acquired:\s*(\d+)\s*full high perf,\s*(\d+)\s*full low latency", wifi_text)
    rel = re.search(r"Locks released:\s*(\d+)\s*full high perf,\s*(\d+)\s*full low latency", wifi_text)
    ps_m = re.search(r"(?:PowerSave\w*|power_save\w*|mSuspend\w*|suspend\w*|screenState)\s*[:=]\s*([^\s,;]+)", wifi_text, re.I)
    role_m = re.search(r"role=([A-Za-z0-9_]+)", wifi_text)
    parts = []
    if acq and rel:
        hp = int(acq.group(1)) - int(rel.group(1))
        ll = int(acq.group(2)) - int(rel.group(2))
        parts.append(f"ll_held={ll}(acq={acq.group(2)}/rel={rel.group(2)}),hp_held={hp}")
    if role_m:
        parts.append(f"role={role_m.group(1)}")
    if ps_m:
        parts.append(f"ps={ps_m.group(1)}")
    for ln in wifi_text.splitlines():
        s = ln.strip()
        if re.search(r"(suspend|power.?save|idleShutdown)", s, re.I) and "History" not in s and len(s) < 90:
            parts.append(sanitize_text(s))
            if len(parts) >= 4:
                break
    return ";".join(parts) if parts else "none"


def read_full_checkpoint(adb_bin: str, serial: str) -> dict:
    cmd = (
        "dumpsys battery 2>/dev/null | grep -E 'AC powered:|USB powered:|level:'; "
        "echo '---THERM---'; "
        "dumpsys thermalservice 2>/dev/null | grep -E 'Temperature\\{|mStatus=' | tail -n 12; "
        "logcat -d -t 25000 2>/dev/null | grep '[S]DHMS:y : SIOP::' | tail -n 1; "
        "echo '---AF---'; "
        "dumpsys media.audio_flinger 2>/dev/null | grep -v '^-' | grep -E 'Output thread|Input thread|Standby:|Frames read:|Tracks of which|Input device:|  yes ' | head -n 180; "
        "echo '---WIFI---'; "
        "dumpsys wifi 2>/dev/null | grep -iE 'PowerSave|power_save|Locks acquired|Locks released|suspend|SoftApManager.*role=' | grep -vE 'rec\\[|mAllowedAcs|SupportedFeatures|ssid|bssid' | tail -n 12"
    )
    rc, out, _, _ = run_cmd([adb_bin, "-s", serial, "shell", cmd], timeout=7.0)
    if rc != 0 or not out:
        return {"ac": False, "usb": False, "lvl": "?", "th": {}, "af": parse_audio_flinger_states(""), "wifi": "n/a"}
    sec_therm = out.split("---AF---", 1)[0]
    sec_af = out.split("---AF---", 1)[1].split("---WIFI---", 1)[0] if "---AF---" in out else ""
    sec_wifi = out.split("---WIFI---", 1)[1] if "---WIFI---" in out else ""
    ac = "AC powered: true" in sec_therm
    usb = "USB powered: true" in sec_therm
    m_lvl = re.search(r"level:\s*(\d+)", sec_therm)
    lvl = m_lvl.group(1) if m_lvl else "?"
    th = parse_thermal_snapshot(sec_therm)
    af = parse_audio_flinger_states(sec_af)
    wifi_s = parse_wifi_policy_summary(sec_wifi)
    return {"ac": ac, "usb": usb, "lvl": lvl, "th": th, "af": af, "wifi": wifi_s}


class MatrixRunner:
    def __init__(self, opts: dict, adb_bin: str, scrcpy_bin: str, serial: str, iface: str, gw_ip: str) -> None:
        self.arm = opts["arm"]
        self.run_num = opts["run_num"]
        self.duration = opts["duration"]
        self.pin_ac = opts["pin_ac"]
        self.cool_start = opts["cool_start"]
        self.abort_if_wifi = opts["abort_if_wifi"]
        self.adb_bin = adb_bin
        self.scrcpy_bin = scrcpy_bin
        self.serial = serial
        self.iface = iface
        self.gw_ip = gw_ip

        self.stop_event = threading.Event()
        self.lock = threading.Lock()
        self.child_pgids: list[int] = []
        self.phone_clock_offset_s = 0.0
        self.void_reasons: list[str] = []
        self.run_start_ts: float | None = None
        self.stayon_active: bool = False
        self.abort_reason: str = ""

        # Instrument 1: ICMP 50Hz
        self.ping_rtts: list[tuple[float, float]] = []
        self.ping_timeouts: list[float] = []
        self.ping_stall_events: list[tuple[float, float, str]] = []

        # Instrument 2: --print-fps + stderr/stdout capture
        self.fps_samples: list[tuple[float, float, int]] = []
        self.scrcpy_lines: list[str] = []
        self.scrcpy_nonfps_lines: list[str] = []
        self.scrcpy_exit_code: int | None = None

        # Instrument 3: Phone thermal + Wi-Fi policy + t=0/30/90/180 snapshots
        self.phone_samples: list[dict] = []
        self.thermal_checkpoints: dict[str, str] = {}
        self.af_checkpoints: dict[str, dict] = {}
        self.wifi_checkpoints: dict[str, str] = {}

        # Step 3 Arm H / M KeepAlive capture
        self.keepalive_summary: str = ""

        # Instrument 4a & 4b: 1s Mac netstat PTY + 1s Phone /proc/net/dev swlan0 PTY
        self.mac_net_samples: list[dict] = []
        self.phone_net_samples: list[dict] = []
        self.prev_swlan: tuple[int, int, int, int] | None = None

        # Instrument 5: Correlated logcat bands
        self.logcat_lines: list[tuple[float, str]] = []
        self.sdhms_temps: list[tuple[float, str, str]] = []

        # Arm G mandatory t=30s check
        self.g_audio_check: dict | None = None

    def calibrate_clock(self) -> None:
        t0 = time.time()
        rc, out, _, _ = run_cmd([self.adb_bin, "-s", self.serial, "shell", "date +%s"], timeout=4.0)
        t1 = time.time()
        if rc == 0 and out.strip():
            try:
                p_ts = float(out.strip().splitlines()[0].strip())
                self.phone_clock_offset_s = p_ts - ((t0 + t1) / 2.0)
            except ValueError:
                self.phone_clock_offset_s = 0.0

    def format_checkpoint(self, ac: bool, lvl: str, th: dict) -> str:
        wifi_s = f"{th['wifi']:.1f}C" if th.get("wifi") is not None else "n/a"
        ap_s = f"{th['ap']:.1f}C" if th.get("ap") is not None else "n/a"
        skin_s = f"{th['skin']:.1f}C(mStatus={th['skin_status']})" if th.get("skin") is not None else "n/a"
        return f"AC={ac} bat={lvl}% WIFI={wifi_s} AP={ap_s} SKIN={skin_s}"

    def _ping_worker(self) -> None:
        try:
            proc = subprocess.Popen(
                ["/sbin/ping", "-i", "0.02", "-W", "1000", self.gw_ip],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
                bufsize=1,
                start_new_session=True,
            )
            with self.lock:
                self.child_pgids.append(proc.pid)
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
                            self.ping_rtts.append((ts, rtt))
                            if rtt > 500.0:
                                self.ping_stall_events.append((ts, rtt, "ICMP_RTT"))
                elif "Request timeout" in s or "timeout" in s.lower():
                    with self.lock:
                        self.ping_timeouts.append(ts)
                        self.ping_stall_events.append((ts, 1000.0, "ICMP_TIMEOUT"))
        finally:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except Exception:
                pass

    def _mac_netstat_worker(self) -> None:
        master_fd: int | None = None
        slave_fd: int | None = None
        proc = None
        try:
            master_fd, slave_fd = pty.openpty()
            proc = subprocess.Popen(
                ["netstat", "-w", "1", "-I", self.iface],
                stdin=subprocess.DEVNULL,
                stdout=slave_fd,
                stderr=slave_fd,
                close_fds=True,
                start_new_session=True,
            )
            os.close(slave_fd)
            slave_fd = None
            with self.lock:
                self.child_pgids.append(proc.pid)
        except Exception:
            for fd in (slave_fd, master_fd):
                if fd is not None:
                    try:
                        os.close(fd)
                    except Exception:
                        pass
            return
        buf = ""
        try:
            while not self.stop_event.is_set():
                r, _, _ = select.select([master_fd], [], [], 0.25)
                if not r:
                    continue
                try:
                    chunk = os.read(master_fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk.decode("utf-8", errors="replace")
                while "\n" in buf:
                    line, buf = buf.split("\n", 1)
                    parsed = parse_netstat_w_line(line)
                    if parsed:
                        ts = time.time()
                        in_p, in_b, out_p, out_b = parsed
                        with self.lock:
                            self.mac_net_samples.append({
                                "ts": ts,
                                "in_pkts": in_p,
                                "in_bytes": in_b,
                                "out_pkts": out_p,
                                "out_bytes": out_b,
                            })
        finally:
            try:
                os.close(master_fd)
            except OSError:
                pass
            if proc is not None:
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except Exception:
                    pass

    def _phone_netdev_1s_worker(self) -> None:
        master_fd: int | None = None
        slave_fd: int | None = None
        proc = None
        remote_loop = "while true; do date +%s; grep -E '^ *(swlan0|ap0):' /proc/net/dev 2>/dev/null; sleep 1; done"
        try:
            master_fd, slave_fd = pty.openpty()
            proc = subprocess.Popen(
                [self.adb_bin, "-s", self.serial, "shell", remote_loop],
                stdin=subprocess.DEVNULL,
                stdout=slave_fd,
                stderr=slave_fd,
                close_fds=True,
                start_new_session=True,
            )
            os.close(slave_fd)
            slave_fd = None
            with self.lock:
                self.child_pgids.append(proc.pid)
        except Exception:
            for fd in (slave_fd, master_fd):
                if fd is not None:
                    try:
                        os.close(fd)
                    except Exception:
                        pass
            return
        buf = ""
        cur_ts: float | None = None
        try:
            while not self.stop_event.is_set():
                r, _, _ = select.select([master_fd], [], [], 0.3)
                if not r:
                    continue
                try:
                    chunk = os.read(master_fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk.decode("utf-8", errors="replace")
                while "\n" in buf:
                    raw_ln, buf = buf.split("\n", 1)
                    s = raw_ln.strip()
                    if re.match(r"^\d{10}$", s):
                        cur_ts = float(int(s)) - self.phone_clock_offset_s
                    elif re.match(r"^(?:swlan0|ap0):", s):
                        cur_sw = parse_proc_net_dev_swlan(s)
                        if cur_sw:
                            ts = cur_ts if cur_ts is not None else time.time()
                            if self.prev_swlan is not None:
                                sample = {
                                    "ts": ts,
                                    "rx_bytes_d": max(0, cur_sw[0] - self.prev_swlan[0]),
                                    "rx_pkts_d": max(0, cur_sw[1] - self.prev_swlan[1]),
                                    "tx_bytes_d": max(0, cur_sw[2] - self.prev_swlan[2]),
                                    "tx_pkts_d": max(0, cur_sw[3] - self.prev_swlan[3]),
                                }
                                with self.lock:
                                    self.phone_net_samples.append(sample)
                            self.prev_swlan = cur_sw
        finally:
            try:
                os.close(master_fd)
            except OSError:
                pass
            if proc is not None:
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except Exception:
                    pass

    def _phone_poll_worker(self) -> None:
        shell_cmd = (
            "echo '===BATT==='; dumpsys battery 2>/dev/null | grep -E 'AC powered|USB powered|Wireless powered|level:|temperature:'; "
            "echo '===THERM==='; dumpsys thermalservice 2>/dev/null | grep -E 'mStatus=|Temperature\\{' | tail -n 12; "
            "echo '===WIFI==='; dumpsys wifi 2>/dev/null | grep -iE 'PowerSave|power_save|LowLatency|full low latency|SoftApManager|mCurrentRole|CurrentSoftAp|SemWifiAp' | grep -vE 'rec\\[|mAllowedAcs|SupportedFeatures' | tail -n 15"
        )
        while not self.stop_event.is_set():
            ts = time.time()
            rc, out, _, _ = run_cmd([self.adb_bin, "-s", self.serial, "shell", shell_cmd], timeout=4.5)
            if rc == 0 and out:
                section = ""
                batt_lines, therm_lines, wifi_lines = [], [], []
                for ln in out.splitlines():
                    s = ln.strip()
                    if s in ("===BATT===", "===THERM===", "===WIFI==="):
                        section = s
                        continue
                    if not s:
                        continue
                    if section == "===BATT===":
                        batt_lines.append(s)
                    elif section == "===THERM===":
                        therm_lines.append(s)
                    elif section == "===WIFI===":
                        wifi_lines.append(sanitize_text(s))

                ac_pw = "?"
                usb_pw = "?"
                lvl = "?"
                for b in batt_lines:
                    if b.startswith("AC powered:"):
                        ac_pw = b.split(":", 1)[1].strip()
                    elif b.startswith("USB powered:"):
                        usb_pw = b.split(":", 1)[1].strip()
                    elif b.startswith("level:"):
                        lvl = b.split(":", 1)[1].strip()

                with self.lock:
                    self.phone_samples.append({
                        "ts": ts,
                        "ac": ac_pw,
                        "usb": usb_pw,
                        "level": lvl,
                        "therm": therm_lines,
                        "wifi": wifi_lines,
                    })
            self.stop_event.wait(5.0)

    def _logcat_worker(self) -> None:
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
                self.child_pgids.append(proc.pid)
        except Exception:
            return

        band_re = re.compile(r"(SDHMS|WIFI:|camera|CameraService|AudioFlinger|AudioRecord|media\.audio|media\.codec|CCodec)", re.I)
        noise_re = re.compile(r"(CCodecConfig|FASModelGlobal|OverlayConfig|codecHandlesFormat|shapeMediaFormat|setup formats)", re.I)
        ts_re = re.compile(r"^(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})\.(\d{3})\s+(.*)$")
        year = dt.datetime.now().year
        try:
            assert proc.stdout is not None
            for line in proc.stdout:
                if self.stop_event.is_set():
                    break
                if not band_re.search(line) or noise_re.search(line):
                    continue
                s = sanitize_text(line.strip())
                m = ts_re.match(s)
                mac_ts = time.time()
                if m:
                    mo, da, hh, mm, ss, ms, _ = m.groups()
                    try:
                        p_dt = dt.datetime(year, int(mo), int(da), int(hh), int(mm), int(ss), int(ms) * 1000)
                        mac_ts = p_dt.timestamp() - self.phone_clock_offset_s
                    except Exception:
                        pass
                mw = re.search(r"\bWIFI:(\d+)\b", s)
                ma = re.search(r"\bAP:(\d+)\b", s)
                if mw and ma:
                    wifi_c = int(mw.group(1)) / 10.0
                    ap_c = int(ma.group(1)) / 10.0
                    with self.lock:
                        self.sdhms_temps.append((mac_ts, f"{wifi_c:.1f}", f"{ap_c:.1f}"))
                        if wifi_c > self.abort_if_wifi and f"WIFI>{self.abort_if_wifi:.1f}C" not in self.void_reasons:
                            self.void_reasons.append(f"WIFI>{self.abort_if_wifi:.1f}C ({wifi_c:.1f}C)")
                with self.lock:
                    if len(self.logcat_lines) < 400:
                        self.logcat_lines.append((mac_ts, s[:220]))
        finally:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except Exception:
                pass

    def _load_stimulus(self, muted: bool) -> None:
        run_cmd([self.adb_bin, "-s", self.serial, "reverse", "tcp:18080", "tcp:18080"], timeout=4.0)
        if muted:
            run_cmd([
                self.adb_bin, "-s", self.serial, "shell",
                "am start -W -a android.intent.action.VIEW -d 'http://127.0.0.1:18080/stimulus.html?muted=1' com.android.chrome >/dev/null 2>&1"
            ], timeout=8.0)
            time.sleep(3.5)
        else:
            run_cmd([
                self.adb_bin, "-s", self.serial, "shell",
                "am start -W -a android.intent.action.VIEW -d 'http://127.0.0.1:18080/stimulus.html' com.android.chrome >/dev/null 2>&1"
            ], timeout=8.0)
            for _ in range(4):
                time.sleep(1.5)
                run_cmd([self.adb_bin, "-s", self.serial, "shell", "input tap 540 1200"], timeout=4.0)
                time.sleep(1.0)
                cp = read_full_checkpoint(self.adb_bin, self.serial)
                if cp["af"]["out_standby"] == "no" and cp["af"]["out_active_tracks"] >= 1:
                    break

    def _set_stayon(self, enabled: bool) -> None:
        val = "true" if enabled else "false"
        if enabled == self.stayon_active:
            return
        run_cmd([self.adb_bin, "-s", self.serial, "shell", f"svc power stayon {val}"], timeout=4.0)
        self.stayon_active = enabled

    def _run_preflight_gates(self) -> None:
        spec = ARM_SPECS[self.arm]
        muted = bool(spec.get("muted"))
        is_camera = "--video-source=camera" in spec["flags"]
        self._set_stayon(True)
        ok_u, u_reason = ensure_device_awake_and_unlocked(self.adb_bin, self.serial, require_display_on=True)
        if not ok_u:
            self._set_stayon(False)
            print(f"VOID/ABORT: device locked or display off at preflight ({u_reason}).", file=sys.stderr)
            sys.exit(5)

        run_cmd([self.adb_bin, "-s", self.serial, "reverse", "tcp:18080", "tcp:18080"], timeout=4.0)
        run_cmd([self.adb_bin, "-s", self.serial, "shell", "am force-stop com.android.chrome; cmd media_session volume --stream 3 --set 1"], timeout=5.0)

        cp = read_full_checkpoint(self.adb_bin, self.serial)
        ac, usb, lvl, th = cp["ac"], cp["usb"], cp["lvl"], cp["th"]
        if self.pin_ac and not ac:
            print(f"VOID/ABORT: --pin-ac set, but phone AC powered={ac} (USB={usb}, bat={lvl}%).", file=sys.stderr)
            sys.exit(3)

        did_cool = False
        if self.cool_start:
            wifi_t = th.get("wifi")
            deadline = time.time() + 720.0
            saved_b, saved_m = "25", "1"
            if wifi_t is None or wifi_t > 44.0:
                _, orig_b, _, _ = run_cmd([self.adb_bin, "-s", self.serial, "shell", "settings get system screen_brightness; settings get system screen_brightness_mode"], timeout=4.0)
                b_lines = [ln.strip() for ln in orig_b.splitlines() if ln.strip().isdigit()]
                if len(b_lines) >= 1:
                    saved_b = b_lines[0]
                if len(b_lines) >= 2:
                    saved_m = b_lines[1]
            while (wifi_t is None or wifi_t > 44.0) and time.time() < deadline:
                did_cool = True
                print(f"[link_matrix] Cool-start: WIFI={wifi_t}C (> 44.0C or unknown) — AMOLED #000 idle + dim (stay unlocked) to <=42.2C...", flush=True)
                run_cmd([
                    self.adb_bin, "-s", self.serial, "shell",
                    "am force-stop com.android.chrome; settings put system screen_brightness_mode 0; settings put system screen_brightness 1; "
                    "am start -a android.intent.action.VIEW -d 'http://127.0.0.1:18080/cool.html' com.android.chrome >/dev/null 2>&1"
                ], timeout=6.0)
                while time.time() < deadline:
                    time.sleep(15.0)
                    cp = read_full_checkpoint(self.adb_bin, self.serial)
                    ac, usb, lvl, th = cp["ac"], cp["usb"], cp["lvl"], cp["th"]
                    wifi_t = th.get("wifi")
                    ap_t = th.get("ap")
                    print(f"[link_matrix] Cool-start poll: WIFI={wifi_t}C AP={ap_t}C AC={ac} bat={lvl}%", flush=True)
                    if wifi_t is not None and wifi_t <= 42.2:
                        break
                run_cmd([self.adb_bin, "-s", self.serial, "shell", f"settings put system screen_brightness {saved_b}; settings put system screen_brightness_mode {saved_m}"], timeout=4.0)
                self._load_stimulus(muted)
                time.sleep(1.0)
                cp = read_full_checkpoint(self.adb_bin, self.serial)
                ac, usb, lvl, th = cp["ac"], cp["usb"], cp["lvl"], cp["th"]
                wifi_t = th.get("wifi")
            if self.pin_ac and not ac:
                print(f"VOID/ABORT: --pin-ac failed after cooldown (AC={ac}).", file=sys.stderr)
                sys.exit(3)
            if wifi_t is None or wifi_t > 44.0:
                print(f"VOID/ABORT: --cool-start failed: WIFI={wifi_t}C still > 44.0C/unknown after 12 min.", file=sys.stderr)
                sys.exit(4)

        if not did_cool:
            self._load_stimulus(muted)
            cp = read_full_checkpoint(self.adb_bin, self.serial)
            ac, lvl, th = cp["ac"], cp["lvl"], cp["th"]

        ok_post, post_reason = ensure_device_awake_and_unlocked(self.adb_bin, self.serial, require_display_on=True)
        if not ok_post:
            self._set_stayon(False)
            print(f"VOID/ABORT: device locked before t=0 ({post_reason}).", file=sys.stderr)
            sys.exit(5)

        if not is_camera:
            ok_stim, stim_reason = check_chrome_stimulus_alive(self.adb_bin, self.serial, muted, cp["af"])
            if not ok_stim:
                self._load_stimulus(muted)
                cp = read_full_checkpoint(self.adb_bin, self.serial)
                ok_stim, stim_reason = check_chrome_stimulus_alive(self.adb_bin, self.serial, muted, cp["af"])
            if not ok_stim:
                self._set_stayon(False)
                print(f"VOID/ABORT: Chrome A/V stimulus not active at preflight ({stim_reason}).", file=sys.stderr)
                sys.exit(6)

        self.thermal_checkpoints["t0_pre"] = self.format_checkpoint(ac, lvl, th)
        print(f"[link_matrix] t=0 preflight checkpoint: {self.thermal_checkpoints['t0_pre']} | AF_out={cp['af']['out_standby']}({cp['af']['out_active_tracks']}) | wifi={cp['wifi']}", flush=True)

    def _start_keepalive_harness(self) -> tuple[subprocess.Popen | None, Path | None]:
        ka_log_path = STATE_DIR / "keepalive_stream.log"
        run_cmd(["defaults", "write", "com.androidbridge.mac", "flag_link_keepalive", "-bool", "true"], timeout=3.0)
        log_f = open(ka_log_path, "w", encoding="utf-8")
        log_proc = subprocess.Popen(
            [
                "/usr/bin/log", "stream", "--style", "compact", "--predicate",
                'process == "AndroidBridgeMac" AND eventMessage CONTAINS "AndroidBridge/keepalive"',
            ],
            stdin=subprocess.DEVNULL,
            stdout=log_f,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        time.sleep(0.5)
        run_cmd([
            "swift", "-e",
            'import Foundation; DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.androidbridge.mac.testKeepAlive.start"), object: nil, userInfo: nil, deliverImmediately: true)',
        ], timeout=6.0)
        started = False
        for _ in range(20):
            time.sleep(0.2)
            txt = ka_log_path.read_text(encoding="utf-8", errors="replace")
            if "AndroidBridge/keepalive START" in txt:
                started = True
                break
        if not started:
            self.void_reasons.append("keepalive_not_started")
            print("[link_matrix] WARN: LinkKeepAlive START not seen within 4s!", file=sys.stderr)
        return log_proc, ka_log_path

    def _stop_keepalive_harness(self, log_proc: subprocess.Popen | None, ka_log_path: Path | None) -> None:
        run_cmd([
            "swift", "-e",
            'import Foundation; DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.androidbridge.mac.testKeepAlive.stop"), object: nil, userInfo: nil, deliverImmediately: true)',
        ], timeout=6.0)
        run_cmd(["defaults", "write", "com.androidbridge.mac", "flag_link_keepalive", "-bool", "false"], timeout=3.0)
        time.sleep(0.8)
        if log_proc:
            try:
                os.killpg(log_proc.pid, signal.SIGTERM)
                log_proc.wait(timeout=2.0)
            except Exception:
                pass
        if ka_log_path and ka_log_path.exists():
            lines = [ln.strip() for ln in ka_log_path.read_text(encoding="utf-8", errors="replace").splitlines() if "AndroidBridge/keepalive" in ln]
            start_ln = next((l for l in lines if "START" in l), "no_start")
            stop_ln = next((l for l in reversed(lines) if "STOP" in l), "")
            if not stop_ln:
                stop_ln = next((l for l in reversed(lines) if "sent=" in l), "no_stop")
            self.keepalive_summary = sanitize_text(f"{start_ln} | {stop_ln}")

    def run(self) -> Path:
        try:
            return self._run_impl()
        finally:
            self._set_stayon(False)

    def _run_impl(self) -> Path:
        run_cmd(["defaults", "write", "com.androidbridge.mac", "flag_link_keepalive", "-bool", "false"], timeout=3.0)
        self._run_preflight_gates()
        spec = ARM_SPECS[self.arm]
        if spec.get("screen_off"):
            # -S turns the panel off once scrcpy launches; only unlock is kept, not stayon.
            self._set_stayon(False)
        else:
            self._set_stayon(True)
        ok_t0, r_t0 = ensure_device_awake_and_unlocked(self.adb_bin, self.serial, require_display_on=not bool(spec.get("screen_off")))
        if not ok_t0:
            print(f"VOID/ABORT: device locked at t=0 ({r_t0}).", file=sys.stderr)
            sys.exit(5)
        self.calibrate_clock()

        threads = [
            threading.Thread(target=self._ping_worker, daemon=True),
            threading.Thread(target=self._mac_netstat_worker, daemon=True),
            threading.Thread(target=self._phone_netdev_1s_worker, daemon=True),
            threading.Thread(target=self._phone_poll_worker, daemon=True),
            threading.Thread(target=self._logcat_worker, daemon=True),
        ]
        for t in threads:
            t.start()

        ka_proc, ka_log = (None, None)
        if spec.get("keepalive_50hz"):
            ka_proc, ka_log = self._start_keepalive_harness()

        scrcpy_argv = [
            self.scrcpy_bin,
            "-s",
            self.serial,
            "-V",
            "debug",
            *spec["flags"],
            "--max-fps=60",
            "--print-fps",
            f"--window-title=LinkMatrix-{self.arm}-R{self.run_num}",
        ]
        print(f"[link_matrix] Arm={self.arm} Run={self.run_num} Duration={self.duration}s ({spec['desc']})", flush=True)
        print(f"[link_matrix] Args: {' '.join(sanitize_text(a) for a in scrcpy_argv)}", flush=True)

        self.run_start_ts = time.time()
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
        with self.lock:
            self.child_pgids.append(proc.pid)

        def _capture_cp(label: str, run_g_check: bool = False) -> None:
            cp = read_full_checkpoint(self.adb_bin, self.serial)
            _, kg_out, _, _ = run_cmd(
                [self.adb_bin, "-s", self.serial, "shell", "dumpsys window 2>/dev/null | grep -E 'isKeyguardShowing|mDreamingLockscreen'"],
                timeout=4.0,
            )
            with self.lock:
                self.thermal_checkpoints[label] = self.format_checkpoint(cp["ac"], cp["lvl"], cp["th"])
                self.af_checkpoints[label] = cp["af"]
                self.wifi_checkpoints[label] = cp["wifi"]
                if "isKeyguardShowing=true" in kg_out and "re_locked" not in self.void_reasons:
                    self.void_reasons.append("re_locked")
            if run_g_check and self.arm == "G":
                rc, af_out, _, _ = run_cmd(
                    [self.adb_bin, "-s", self.serial, "shell", "dumpsys media.audio_flinger | grep -A 35 'Input thread'"],
                    timeout=5.0,
                )
                af_info = parse_audio_flinger_active(af_out if rc == 0 else "")
                with self.lock:
                    has_audio_log = any("audio" in ln.lower() and "audio capture failed" not in ln.lower() for ln in self.scrcpy_lines)
                    has_audio_err = any("audio capture failed" in ln.lower() for ln in self.scrcpy_lines)
                af_info["has_scrcpy_audio"] = has_audio_log and not has_audio_err
                self.g_audio_check = af_info
                if not (af_info["valid"] and af_info["has_scrcpy_audio"]):
                    with self.lock:
                        self.void_reasons.append(
                            f"G_audio_invalid(valid={af_info['valid']},frames={af_info['frames']},tracks={af_info['active_tracks']},scrcpy_audio={af_info['has_scrcpy_audio']})"
                        )

        def _checkpoints_worker() -> None:
            t_schedule = [
                ("t0", min(4.0, max(1.0, self.duration * 0.1)), False),
                ("t30", min(30.0, max(2.0, self.duration * 0.35)), True),
                ("t90", min(90.0, max(3.0, self.duration * 0.55)), False),
                ("t180", max(4.0, self.duration - 8.0), False),
            ]
            elapsed = 0.0
            fps_checked = False
            for label, target_s, do_g in t_schedule:
                if not fps_checked and target_s > 21.0 and self.duration >= 30:
                    w_fps = max(0.0, 21.0 - elapsed)
                    if self.stop_event.wait(w_fps):
                        return
                    elapsed = 21.0
                    fps_checked = True
                    if spec.get("require_stimulus_fps"):
                        t_base = self.run_start_ts or 0.0
                        fps_20s = sorted((f + sk) for ts, f, sk in self.fps_samples if t_base <= ts <= t_base + 21.0)
                        med_20s = pct(fps_20s, 0.50) if fps_20s else 0.0
                        if not fps_20s or med_20s < 55.0:
                            msg = f"stimulus_fps_lt_55(med={med_20s:.1f},n={len(fps_20s)})"
                            with self.lock:
                                self.abort_reason = msg
                                if msg not in self.void_reasons:
                                    self.void_reasons.append(msg)
                            print(f"VOID/ABORT: {msg}", file=sys.stderr, flush=True)
                            try:
                                proc.terminate()
                            except Exception:
                                pass
                            return
                wait_s = max(0.0, target_s - elapsed)
                if self.stop_event.wait(wait_s):
                    return
                elapsed = target_s
                _capture_cp(label, run_g_check=do_g)

        def _killer() -> None:
            if not self.stop_event.wait(self.duration):
                try:
                    proc.terminate()
                except Exception:
                    pass
                deadline_k = time.time() + 2.0
                while time.time() < deadline_k and proc.poll() is None:
                    time.sleep(0.1)
                if proc.poll() is None:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except Exception:
                        pass

        threading.Thread(target=_checkpoints_worker, daemon=True).start()
        threading.Thread(target=_killer, daemon=True).start()

        buf = ""
        deadline = time.time() + self.duration + 6.0
        while time.time() < deadline:
            r, _, _ = select.select([master_fd], [], [], 0.25)
            if r:
                try:
                    chunk = os.read(master_fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk.decode("utf-8", errors="replace")
                while "\n" in buf:
                    ln, buf = buf.split("\n", 1)
                    ts = time.time()
                    clean = sanitize_text(ln.rstrip("\r"))
                    if clean:
                        with self.lock:
                            self.scrcpy_lines.append(clean)
                    fps_parsed = parse_fps_line(ln)
                    if fps_parsed:
                        self.fps_samples.append((ts, fps_parsed[0], fps_parsed[1]))
                    elif clean:
                        with self.lock:
                            self.scrcpy_nonfps_lines.append(clean)
            elif proc.poll() is not None:
                break

        try:
            self.scrcpy_exit_code = proc.wait(timeout=3.0)
        except Exception:
            self.scrcpy_exit_code = proc.poll()
        try:
            os.close(master_fd)
        except OSError:
            pass

        if spec.get("keepalive_50hz"):
            self._stop_keepalive_harness(ka_proc, ka_log)

        if "t180" not in self.thermal_checkpoints:
            _capture_cp("t180", run_g_check=False)

        self.stop_event.set()
        for t in threads:
            t.join(timeout=2.5)
        for pgid in self.child_pgids:
            try:
                os.killpg(pgid, signal.SIGTERM)
            except Exception:
                pass

        return self._write_report(scrcpy_argv)

    def _write_report(self, scrcpy_argv: list[str]) -> Path:
        REPORTS = REPO_ROOT / "reports"
        REPORTS.mkdir(parents=True, exist_ok=True)
        ts_str = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
        report_path = REPORTS / f"link_matrix_{self.arm}_r{self.run_num}_{ts_str}.md"

        warmup_s = 15.0 if self.duration > 30 else 0.0
        win_start = (self.run_start_ts or 0.0) + warmup_s
        wm = compute_window_metrics(self.ping_rtts, self.ping_timeouts, self.ping_stall_events, self.fps_samples, win_start)
        rtts_sorted = wm["rtts_sorted"]
        p50 = wm["p50"]
        p95 = wm["p95"]
        max_rtt = wm["max_rtt"]
        episodes = cluster_stall_episodes(wm["stalls_w"])
        stalls = len(episodes)

        worst_ep = max(episodes, key=lambda e: e["max_rtt"]) if episodes else None
        if worst_ep:
            w0, w1 = worst_ep["start"] - 2.5, worst_ep["end"] + 1.5
            fps_win = [f for ts, f, _ in wm["fps_w"] if w0 <= ts <= w1]
            fps_min_stall = f"{min(fps_win):.0f}" if fps_win else (f"{min(f for _, f, _ in wm['fps_w']):.0f} (no in-win sample)" if wm["fps_w"] else "n/a")
            mid_t = (worst_ep["start"] + worst_ep["end"]) / 2.0 - 0.5
            if self.sdhms_temps:
                nearest_t = min(self.sdhms_temps, key=lambda x: abs(x[0] - mid_t))
                wifi_ap_str = f"WIFI:{nearest_t[1]}C / AP:{nearest_t[2]}C"
            else:
                wifi_ap_str = "n/a"
            sw_deltas = [d for d in self.phone_net_samples if d["ts"] >= win_start and worst_ep["start"] - 2.5 <= d["ts"] <= worst_ep["end"] + 1.5]
            if not sw_deltas:
                sw_deltas = [d for d in self.phone_net_samples if d["ts"] >= win_start]
            mac_deltas = [m["in_pkts"] for m in self.mac_net_samples if m["ts"] >= win_start and worst_ep["start"] - 2.5 <= m["ts"] <= worst_ep["end"] + 1.0]
        else:
            fps_min_stall = f"{min(f for _, f, _ in wm['fps_w']):.0f}" if wm["fps_w"] else "n/a"
            if self.sdhms_temps:
                wifi_vals = [float(x[1]) for x in self.sdhms_temps]
                ap_vals = [float(x[2]) for x in self.sdhms_temps]
                wifi_ap_str = f"WIFI:{max(wifi_vals):.1f}C / AP:{max(ap_vals):.1f}C (peak)"
            else:
                wifi_ap_str = "n/a"
            sw_deltas = [d for d in self.phone_net_samples if d["ts"] >= win_start]
            mac_deltas = [m["in_pkts"] for m in self.mac_net_samples if m["ts"] >= win_start]

        sw_rx_min = min((d["rx_pkts_d"] for d in sw_deltas), default=-1)
        sw_tx_min = min((d["tx_pkts_d"] for d in sw_deltas), default=-1)
        mac_in_min = min(mac_deltas, default=-1)
        mac_in_overall_min = min((m["in_pkts"] for m in self.mac_net_samples if m["ts"] >= win_start), default=-1)
        sw_rx_zero = "YES (~0)" if (sw_rx_min == 0 or sw_tx_min == 0 or mac_in_min <= 5) else f"NO (sw_rx_min={sw_rx_min}/s, sw_tx_min={sw_tx_min}/s, mac_in_min={mac_in_min}/s, overall_min={mac_in_overall_min}/s)"

        batt_states = sorted({f"AC={s['ac']},USB={s['usb']}" for s in self.phone_samples})
        lvl_start = self.phone_samples[0]["level"] if self.phone_samples else "?"
        lvl_end = self.phone_samples[-1]["level"] if self.phone_samples else "?"

        instruments_ok = all([
            wm["total_pings"] > 0,
            len(wm["fps_w"]) > 0,
            len(self.phone_samples) > 0,
            len(self.mac_net_samples) > 0 and len(self.phone_net_samples) > 0,
            self.scrcpy_exit_code is not None,
        ])
        if not instruments_ok:
            self.void_reasons.append("missing_instrument")

        has_no_audio = "--no-audio" in ARM_SPECS[self.arm]["flags"]
        af_no_audio_ok = bool(self.af_checkpoints) and all(
            a.get("in_standby") == "none" and a.get("in_active_tracks", 0) == 0 and a.get("in_frames", 0) == 0
            for a in self.af_checkpoints.values()
        )
        af30 = self.af_checkpoints.get("t30", {})
        if has_no_audio and not af_no_audio_ok:
            self.void_reasons.append("audio_capture_unexpected")
        if has_no_audio and ARM_SPECS[self.arm].get("require_stimulus_fps") and not ARM_SPECS[self.arm].get("muted"):
            if af30 and not (af30.get("out_standby") == "no" and af30.get("out_active_tracks", 0) >= 1):
                self.void_reasons.append("stimulus_out_standby_yes")

        last_stderr = self.scrcpy_nonfps_lines[-1] if self.scrcpy_nonfps_lines else (self.scrcpy_lines[-1] if self.scrcpy_lines else "none")
        g_note = f" | G_audio(valid={self.g_audio_check['valid']},frames={self.g_audio_check['frames']},tracks={self.g_audio_check['active_tracks']})" if self.g_audio_check else ""
        is_linkloss = (self.scrcpy_exit_code != 0 and not self.abort_reason) or any(
            ("Device disconnected" in ln or "Closing after device disconnection" in ln)
            for ln in self.scrcpy_lines
        )
        if self.void_reasons:
            verdict_tag = f"VOID({';'.join(self.void_reasons)})"
        elif is_linkloss:
            ll_file = STATE_DIR / f"linkloss_{self.arm}.count"
            cur_ll = int(ll_file.read_text().strip()) + 1 if ll_file.exists() else 1
            ll_file.write_text(str(cur_ll), encoding="utf-8")
            verdict_tag = f"LINKLOSS(count={cur_ll})"
        elif stalls > 0 or wm["loss_pct"] > 0.2 or p95 > 25.0 or wm["zero_fps"] > 0:
            verdict_tag = "STALL_FAIL"
        else:
            verdict_tag = "PASS"

        af_t30_str = f"out_standby={af30.get('out_standby','?')}(t={af30.get('out_active_tracks','?')}),in_standby={af30.get('in_standby','?')}(t={af30.get('in_active_tracks','?')},f={af30.get('in_frames','?')}),sys_mic_t={af30.get('sys_mic_tracks',0)}"
        no_audio_val = 1 if (has_no_audio and af_no_audio_ok) else 0
        ka_note = f" | keepalive=({self.keepalive_summary})" if self.keepalive_summary else ""
        cmd_sanitized = " ".join(sanitize_text(a) for a in scrcpy_argv)
        stall_disp = f"n/a(LINKLOSS,raw={stalls})" if is_linkloss else f"{stalls} (samples={len(wm['stalls_w'])}, timeouts={len(wm['tmo_w'])}, loss={wm['loss_pct']:.2f}%/{wm['total_pings']})"

        summary_line = (
            f"{self.arm} | R{self.run_num} | {verdict_tag} | win={int(warmup_s)}-{self.duration}s | stalls={stall_disp} | "
            f"max={max_rtt:.1f}ms | p50/p95={p50:.1f}/{p95:.1f}ms | print-fps min={fps_min_stall} zero_fps={wm['zero_fps']} | "
            f"{wifi_ap_str} | swlan0_stall={sw_rx_zero} | en0_in_min={mac_in_min}/s sw_rx={sw_rx_min}/s sw_tx={sw_tx_min}/s | "
            f"no_audio_expected={no_audio_val} AF@t30=[{af_t30_str}] | exit={self.scrcpy_exit_code} last='{last_stderr}'{g_note}{ka_note}"
        )

        def _fmt_af_all() -> str:
            out_parts = []
            for k in ("t0", "t30", "t90", "t180"):
                a = self.af_checkpoints.get(k)
                if a:
                    out_parts.append(f"{k}=(out:{a['out_standby']}/{a['out_active_tracks']}t,in:{a['in_standby']}/{a['in_active_tracks']}t/{a['in_frames']}f)")
                else:
                    out_parts.append(f"{k}=n/a")
            return " | ".join(out_parts)

        def _fmt_wifi_all() -> str:
            return " | ".join(f"{k}=[{self.wifi_checkpoints.get(k, 'n/a')}]" for k in ("t0", "t30", "t90", "t180"))

        lines = [
            f"# Link Matrix Report — Arm {self.arm} Run {self.run_num}",
            "",
            f"- **Arm:** `{self.arm}` ({ARM_SPECS[self.arm]['desc']}) | **Run:** `{self.run_num}` | **Duration:** `{self.duration}s`",
            f"- **Validity:** `{verdict_tag}` | **Instruments Complete:** `{'YES' if instruments_ok else 'NO'}` | **scrcpy exit:** `{self.scrcpy_exit_code}` | **LINKLOSS:** `{is_linkloss}`",
            f"- **Charging State:** `{', '.join(batt_states)}` | **Battery:** `{lvl_start}% -> {lvl_end}%`",
            f"- **Thermal Checkpoints:** `t0_pre=[{self.thermal_checkpoints.get('t0_pre', 'n/a')}]` | `t0=[{self.thermal_checkpoints.get('t0', 'n/a')}]` | `t30=[{self.thermal_checkpoints.get('t30', 'n/a')}]` | `t90=[{self.thermal_checkpoints.get('t90', 'n/a')}]` | `t180=[{self.thermal_checkpoints.get('t180', 'n/a')}]`",
            f"- **AudioFlinger (t0/t30/t90/t180):** `{_fmt_af_all()}`",
            f"- **Wi-Fi Policy (t0/t30/t90/t180):** `{_fmt_wifi_all()}`",
            f"- **scrcpy last non-fps line:** `{last_stderr}`",
            f"- **Command:** `{cmd_sanitized}`",
            "",
            "## Summary Line",
            f"`{summary_line}`",
            "",
            "## Instrument 1: 50 Hz Gateway ICMP",
            f"- Window: `t={int(warmup_s)}..{self.duration}s` | Replies: `{len(wm['rtts_w'])}` | Timeouts: `{len(wm['tmo_w'])}` (`{wm['loss_pct']:.2f}%` of `{wm['total_pings']}`) | Stall episodes (>500ms or timeout): `{stalls}` (`{len(wm['stalls_w'])}` samples)",
            f"- RTT p50 / p95 / max: `{p50:.1f}` / `{p95:.1f}` / `{max_rtt:.1f} ms`",
            "",
            "## Instrument 2: scrcpy --print-fps",
            f"- FPS samples (win): `{len(wm['fps_w'])}` (total `{len(self.fps_samples)}`) | Window min/median/max: `{min((f for _,f,_ in wm['fps_w']), default=0):.0f}` / `{pct(sorted(f for _,f,_ in wm['fps_w']), 0.5):.0f}` / `{max((f for _,f,_ in wm['fps_w']), default=0):.0f}` fps | `zero_fps={wm['zero_fps']}`",
            "",
            "## Instrument 3 & 4: Phone Thermal / Wi-Fi / 1s Counter Deltas",
            f"- Mac `{self.iface}` min in_pkts during window: `{mac_in_min}/s` (overall min `{mac_in_overall_min}/s`) | Phone `swlan0` 1s min deltas during window: `rx={sw_rx_min}/s`, `tx={sw_tx_min}/s`",
        ]
        if self.g_audio_check:
            lines += [
                "",
                "## Arm G Audio-Validity Check (t=30s)",
                f"- valid=`{self.g_audio_check['valid']}` | scrcpy_audio=`{self.g_audio_check['has_scrcpy_audio']}` | frames=`{self.g_audio_check['frames']}` | active_tracks=`{self.g_audio_check['active_tracks']}`",
                "```",
                sanitize_text(self.g_audio_check["block"]),
                "```",
            ]
        if self.phone_samples:
            last_p = self.phone_samples[-1]
            lines += ["", "### Latest Phone Wi-Fi & Thermal Snapshot", "```", *last_p["therm"], *last_p["wifi"], "```"]
        if self.logcat_lines:
            lines += ["", "### Correlated Logcat Bands (up to 60 lines)", "```", *[ln for _, ln in self.logcat_lines[:60]], "```"]
        lines += ["", "### scrcpy Non-FPS & Tail Lines", "```", *self.scrcpy_nonfps_lines[-15:], "---", *self.scrcpy_lines[-15:], "```"]

        report_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        print("\n" + summary_line, flush=True)
        print(f"Saved report -> {report_path}", flush=True)
        return report_path


def main() -> int:
    opts = parse_args(RAW_ARGS)
    if opts["self_test"]:
        return self_test()
    adb_bin, scrcpy_bin = discover_binaries()
    if not adb_bin or not scrcpy_bin:
        print(f"Missing binaries adb={adb_bin} scrcpy={scrcpy_bin}", file=sys.stderr)
        return 1
    serial = detect_wireless_serial(adb_bin)
    if not serial:
        print("ERROR: No online wireless ADB device found.", file=sys.stderr)
        return 1
    iface, gw_ip = detect_network_endpoints(serial)
    if not gw_ip:
        cand = serial.split(":", 1)[0]
        gw_ip = cand if re.match(r"^\d+\.\d+\.\d+\.\d+$", cand) else "127.0.0.1"
    runner = MatrixRunner(opts, adb_bin, scrcpy_bin, serial, iface, gw_ip)
    runner.run()
    return 7 if runner.abort_reason else 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
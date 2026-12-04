#!/bin/bash
# ==============================================================================
# AndroidBridge — Automatic Git-Tag Lag Bisector (A6)
# Double-clickable on macOS (.command). Builds BOTH Mac app and Android APK from
# each git tag (newest -> oldest) inside a temporary git worktree (never touches
# working tree), runs the 2-minute quick scrcpy test, stops at the first smooth
# tag, and ALWAYS restores your current Mac app + APK via exit traps.
#
# Usage:
#   Double-click in Finder           -> Auto-bisect tags newest -> oldest
#   ./tools/lag_bisect.command       -> Auto-bisect tags newest -> oldest
#   ./tools/lag_bisect.command --duration 60  -> Custom test duration per tag
#   ./tools/lag_bisect.command --dry-run      -> Verify git tags/worktree safely
# ==============================================================================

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

BISECT_TMP="$(mktemp -d "${TMPDIR:-/tmp}/ab_lag_bisect.XXXXXX")"
ACTIVE_WT_FILE="$BISECT_TMP/active_worktree"
BACKUP_APP_DIR="$BISECT_TMP/backup_app"
BACKUP_APK_FILE="$BISECT_TMP/backup_current.apk"
ADB_BIN_FILE="$BISECT_TMP/adb_bin"
INSTALL_SERIAL_FILE="$BISECT_TMP/install_serial"
MAC_WAS_RUNNING_FILE="$BISECT_TMP/mac_was_running"

bash_bisect_cleanup() {
  local rc=$?
  echo "[lag_bisect][trap] Cleaning temporary worktree and restoring current build..."
  pkill -x scrcpy >/dev/null 2>&1 || true
  pkill -x AndroidBridgeMac >/dev/null 2>&1 || true

  if [ -f "$ACTIVE_WT_FILE" ]; then
    local wt
    wt="$(cat "$ACTIVE_WT_FILE" 2>/dev/null || true)"
    if [ -n "$wt" ] && [ -d "$wt" ]; then
      git -C "$REPO_ROOT" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt" >/dev/null 2>&1 || true
    fi
  fi
  git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true

  if [ -d "$BACKUP_APP_DIR/AndroidBridge.app" ] && [ -w "/Applications" ]; then
    rm -rf "/Applications/AndroidBridge.app" >/dev/null 2>&1 || true
    ditto "$BACKUP_APP_DIR/AndroidBridge.app" "/Applications/AndroidBridge.app" >/dev/null 2>&1 || true
    echo "[lag_bisect][trap] Restored /Applications/AndroidBridge.app"
  fi

  if [ -f "$BACKUP_APK_FILE" ] && [ -f "$ADB_BIN_FILE" ]; then
    local adb_b ser
    adb_b="$(cat "$ADB_BIN_FILE" 2>/dev/null || true)"
    ser="$(cat "$INSTALL_SERIAL_FILE" 2>/dev/null || true)"
    if [ -n "$adb_b" ] && [ -x "$adb_b" ] && [ -n "$ser" ]; then
      "$adb_b" -s "$ser" install -r -d "$BACKUP_APK_FILE" >/dev/null 2>&1 || true
      "$adb_b" -s "$ser" shell am start-foreground-service -n com.androidbridge/.service.BridgeService >/dev/null 2>&1 || true
      echo "[lag_bisect][trap] Restored current working-tree APK on device"
    fi
  fi

  if [ -f "$MAC_WAS_RUNNING_FILE" ] && [ -d "/Applications/AndroidBridge.app" ]; then
    open -g "/Applications/AndroidBridge.app" >/dev/null 2>&1 || true
  fi

  rm -rf "$BISECT_TMP" >/dev/null 2>&1 || true
  return "$rc"
}
trap bash_bisect_cleanup EXIT INT TERM HUP

PYTHON_BIN=""
for py in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3 "$(command -v python3 2>/dev/null || true)"; do
  if [ -n "$py" ] && [ -x "$py" ]; then
    PYTHON_BIN="$py"
    break
  fi
done

if [ -z "$PYTHON_BIN" ]; then
  echo "[lag_bisect] ERROR: python3 not found." >&2
  exit 1
fi

"$PYTHON_BIN" - "$REPO_ROOT" "$BISECT_TMP" "$@" <<'PYEOF'
from __future__ import annotations
import datetime as dt
import glob
import hashlib
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import time
from pathlib import Path

REPO_ROOT = Path(sys.argv[1]).resolve()
BISECT_TMP = Path(sys.argv[2]).resolve()
RAW_ARGS = sys.argv[3:]

ACTIVE_WT_FILE = BISECT_TMP / "active_worktree"
BACKUP_APP_DIR = BISECT_TMP / "backup_app"
BACKUP_APK_FILE = BISECT_TMP / "backup_current.apk"
ADB_BIN_FILE = BISECT_TMP / "adb_bin"
INSTALL_SERIAL_FILE = BISECT_TMP / "install_serial"
MAC_WAS_RUNNING_FILE = BISECT_TMP / "mac_was_running"

HOME_STR = os.path.expanduser("~")


def now_hms() -> str:
    return dt.datetime.now().strftime("%H:%M:%S")


def log(msg: str) -> None:
    print(f"[{now_hms()}] {msg}", flush=True)


def mask_serial(serial: str) -> str:
    if not serial:
        return "<none>"
    h = hashlib.sha256(serial.encode("utf-8", errors="ignore")).hexdigest()[:6]
    return f"<serial-{h}>"


def sanitize_text(text: str) -> str:
    out = text or ""
    if HOME_STR and HOME_STR != "/":
        out = out.replace(HOME_STR, "~")
    out = re.sub(r"\b(?:\d{1,3}\.){3}\d{1,3}\b", lambda m: ".".join(m.group(0).split(".")[:3]) + ".xxx", out)
    return out


def run_cmd(
    argv: list[str],
    cwd: Path | None = None,
    timeout: float = 30.0,
) -> tuple[int, str, str, bool]:
    try:
        proc = subprocess.Popen(
            argv,
            cwd=str(cwd) if cwd else None,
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
                out, err = proc.communicate(timeout=2.0)
            except Exception:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except Exception:
                    proc.kill()
                out, err = "", ""
            return 124, out or "", err or "", True
    except FileNotFoundError:
        return 127, "", f"not found: {argv[0]}", False
    except Exception as exc:
        return 1, "", str(exc), False


def find_bin(candidates: list[str]) -> str:
    for c in candidates:
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return ""


def parse_args(args: list[str]) -> tuple[int, bool, bool]:
    test_sec = 120
    dry_run = False
    no_wait = False
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--dry-run":
            dry_run = True
        elif a in ("--yes", "--no-wait", "-y"):
            no_wait = True
        elif a in ("--duration", "-d") and i + 1 < len(args):
            try:
                test_sec = max(5, int(args[i + 1]))
            except ValueError:
                pass
            i += 1
        i += 1
    return test_sec, dry_run, no_wait


def list_tags_newest_first() -> list[str]:
    # Walk commits in topological newest-to-oldest order so same-second tags still sort newest -> oldest
    rc, out, _, _ = run_cmd(
        ["git", "for-each-ref", "--sort=-creatordate", "--sort=-version:refname", "--format=%(refname:short)", "refs/tags"],
        cwd=REPO_ROOT,
        timeout=8.0,
    )
    if rc != 0:
        return []
    return [t.strip() for t in out.splitlines() if t.strip() and t.strip() != "pre-lag-fix"]


def build_tag_in_worktree(wt_dir: Path) -> tuple[bool, Path | None, Path | None, str]:
    # 1. Build Android APK
    gradlew = wt_dir / "android" / "gradlew"
    if not gradlew.is_file():
        return False, None, None, "android/gradlew missing in tag"
    os.chmod(gradlew, 0o755)
    rc_a, out_a, err_a, to_a = run_cmd([str(gradlew), "assembleDebug"], cwd=wt_dir / "android", timeout=360.0)
    apk_path = wt_dir / "android/app/build/outputs/apk/debug/app-debug.apk"
    if rc_a != 0 or not apk_path.is_file():
        tail = ((err_a or out_a).strip().splitlines() or ["apk build failed"])[-1]
        return False, None, None, f"APK build failed (timeout={to_a}): {tail[:120]}"

    # 2. Build Mac App inside isolated worktree DerivedData (never touches main working tree!)
    derived_dir = wt_dir / ".bisect_derived"
    macos_dir = wt_dir / "macos"
    if (macos_dir / "project.yml").is_file() and shutil.which("xcodegen"):
        rc_xg, _, err_xg, _ = run_cmd(["xcodegen", "generate"], cwd=macos_dir, timeout=45.0)
        if rc_xg != 0:
            return False, apk_path, None, f"xcodegen failed: {err_xg.strip()[:120]}"

    xcodeproj = next(macos_dir.glob("*.xcodeproj"), None)
    if not xcodeproj:
        return False, apk_path, None, "no .xcodeproj found in macos/"

    rc_m, out_m, err_m, to_m = run_cmd(
        [
            "xcodebuild",
            "-project",
            str(xcodeproj),
            "-scheme",
            "AndroidBridgeMac",
            "-configuration",
            "Release",
            "-derivedDataPath",
            str(derived_dir),
            "CODE_SIGN_IDENTITY=-",
            "CODE_SIGNING_REQUIRED=NO",
            "CODE_SIGNING_ALLOWED=NO",
            "build",
        ],
        cwd=macos_dir,
        timeout=360.0,
    )
    built_apps = list(derived_dir.glob("Build/Products/Release/*.app"))
    if rc_m != 0 or not built_apps:
        tail = ((err_m or out_m).strip().splitlines() or ["macOS build failed"])[-1]
        return False, apk_path, None, f"macOS build failed (timeout={to_m}): {tail[:120]}"

    app_bundle = built_apps[0]
    run_cmd(["codesign", "--force", "--deep", "--sign", "-", str(app_bundle)], timeout=20.0)
    return True, apk_path, app_bundle, "OK"


def run_quick_scrcpy_check(scrcpy_bin: str, adb_bin: str, serial: str, duration_sec: int, label: str) -> dict:
    run_cmd([adb_bin, "-s", serial, "shell", "input", "keyevent", "224"], timeout=4.0)
    argv = [
        scrcpy_bin,
        "-s",
        serial,
        "--video-bit-rate=8M",
        "--max-fps=60",
        "--print-fps",
        f"--window-title=LagBisect-{label}",
    ]
    proc = subprocess.Popen(
        argv,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        bufsize=1,
        start_new_session=True,
    )
    fps_re = re.compile(r"(?:INFO:\s*)?(\d+(?:\.\d+)?)\s*fps(?:\s*\(\+(\d+)\s*frames?\s*skipped\))?", re.IGNORECASE)
    fps_vals: list[float] = []
    skipped_total = 0
    skipped_bursts = 0
    t_start = time.time()

    try:
        assert proc.stdout is not None
        while (time.time() - t_start) < duration_sec:
            line = proc.stdout.readline()
            if not line:
                if proc.poll() is not None:
                    break
                continue
            m = fps_re.search(line.strip())
            if m:
                v = float(m.group(1))
                sk = int(m.group(2)) if m.group(2) else 0
                fps_vals.append(v)
                skipped_total += sk
                if sk > 0:
                    skipped_bursts += 1
    finally:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except Exception:
            proc.terminate()
        try:
            proc.wait(timeout=2.0)
        except Exception:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except Exception:
                proc.kill()

    under_30 = sum(1 for v in fps_vals if v < 30.0)
    high_motion = sum(1 for v in fps_vals if v >= 30.0)
    static_idle = (high_motion < max(3, int(0.10 * len(fps_vals)))) and skipped_bursts == 0
    active_stalls = under_30 if not static_idle else sum(1 for v in fps_vals if 0.0 < v < 30.0) + skipped_bursts
    avg_fps = round(statistics.mean(fps_vals), 1) if fps_vals else 0.0
    return {
        "samples": len(fps_vals),
        "under_30": under_30,
        "active_stalls": active_stalls,
        "skipped_total": skipped_total,
        "skipped_bursts": skipped_bursts,
        "avg_fps": avg_fps,
        "static_idle": static_idle,
        "smooth": (len(fps_vals) >= 5 and active_stalls == 0 and skipped_bursts == 0),
    }


def auto_detect_drive_dir() -> Path | None:
    for pat in (
        os.path.expanduser("~/Library/CloudStorage/GoogleDrive-*/My Drive/AndroidBridge — Shared Workspace"),
        os.path.expanduser("~/Library/CloudStorage/GoogleDrive-*/My Drive/AndroidBridge — AI Sync"),
        os.path.expanduser("~/Library/CloudStorage/GoogleDrive-*/My Drive/AndroidBridge*"),
        "/Volumes/GoogleDrive/My Drive/AndroidBridge*",
    ):
        matches = [m for m in sorted(glob.glob(pat)) if os.path.isdir(m)]
        if matches:
            return Path(matches[0])
    return None


def main() -> int:
    test_sec, dry_run, no_wait = parse_args(RAW_ARGS)
    tags = list_tags_newest_first()
    est_per_tag_min = round((150 + test_sec) / 60.0, 1)
    est_total_min = round(max(1, len(tags)) * est_per_tag_min + 3.0, 0)

    log("==================================================================")
    log("AndroidBridge Automatic Git-Tag Lag Bisector (A6)")
    log(f"Found {len(tags)} git tag(s) (newest -> oldest): {', '.join(tags[:12]) or 'none'}")
    log(f"WARNING — ESTIMATED TOTAL RUN TIME: up to ~{int(est_total_min)} minutes worst-case")
    log(f"(~{est_per_tag_min} min per tag = Mac+APK build + {test_sec}s test; stops early at first smooth tag).")
    log("Your working tree will NOT be modified, and your current Mac app + APK will be restored at the end.")
    log("==================================================================")

    if dry_run:
        if not (REPO_ROOT / ".git").exists():
            log("Dry-run: no .git repo in current directory; syntax & argument pipeline verified.")
            return 0
        if tags:
            wt = BISECT_TMP / "dryrun_wt"
            ACTIVE_WT_FILE.write_text(str(wt), encoding="utf-8")
            rc, _, err, _ = run_cmd(["git", "worktree", "add", "--detach", str(wt), tags[0]], cwd=REPO_ROOT, timeout=15.0)
            run_cmd(["git", "worktree", "remove", "--force", str(wt)], cwd=REPO_ROOT, timeout=15.0)
            ACTIVE_WT_FILE.unlink(missing_ok=True)
            log(f"Dry-run worktree check on {tags[0]}: rc={rc} {err.strip()}")
        else:
            log("Dry-run: git repo reachable, 0 tags currently present.")
        return 0

    if not tags:
        log("ERROR: No git tags found in repository to bisect.")
        return 1

    if not no_wait:
        log("Starting automatically in 8 seconds (press Ctrl+C now to cancel)...")
        time.sleep(8.0)

    adb_bin = find_bin(
        [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            os.path.expanduser("~/Library/Android/sdk/platform-tools/adb"),
            shutil.which("adb") or "",
        ]
    )
    scrcpy_bin = find_bin(["/opt/homebrew/bin/scrcpy", "/usr/local/bin/scrcpy", shutil.which("scrcpy") or ""])
    if not adb_bin or not scrcpy_bin:
        log("ERROR: adb or scrcpy not found.")
        return 1
    ADB_BIN_FILE.write_text(adb_bin, encoding="utf-8")

    _, dev_out, _, _ = run_cmd([adb_bin, "devices", "-l"], timeout=8.0)
    usb_ser = ""
    wifi_ser = ""
    for ln in dev_out.splitlines()[1:]:
        parts = ln.strip().split()
        if len(parts) >= 2 and parts[1] == "device":
            s = parts[0]
            if "usb:" in ln or (":" not in s and "._adb-tls-" not in s):
                usb_ser = usb_ser or s
            else:
                wifi_ser = wifi_ser or s

    cast_serial = wifi_ser or usb_ser
    install_serial = usb_ser or wifi_ser
    if not cast_serial or not install_serial:
        log("ERROR: No connected ADB device in 'device' state.")
        return 1
    INSTALL_SERIAL_FILE.write_text(install_serial, encoding="utf-8")

    # Backup current Mac app + current working-tree APK so trap restores 100%
    _, pg_out, _, _ = run_cmd(["pgrep", "-x", "AndroidBridgeMac"], timeout=3.0)
    if pg_out.strip():
        MAC_WAS_RUNNING_FILE.write_text("1", encoding="utf-8")
    run_cmd(["pkill", "-x", "AndroidBridgeMac"], timeout=3.0)

    if os.path.isdir("/Applications/AndroidBridge.app"):
        BACKUP_APP_DIR.mkdir(parents=True, exist_ok=True)
        run_cmd(["ditto", "/Applications/AndroidBridge.app", str(BACKUP_APP_DIR / "AndroidBridge.app")], timeout=30.0)

    existing_apk = REPO_ROOT / "android/app/build/outputs/apk/debug/app-debug.apk"
    if not existing_apk.is_file():
        log("Building backup of current working-tree APK so we can restore cleanly afterward...")
        run_cmd([str(REPO_ROOT / "android/gradlew"), "assembleDebug"], cwd=REPO_ROOT / "android", timeout=300.0)
    if existing_apk.is_file():
        shutil.copy2(existing_apk, BACKUP_APK_FILE)

    rows: list[dict] = []
    first_smooth_tag: str | None = None
    prev_bad_tag: str | None = None

    for tag in tags:
        log(f"--- Testing tag `{tag}` ---")
        wt_dir = BISECT_TMP / f"wt_{re.sub(r'[^A-Za-z0-9_.-]', '_', tag)}"
        ACTIVE_WT_FILE.write_text(str(wt_dir), encoding="utf-8")
        rc_wt, _, err_wt, _ = run_cmd(["git", "worktree", "add", "--detach", str(wt_dir), tag], cwd=REPO_ROOT, timeout=25.0)
        if rc_wt != 0:
            rows.append({"tag": tag, "status": f"WORKTREE_ERR ({err_wt.strip()[:80]})"})
            continue

        try:
            ok, apk_p, app_p, build_msg = build_tag_in_worktree(wt_dir)
            if not ok or not apk_p or not app_p:
                log(f"Tag {tag} build skipped/failed: {build_msg}")
                rows.append({"tag": tag, "status": build_msg})
                continue

            rc_in, _, err_in, _ = run_cmd([adb_bin, "-s", install_serial, "install", "-r", "-d", str(apk_p)], timeout=60.0)
            if rc_in != 0:
                rows.append({"tag": tag, "status": f"APK_INSTALL_ERR ({err_in.strip()[:80]})"})
                continue

            run_cmd([adb_bin, "-s", install_serial, "shell", "am", "start-foreground-service", "-n", "com.androidbridge/.service.BridgeService"], timeout=6.0)
            run_cmd(["pkill", "-x", "AndroidBridgeMac"], timeout=3.0)
            run_cmd(["open", "-g", str(app_p)], timeout=6.0)
            time.sleep(3.0)

            res = run_quick_scrcpy_check(scrcpy_bin, adb_bin, cast_serial, test_sec, tag)
            run_cmd(["pkill", "-x", "AndroidBridgeMac"], timeout=3.0)
            rows.append({"tag": tag, "status": "TESTED", **res})
            log(
                f"Tag {tag}: <30fps={res['under_30']} active_stalls={res['active_stalls']} "
                f"skipped={res['skipped_total']} avg_fps={res['avg_fps']} smooth={res['smooth']}"
            )
            if res["smooth"]:
                first_smooth_tag = tag
                break
            prev_bad_tag = tag
        finally:
            run_cmd(["git", "worktree", "remove", "--force", str(wt_dir)], cwd=REPO_ROOT, timeout=25.0)
            ACTIVE_WT_FILE.unlink(missing_ok=True)

    ts_slug = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
    reports_dir = REPO_ROOT / "reports"
    reports_dir.mkdir(parents=True, exist_ok=True)
    report_path = reports_dir / f"lag_bisect_{ts_slug}.md"

    md: list[str] = [
        f"# AndroidBridge Git-Tag Lag Bisect Report (`{ts_slug}`)",
        "",
        f"- **Cast Transport Tested:** `{mask_serial(cast_serial)}` (`{test_sec}s` per tag)",
        f"- **First Smooth Tag Found:** `{first_smooth_tag or 'NONE (all tested tags stalled)'}`",
        f"- **Earliest Bad Tag Above Smooth Tag:** `{prev_bad_tag or 'HEAD'}`",
        "",
        "## Tag Results (Newest -> Oldest)",
        "",
        "| Tag | Build / Run Status | `<30 fps` Readings | Active Stalls | Skipped Frames | Avg FPS | Verdict |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | :--- |",
    ]
    for r in rows:
        if r["status"] != "TESTED":
            md.append(f"| `{r['tag']}` | `{sanitize_text(r['status'])}` | — | — | — | — | `SKIPPED` |")
        else:
            md.append(
                f"| `{r['tag']}` | `OK` | `{r['under_30']}` | `{r['active_stalls']}` | `{r['skipped_total']}` | `{r['avg_fps']}` | "
                f"`{'SMOOTH' if r['smooth'] else 'STALLED'}` |"
            )

    if first_smooth_tag:
        bad_ref = prev_bad_tag or "HEAD"
        _, log_out, _, _ = run_cmd(["git", "log", "--oneline", f"{first_smooth_tag}..{bad_ref}"], cwd=REPO_ROOT, timeout=10.0)
        _, diff_out, _, _ = run_cmd(["git", "diff", "--stat", f"{first_smooth_tag}..{bad_ref}"], cwd=REPO_ROOT, timeout=10.0)
        md.extend(
            [
                "",
                f"## Commits Between `{first_smooth_tag}` (Smooth) and `{bad_ref}` (First Bad)",
                "```text",
                sanitize_text(log_out.strip() or "(no commits)"),
                "```",
                "",
                "## Diff Stat",
                "```text",
                sanitize_text(diff_out.strip() or "(no diff)"),
                "```",
            ]
        )

    report_text = "\n".join(md) + "\n"
    report_path.write_text(report_text, encoding="utf-8")

    drive_dir = auto_detect_drive_dir()
    if drive_dir and drive_dir.is_dir():
        try:
            (drive_dir / "reports").mkdir(parents=True, exist_ok=True)
            shutil.copy2(report_path, drive_dir / "reports" / report_path.name)
            shutil.copy2(report_path, drive_dir / report_path.name)
        except Exception:
            pass

    log(f"Bisect report written to: {sanitize_text(str(report_path))}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF

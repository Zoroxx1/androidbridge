#!/usr/bin/env python3
"""
Deterministic, stdlib-only full-repo snapshot generator for AndroidBridge.
Writes 4 O(1)-indexed markdown snapshots into <repo>/.bridge_snapshots/:
  - 00_Repo_Manifest_and_Health.md  (< 25 KB summary, manifest, symbols, doctor telemetry)
  - 01_Android_Full_Snapshot.md     (100% of Android files + root Gradle with L0001 line numbers & exact char offsets)
  - 02_MacOS_Full_Snapshot.md       (100% of macOS, tools, and root docs/configs with L0001 line numbers & exact char offsets)
  - AndroidBridge_Codebase_Snapshot.md (combined full-repo line-numbered snapshot)
"""

from __future__ import annotations

import argparse
import datetime
import glob
import hashlib
import os
import re
import shutil
import sys
from pathlib import Path

SKIP_DIRS = {
    ".git",
    ".gradle",
    ".idea",
    ".build",
    "build",
    "DerivedData",
    ".bridge_snapshots",
    ".bridge_telemetry",
    "__pycache__",
    "node_modules",
}

BINARY_EXTS = {
    ".png", ".jpg", ".jpeg", ".webp", ".gif", ".icns", ".ico",
    ".jar", ".apk", ".aab", ".so", ".dylib", ".a", ".o",
    ".zip", ".tar", ".gz", ".pdf", ".ttf", ".otf", ".dmg",
    ".xcframework", ".car", ".nib",
}

SECRET_EXACT = {"local.properties", "google-services.json"}
SECRET_EXTS = {".keystore", ".jks", ".p12", ".pem", ".key"}

TEXT_EXTS = {
    ".kt", ".java", ".swift", ".c", ".h", ".m", ".mm", ".metal",
    ".xml", ".gradle", ".kts", ".toml", ".yml", ".yaml", ".plist",
    ".entitlements", ".pro", ".sh", ".py", ".md", ".json", ".txt",
    ".gitignore", ".properties", ".ts", ".tsx", ".css", ".html",
}

LANG_MAP = {
    ".kt": "kotlin",
    ".java": "java",
    ".swift": "swift",
    ".c": "c",
    ".h": "c",
    ".m": "objc",
    ".mm": "objcpp",
    ".metal": "metal",
    ".xml": "xml",
    ".gradle": "groovy",
    ".kts": "kotlin",
    ".toml": "toml",
    ".yml": "yaml",
    ".yaml": "yaml",
    ".plist": "xml",
    ".entitlements": "xml",
    ".pro": "text",
    ".sh": "bash",
    ".py": "python",
    ".md": "markdown",
    ".json": "json",
    ".txt": "text",
    ".gitignore": "text",
    ".properties": "properties",
    ".ts": "typescript",
    ".tsx": "tsx",
    ".css": "css",
    ".html": "html",
}

SYMBOL_RE = re.compile(
    r"^\s*(?:(?:public|private|internal|fileprivate|open|protected|sealed|data|abstract|final|override)\s+)*"
    r"(class|object|interface|actor|struct|enum)\s+([A-Za-z_][A-Za-z0-9_]*)"
)


def is_secret_or_binary(rel_path: str, name: str) -> bool:
    low = name.lower()
    if low in SECRET_EXACT or low.startswith(".env"):
        return True
    ext = Path(name).suffix.lower()
    if ext in SECRET_EXTS or ext in BINARY_EXTS:
        return True
    if ext not in TEXT_EXTS and low != ".gitignore" and name != "gradlew":
        return True
    return False


def should_skip_dir(rel_dir: str, dir_name: str) -> bool:
    if dir_name in SKIP_DIRS:
        return True
    if rel_dir.endswith(".xcodeproj/project.xcworkspace") or rel_dir.endswith(".xcodeproj/xcuserdata"):
        return True
    return False


def format_numbered_block(rel_path: str, text: str) -> tuple[str, int]:
    ext = Path(rel_path).suffix.lower()
    lang = LANG_MAP.get(ext, "")
    lines = text.splitlines()
    numbered = "\n".join(f"L{i:04d}: {line}" for i, line in enumerate(lines, 1))
    fence = "````" if ext == ".md" else "```"
    block = f"## `{rel_path}`\n\n{fence}{lang}\n{numbered}\n{fence}\n\n"
    return block, len(lines)


def extract_symbols(rel_path: str, text: str) -> list[str]:
    if not rel_path.endswith((".kt", ".swift")):
        return []
    out: list[str] = []
    for line in text.splitlines():
        m = SYMBOL_RE.match(line)
        if m:
            out.append(f"{m.group(1)} {m.group(2)}")
    return out[:20]


def build_indexed_snapshot(title: str, now_ist: str, entries: list[dict]) -> tuple[str, dict[str, tuple[int, int]]]:
    """Builds a snapshot with exact 0-based Python Unicode char offsets (Start Char..End Char)."""
    header_top = f"# {title}\n\n- **Synced:** {now_ist}\n- **Files:** {len(entries)}\n\n## Character Offset Index\n\n"

    # Iterative stabilization (converges in 2 passes since index table width stabilizes immediately).
    offsets: dict[str, tuple[int, int]] = {e["rel"]: (0, 0) for e in entries}
    final_doc = ""
    for _ in range(4):
        table_lines = ["| File | Lines | Start Char | End Char | SHA-256 (12) |", "| :--- | ---: | ---: | ---: | :--- |"]
        for e in entries:
            sc, ec = offsets[e["rel"]]
            table_lines.append(f"| `{e['rel']}` | {e['lines']} | {sc} | {ec} | `{e['sha12']}` |")
        prefix = header_top + "\n".join(table_lines) + "\n\n"

        parts = [prefix]
        cursor = len(prefix)
        new_offsets: dict[str, tuple[int, int]] = {}
        for e in entries:
            block = e["block"]
            start_c = cursor
            end_c = cursor + len(block)
            new_offsets[e["rel"]] = (start_c, end_c)
            parts.append(block)
            cursor = end_c

        final_doc = "".join(parts)
        if new_offsets == offsets:
            break
        offsets = new_offsets

    return final_doc, offsets


def auto_detect_drive_dir() -> Path | None:
    pattern = os.path.expanduser("~/Library/CloudStorage/GoogleDrive-*/My Drive/AndroidBridge — Shared Workspace")
    matches = sorted(glob.glob(pattern))
    return Path(matches[0]) if matches else None


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate O(1)-indexed AndroidBridge codebase snapshots.")
    parser.add_argument("--drive-dir", type=str, default=None, help="Optional Google Drive Desktop target directory.")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    out_dir = repo_root / ".bridge_snapshots"
    telemetry_dir = repo_root / ".bridge_telemetry"
    out_dir.mkdir(parents=True, exist_ok=True)

    ist = datetime.timezone(datetime.timedelta(hours=5, minutes=30))
    now_ist = datetime.datetime.now(ist).strftime("%Y-%m-%d %H:%M:%S IST")

    android_entries: list[dict] = []
    macos_entries: list[dict] = []
    skipped_entries: list[dict] = []

    for dp, dns, fns in os.walk(repo_root):
        rel_dp = os.path.relpath(dp, repo_root)
        if rel_dp == ".":
            rel_dp = ""
        kept_dirs = []
        for d in sorted(dns):
            child_rel = f"{rel_dp}/{d}" if rel_dp else d
            if not should_skip_dir(child_rel, d):
                kept_dirs.append(d)
        dns[:] = kept_dirs

        for fn in sorted(fns):
            full = Path(dp) / fn
            rel = f"{rel_dp}/{fn}" if rel_dp else fn
            try:
                size = full.stat().st_size
            except OSError:
                continue

            if is_secret_or_binary(rel, fn):
                skipped_entries.append({"rel": rel, "bytes": size})
                continue

            try:
                raw_bytes = full.read_bytes()
                text = raw_bytes.decode("utf-8", errors="replace")
            except OSError:
                skipped_entries.append({"rel": rel, "bytes": size})
                continue

            sha12 = hashlib.sha256(raw_bytes).hexdigest()[:12]
            block, line_count = format_numbered_block(rel, text)
            entry = {
                "rel": rel,
                "lines": line_count,
                "bytes": size,
                "sha12": sha12,
                "block": block,
                "symbols": extract_symbols(rel, text),
            }

            if rel.startswith("android/") or rel in ("build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", "gradle.properties"):
                android_entries.append(entry)
            else:
                macos_entries.append(entry)

    android_doc, android_offsets = build_indexed_snapshot("AndroidBridge — 01 Android Full Snapshot", now_ist, android_entries)
    macos_doc, macos_offsets = build_indexed_snapshot("AndroidBridge — 02 macOS & Tools Full Snapshot", now_ist, macos_entries)
    combined_doc, _ = build_indexed_snapshot(
        "AndroidBridge — Synced Codebase Snapshot (Full Repo)",
        now_ist,
        android_entries + macos_entries,
    )

    (out_dir / "01_Android_Full_Snapshot.md").write_text(android_doc, encoding="utf-8")
    (out_dir / "02_MacOS_Full_Snapshot.md").write_text(macos_doc, encoding="utf-8")
    (out_dir / "AndroidBridge_Codebase_Snapshot.md").write_text(combined_doc, encoding="utf-8")

    # Build 00_Repo_Manifest_and_Health.md (keep compact < 25 KB)
    m_lines = [
        "# AndroidBridge — 00 Repo Manifest & Health",
        "",
        f"- **Synced:** {now_ist}",
        f"- **Repo Root:** `{repo_root}`",
        f"- **Android Snapshot:** `01_Android_Full_Snapshot.md` ({len(android_entries)} files, {len(android_doc):,} chars)",
        f"- **macOS/Tools Snapshot:** `02_MacOS_Full_Snapshot.md` ({len(macos_entries)} files, {len(macos_doc):,} chars)",
        f"- **Skipped Binary/Local Files:** {len(skipped_entries)}",
        "",
        "## File Inventory & O(1) Character Offsets",
        "",
        "| Relative Path | Snapshot | Lines | Bytes | Start Char | End Char | SHA-256 (12) |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | :--- |",
    ]
    for e in android_entries:
        sc, ec = android_offsets[e["rel"]]
        m_lines.append(f"| `{e['rel']}` | `01_Android` | {e['lines']} | {e['bytes']} | {sc} | {ec} | `{e['sha12']}` |")
    for e in macos_entries:
        sc, ec = macos_offsets[e["rel"]]
        m_lines.append(f"| `{e['rel']}` | `02_MacOS` | {e['lines']} | {e['bytes']} | {sc} | {ec} | `{e['sha12']}` |")
    for s in skipped_entries[:40]:
        m_lines.append(f"| `{s['rel']}` | `SKIPPED_BINARY_OR_LOCAL` | — | {s['bytes']} | — | — | — |")
    if len(skipped_entries) > 40:
        m_lines.append(f"| *(+{len(skipped_entries) - 40} more skipped binary/local files)* | `SKIPPED` | — | — | — | — | — |")

    m_lines.extend(["", "## Symbol Index (`.kt` / `.swift`)", ""])
    for e in android_entries + macos_entries:
        if e["symbols"]:
            m_lines.append(f"- `{e['rel']}`: " + ", ".join(f"`{sym}`" for sym in e["symbols"]))

    offline_path = telemetry_dir / "offline_doctor.md"
    if offline_path.is_file():
        m_lines.extend(["", "---", "", offline_path.read_text(encoding="utf-8", errors="replace").strip()])

    live_path = telemetry_dir / "live_doctor.md"
    if live_path.is_file():
        m_lines.extend(["", "---", "", live_path.read_text(encoding="utf-8", errors="replace").strip()])

    manifest_text = "\n".join(m_lines) + "\n"
    if len(manifest_text.encode("utf-8")) > 24_500:
        manifest_text = manifest_text[:24_000] + "\n\n*(truncated to stay under 25 KB budget)*\n"

    (out_dir / "00_Repo_Manifest_and_Health.md").write_text(manifest_text, encoding="utf-8")

    drive_target = Path(args.drive_dir) if args.drive_dir else auto_detect_drive_dir()
    if drive_target and drive_target.is_dir():
        for fname in (
            "00_Repo_Manifest_and_Health.md",
            "01_Android_Full_Snapshot.md",
            "02_MacOS_Full_Snapshot.md",
            "AndroidBridge_Codebase_Snapshot.md",
        ):
            shutil.copy2(out_dir / fname, drive_target / fname)
        print(f"Copied 4 snapshots to Google Drive Desktop folder: {drive_target}")
    else:
        print("Google Drive Desktop mount not found; snapshots written to .bridge_snapshots/ (upload via Drive API).")

    for fname in (
        "00_Repo_Manifest_and_Health.md",
        "01_Android_Full_Snapshot.md",
        "02_MacOS_Full_Snapshot.md",
        "AndroidBridge_Codebase_Snapshot.md",
    ):
        p = out_dir / fname
        print(f"  {fname}: {p.stat().st_size:,} bytes")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())

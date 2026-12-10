# AndroidBridge — Antigravity Implementation Guide

**Branch:** `arena/fe6407fb-androidbridge`  
**Base:** `13e9e89bc88614933d6c6a2848dc5ef6ab91f932` of `main`  
**Status:** Active — carry all work on this branch only.

This guide tells Antigravity what is **done**, what is **remaining**, and how to execute each remaining item from the `ANDROIDBRIDGE_MASTER_SPEC.md`. The golden rule from the spec: **never edit, skip, or delete existing tests** (`macos/Tests/CastMappingTests`), and **benchmark before & after every change using `bench.py`**.

---

## ✅ DONE — already committed & pushed

**Commit:** `b17e826` — `fix(clipboard): instant background phone-to-Mac clipboard sync via accessibility copy detection`

### Files changed
| File | Change |
|---|---|
| `android/app/src/main/res/xml/accessibility_service_config.xml` | Enabled `typeNotificationStateChanged\|typeViewClicked` so the accessibility service receives copy-to-clipboard system events |
| `android/app/src/main/java/com/androidbridge/service/BridgeAccessibilityService.kt` | Implemented `onAccessibilityEvent` to detect "Copied to clipboard" toast (`TYPE_NOTIFICATION_STATE_CHANGED`) and Copy button clicks (`TYPE_VIEW_CLICKED`), then immediately forward via `tryReadAndForwardClipboard()`; added 1.5s cooldown |

### What this fixes (spec §2.1 — #1 Priority Bug)
On Android 10–16, `ClipboardManager.OnPrimaryClipChangedListener` is silently blocked for background apps unless the app has window focus. The `BridgeAccessibilityService` is bound by the system in the background, so copy detection now works **without opening the app** — phone→Mac clipboard sync is instantaneous (< 150 ms target) over Wi-Fi, Mobile Hotspot, and P2P.

### Guards preserved (SEC-04)
All existing guards in `tryReadAndForwardClipboard()` still apply: `EXTRA_IS_SENSITIVE` password filtering, timestamp dedupe, connection & feature-toggle gating, echo suppression, external-cast gating.

---

## 📋 REMAINING WORK — ordered by spec section

### Spec §1 — Build Reproducibility, Test Coverage, Distribution, God-Files, Repo Hygiene

| # | Item | What to do | Priority |
|---|------|-----------|----------|
| 1.1 | Commit `gradle-wrapper.jar` | `android/gradle/wrapper/gradle-wrapper.jar` is untracked/missing; fresh clones fail `./gradlew`. Commit it. | High |
| 1.2 | GitHub Actions CI | Add `.github/workflows/` for Android (`assembleDebug` + unit tests) and macOS (`swift test` / `xcodebuild`). | High |
| 1.3 | Android unit/protocol tests | Add suites for pairing handshake, path-traversal guards, protocol framing, reconnect state machine. **Do not touch existing `macos/Tests/CastMappingTests`.** | High |
| 1.4 | Bundle scrcpy + adb | Copy into `macos/AndroidBridgeMac.app/Contents/Helpers/` instead of hardcoding `/opt/homebrew` paths. | Medium |
| 1.5 | CODE_SIGN_IDENTITY | Set persistent value in `macos/project.yml` (self-signed cert or Developer ID + notarization) so TCC Automation (`-1743`) survives rebuilds. | High |
| 1.6 | Sparkle auto-update | Integrate Sparkle EdDSA auto-updates. | Medium |
| 1.7 | CoreMediaIO CMIOExtension | Migrate legacy `macos/AndroidBridgeCamera` DAL plugin to native `CMIOExtension` system extension. | Medium |
| 1.8 | Decompose god-files | Split `BridgeAgentService.kt` (~2,379 lines), `ScreenMirrorWindow.swift` (~2,043), `TransferEngine.swift` (~1,924), `DragBridgeController.swift` (~1,900) into focused modules. | Medium |
| 1.9 | Archive `reports/` | 100+ files in `reports/` bloat `main`. Move out of `main` (archive or git-lfs). | Low |

### Spec §2 — Critical Bug Fixes & Competitive Parity

| # | Bug | What to do | Priority |
|---|-----|-----------|----------|
| 2.1 | ✅ **Clipboard background sync** | DONE (committed). Verify with `bench.py --target clipboard`. | — |
| 2.2 | Auto-reconnect & Hotspot/P2P | Persist `(host, port, lanHosts, cert_sha256, phoneName)` in `UserDefaults`/`KeychainManager`; cap backoff at 10s with jitter; probe cached IP + default gateway (`192.168.43.1`) in parallel with Bonjour mDNS; Android `ConnectivityManager.NetworkCallback` (`onAvailable`) to re-register NSD + bind TLS server socket on Hotspot/Wi-Fi; `RECEIVE_BOOT_COMPLETED` auto-starts `BridgeService`. | High |
| 2.3 | Calls timer / stuck notifications / call audio | Fix `CALL_STATE_OFFHOOK` to emit `phase: "dialing"` not `"active"`; promote to `"active"` on Samsung InCallUI `CHRONOMETER` notification (8s fallback, log `source=timeout`); store deterministic notification IDs and `removeDeliveredNotifications`/`removePendingNotificationRequests` on `call_ended`; wire 16 kHz / 20 ms PCM relay for VoIP; optimize `AudioManager` mode recovery / Bluetooth headset routing. | High |
| 2.4 | SMS sync & Liquid Glass UI | Query `Telephony.Sms.READ` + `THREAD_ID`, group by `thread_id`, emit `sms_threads` + per-thread `OFFSET` paging + `sms_truncated`; register `ContentObserver` on `content://sms`; route Mac "Mark as read" via phone thread deep-link (never fake silent 0-row update); render Apple Messages-style Liquid Glass bubbles with timestamps, date separators, bold unread rows, "Mark all as read". | High |
| 2.5 | Send Tab multi-browser | Add Firefox via Accessibility (`AXUIElementSetMessagingTimeout(app, 2.0)` + `kAXURLAttribute` on `AXWebArea`) alongside Safari/Chrome/Arc/Brave/Edge/Vivaldi/Opera/Orion; move `NSAppleScript` off main thread. | Medium |

### Spec §3 — New Features & Menu Bar Bento Redesign

| # | Feature | What to do | Priority |
|---|---------|-----------|----------|
| 3.1 | Live Phone Microphone Listen-In | Mac menu-bar toggle button; Android `AudioRecord` (16 kHz/48 kHz mono PCM or Opus) in `FOREGROUND_SERVICE_TYPE_MICROPHONE` with active-mic notification; Mac `AVAudioEngine` + `AVAudioPlayerNode` to default output with < 40 ms jitter-bounded buffer. | Medium |
| 3.2 | Dual Wireless ADB + App Pairing QR | Preserve `08ac313` Bento style; keep 6-digit pairing + QR; two buttons next to "Connect Wireless ADB": "Connect Wireless ADB with USB" (`adb tcpip 5555` + connect) and "Connect Wireless ADB with QR Code" (Wireless Debugging QR flow); bottom/footer bar "Scan QR to Auto-Connect" on both Phone and Mac. | Medium |
| 3.3 | Mac Phone Control Center (Quick Controls) | Media/Now Playing (track, artist, art, Play/Pause, Next/Prev, Seek via `MediaSessionManager`); Volume & Focus sliders (Media/Ringtone/Notification/Alarm + Ringer Mode + DND via `AudioManager`/`ACCESS_NOTIFICATION_POLICY`); Display & Hardware (Brightness + Auto-Brightness + Screen Timeout via `WRITE_SETTINGS`, Torch 5-level via `turnOnTorchWithStrengthLevel`, Lock Screen + Screenshot via `BridgeAccessibilityService`, Find My Phone ring+flash, live Wi-Fi/5G/Bluetooth/storage telemetry); ADB-backed power toggles (Dark Mode, Battery Saver, Wi-Fi, Bluetooth). | Medium |

### Spec §4 — macOS Native Liquid Glass & Window Polish

| # | Fix | What to do | Priority |
|---|-----|-----------|----------|
| 4.1 | True single-layer Liquid Glass | `LiquidGlassStyle.swift`: `NSGlassEffectView` as `window.contentView` root with `window.backgroundColor = .clear` and `window.isOpaque = false` on macOS 26+; `NSVisualEffectView(.underWindowBackground)` only for `< macOS 26`; eliminate opaque `#18181A` / `.controlBackgroundColor` fills in cards/lists/sidebars. | High |
| 4.2 | Traffic Lights & Titlebar | Real feature windows as key-capable `NSWindow`s (fix hollow inactive traffic lights); `titleVisibility = .hidden`; clean SwiftUI content headers (no double-stroked title text); keep `.moveToActiveSpace`, zero `.activateAllWindows`; `.nonactivatingPanel` + `.fullScreenAuxiliary` only for floating HUDs. | High |
| 4.3 | Per-window layout fixes | Notifications: `fixedSize(horizontal: true)` + overflow `Menu` for "Muted (4)", "Sync", "Clear All". Menu Bar Bento: zero footer truncation, remove initial focus ring. Calls: remove clipped `NSTabView` border, circular glass keypad keys, remove `NSButton` `.rounded` double-bezel on `Call`. Webcam: fix `NSStackView` full-width alignment, remove double-bezel. Phone Files: Finder-grade translucent Liquid Glass sidebar, unified toolbar, breadcrumb bar. Control bars: Liquid Glass **siblings** of video view (never ancestors). | Medium |

### Spec §5 — Performance & Latency Optimization (bench.py mandated)

| # | Target | Spec threshold | bench.py target key |
|---|--------|---------------|-------------------|
| 5.1 | Webcam glass-to-glass latency | Minimize; zero-copy `CVPixelBuffer` -> `AVSampleBufferDisplayLayer` | `webcam_glass_to_glass_ms` |
| 5.2 | Phone Files initial listing | Parallel stat/cache pre-warm | `phone_files_list_ms` |
| 5.3 | File transfer throughput | Pipelined 64 KB chunks + tuned socket buffers | `file_transfer_hotspot_mbps`, `file_transfer_wifi_mbps` |
| 5.4 | Reconnect time | < 500 ms on cached endpoint | `reconnect_cached_ms` |
| 5.5 | Clipboard phone→Mac | < 150 ms background | `clipboard_phone_to_mac_ms` |

**Rule:** run `bench.py` BEFORE and AFTER every optimization; record numbers in PR description.

---

## 🛠 HOW TO RUN bench.py

```bash
# Full suite (online, attempts real device/Mac)
python3 bench.py

# CI-safe synthetic only
python3 bench.py --offline

# Single target
python3 bench.py --target reconnect
python3 bench.py --target clipboard

# Machine-readable JSON
python3 bench.py --json

# Exit code: 0 = all targets met; 1 = any target missed (CI gate)
```

---

## 📤 WORKFLOW FOR ANTIGRAVITY

1. **Work only on branch `arena/fe6407fb-androidbridge`** — never switch, never create other branches.
2. **Before coding:** run `bench.py --offline` to capture baseline.
3. **Implement** one spec item at a time (ordered by priority above).
4. **Never touch** `macos/Tests/CastMappingTests`.
5. **After coding:** run `bench.py` again; compare before/after numbers.
6. **Commit** with conventional message (`fix(…)`, `feat(…)`, `refactor(…)`).
7. **Push** only to `arena/fe6407fb-androidbridge`.
8. **Open PR** from this branch when a feature group is complete.

---

## 🔗 REFERENCE

- Spec: `/tmp/arena-coding-uploads/ANDROIDBRIDGE_MASTER_SPEC.md` (also `ANDROIDBRIDGE_MASTER_SPEC.pdf`)
- Bench: `bench.py` (repo root)
- Done change: commit `b17e826` on `arena/fe6407fb-androidbridge`

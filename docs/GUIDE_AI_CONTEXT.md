# AndroidBridge — Guide AI Handoff Context

> **Purpose:** Single-file onboarding brief so a fresh Guide AI session connected to this GitHub repository immediately has full context on architecture, verified commit state, live lag diagnostics, and the next major goal. Zero PII.

---

## 1. Project Overview & Target Hardware

- **Project:** `AndroidBridge` — a local-first, native **macOS (Swift 6 / SwiftUI / AppKit)** menu-bar app + **Android (Kotlin)** companion app.
- **Target Devices:**
  - **Mac:** Apple Silicon macOS (14–15+), native Swift 6 (`AndroidBridgeMac`).
  - **Phone:** Non-rooted Samsung Galaxy S24 (`SM-S921E`, Android 17 / API 37, One UI).
- **Non-Cast Features (All Working — Must Stay 100% Intact):**
  - Encrypted TLS WebSocket control channel (`:8765`), dual-lane binary `TransferEngine` (USB ADB `localabstract:com.androidbridge.agent.v2` or direct Wi-Fi TLS `:7789`), SMS, Calls, Notifications, Phone Files browser, Clipboard sync, QR Pairing, Webcam, Battery sync.

---

## 2. Current Verified State on `main` (HEAD `b741385`)

### Screen Mirror & Samsung DeX (`scrcpy 5.0.1` + `adb 37.0.1`)
- **`4b7f01c` — Ground-Up Mirror & DeX Rebuild:**
  - Single-daemon `ScrcpyEnvironment` (`adb kill-server` count in `macos/` = `0`), USB-first > `_adb-tls-connect._tcp` > `ip:port` selection, single-shot preflight radio & DeX probe.
  - Transport-adaptive `Auto` flag matrix (`0 ms` USB; `6M` + `35/65 ms` 5 GHz LAN; `4M` H.264 + `150/150 ms` + `--audio-output-buffer=15` on Mobile Hotspot / 2.4 GHz), `--hwdec=videotoolbox`, `--keep-active`, Samsung `<210B` server cmdline guard.
  - Hands-free Samsung DeX (`--new-display=1920x1080/160`, `--no-vd-destroy-content`, `-S` physical screen off, race-free `force_desktop_mode_on_external_displays` staging/cleanup).
  - Full Mac + Android cast isolation (pauses `ClipboardSync`, `TransferEngine` background loops, mDNS/WebRTC discovery churn, Android 5-min contacts sync & 60s mDNS churn, and skips `DragOverlayHost` on virtual displays).
- **`6126fca`, `9b1f16d` — Docked Liquid Glass Control Bar & Right-Click Send:**
  - Restored docked, hover-fading, collapsible `CastControlBar` with **Volume Down / Volume Up**, Back, Home, Recents, Send from Phone, Rotate, Screen Off, DeX toggle, and Battery readout.
  - Mapped two-finger click (`--mouse-bind=----:++++`) to Mac's **Send File Under Cursor / Locate / Pick & Send** menu (`Option + two-finger click` passes through).
- **`1e69c08`, `790e63a`, `2ed5361` — Instant Lazy `DragReadyChip` & Wireless Failover:**
  - Fixed `TransferEngine.swift` Wi-Fi TLS `:7789` failover during wireless cast so file lookups and fetches stay off `scrcpy`'s wireless `adbd` socket.
  - Restored ~2 ms `MediaStore.Files`-first lookup + single-query batched `resolveLabelGroupsBatch` (`MediaStore.Files IN (...)`) in `BridgeAgentService.kt`.
  - Switched `DragBridgeController.swift` `handleResolvedFilesSend` to instant lazy `NSFilePromiseProvider` items in `DragReadyChip` (zero upfront copy; streams in background on drop).
- **`66af12e`, `a5bd5b7`, `b741385` — Multi-Select Accuracy & `Share → AndroidBridge` Lazy Chip:**
  - Flushed Android's `AccessibilityCache` (`clearCache()` on API 33+ + `root.refresh()`) before reads in zero-event `BridgeAccessibilityService.kt`, isolated checkbox-only reads, fixed full-width list-row matching (`displayW + 4`), and guarded `Select all` folder expansion.
  - Fixed `BridgeAgentService.kt` `handleControl` `NumberFormatException` on string `notif_action` IDs.
  - Added `BridgeAgentService.offerSharedUrisToMac()` and routed `MainActivity.handleShareIntent` (`ACTION_SEND` / `ACTION_SEND_MULTIPLE`) to pop Mac's instant lazy `DragReadyChip` for arbitrary scrolled multi-page selections (1, 10, 28, 31, 100+ files).
  - Retained concurrent in-flight `AgentPromiseDelegate` instances in `ShareDragChipView` until all promised files finish.

### Build & Health Verification
- `./tools/bridge_doctor.sh --offline` passes cleanly: Android `assembleDebug` exit `0`, macOS Swift 6 Release exit `0`, `codesign --verify --deep --strict` exit `0`, `adb kill-server` in `macos/` = `0`.

---

## 3. Live Lag Diagnostics Summary (`reports/lag_report_*.md`)

Two controlled runs of `tools/lag_doctor.command` were executed on the user's real wireless setup (**Phone Mobile Hotspot `swlan0`, 5 GHz Channel 149, 80 MHz, 802.11ax**):

- **Ruled Out:** Phone thermal throttling (`thermalStatus = 0` across all runs, `37.5–41.1°C`), Battery Saver (`low_power = 0`), Mac Low Power Mode (`0`), duplicate ADB daemons (`1` daemon), and ADB/scrcpy version mismatch (`adb 1.0.41`, `scrcpy 5.0.1`).
- **Run #1 (`reports/lag_report_20261205_003243.md`):**
  - `T-WIFI` (both Mac & Phone apps OFF, `151.6s`): `36` skipped frames across `13` bursts, `85` ICMP ping spikes `>100 ms` (`9` timeouts / `6,599` probes).
  - `T-WIFI-APP` (Phone app ON, Mac app QUIT, `300.2s`): `61` skipped frames across `14` bursts, `505` ICMP spikes (`226` timeouts, concentrated after `300s` screen-off timeout).
- **Run #2 (`reports/lag_report_20261205_010410.md`, v2 with PTY live timestamps & `--keep-active`):**
  - `T-WIFI` (both apps OFF, `120.3s`): **`10` true stalls (`73` skipped frames across `10` bursts)** even with only `3` ICMP timeouts out of `5,257` probes; Mac Wi-Fi Tx rate dipped to `51 Mbps` (`MCS Index 3`, `-66 dBm`).
  - `T-WIFI-BRIDGE` (both apps ON): ran `11.8s` with `0` stalls / `0` skipped frames before exiting early.
- **Mac `awdl0`:** Currently `UP / active` (`settings_suppress_awdl_wireless = 0`, though `/etc/sudoers.d/androidbridge-awdl` is already installed).
- **Takeaway:** `scrcpy` streams video/audio over **ADB TCP**, so brief wireless hotspot / `awdl0` hiccups trigger TCP head-of-line blocking, skipped-frame bursts, and stalls even when both AndroidBridge apps are completely off.

---

## 4. Next Goal — What We Want to Design & Build

Build a **ground-up, 100% standalone, macOS-only native replacement for `scrcpy`** ("iPhone Mirroring for Android") as a clean, modular engine that embeds directly inside `AndroidBridge`:

1. **100% Standalone Native macOS `.app` (Zero Browser, Zero External Dependencies):**
   - Pure Swift 6 + Apple frameworks (`Network.framework`, `VideoToolbox`, `Metal` / `AVSampleBufferDisplayLayer`, `AVAudioEngine`).
   - Strictly NO browser, NO WebUSB, NO WKWebView, NO Electron, NO Homebrew/CLI tools (`scrcpy`/`adb` binaries) required to be installed by the user.
2. **Locked 60 FPS on Wi-Fi at All Costs:**
   - Media over **UDP / QUIC datagrams** (zero TCP head-of-line blocking): drop stale frames on RF spikes, snap straight to live, dynamically adapt bitrate/resolution before queues build, instant IDR/PLI recovery, and low-latency Opus audio with PLC + max-lead catch-up.
3. **Wireless-First + Unlimited Wired USB:**
   - One-click Continuity-style wireless auto-connect (5 GHz LAN & Mobile Hotspot), plus automatic upgrade to unlimited wired USB (native res, 60–120 FPS, lossless audio) whenever plugged in.
4. **Full Mirror + Samsung DeX + Existing Features Coexistence:**
   - Supports both Mirror (with optional screen-off) and hands-free DeX virtual display (`1920x1080/160`) on non-rooted Android 17 / One UI, with clean integration hooks for `CastControlBar`, two-finger-click `DragReadyChip`, and all existing AndroidBridge features.

---

## 5. Collaboration Rules

- **Zero PII:** Never commit or log IPs, device serials, MACs, SSIDs, phone numbers, or personal file names.
- **No Regressions:** Keep all non-cast features and existing working Mirror/DeX on `main` intact; develop experimental engines on feature branches or behind a toggle.
- **Key Reports & Tools in Repo:**
  - `reports/lag_report_20261205_003243.md` & `reports/lag_report_20261205_010410.md` (latest: `reports/lag_report_latest.md`)
  - `tools/bridge_doctor.sh`, `tools/lag_doctor.command`, `tools/lag_bisect.command`, `tools/build_macos_app.sh`

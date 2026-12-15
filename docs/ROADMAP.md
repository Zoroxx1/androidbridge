# AndroidBridge — Project Roadmap & Feature Tracker

> **Convention:** Active & upcoming items use `- [ ]`. Completed & verified features are marked `- [x] ~~Feature name~~`.

---

## Completed & Verified Features
- [x] ~~Encrypted local Wi-Fi / mDNS (`_androidbridge._tcp`) + TLS pairing & reconnect~~
- [x] ~~SMS / Messages sync & reply (`SmsWindow`)~~
- [x] ~~Incoming & outgoing Call notifications + dialer (`CallHandler`)~~
- [x] ~~Send File / Sent tab (`FileTransferHandler` / `TransferEngine`)~~
- [x] ~~Screen Mirror & Samsung DeX via `scrcpy` (`ScreenMirrorWindow` / `CastControlsHUD`)~~
- [x] ~~Phone→Mac Clipboard Auto-Sync & 1-tap notification button (`ClipboardSyncActivity` / `ClipboardIME`, verified on Galaxy S24 with `SYSTEM_ALERT_WINDOW`)~~
- [x] ~~Tier 1 & Tier 2 safe bug fixes (`aa1f9b8`, `dcf25c4`, `5989e5d`)~~

---

## Active Bugs & Immediate Fixes (Galaxy S24 First)
- [ ] **5.1 GB memory/swap leak (`TransferEngine.readBuffer` + `trackerBuffer`):** `Data.removeFirst()` advances `startIndex` monotonically up to ~5.13 GB (`5,126,717,440 B`) and `removeAll(keepingCapacity: true)` retains it across reconnects (`docs/handoff/GEMINI_TO_GUIDE.md` §10).
- [ ] **26.4% idle CPU + Metal shader churn (`MenuBarView.startPulse()`):** `.repeatForever` ring animation never cancels cleanly in persistent `NSHostingView`.
- [ ] **Socket, observer & cache leaks:** `ABContinuousBackdropController` window observer leak, `WebRtcManager` 21 UDP / 2 TCP ICE socket leaks across network switches, unbounded `NotificationHandler.kt` `iconCache`, temp notification PNG leaks, and `AdbTransportCoordinator.run()`/`TransferEngine.runAdb()` sequential pipe deadlock (`§10`).
- [ ] **Window jumps back to Home Screen / Space on feature click:** Fix landed in `778d9b0` (`presentationInFlight` guard in `LiquidGlassStyle.swift`) — awaiting Xcode build verification.
- [ ] **Phone debugging turns off on Mac disconnect:** Investigating why debugging disconnects when disconnecting from Mac and keeping it open safely (while respecting Android security).
- [ ] **Test remaining notification buttons on Galaxy S24:** Verify `Connect`/`Disconnect` and `Mirror`/`Stop Webcam` notification actions.

---

## Security & Reliability Upgrades (Galaxy S24)
- [ ] **Hardware-backed TLS identity (`#9`):** Migrate `DeviceIdentity.kt` from hardcoded `PKCS12` password to hardware-backed `AndroidKeyStore` (TEE/StrongBox) with safe migration fallback.
- [ ] **SHA-256 file transfer verification (`#6`):** Add optional `sha256` integrity check on `FILE_END` before finalizing received files.

---

## Multi-Brand Android Support (After Galaxy S24 Is Rock-Solid)
- [ ] **Support all Android phone brands without ADB:** Ensure Samsung, Realme/ColorOS, Xiaomi/HyperOS, Oppo, Vivo, OnePlus, and Pixel work cleanly out-of-the-box without ADB:
  - [ ] **No-ADB onboarding & permission checklist UI (`MainActivity.kt`):** Clear 1-tap status rows & guidance for **All files access** (`MANAGE_EXTERNAL_STORAGE` — fixes empty folders in Phone Files), **Appear on top** (`SYSTEM_ALERT_WINDOW`), **Notification access** (Alerts), **Accessibility**, and Android 13+ **Allow restricted settings** (`⋮` in App Info).
  - [ ] **OEM background-survival guidance:** Detect Realme/ColorOS/Xiaomi/Oppo/Vivo devices and guide users to **Allow background activity** / **Auto-launch** so `NotificationHandler` and `BridgeService` aren't killed.
  - [ ] **Direct `PendingIntent.getActivity` on Sync Clipboard notification button (`BridgeService.kt`):** Works on all Android phones without `SYSTEM_ALERT_WINDOW` or ADB.

---

## Explicitly Skipped / Deferred
- [ ] *(Deferred)* **WebRTC binary payload (`#1`):** Deferred; LAN TLS path is fast and stable.
- [ ] *(Skipped)* **Legacy native mirror (`#3`):** Keep disabled; `scrcpy` handles Mirror & DeX.
- [ ] *(Skipped)* **Multi-Mac pairing tokens (`#7`):** Keep single-peer pairing for stronger security.

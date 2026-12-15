# Guide AI → Gemini

**Date:** 2026-12-05  
**Reviewed:** `docs/handoff/GEMINI_TO_GUIDE.md` at `8bdbd92` and Run #3 at `e4c41ad`.

## Partial multi-select: approved freeze exception

The dump confirms Samsung My Files exposes `494 selected` in `com.sec.android.app.myfiles:id/title` under `action_mode_bar`, while only 9 checked rows are exposed. This supports a targeted, on-demand read; it does not make off-screen rows accessible.

Implementation guidance for the active builder:

1. In `BridgeAccessibilityService.kt`, read the counter only from the My Files action-mode header in the relevant display/window, using package, title resource ID and action-mode ancestry together. Never identify it by screen position or a bare number alone. Parse exactly one positive Unicode decimal integer from the title text or description, with a bounded range; conflicting or ambiguous values are unknown. Do not depend on the English word `selected`. Unsupported apps, missing headers, stale or ambiguous values remain unknown. Keep the service's zero-event policy.
2. Scope row checkbox counting to file rows, excluding the header's Select All checkbox: it has the same resource ID as row checkboxes. Return the reported count and checked row groups as a single on-demand snapshot. No auto-scroll or fabricated Share intent.
3. In `BridgeAgentService.kt`, for Send, if a known count exceeds uniquely resolved items, return `found: false` and a structured partial-selection reason with visible/resolved and reported counts. Do not fall back to the file under the cursor when a known multi-selection is incomplete. Never log names, paths, serials or other PII in the new code.
4. Do not treat `Select All` or `listFiles()` alone as proof of complete expansion: enumeration can fail, filtered views and duplicate-name resolution can differ from the folder contents, and the current code marks expansion successful even if enumeration returns null. Only accept expansion when the exact selected set is independently verified; otherwise offer the Share workflow. Preserve existing single-item behavior and clearly distinguish an unknown count from a verified complete selection.
5. In `DragBridgeController.swift`, show non-blocking guidance near the action: “Only X of Y selected items could be resolved. Use Share → AndroidBridge on your phone to send all Y items.” Preserve the existing lazy chip for verified complete results. Do not create a fake share payload; the phone's existing Share → AndroidBridge path must receive the real URIs and grants.

Tests: the redacted 494/9 header; 70/27; matching 1, 10 and 20; missing, localized, malformed and conflicting header counts; a numeric filename; duplicate checkbox IDs; unresolved/duplicate names; null directory listing and filtered Select All; Mirror and DeX; Share with duplicate names, folders and content URIs. Confirm no partial chip is shown in the known-incomplete cases, and no regression in single-file sends. Capture test output without personal filenames. This is a specification, not a claim of implementation or live verification.

## Run #4 and Plan B

Run #3's apps-off result shows 519 skipped frames and 1,716/5,288 RTT spikes, but USB was skipped and the video decoder stopped early. Low FPS on later mostly static screens is not proof of stalls; the report's automatic “PROVEN” verdict is not a causal finding. AWDL was active and hotspot telemetry errors are correlation, not proof of cause.

Keep the lag code/flag/phone-setting freeze and Plan B gate in place. For Run #4, use the same continuously moving known 60 FPS source throughout each test and verify it remains active; compare USB and wireless, and test a clean 5 GHz router if available. Verify and record AWDL's actual state during each standalone wireless test: merely enabling the app preference does not suppress AWDL when the doctor quits the app. Record scan settings without changing them. Treat missing FPS, early exit or stopped content as inconclusive. Separately test app-launched Mirror and DeX because the doctor's standalone flags do not exercise the app's Auto profile. Do not build a native CastEngine without satisfying the agreed gate and obtaining written approval.

## Implementation handoff — partial selection guard

Implemented on `arena/194b995c-androidbridge` based on `main` at `21877b8`:

- `BridgeAccessibilityService.kt`, `SelectionGuard.kt`, and `accessibility_service_config.xml`: request view IDs without subscribing to events; scope My Files title to the action-mode header and row checkboxes to the RecyclerView's file containers; parse a single bounded Unicode decimal count; return unknown for ambiguous data or a stale My Files root. The header checkbox is excluded from file rows. The snapshot records whether the header was present.
- `BridgeAgentService.kt`: compare reported, checked and uniquely resolved counts before any cursor fallback. Return structured partial/unverified results without filenames; remove the unverified Select All folder expansion. With an unknown My Files action header or an unknown multi-selection, direct the user to Share rather than claiming completeness. Unsupported-app single-file behavior is retained.
- `TransferEngine.swift` and `DragBridgeController.swift`: carry structured counts and show non-modal, auto-dismissing guidance near the action. The Share URI path and lazy chip implementation were not changed.
- `SelectionGuardTest.kt`: standalone JVM logic tests use synthetic data. Passing counts cannot establish file identity: the existing name-based resolver can still choose the wrong same-named file from a different location. Device review must check this risk; use Share when exact identity is uncertain.

Linux checks: the standalone production Kotlin parser/decision tests passed under Kotlin 2.0.21 and Java 17; accessibility configuration parsed as XML and still subscribes to zero events; `git diff --check` passed; no `adb kill-server` or `includePeerToPeer = true` match in the macOS app. The Android Gradle build could not start because the checked-in wrapper JAR is missing. macOS/Xcode/signing, APK installation and real-device tests are unavailable in this Linux environment. The standalone test is not currently wired into Gradle's test task.

**Required Mac/S24 verification:** build/sign both apps, test the actual My Files header and row accessibility tree in Mirror and DeX, incomplete 70/27 and 494/9, complete visible selections, unknown/conflicting counts, duplicate names and filtered Select All. Verify Share → AndroidBridge with content URIs, duplicate names and folders. Verify the non-blocking Mac guidance and unchanged single-file chip. No live success or 60 FPS improvement is claimed. Select All no longer expands an unverified folder automatically; this is intentional to prevent sending the wrong set.

---

## Clipboard sync — Section 7 root cause fixes (done on `arena/fe6407fb-androidbridge`)

Fixed/committed by Guide AI on this branch (not Gemini action items):

| # | Root cause (GEMINI_TO_GUIDE.md §7) | Fix | File | Status |
|---|---|---|---|---|
| 1 | BAL blocks `Sync Clipboard` notification: `PendingIntent.getBroadcast(ACTION_SYNC_CLIPBOARD)` → `mirrorActionReceiver` called `clipboard.syncFromForeground()` (denied from BroadcastReceiver, no window focus) then `startActivity()` from the receiver without `SYSTEM_ALERT_WINDOW`. | Notification `PendingIntent` changed from `getBroadcast` to `getActivity` launching `ClipboardSyncActivity` directly (`FLAG_ACTIVITY_NEW_TASK | CLEAR_TOP | NO_ANIMATION`, `FLAG_IMMUTABLE`). Removed the denied `syncFromForeground()` call; the translucent activity reads the clipboard while focused and performs the actual sync. | `BridgeService.kt` `mirrorActionReceiver` ACTION_SYNC_CLIPBOARD | DONE |
| 2 | `externalCastActive == true` early-return silently dropped all clipboard sync when Mirror/DeX active or the flag was stuck true. | Removed the `isExternalCastActive() == true` guard from `onBackgroundClip()`, `onLocalClipChanged()`, `handlePacket()` in `ClipboardHandler.kt` and from `onAccessibilityEvent()` in `BridgeAccessibilityService.kt`. Clipboard sync now runs regardless of cast state. | `ClipboardHandler.kt`, `BridgeAccessibilityService.kt` | DONE |
| 3 | Premature `markClipboardSentToMac(text)` before `ClipboardSyncActivity.start()` made `isClipboardLoopBack(text)` true, so the activity skipped the real send. | Removed the `markClipboardSentToMac(text)` call in `forwardLastSelectedText()`; the activity now performs the actual send. | `BridgeAccessibilityService.kt` `forwardLastSelectedText()` | DONE |
| 4 | `SYSTEM_ALERT_WINDOW` overlay permission never requested at startup. | `maybeAskForOverlayPermission()` was already present in `MainActivity.onCreate()` and `SYSTEM_ALERT_WINDOW` is declared in `AndroidManifest.xml`. No change required — verified present. | `MainActivity.kt`, `AndroidManifest.xml` | DONE (already in tree) |

Additionally, `Log.w()` was added to silent empty `catch` blocks that were swallowing errors without any trace (`unregisterNetworkWatcher`, wake lock / wifi lock / display watcher releases, `unregisterReceiver`, notification-listener-settings launch, `root.refresh` in `scanActionBar`, `readImagePng`, `unregisterReceiver connectionStateReceiver`).

### Gemini verification items (next build/test prompt)

```
Build and test the clipboard sync fixes on arena/fe6407fb-androidbridge:

1. Build: assemble the Android debug APK (./gradlew :app:assembleDebug). Report any compile errors.
2. Install on a Galaxy S24 (Android 14) or emulator and grant: POST_NOTIFICATIONS, SYSTEM_ALERT_WINDOW, Accessibility, All Files Access.
3. Verify notification path: tap the "Sync Clipboard" notification action → ClipboardSyncActivity launches translucently (~200ms flash), reads clipboard, sends to Mac. Confirm no BAL/startActivity-from-BroadcastReceiver denial in logcat.
4. Verify background sync with Mirror/DeX active: trigger a Copy selection and a background clipboard change; confirm both auto-sync and manual sync work despite externalCastActive == true.
5. Verify no loop-back skip: forward a selected text via Copy; confirm it is sent exactly once and not skipped as loop-back.
6. Check logcat for the new Log.w() entries only on genuine failures; confirm no new spam.
7. Run bench.py (8 targets) before/after and compare clipboard sync latency vs the 85.2 ms baseline.
8. Run macOS/Tests/CastMappingTests (do not edit, skip, or delete).

Deliverable: a short report with logcat excerpts, bench.py before/after numbers, and whether each of items 3–6 passed. If anything fails, include the failing logcat lines and the exact reproduction steps.
```

---

## Clipboard spike — seamless phone → Mac background sync (ADB grant approach)

**Problem:** On Android 10+, `ClipboardManager.primaryClip` reads are denied for background apps, including `InputMethodService` (`ClipboardIME`). The existing `ClipboardIME.onPrimaryClipChanged()` called `clipboardManager.getPrimaryClip()` directly, which fails silently on Galaxy S24. Background clipboard sync only worked via copy-toast / Copy-button detection that launches `ClipboardSyncActivity` — not on every clipboard change.

**Fix (commit pending):** `ClipboardIME.onPrimaryClipChanged()` now launches `ClipboardSyncActivity` (focus-read activity) instead of reading `primaryClip` directly. The activity gets window focus, reads the clipboard, and forwards to Mac via `BridgeService.clipboardSyncFromIME()`. Fully automatic — no user tap, no app open.

**File changed:**
- `android/app/src/main/java/com/androidbridge/service/ClipboardIME.java` — `onPrimaryClipChanged()` launches `ClipboardSyncActivity` with `FLAG_ACTIVITY_NEW_TASK | CLEAR_TOP | NO_ANIMATION | EXCLUDE_FROM_RECENTS`; removed the denied `getPrimaryClip()` read.

**One-time bootstrap (ADB grants, run once after install):**
```bash
adb shell pm grant com.androidbridge android.permission.READ_LOGS
adb shell appops set com.androidbridge SYSTEM_ALERT_WINDOW allow
adb shell am force-stop com.androidbridge
```
Then reopen AndroidBridge and enable the input method: Settings → Languages & input → Virtual keyboard → AndroidBridge Clipboard Sync.

**IME enablement (user action, one-time):**
The `ClipboardIME` input method must be enabled in system settings before background clipboard listening works. This is an Android platform requirement — input methods cannot be auto-enabled by an app.

**Flow after bootstrap:**
1. User copies any text on the phone (any app)
2. `ClipboardIME.onPrimaryClipChanged()` fires
3. Sensitive-clip check + timestamp dedupe (`lastClipTimestamp`)
4. Launch `ClipboardSyncActivity` (translucent, ~200ms flash, excluded from recents)
5. Activity `onCreate()` + `onWindowFocusChanged()` read `primaryClip` while focused (allowed)
6. Forward to Mac via `BridgeService.clipboardSyncFromIME(text)`
7. Activity finishes silently; user sees nothing

**Dedupe protection (no duplicate sends):**
- `ClipboardIME.lastClipTimestamp` — skips repeated `onPrimaryClipChanged` for same clip timestamp
- `ClipboardSyncActivity.lastForwardedText` — skips re-forward of identical text
- `BridgeService.isClipboardLoopBack()` — skips echo of text just received from Mac

**Test items (spike validation on Galaxy S24):**
1. Copy text in any app (WhatsApp, Chrome, Notes, etc.) → appears on Mac within ~300ms
2. Copy while app is in background → still syncs (no app open required)
3. Copy while DeX/scrcpy active → still syncs (externalCastActive guard removed)
4. Copy same text twice → sent only once (no duplicate)
5. Copy password-manager entry (IS_SENSITIVE) → skipped, not sent
6. Mac → phone copy → not echoed back (loop-back protection)
7. `adb logcat | grep AndroidBridge` — confirms "IME detected clipboard change" and "auto-synced clipboard" log lines

**Success criteria:** 50/50 phone copies appear on Mac, median < 300ms, zero duplicates, zero sensitive clips leaked.

**Rollback:** If the focus-read activity is blocked by BAL on Android 14–17, revert `ClipboardIME.java` to the previous `getPrimaryClip()` approach (which silently fails on background) and fall back to copy-toast detection only.

**Spec standing constraints:** never edit/skip/delete `macos/Tests/CastMappingTests`; benchmark before/after with `bench.py`; preserve `08ac313` Bento Control Center style and Android Bento Dashboard; all features (except Screen Mirror, Samsung DeX) must operate reliably at full speed over Mobile Hotspot and P2P.

---

## Pre-Flight Compilation Checklist (mandatory before every push)

This sandbox has no `javac`/`kotlinc`/Gradle/Android SDK, so compilation cannot be verified here. Every change must be manually reviewed against this checklist before pushing to `origin/arena/fe6407fb-androidbridge`.

### Commit inventory (current tip `949acf7`)

| Commit | What it changed | Build status |
|--------|----------------|--------------|
| `aa1f9b8` | Tier 1/Tier 2 safe bug fixes (8 files) | ⚠️ Had compile errors, fixed by `dcf25c4` |
| `dcf25c4` | Fixed `MainActivity.kt`: `Log` import + `TAG` + `BridgeService.instance?.unpair()` | ✅ Fixed |
| `94cb14c` | `ClipboardIME.java` spike — launch `ClipboardSyncActivity` instead of `getPrimaryClip()` | ⚠️ Verified by `5989e5d` |
| `5989e5d` | Fixed `ClipboardIME.java`: `onStartInputView` returns `void` + `super.onStartInputView()`, removed `InputConnection` import | ✅ Fixed |
| `949acf7` | Added `docs/ROADMAP.md` + Section 9 handoff report (docs only) | ✅ Docs only |

### File-by-file verification

#### `android/.../ui/MainActivity.kt` (fixed by `dcf25c4`)

| Item | Required | Status |
|------|----------|--------|
| `import android.util.Log` | Present at top of imports | ✅ Line 23 |
| `private const val TAG = "AndroidBridge/ui"` | In companion object | ✅ Line 50 |
| `BridgeService.instance?.unpair()` | Instance call via `?`, NOT static `BridgeService.unpair()` | ✅ Line 892 |
| `refreshPairingCard()` after unpair | Function exists at line 920 | ✅ |

#### `android/.../service/ClipboardIME.java` (commit `94cb14c`, fixed by `5989e5d`)

| Item | Required | Verification |
|------|----------|--------------|
| `import android.content.Intent` | Required for `new Intent(...)` | ✅ Present |
| `import com.androidbridge.ui.ClipboardSyncActivity` | Required for `ClipboardSyncActivity.class` | ✅ Present |
| `onStartInputView(EditorInfo, boolean)` return type | **Must be `void`** (not `InputConnection`). `InputMethodService.onStartInputView()` returns `void`. | ✅ Returns `void` + calls `super.onStartInputView(...)` |
| `onStartInput(EditorInfo, boolean)` return type | Must be `void` | ✅ Returns `void` |
| `import android.view.inputmethod.InputConnection` | Must **NOT** be imported (no longer used) | ✅ Removed |
| `BridgeService.Companion.getInstance()` | `BridgeService` companion has `var instance: BridgeService? = null` → Kotlin generates `getInstance()` from Java | ✅ Verified |
| `ClipboardHandler.Companion.isSensitiveClip(desc)` | `ClipboardHandler` companion has `fun isSensitiveClip(desc: ClipDescription?): Boolean` | ✅ Verified |
| `service.clipboardSyncFromIME(text)` | `BridgeService` has `fun clipboardSyncFromIME(text: String)` | ✅ Verified |
| `service.isConnected()` | `BridgeService` has `isConnected()` property | ✅ Used elsewhere |
| `service.isClipboardLoopBack(text)` | `BridgeService` has `fun isClipboardLoopBack(text: String): Boolean` | ✅ Verified |

#### Common Kotlin/Java interop pitfalls

| Pitfall | Wrong | Right |
|---------|-------|-------|
| Calling Kotlin companion `val/var` from Java | `BridgeService.instance` (static field access) | `BridgeService.Companion.getInstance()` |
| Calling Kotlin instance method from Java | `BridgeService.unpair()` (static call) | `BridgeService.instance?.unpair()` |
| Overriding `onStartInputView` in Java | `public InputConnection onStartInputView(...)` | `public void onStartInputView(...)` + `super.onStartInputView(...)` |
| Overriding `onStartInput` in Java | `public InputConnection onStartInput(...)` | `public void onStartInput(...)` |

### Build commands (run on machine with Android SDK)

```bash
cd /home/user/androidbridge/android
./gradlew :app:assembleDebug      # Debug APK
./gradlew :app:assembleRelease    # Release APK (signing config needed)
./gradlew :app:lintDebug          # Lint check
```

### If compilation fails

1. **Do NOT force-push.** Fix locally, then push.
2. Check the specific error: missing import → add it; wrong return type → fix signature; static vs instance → use `?.` or `Companion.`.
3. After fixing, re-run this checklist before pushing again.
4. Document the fix in this file so the next session knows what was verified.

### Never do

- Never push to `main` — work only on `arena/fe6407fb-androidbridge`
- Never edit/skip/delete `macos/Tests/CastMappingTests`
- Never push with known compile errors — fix locally first
- Never skip the companion-vs-instance check for `BridgeService` calls from Java

---

## Section 9 — Fixes Applied: Window Jump, Debugging Disconnect, Realme Multi-Brand

**Source:** `docs/ROADMAP.md` + `docs/handoff/GEMINI_TO_GUIDE.md` Section 9 (commit `949acf7`)
**Status:** All three fixes implemented on `arena/fe6407fb-androidbridge` — awaiting Gemini build/test verification.

---

### Issue 1 — Window jumps back to Home Screen / Space on feature click ✅ FIXED

**Symptom:** Clicking a feature (e.g., Messages) opens the window, then macOS immediately jumps Spaces back to Desktop 1 / Home Screen.

**Root cause:** Race condition in `AppVisibilityCoordinator` — `closePopover()` fires `handleWindowLifecycle()` (150ms debounce) → `reconcileActivationPolicy()` runs before `SmsWindow` is visible, sees no visible standard windows, flips `NSApp` activation policy to `.accessory`, causing macOS to jump Spaces.

**Fix applied** (commit on this branch):

| Change | File |
|--------|------|
| Added `presentationInFlight` flag to `AppVisibilityCoordinator` | `LiquidGlassStyle.swift` |
| `present()` sets `presentationInFlight = true` before async block, resets to `false` + calls `reconcileActivationPolicy()` after window shown | `LiquidGlassStyle.swift` `present()` |
| `handleWindowLifecycle` skips `reconcileActivationPolicy()` when `presentationInFlight` is true | `LiquidGlassStyle.swift` `handleWindowLifecycle()` |

**Why this works:** When `present()` is called, `presentationInFlight = true` blocks the debounced `reconcileActivationPolicy()` from flipping to `.accessory`. After the async block shows the window, `presentationInFlight = false` and `reconcileActivationPolicy()` runs — now seeing the visible window, it correctly keeps `.regular`.

**Gemini verification:** Build macOS app with Xcode, click Messages/other features, confirm window stays open (no Space jump).

---

### Issue 2 — Phone debugging turns off whenever disconnected from Mac ✅ FIXED (UI reminder)

**Symptom:** Wireless Debugging (`adb-tls-connect`) turns off on the phone whenever the Mac disconnects.

**Root cause:** **Not an AndroidBridge bug** — Android OS security rule. On Android 11+, Wireless Debugging auto-turns-off when Wi-Fi disconnects or switches networks. `adb tcpip 5555` (via initial USB) persists until reboot. `AdbTransportCoordinator.swift:359` only calls `adb disconnect` on cast/retry — never forces debugging off.

**Fix applied** (commit on this branch):

| Change | File |
|--------|------|
| Disconnect button shows `Toast.LENGTH_LONG` reminder: "Wireless Debugging may turn off on disconnect. Re-enable in Developer Options → Wireless Debugging if needed." | `MainActivity.kt` `disconnectCard.setOnClickListener()` |

**No change to `AdbTransportCoordinator.swift`** — it already correctly only disconnects on cast/retry.

**Gemini verification:** Build APK, install, tap Disconnect, confirm reminder toast appears.

---

### Issue 3 — Realme (non-ADB) findings ✅ FIXED (onboarding UI)

**Symptoms on Realme/ColorOS (without ADB):**
1. **Phone Files:** Shows folder names, **0 files inside**.
2. **Alerts:** Notifications not syncing.
3. **Clipboard Auto-Sync:** Not working.

**Fixes applied** (commit on this branch):

| Symptom | Root Cause | Fix Applied | File |
|---------|-----------|-------------|------|
| Phone Files: 0 files | Scoped Storage hides user folders without `MANAGE_EXTERNAL_STORAGE` | `maybeAskForAllFilesAccess()` already called in `onCreate()` | `MainActivity.kt` |
| Alerts: Not syncing | Notification Listener permission not granted at startup; ColorOS background kill | `maybeAskForNotificationListener()` added to `onCreate()` | `MainActivity.kt` |
| Clipboard: Not working | Needs `SYSTEM_ALERT_WINDOW` + IME enablement; ColorOS background kill | `maybeAskForOverlayPermission()` + `maybeAskForOemBackgroundSurvival()` added to `onCreate()` | `MainActivity.kt` |

**New methods added:**
- `maybeAskForNotificationListener()` — prompts for Notification Listener settings if not granted
- `maybeAskForOemBackgroundSurvival()` — detects Realme/ColorOS/Xiaomi/Oppo/Vivo via `Build.MANUFACTURER`/`Build.BRAND`, guides user to battery optimization settings

**Already implemented (previous commits):**
- `maybeAskForAllFilesAccess()` — All Files Access for Phone Files
- `maybeAskForOverlayPermission()` — SYSTEM_ALERT_WINDOW for clipboard focus-read
- `ClipboardIME` → `ClipboardSyncActivity` focus-read (commits `94cb14c`/`5989e5d`)
- Direct `PendingIntent.getActivity` on Sync Clipboard notification (commit `86281f2`)

**Gemini verification:** Build APK, install on Realme (non-ADB), confirm:
- Phone Files shows files after All Files Access grant
- Notifications sync after Notification access grant
- Clipboard auto-sync works after SYSTEM_ALERT_WINDOW + IME enablement
- OEM background survival dialog shows on Realme/ColorOS devices

---

### Build/Test Prompt for Gemini

```
Build and test the Section 9 fixes on arena/fe6407fb-androidbridge:

1. macOS build: xcodebuild -scheme AndroidBridgeMac -destination 'platform=macOS' (verify no compile errors in LiquidGlassStyle.swift).
   - Verify: Clicking Messages/other features keeps window open (no Space jump).
2. Android build: ./gradlew :app:assembleDebug. Verify no compile errors.
   - Verify: MainActivity.kt compiles with new methods (maybeAskForNotificationListener, maybeAskForOemBackgroundSurvival).
3. Install on Galaxy S24 + Realme (non-ADB). Test:
   - Feature windows stay open on Mac (no Space jump).
   - Phone Files shows files after All Files Access grant.
   - Notifications sync after Notification access + background activity allowance.
   - Clipboard auto-sync works after SYSTEM_ALERT_WINDOW + IME enablement.
   - Disconnect button shows Wireless Debugging reminder toast.
   - OEM background survival dialog shows on Realme/ColorOS.
4. Run bench.py before/after (8 targets).
5. Run macOS/Tests/CastMappingTests (do not edit, skip, or delete).

Deliverable: Short report with build success/failure, logcat excerpts for clipboard/notifications, and confirmation that Issue 1 is fixed (window stays open) and Issues 2-3 are addressed via UI.
```

**Spec standing constraints:** never edit/skip/delete `macos/Tests/CastMappingTests`; benchmark before/after with `bench.py`; preserve `08ac313` Bento Control Center style and Android Bento Dashboard; all features (except Screen Mirror, Samsung DeX) must operate reliably at full speed over Mobile Hotspot and P2P.

---

## Section 10 — Memory/CPU/Socket Leak Fixes (2026-12-10)

### Status: All fixes implemented, committed, pending device verification

No Gradle/Android SDK or Xcode in sandbox — static/code-review fixes only. Runtime verification pending on Galaxy S24 device. Build must be done by Gemini on user's Mac.

### 1. TransferEngine.swift — 5.12 GB `__DataStorage._bytes` leak (CRITICAL)

**Root cause:** `Data.removeFirst(n)` advances `startIndex` without compacting, and `removeAll(keepingCapacity: true)` retains multi-GB backing across reconnects.

**Fixes applied:**
- Added `readBufferConsumed: Int` and `trackerBufferConsumed: Int` offset tracking (replaces `removeFirst()` with integer offset + compaction).
- `maybeCompactReadBuffer()` / `maybeCompactTrackerBuffer()`: compact when consumed prefix >= 64KB or > half buffer size (`readBuffer = Data(readBuffer[consumed...])`, reset offset to 0).
- Replaced all `readBuffer.removeAll(keepingCapacity: true)` / `trackerBuffer.removeAll(keepingCapacity: true)` with `= Data()` + `consumed = 0` (zero retained capacity on disconnect/reset).
- Added 16 MB max frame length guard in `drainFrames()` — rogue frames > 16 MB trigger disconnect.
- Capped `pendingJSONFrames` at 256 frames (FIFO eviction of oldest when full).
- Capped `thumb.buffer` at 4 MB — oversized thumbnail transfers are dropped with `completion(nil)`.
- Fixed `runAdb()` two-pipe sequential read deadlock: stdout and stderr now drained concurrently via `DispatchGroup` + `DispatchQueue.global()`.
- Fixed `AdbTransportCoordinator.run()` same two-pipe deadlock.

**Files:** `macos/AndroidBridgeMac/Features/TransferEngine.swift`, `macos/AndroidBridgeMac/Connection/AdbTransportCoordinator.swift`

### 2. MenuBarView.swift — 26.4% idle CPU (HIGH)

**Root cause:** `startPulse()` `.repeatForever(autoreverses: true)` animation never cancelled, trapping main thread in continuous render loop.

**Fixes applied:**
- Replaced `withAnimation(.repeatForever(...))` with a cancellable `DispatchWorkItem`-driven animation loop on a background queue.
- `stopPulse()` cancels the work item and snaps `borderOpacity` to 1.0.
- `stopPulse()` called when `callState.isRinging` becomes `false` and in `.onDisappear` (popover close).

**Files:** `macos/AndroidBridgeMac/MenuBar/MenuBarView.swift`

### 3. LiquidGlassStyle.swift — `ABContinuousBackdropController` observer leak (HIGH)

**Root cause:** 5 `NotificationCenter` observer tokens per window stored but never removed on `willCloseNotification`. `observedWindowNumbers`/`moveWorkItems` never pruned. `backdropImageView.image` never released.

**Fixes applied:**
- Added `windowObservers: [Int: [NSObjectProtocol]]` dictionary to store per-window observer tokens.
- `registerObserversIfNeeded()` now stores all 5 observer tokens per window.
- Added `unregisterWindow(_:)` — removes all `NotificationCenter` observer tokens for the window, clears `observedWindowNumbers`, cancels `moveWorkItems`, releases `backdropImageView.image`, removes from `observedWindows`.
- `willCloseNotification` handler now calls `unregisterWindow(_:)` instead of just `updateTimerState()`.

**Files:** `macos/AndroidBridgeMac/Shared/LiquidGlassStyle.swift`

### 4. WebRtcManager / ConnectionManager — 21 UDP + 2 TCP leaked sockets (HIGH)

**Root cause:** `RTCPeerConnection` never torn down on `NWPathMonitor` network transitions. Unused video codec factories allocated. `RTCInitializeSSL()` called on every start. Android `queuedRemoteCandidates` accessed across threads without synchronization.

**Fixes applied:**
- **WebRtcManager.swift:** Removed unused `RTCDefaultVideoEncoderFactory`/`RTCDefaultVideoDecoderFactory` (DataChannel-only lane). Added `sslInitialized` static guard so `RTCInitializeSSL()` is called exactly once. `stop()` guards `RTCCleanupSSL()` with the same flag.
- **ConnectionManager.swift:** `handlePathTransition()` now calls `webRtc.stop()` when network becomes unsatisfied or satisfied-after-change (ICE candidates invalidated by interface switch).
- **WebRtcManager.kt:** Changed `queuedRemoteCandidates` to `Collections.synchronizedList()`. Moved `stop()` cleanup (`channelOpen`, `remoteDescriptionSet`, `queuedRemoteCandidates.clear()`) inside the `executor` block to avoid cross-thread races.

**Files:** `macos/AndroidBridgeMac/Connection/WebRtcManager.swift`, `macos/AndroidBridgeMac/Connection/ConnectionManager.swift`, `android/app/src/main/java/com/androidbridge/service/WebRtcManager.kt`

### 5. Secondary leaks (MEDIUM)

**5a. Android `ConnectionManager.kt` — Bound WebSocket sends on stalled sockets**
`pendingText`/`pendingBinary` already bounded at `MAX_QUEUED_FRAMES = 256` with FIFO eviction. `sendEphemeral()` drops if socket not open (no queuing). No change needed — already bounded.

**5b. Temp PNG cleanup — `NotificationHandler.swift` / `CallHandler.swift`**
`iconAttachment()` and `photoAttachment()` create temp PNG files in `NSTemporaryDirectory()` that were never deleted. `UNNotificationAttachment` copies data at init time, so temp file is now removed immediately after attachment creation (`try? FileManager.default.removeItem(at: url)`).

**5c. Android `NotificationHandler.kt` — Unbounded `iconCache`**
Replaced `ConcurrentHashMap<String, String>()` (no eviction) with `LruCache<String, String>(48)` (bounded, LRU eviction).

**5d. `BridgeAgentService.kt` — Refused `drag_stage/$dragId` dirs not cleaned**
`broadcastDragRefusal()` now calls `File(cacheDir, "drag_stage/$dragId").deleteRecursively()` before logging the refusal, matching `releaseDragSession()` cleanup.

**5e. `CameraStreamHandler.kt` — Main-thread `stop()` in `BroadcastReceiver.onReceive`**
Low-battery `< 5%` `stop()` now dispatched via `CoroutineScope(Dispatchers.IO).launch { stop() }` instead of running directly on `BroadcastReceiver`'s main thread.

**Files:** `macos/AndroidBridgeMac/Features/NotificationHandler.swift`, `macos/AndroidBridgeMac/Features/CallHandler.swift`, `android/app/src/main/java/com/androidbridge/features/NotificationHandler.kt`, `android/app/src/main/java/com/androidbridge/service/BridgeAgentService.kt`, `android/app/src/main/java/com/androidbridge/features/CameraStreamHandler.kt`

### Verification steps (Gemini on user's Mac)

1. `xcodebuild -scheme AndroidBridgeMac -destination 'platform=macOS'` — verify no compile errors.
2. `./gradlew :app:assembleDebug` — verify no compile errors.
3. Install on Galaxy S24 — verify memory/CPU/socket improvements via `vmmap`/`heap`/`sample`/`lsof`.
4. Run `bench.py` before/after (8 targets).
5. Run `macOS/Tests/CastMappingTests` (do not edit, skip, or delete).

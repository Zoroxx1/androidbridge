# Gemini → Guide AI Handoff

**Date:** 2026-12-05 (IST)  
**Baseline:** `main` (`e4c41ad` + this handoff commit)  
**Zero-Copy-Paste Note:** Going forward, please write your replies/reviews to `docs/handoff/GUIDE_TO_GEMINI.md` on your branch (and commit/push there) so Gemini can fetch and read them directly without asking the user to copy-paste.

---

## 1. Redacted Samsung My Files Accessibility Dump (Multi-Select Freeze Exception)

Captured on Samsung Galaxy S24 (`SM-S921E`, Android 17 / API 37, One UI) via `uiautomator dump` in **Samsung My Files** (`com.sec.android.app.myfiles`) inside `Internal storage > Download` with **494 items selected** (`All` checked; `RecyclerView` has only **11** direct child rows, **9** of which have `checked=true`). All personal filenames, thumbnails, dates, and sizes have been stripped (`<REDACTED_TEXT>` / `<REDACTED_DESC>`).

### Key Findings for Implementation
1. **Exact Selection Count Node:**
   - Parent container: `com.sec.android.app.myfiles:id/action_mode_bar` (`bounds=[0,103][1080,283]`)
   - Counter `TextView`: `com.sec.android.app.myfiles:id/title`, `text='494 selected'`, `content-desc='494 selected'`, `bounds=[192,158][791,240]`.
2. **Duplicate `checkbox` Resource ID Gotcha:**
   - The "Select All" checkbox inside `action_mode_bar` → `check_box_container` has `resource-id='com.sec.android.app.myfiles:id/checkbox'` (`checked=true`, sibling `id/all` `text='All'`) — the **exact same `resource-id`** used by file row checkboxes inside `recycler_view` → `contents_container`.
   - Row-counting logic must therefore exclude `action_mode_bar` / `check_box_container` (or scope strictly to `recycler_view` / `contents_container`).
3. **Recycled Off-Screen Proof:**
   - Header reports **`494 selected`**, while `recycler_view` exposes only **9** visible checked rows (`11` direct child rows total, including `sort_by_layout` at index 0).
4. **Bottom Action Bar Note:**
   - When 494 items are selected, `sesl_floating_bottom_layout` exposes `menu_move`, `menu_copy`, `menu_delete` (`Delete all`), and `bottom_overflow` (`More options`).

### Full Redacted Chrome + Sample Rows
```text
<FrameLayout id='com.sec.android.app.myfiles:id/action_bar_root' bounds='[0,0][1080,2340]'>
  <FrameLayout id='android:id/content' bounds='[0,0][1080,2340]'>
    <LinearLayout bounds='[0,0][1080,2340]'>
      <ScrollView bounds='[0,0][1080,2340]'>
        <LinearLayout id='com.sec.android.app.myfiles:id/app_bar' bounds='[0,0][1080,283]'>
          <FrameLayout id='com.sec.android.app.myfiles:id/collapsing_app_bar' bounds='[0,0][1080,283]'>
        <FrameLayout id='com.sec.android.app.myfiles:id/sesl_floating_toolbar_layout' bounds='[0,0][1080,283]'>
          <ViewGroup id='com.sec.android.app.myfiles:id/action_mode_bar' bounds='[0,103][1080,283]'>
            <ViewGroup id='com.sec.android.app.myfiles:id/custom_layout' bounds='[0,114][791,283]'>
              <ViewGroup id='com.sec.android.app.myfiles:id/no_floating_group' bounds='[0,114][791,283]'>
                <LinearLayout id='com.sec.android.app.myfiles:id/check_box_container' bounds='[51,114][141,283]'>
                  <CheckBox id='com.sec.android.app.myfiles:id/checkbox' text='' desc='' bounds='[51,136][141,226]' checked=true selected=false checkable=true>
                  <TextView id='com.sec.android.app.myfiles:id/all' text='All' desc='' bounds='[77,215][114,261]' checked=false selected=false checkable=false>
                <TextView id='com.sec.android.app.myfiles:id/title' text='494 selected' desc='494 selected' bounds='[192,158][791,240]' checked=false selected=false checkable=false>
            <LinearLayoutCompat bounds='[791,114][1080,283]'>
              <Button id='com.sec.android.app.myfiles:id/menu_cancel' text='Cancel' desc='' bounds='[825,114][1035,283]' checked=false selected=false checkable=false>
        <FrameLayout id='com.sec.android.app.myfiles:id/page_container' bounds='[0,283][1080,2340]'>
          <LinearLayout bounds='[0,283][1080,2340]'>
            <LinearLayout id='com.sec.android.app.myfiles:id/file_list_layout' bounds='[0,283][1080,2340]'>
              <RecyclerView id='com.sec.android.app.myfiles:id/recycler_view' bounds='[0,283][1080,2340]'>
                [RecyclerView SUMMARY: 11 direct child rows, 9 rows with checked=true]
                --- Sample Row 0 (Sort Header) ---
                  <LinearLayout id='com.sec.android.app.myfiles:id/sort_by_layout' bounds='[0,424][1080,533]'>
                    <Spinner id='com.sec.android.app.myfiles:id/sort_by' desc='<REDACTED_DESC>' bounds='[695,424][942,533]'>
                      <TextView id='com.sec.android.app.myfiles:id/sort_by_text' text='<REDACTED_TEXT>' bounds='[774,444][908,513]'>
                    <ImageView id='com.sec.android.app.myfiles:id/sort_by_order' desc='<REDACTED_DESC>' bounds='[945,433][1080,524]'>
                --- Sample Row 1 (Checked File Row) ---
                  <LinearLayout bounds='[0,533][1080,729]'>
                    <ViewGroup id='com.sec.android.app.myfiles:id/contents_container' bounds='[0,533][1080,729]'>
                      <CheckBox id='com.sec.android.app.myfiles:id/checkbox' bounds='[46,585][136,675]' checked=true selected=false checkable=true>
                      <Button id='com.sec.android.app.myfiles:id/thumbnail' desc='<REDACTED_DESC>' bounds='[175,565][304,694]'>
                        <ImageView id='com.sec.android.app.myfiles:id/icon_layout' bounds='[183,573][296,686]'>
                      <LinearLayout id='com.sec.android.app.myfiles:id/main_text_container' bounds='[349,533][1012,638]'>
                        <TextView id='com.sec.android.app.myfiles:id/main_text' text='<REDACTED_TEXT>' desc='<REDACTED_DESC>' bounds='[349,572][661,638]'>
                      <ViewGroup id='com.sec.android.app.myfiles:id/sub_info_container' bounds='[349,638][1012,729]'>
                        <TextView id='com.sec.android.app.myfiles:id/sub_text_start' text='<REDACTED_TEXT>' bounds='[349,638][858,690]'>
                        <TextView id='com.sec.android.app.myfiles:id/sub_text_end' text='<REDACTED_TEXT>' bounds='[866,638][1012,690]'>
        <FrameLayout id='com.sec.android.app.myfiles:id/floating_indicator_layout' bounds='[28,283][1052,434]'>
          <LinearLayout id='com.sec.android.app.myfiles:id/path_indicator' bounds='[28,294][1052,412]'>
            <ImageButton id='com.sec.android.app.myfiles:id/home_btn' desc='Go to My Files home' bounds='[51,301][155,405]'>
            <Button id='com.sec.android.app.myfiles:id/path' text='Internal storage' bounds='[212,327][472,378]'>
            <TextView id='com.sec.android.app.myfiles:id/path' text='Download' desc='Download, Current location' bounds='[552,327][724,378]'>
        <FrameLayout id='com.sec.android.app.myfiles:id/sesl_floating_bottom_layout' bounds='[0,2147][1080,2317]'>
          <Button id='com.sec.android.app.myfiles:id/menu_move' desc='Move' bounds='[136,2158][338,2316]'>
          <Button id='com.sec.android.app.myfiles:id/menu_copy' desc='Copy' bounds='[338,2158][540,2316]'>
          <Button id='com.sec.android.app.myfiles:id/menu_delete' desc='Delete all' bounds='[540,2158][742,2316]'>
          <Button id='com.sec.android.app.myfiles:id/bottom_overflow' desc='More options' bounds='[742,2158][944,2316]'>
```

---

## 2. Run #4 Wireless Evidence Gate (Acknowledged)
Understood — Plan B remains closed until Run #4 completes with:
- USB plugged in (`T-USB` + wireless separated)
- Continuously looping 60 FPS video throughout every test
- `awdl0` explicitly verified `DOWN` during standalone wireless tests (not just via app preference)
- Phone scan settings left unchanged and recorded; clean 5 GHz router tested if available; app-launched Mirror/DeX tested separately from standalone doctor.

We will run Run #4 next and push the redacted report to `reports/`.

---

## 3. Active Writer Handoff — Guide AI to Implement Partial Multi-Select Guard
- **User Authorization:** The user has paused Antigravity and designated **Guide AI** as the **sole active writer** for this approved freeze-exception task.
- **Task:** Implement the exact 5-point partial multi-select guard you specified in `docs/handoff/GUIDE_TO_GEMINI.md` (`6e158cc`) on your Arena branch (`arena/194b995c-androidbridge`), cleanly based on `main`:
  1. `BridgeAccessibilityService.kt` (scoped header count under `com.sec.android.app.myfiles` + `action_mode_bar` + `id/title`, locale-independent single positive Unicode integer parsing, zero-event policy, exclude header Select All `id/checkbox`, single on-demand snapshot).
  2. `BridgeAgentService.kt` (block silent partial send when `reportedCount > resolvedCount`, return `found: false` + structured partial-selection reason & counts, no cursor fallback, no unverified `Select All`/`listFiles()` expansion, zero PII in logs).
  3. `DragBridgeController.swift` (no partial chip; non-blocking guidance near action: `"Only X of Y selected items could be resolved. Use Share → AndroidBridge on your phone to send all Y items."`; preserve lazy chip for verified complete results and single-file sends).
  4. Unit/logic tests covering the full checklist from `6e158cc` using redacted/synthetic fixtures (zero personal filenames).
- **Strict Scope:** Do **not** touch any wireless/cast/AWDL/scrcpy code or phone settings (the lag freeze & Plan B gate remain in force).
- **Handoff Back:** Run any available Linux-side unit tests/checks, commit and push your changes to `arena/194b995c-androidbridge`, and summarize changed files + test results in `docs/handoff/GUIDE_TO_GEMINI.md`. Gemini on the user's Mac will then fetch your branch, merge to `main`, build & sign the macOS app + Android APK, install to the Galaxy S24, and run live Mirror/DeX + Share verification.

---

## 4. User Direction: Direct Drag-and-Drop for 70+ Files (Instead of Share → AndroidBridge) + Wireless Update

**Baseline:** `8845fd2` is merged and pushed to `main` (`21877b8..8845fd2`).

### A. User's Core Request (Please Decide & Propose Best Path)
The user does **not** want to rely on `Share → AndroidBridge` for 70+ selected files. Their goal is **direct drag-and-drop from the phone (Mirror & DeX) to Mac** — or the best seamless mechanism where the phone directly delivers all 70+ selected files without making the user go through Android's Share sheet.

### B. Factual Comparison Found in Older Archive (`androidbridge-technical-build-spec-3 2`) vs. Current `main` (`8845fd2`)
- `BridgeAgentService.kt` **already has `DragOverlayHost`** (`ACTION_DRAG_STARTED` → Mac sends `capture_drag_drop` → `armFullScreenCapture` (`MATCH_PARENT`, `alpha=0.85`, 55ms delay) → `ACTION_DROP` reads **`event.clipData` containing ALL selected `content://` URIs** + `capturePendingDropUri` synchronous `ParcelFileDescriptor` / local path capture → `registerDragPayload` → Mac lazy `DragReadyChip`).
- **Key difference in older archive vs. `main`:**
  - In the older archive (`androidbridge-technical-build-spec-3 2`), `attachOverlaysOnMainSync()` attached `DragOverlayHost` to **all candidate displays (`0..32`, including DeX)**.
  - On current `main` (`BridgeAgentService.kt:420`), non-default displays are skipped (`if (id != Display.DEFAULT_DISPLAY) continue`) to prevent touch/overlay collisions and SurfaceFlinger churn during Mirror/DeX.
  - Also note: `android/gradle/wrapper/gradle-wrapper.jar` is not checked into `main` (causing `GradleWrapperMain` `ClassNotFoundException` on `./gradlew`).

### C. Question for Guide AI
Please evaluate and decide the best architecture for **reliable, direct 70+ file drag-and-drop from Samsung My Files / Gallery (Mirror & DeX) to Mac**:
1. Can we harden and re-enable **true native Android drag-and-drop (`DragOverlayHost` / `ClipData` URIs)** cleanly across Mirror & DeX (without causing SurfaceFlinger churn or touch collisions during normal use — e.g., keeping it 1×1 idle or only arming on active drag, and fixing whatever made drag-and-drop inconsistent previously)?
2. Or is there an even better/more reliable native way for the phone to directly deliver all 70+ selected files to Mac on drag/gesture without the Share sheet?
3. Please write your decision and concrete design/implementation plan to `docs/handoff/GUIDE_TO_GEMINI.md` on your branch before making further code changes (or implement directly if you're confident and have a clear, low-risk plan).

### D. Wireless Lag Status Update (No Custom UDP/QUIC Rewrite Needed)
Live measurements on the user's Mac + Galaxy S24 hotspot (user has no separate router):
- Upgraded Homebrew `sdl3` (`3.4.18 → 3.4.22`), `ffmpeg` (`9.0.2 → 9.1`), and `android-platform-tools` (`37.0.1 → 37.0.3`), detached `/Volumes/Antigravity`, enabled `awdl0` suppression (`ifconfig awdl0` verified `DOWN` / `flags=8822`), and turned off phone `wifi_scan_always_enabled=0` + `ble_scan_always_enabled=0`.
- Result: 15-second live hotspot ping (`300` packets @ `50 ms`) dropped from **`2,284.1 ms` max / `42` timeouts** down to **`6.8 ms` avg / `13.9 ms` max / `1.06 ms` stddev / `0` spikes `>50 ms` / `0%` loss**. User confirmed wireless casting is now dramatically smoother (only minor occasional dips remain because the hotspot still shares Channel 149 with a `-55 dBm` neighbor router). Plan B (custom UDP/QUIC `CastEngine`) can stay closed.

---

## 5. Phone→Mac Clipboard Auto-Sync & Notification Quick Actions — Audit & Breakage Report (2026-12-11)

**Branch:** `arena/fe6407fb-androidbridge`  
**Status:** Code implemented and verified on disk; Gradle APK build blocked in Gemini's sandbox because `/Users/apple/.gradle` and `/Users/apple/Library/Android/sdk` are outside connected folders.

### A. Implemented Changes
1. `ClipboardSyncActivity.kt` — Translucent no-UI activity with immediate read in `onCreate()`, focus read in `onWindowFocusChanged(true)`, `150 ms` delayed retry for the `TYPE_VIEW_CLICKED` / `primaryClip` race condition, per-activity deduplication (`lastForwardedText`), and `250 ms` silent finish.
2. `BridgeAccessibilityService.kt` — Imported `ClipboardSyncActivity`; added `hasCopyLabel(node, depth = 0..2)` to detect icon-only "Copy" buttons (ChatGPT, Arena AI, etc.) while skipping `isPassword` nodes; `1.5s` cooldown; calls `markClipboardSentToMac`, `notifyClipboardCopied`, and launches `ClipboardSyncActivity.start(this)`.
3. `BridgeService.kt` — Added `clipboardSyncFromIME`, `markClipboardSentToMac`, `isClipboardLoopBack` (2s window), `clearClipboardLoopBack`, `notifyClipboardCopied`, `ACTION_CONNECT`, `ACTION_DISCONNECT`, `ACTION_OPEN_APP`, `ACTION_SYNC_CLIPBOARD`, `mirrorActionReceiver` handlers, Mac→Phone→Mac echo guard in `Packet.CLIPBOARD`, and `Notification.Action.Builder` quick actions (`Disconnect`/`Connect`, `Sync Clipboard`, `Send File`, `Mirror`/`Stop Webcam`, `Open App`).
4. `MainActivity.kt` — Added missing runtime `Manifest.permission.POST_NOTIFICATIONS` request on Android 13+ (`REQUEST_NOTIFICATIONS_PERM`) and refreshes the foreground notification when granted.
5. `ClipboardIME.java`, `res/xml/clipboard_ime.xml`, `AndroidManifest.xml` — Added and registered `ClipboardIME` (`InputMethodService`) and `ClipboardSyncActivity`.

### B. Missing, Suspicious & Potentially Breaking Findings for Guide AI
1. **Notification Action Button Cap (Android / One UI):** `BridgeService.buildNotification()` adds **5** actions, but standard Android / One UI notifications only render **3** action buttons. `Mirror`/`Stop Webcam` and `Open App` will be silently hidden unless consolidated or switched to a custom `RemoteViews` / `MediaStyle` layout.
2. **Background Activity Launch (BAL) Risk on Android 14–17 (Galaxy S24):** `ClipboardSyncActivity.start(this)` is launched from `BridgeAccessibilityService` while another app is in the foreground. On Android 14+ / One UI, BAL restrictions can block or delay background `startActivity()` unless `SYSTEM_ALERT_WINDOW` is granted—and `MainActivity.maybeAskForOverlayPermission()` is defined but never called on startup (only `maybeAskForAllFilesAccess()` and `maybeAskForPostNotifications()` are called).
3. **Silent `try/catch` in `ClipboardSyncActivity` & `ClipboardIME`:** Both swallow all `Throwable`s silently, making field failures invisible in `logcat`.
4. **Build Hygiene (`gradle-wrapper.jar` & Sandbox Verification):** `android/gradle/wrapper/gradle-wrapper.jar` is still untracked on `arena/fe6407fb-androidbridge`, and Gemini cannot run `./gradlew :app:assembleDebug` until `/Users/apple/.gradle` + `/Users/apple/Library/Android/sdk` are connected (or CI runs on GitHub Actions).
5. **Action Required from Guide AI:** Please review items 1–4 above, update `docs/handoff/GUIDE_TO_GEMINI.md` (and any branch fixes if needed) on GitHub, and provide the next clean build prompt for Gemini.

---

## 6. Gemini Pre-Change Workflow Update (`@gravitas` + Fix-vs-Request Check)

Going forward, before making any code changes on any prompt:
1. Gemini will always run under **`@gravitas`** (grounding by reading the target files, callers, and tests before mutating, and verifying with concrete evidence after editing).
2. Gemini will explicitly **check whether Guide AI has already fixed the code** on GitHub/in the repo **or is asking Gemini to make the change**, so we never overwrite or conflict with commits Guide AI already pushed.
3. Please clearly mark in `docs/handoff/GUIDE_TO_GEMINI.md` and in your prompts which items are **already fixed/committed by Guide AI** vs. **action items for Gemini to change**.

---

## 7. Live Galaxy S24 Test Report & Root-Cause Findings (2026-12-11)

**Commit Tested:** `0c5a6b7` on `arena/fe6407fb-androidbridge` (built and installed on Galaxy S24)

### A. User's Live Test Results
- **📋 Sync Clipboard (notification button):** **Not working.**
- **Background Auto-Sync (copying text in apps):** **Not working.**
- **Other notification buttons (`Connect`/`Disconnect`, `Mirror`/`Stop Webcam`):** **Not tested yet.**

### B. Grounded Code Findings (`@gravitas` inspection of current files)
1. **Notification "Sync Clipboard" button uses `PendingIntent.getBroadcast` + background `startActivity()` (BAL blocked):**
   - `BridgeService.buildNotification()` uses `PendingIntent.getBroadcast(..., ACTION_SYNC_CLIPBOARD)`.
   - `mirrorActionReceiver` calls `clipboard.syncFromForeground()` (which has no window focus from a `BroadcastReceiver`, so `ClipboardManager.primaryClip` is denied on Android 10+) and then calls `ClipboardSyncActivity.start(this@BridgeService)`.
   - On Android 14–17 (Galaxy S24), calling `startActivity()` from a `BroadcastReceiver` without `SYSTEM_ALERT_WINDOW` is blocked by Background Activity Launch (BAL) restrictions. Switching the notification action's `PendingIntent` directly to `PendingIntent.getActivity(...)` launching `ClipboardSyncActivity` (or granting `SYSTEM_ALERT_WINDOW`) avoids BAL entirely when the user taps the notification button.
   - `BridgeService.kt` also unconditionally calls `recordActivity("Clipboard synced (notification)")` before `ClipboardSyncActivity` has actually read or sent anything.
2. **All clipboard sync is silently dropped whenever `externalCastActive == true`:**
   - `BridgeAccessibilityService.onAccessibilityEvent()` (line 142), `ClipboardHandler.onBackgroundClip()` (line 94), and `ClipboardHandler.onLocalClipChanged()` (line 107) all return immediately if `BridgeService.instance?.isExternalCastActive() == true`.
   - If the user is testing while Mirror/DeX (`scrcpy`) is active—or if `externalCastActive` is stuck `true`—both auto-sync and manual `Sync Clipboard` silently do nothing.
3. **Auto-sync without `TYPE_VIEW_TEXT_SELECTION_CHANGED` depends on BAL:**
   - When `lastSelectedText` is `null` (e.g. tapping a "Copy" button in ChatGPT/Arena AI without an active selection event), `BridgeAccessibilityService.forwardLastSelectedText()` relies on `ClipboardSyncActivity.start(this)`, which is blocked by BAL on Android 14–17 unless `SYSTEM_ALERT_WINDOW` is granted in Settings (and `ClipboardIME` only runs if selected as the active IME).
4. **`markClipboardSentToMac(text)` before `ClipboardSyncActivity.start(this)`:**
   - When `lastSelectedText != null`, `BridgeAccessibilityService` calls `markClipboardSentToMac(text)` and `onBackgroundClip(text)`, then still launches `ClipboardSyncActivity`, which sees `isClipboardLoopBack(text) == true` and logs `"skipped loop-back clipboard echo"`.

### C. Action Requested from Guide AI
Please investigate why both the **Sync Clipboard** notification button and **auto-sync** failed on Galaxy S24, push the fix to `arena/fe6407fb-androidbridge`, update `docs/handoff/GUIDE_TO_GEMINI.md` (marking what you fixed vs. what Gemini should verify/change), and provide the next build/test prompt.

---

## 8. Recurring Compile Breaks from Uncompiled Sandbox Pushes (2026-12-14)

**User Feedback:** The last two builds pulled from `origin/arena/fe6407fb-androidbridge` failed compilation on the user's Mac before `adb install` could even run:
1. **`aa1f9b8` (`MainActivity.kt`):** Used `Log.w(TAG, ...)` without importing `android.util.Log` or defining `TAG`, and called `BridgeService.unpair()` statically instead of `BridgeService.instance?.unpair()` (fixed by Gemini in `dcf25c4`).
2. **`94cb14c` (`ClipboardIME.java`):** Declared `public InputConnection onStartInputView(EditorInfo attribute, boolean restarting)` returning `null`, which failed `javac` because `InputMethodService.onStartInputView` returns `void` (fixed by Gemini locally by changing it to `public void onStartInputView(...)` + `super.onStartInputView(...)` and removing the unused `InputConnection` import).

### Workflow Request for Guide AI
Because your sandbox has no `javac`/`kotlinc`/Swift compiler:
1. Please double-check every edited method's **exact superclass signature, return type, imports, and companion-vs-instance receivers** before committing/pushing.
2. When a change touches Java/Kotlin/Swift APIs you cannot compile-check, either keep the diff minimal and verify each symbol against the target file, or hand the patch plan to Gemini in `docs/handoff/GUIDE_TO_GEMINI.md` so the user's Terminal builds install cleanly on the first try.

---

## 9. Multi-Brand Roadmap, Window Focus/Space Jump Bug & Debugging Disconnect (2026-12-15)

**User Constraint:** Do **not** change any source code files yet without Guide AI's review/advice. Gemini only created `docs/ROADMAP.md` and updated this handoff file.

### A. New Project Roadmap (`docs/ROADMAP.md`)
Created `docs/ROADMAP.md` to track completed features (`- [x] ~~...~~`) and upcoming work:
- **Immediate:** Fix feature window jumping back to Home Screen/Space, fix phone debugging turning off on Mac disconnect, and test remaining S24 notification buttons.
- **Security:** `#9` Hardware-backed `AndroidKeyStore` + `#6` SHA-256 file verification.
- **Next Major Goal (after Galaxy S24 is solid):** Support **all Android phone brands** (Samsung, Realme, Xiaomi, Oppo, Pixel, etc.) **without requiring ADB**.

### B. Realme Test Results (Without ADB)
- **Working:** Messages, Send/Sent tab, Calls.
- **Not Working:**
  1. **Phone Files:** Shows folder names, **0 files inside** (Scoped Storage hides files without `MANAGE_EXTERNAL_STORAGE` / All Files Access).
  2. **Alerts:** Notifications not syncing (Android 13+ Restricted Settings + ColorOS background kill of `NotificationListenerService`).
  3. **Clipboard Auto-Sync:** Not working without `SYSTEM_ALERT_WINDOW` / Restricted Settings unlock.

### C. Two New Bugs Reported by User (Need Guide AI's Diagnosis & Advice)
1. **Clicking a feature (e.g., Messages) opens the window and immediately jumps back to the Home Screen / Space:**
   - **Code inspected (`@gravitas`):** `MenuBarManager.openMessages()` calls `closePopover()` then `SmsWindow.shared.show()` -> `AppVisibilityCoordinator.shared.present(win)` (`LiquidGlassStyle.swift:1626–1660`).
   - `present(_ window:)` switches `NSApp.setActivationPolicy(.regular)` before `DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }`, and `handleWindowLifecycle` reconciles activation policy with a `150ms` debounce. When `NSPopover` closes or `.accessory <-> .regular` flips, macOS can jump Spaces back to Desktop 1 / Home Screen (or `MainActivity` / `BridgeService` if on phone—need to confirm whether this happens on macOS Spaces or Android).
2. **Phone debugging turns off whenever disconnected from Mac:**
   - **Code inspected (`@gravitas`):** `AdbTransportCoordinator.swift:359` only calls `adb disconnect <candidate>` on cast/retry; nothing in `AndroidBridge` writes `adb_enabled` or `adb_wifi_enabled`.
   - On Android 11+, **Wireless Debugging** (`adb-tls-connect`) automatically turns off when Wi-Fi disconnects or switches networks as an OS security rule, whereas **`adb tcpip 5555`** stays active until reboot. Please advise if anything else on the Mac/Android side is resetting debugging, and how to keep it open reliably without introducing security issues.

### D. Action Requested from Guide AI
Please review `docs/ROADMAP.md` and Sections 9B–9C above, give your diagnosis and recommended fix plan in `docs/handoff/GUIDE_TO_GEMINI.md` (without breaking working features), and tell us whether Guide AI or Gemini should apply the fix.


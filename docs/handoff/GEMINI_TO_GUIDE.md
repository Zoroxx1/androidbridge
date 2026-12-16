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

## 10. Memory Bloat (5.1 GB / 5.0 GB Swap), 26.4% Idle CPU & Codebase Leak Audit (2026-12-15)

**Branch:** `arena/fe6407fb-androidbridge` (pulled to `778d9b0`)  
**Target Audited:** Running `/Applications/AndroidBridge.app` (`AndroidBridgeMac`, launched 2026-12-10, uptime `04-15:02:00`, OS `macOS 27.2.1 (26B131)`) + `macos/AndroidBridgeMac/` + `android/app/src/main/`  
**Scope:** Excludes already-reported Section 9 items (window Space-jump fix in `778d9b0`, debugging disconnect reminder, Realme onboarding). Zero PII.

---

### A. Live Process Inspection Summary

| Tool | Observed Metrics |
|---|---|
| `ps` | `RSS = 153,712 KB`, `VSZ = 496,127,248`, `%MEM = 1.8%`, **`%CPU = 26.4%`** (idle!) |
| `vmmap --summary` | **`Physical footprint: 5.1G` (`5.9G` peak)**; `Writable regions: Total=6.6G, written=374.5M–377.2M (6%), resident=132.2M–144.5M (2%), swapped_out=5.0G (76–77%)` |
| `footprint` | **`5262 MB` total**: `Malloc Large = 4767 MB`, `Malloc Small = 365 MB (515 regions)`, `Untagged = 33 MB (74)`, `IOAccelerator = 26 MB (84)`, `CoreAnimation = 24 MB (357)`, `IOSurface = 6064 KB (123)`, `CG Image = 2368 KB (50)`, `CoreImage = 1536 KB (3)` |
| `vmmap -wide / -v` | `DefaultMallocZone` holds ~`4.8G` across `65–69` `Malloc Large` regions spanning a contiguous virtual range (`0x7304400000..0x7435d3c000` = `0x13193c000` bytes), starting with a ~1.25× geometric reallocation ladder (`624K -> 784K -> 1008K -> 1232K -> 1536K -> 1920K -> 2400K -> 3008K -> 3760K -> 4704K -> 5888K -> 7376K -> 9200K -> 11.3M`) followed by ~38 adjacent `128.0M` VM regions |
| `heap -showSizes -s` / `-sortBySize` | `1,287,178–1,297,029` nodes (`~5.34 GB` total): **ONE single `Foundation.__DataStorage._bytes (malloc)` node of `5,126,717,440` bytes (`5.00656e+06 KB`, ~96% of total heap)**; `AGX::G13::ComputeProgramVariant`: **`16,219` (`66,433,024 B`)** + `AGX::ComputeProgramKey`: `4,053` (`3,631,488 B`); `dispatch_group_t`: **`16,291` (`1.30 MB`)**; `SwiftUICore.PropertyList.Element`: `34,384` (`5.34 MB` + storage); `563` `ForEachState<Array<SmsConversation>, Int64, ...>` rows (`~459 KB`) |
| `leaks` | Small `<CGColor>` root leaks (`112 B` each); the `5.126 GB` `__DataStorage._bytes` is **strongly retained / reachable**, not orphaned |
| `sample` (`2s`, `10ms`) | Main thread continuously busy (`17/125` samples) in `UC::DriverCore::continueProcessing() -> NSDisplayCycleFlush -> NSHostingView.layout() -> ViewGraphRootValueUpdater.render -> ShapeStyleResolver.updateValue -> AnimatableAttributeHelper -> RepeatAnimation.animate` |
| `lsof -a -i` | `164` total open FDs including **`21` stale UDP sockets** across old IPv4/IPv6 network prefixes, **`2` TCP `LISTEN` sockets** (WebRTC ICE), and the active loopback `:5037` ADB tracker TCP socket |

---

### B. Root Causes & Recommended Fixes (Ranked by Impact)

#### 1. CRITICAL — 5.12 GB `Foundation.__DataStorage` Leak in `TransferEngine.swift`
- **Locations:** `macos/AndroidBridgeMac/Features/TransferEngine.swift`
  - `readBuffer`: lines `67`, `150`, `821`, `855`, `918`, `1051`, `1063–1091`, `1426`
  - `trackerBuffer`: lines `202`, `416`, `452`, `467`, `482`
  - `pendingJSONFrames`: line `1020`; `thumbWaiters`: line `1463`
- **Root Cause (Reproduced & Verified Live with `swift` on this host):**
  1. `receiveNext(on:)` (`line 1051`) appends incoming TCP/TLS chunks into `self.readBuffer` (`Data()`), and `drainFrames()` (`line 1075`) pops consumed frames with `readBuffer.removeFirst(5 + len)`.
  2. In Swift's `Foundation.Data`, `removeFirst(n)` only advances the slice `startIndex` (`startIndex += n`) **without resetting `startIndex` to `0` or compacting/reclaiming backing storage**. Every byte streamed over `TransferEngine` (file fetches, thumbnails, drag items, notifications) permanently shifts `startIndex` forward and forces `__DataStorage._bytes` to `realloc` in ~1.25× steps up to **`5,126,717,440` bytes (~4.77 GiB)**—matching the exact `624K -> 784K -> ... -> 128.0M` VM ladder observed in `vmmap`.
  3. Worse, all reset/disconnect paths (`lines 150, 821, 855, 918, 1426`) call `readBuffer.removeAll(keepingCapacity: true)`, which **preserves both the multi-GB backing allocation and the huge `startIndex` across reconnects**. (A local Swift reproduction calling `append(262_144)` + `removeFirst(262_144)` × 2,000 + `removeAll(keepingCapacity: true)` left `count = 0`, `startIndex = 524_288_000`, `phys_footprint = 552 MB`.)
  4. The exact same `removeFirst` + `removeAll(keepingCapacity: true)` bug exists on `trackerBuffer` (`lines 416, 452, 467, 482`).
  5. Additionally, `drainFrames()` (`lines 1069–1070`) computes `let len = Int((b1 << 24) | (b2 << 16) | (b3 << 8) | b4)` with **no max frame size validation** (whereas Android `BridgeAgentService.kt:1447` enforces `0..16 MB`). A corrupt/desynced header can stall draining forever while `receiveNext` appends endlessly.
- **Other `Data` Buffers Audited (Cleared / Bounded):**
  - `FileTransfer.swift` (`33–85`): writes chunks directly to `FileHandle` without accumulating in memory (`append` returns early if `handle == nil`).
  - `WebcamReceiver.swift` (`585–627`) / `WebcamFeedWindow.swift`: `annexBToAVCC` uses per-frame local `Data` only (ephemeral, no persistent accumulator).
  - `ScrcpyProcessGroup.swift` (`118–127`): `stderrTail` caps at 12 strings (`Array.removeFirst()`, not `Data`); `errHandle.availableData` is local to each readability callback.
  - `AdbTransportCoordinator.swift` (`151–152`) & `TransferEngine.runAdb` (`810–811`): `readDataToEndOfFile()` returns finite CLI strings, not persistent buffers (though sequential `stdout`/`stderr` reads risk deadlock—see item 6.1).
  - `TransferEngine.swift` `readBuffer` (+ `trackerBuffer`) is therefore the **confirmed sole `5.0 GB` `__DataStorage._bytes` leak source**.
- **Recommended Fix:**
  - Track an integer `readOffset = 0` (`trackerOffset = 0`). When fully drained (`offset == buffer.count`), reset `buffer = Data(); offset = 0` immediately. When remainder > 0 and `offset >= 64 * 1024` (or `offset > buffer.count / 2`), compact via `buffer = Data(buffer[offset...]); offset = 0`.
  - Replace every `removeAll(keepingCapacity: true)` on `readBuffer` and `trackerBuffer` with `= Data()` (zero retained capacity on disconnect/reset).
  - Reject `len < 0 || len > 16 * 1024 * 1024` in `drainFrames()` by cancelling and reconnecting.
  - Cap `pendingJSONFrames` (`line 1020`, e.g. max 256 frames matching Android `ConnectionManager.kt:56`) and cap `thumb.buffer` (`line 1463`, e.g. 4 MB).

#### 2. HIGH — 26.4% Idle CPU + 66 MB `AGX::G13::ComputeProgramVariant` / `16k dispatch_group_t` Churn
- **Locations:**
  - `macos/AndroidBridgeMac/MenuBar/MenuBarView.swift` (`76–103`: `callBar` ring pulse overlay + `startPulse()`)
  - `macos/AndroidBridgeMac/MenuBar/MenuBarManager.swift` (`28–30`: persistent `NSHostingController`)
- **Root Cause:**
  - Live `sample` proves the main thread is trapped in a continuous `RepeatAnimation.animate -> ShapeStyleResolver.updateValue -> ViewGraphRootValueUpdater.render -> NSHostingView.layout() -> NSDisplayCycleFlush` loop (`17/125` samples), burning `26.4%` CPU idle and accumulating `16,219` Metal `AGX::G13::ComputeProgramVariant` objects (`66.43 MB`), `16,291` `dispatch_group_t`s, and `34k+` `SwiftUICore.PropertyList.Element` allocations.
  - In `MenuBarView.swift:98–103`, `startPulse()` runs `withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { ui.borderOpacity = 0.3 }`. When `callState.isRinging` becomes `false` (`lines 92–94`), `ui.borderOpacity = 1.0` is set *without* overriding/cancelling the repeating animation transaction, and `MenuBarManager.popover.contentViewController` stays alive for the app's entire lifetime—so `RepeatAnimation` continues ticking indefinitely even after ringing stops and the popover closes.
- **Recommended Fix:**
  - Replace `@Published borderOpacity` + `withAnimation(.repeatForever)` with a child view mounted only `if callState.isRinging && isPopoverVisible` (using `withTransaction` / explicit finite reset `withAnimation(.linear(duration: 0.01)) { ... }` on `.onDisappear` and `isRinging == false`), or animate via a lightweight `CAShapeLayer` pulse started/removed strictly while ringing & visible.

#### 3. HIGH — Leaked Window Observers & Continuous Backdrop Capture (`LiquidGlassStyle.swift`)
- **Locations:**
  - `macos/AndroidBridgeMac/Shared/LiquidGlassStyle.swift` (`915–1127`: `ABContinuousBackdropController`; `696–703`: `ABAppearance`; `1558–1566`: `AppVisibilityCoordinator`)
- **Root Cause:**
  - `ABContinuousBackdropController.registerObserversIfNeeded(for:)` (`lines 963–991`) installs **5 block-based `NotificationCenter` observers per window** and discards all returned `NSObjectProtocol` tokens, while `willCloseNotification` (`lines 987–991`) never removes `window.windowNumber` from `observedWindowNumbers`, never cancels `moveWorkItems[num]`, and never clears `backdropImageView.image = nil`. Reopened windows accumulate leaked observers/closures or skip observer attachment if `windowNumber` is reused.
  - When `blurMode == .continuous`, `captureNow()` (`lines 1062–1126`) fires at `1 Hz` (`refreshTimer`, `line 1034`) + `80ms` on move, allocating `SCScreenshotManager` + `CIImage` + `CIContext.createCGImage` + `NSImage` + `CGColor` objects (`leaks` flagged leaked `<CGColor>` roots).
  - `AppVisibilityCoordinator.register` (`lines 1558–1566`) similarly tracks `observedWindowNumbers` (`Set<Int>`) with no removal on `willCloseNotification`.
- **Recommended Fix:**
  - Store the 5 observer tokens per `ObjectIdentifier(window)` in `ABContinuousBackdropController` and remove them on `willCloseNotification`, along with removing `observedWindowNumbers`, cancelling `moveWorkItems[num]`, and setting `backdropImageView.image = nil`.

#### 4. HIGH — Leaked UDP & TCP `LISTEN` Sockets (`21` UDP + `2` TCP) in `WebRtcManager`
- **Locations:**
  - `macos/AndroidBridgeMac/Connection/WebRtcManager.swift` (`24–80`, `110–124`)
  - `macos/AndroidBridgeMac/Connection/ConnectionManager.swift` (`343`, `439`, `442`, `503`, `694`)
  - `android/app/src/main/java/com/androidbridge/service/WebRtcManager.kt` (`68–114`)
- **Root Cause:**
  - `lsof` shows **21 UDP sockets** (across stale IPv4/IPv6 network prefixes) and **2 TCP `LISTEN` sockets** still bound inside `AndroidBridgeMac` days after launch.
  - `WebRtcManager` starts with `continualGatheringPolicy = .gatherOnce` (`WebRtcManager.swift:36`) and is never torn down/rebuilt when `NWPathMonitor` fires interface transitions (`handlePathTransition`), so ICE host/STUN sockets from prior networks remain open indefinitely.
  - `ConnectionManager.syncCastStateOrRestartWebRtc()` (`lines 503, 694`) invokes `webRtc.restartIfIdle()` on every inbound `.status` packet, while `start()`/`stop()` repeatedly allocate `RTCDefaultVideoEncoderFactory`/`RTCDefaultVideoDecoderFactory` (unneeded for DataChannel-only traffic) and toggle global `RTCInitializeSSL()` / `RTCCleanupSSL()`.
  - On Android (`WebRtcManager.kt:96–113`), `stop()` clears `queuedRemoteCandidates` on the caller thread while `executor` mutates it asynchronously, creating a `ConcurrentModificationException` / race risk during rapid network transitions.
- **Recommended Fix:**
  - Note `docs/ROADMAP.md` marks WebRTC binary payload as deferred (`line 40`). If kept as a backup signalling lane, gate `WebRtcManager` behind a feature toggle or only start it when mDNS/cached TLS fails; drop unused video codec factories; call `RTCInitializeSSL()` once per process; cleanly tear down `RTCPeerConnection` on network loss/path change; and synchronize `queuedRemoteCandidates` on `executor` on Android.

#### 5. MEDIUM-HIGH — Unbounded Caches, Retained Hidden SwiftUI Windows & Temp Disk Leaks
1. **Cached Hidden `NSHostingController` Windows Keep Re-rendering (`AppVisibilityCoordinator.configureStandardWindow`, `SmsWindow.swift`, `NotificationHandler.swift`):**
   - `LiquidGlassStyle.swift:1590` sets `isReleasedWhenClosed = false`, so `SmsWindow`, `NotificationsPanel`, `DialerPanel`, `PhoneFilesWindow`, and `WebcamControlPanel` stay retained forever after first open.
   - `SmsView` (`563` `SmsConversation` `ForEachState`s in live `heap`) and `NotificationsCenterView` (`NotificationHandler.maxEntries = 200`, each holding an `NSImage?`) keep `@ObservedObject` subscriptions to `SmsStore.shared`, `NotificationHandler.shared`, and `ABAppearance.shared` even while closed, rebuilding hidden SwiftUI trees on every notification/appearance change.
   - Fix: Clear `window.contentViewController` / tear down heavy SwiftUI subtrees on `windowWillClose` (or pause list rendering when hidden), and move `NotificationEntry.appIcon` (`NSImage`) to a bounded `NSCache`.
2. **Mac Temp PNG File Leak (`NotificationHandler.swift:454–464`, `CallHandler.swift:610–620`):**
   - `iconAttachment(base64:)` and `photoAttachment(base64:)` write `icon-<UUID>.png` / `caller-<UUID>.png` to `temporaryDirectory` on every mirrored banner and caller notification and never delete old temp files (`AppDelegate.cleanupPrivateCaches` only cleans at launch). Also `NotificationHandler.seenKeys` (`line 239`) is never pruned when `entries` hits `maxEntries = 200` (`lines 341–343`).
3. **Android Unbounded `iconCache` (`android/.../features/NotificationHandler.kt:124, 495–508`):**
   - `private val iconCache = ConcurrentHashMap<String, String>()` stores base64 PNG strings for every package ever seen with no LRU eviction or size cap. Replace with `android.util.LruCache<String, String>(48)`.
4. **Android Refused Drag Staging Leak (`BridgeAgentService.kt:782–835, 925–945`):**
   - In `DragOverlayHost.onDragEvent(ACTION_DROP)` (`lines 782–835`), `finalizePendingDropUri()` materializes remote `content://` PFDs into `cacheDir/drag_stage/$dragId` *before* checking `frozen == null || frozen <= 0` or `distinctParents > 1`, and refuses the drag (`broadcastDragRefusal`) without deleting `cacheDir/drag_stage/$dragId` (nor calling `releaseDragSession`).
5. **High-Frequency `LinkKeepAlive` Timer Option (`macos/AndroidBridgeMac/Connection/LinkKeepAlive.swift:11, 89`):**
   - `intervalSeconds = 0.02` (`50 Hz`) dispatches `Task { @MainActor }` + WebSocket `link_ping` 50×/sec when `FeatureFlags.linkKeepAlive` is enabled during wireless cast. Keep `linkKeepAlive` off by default or cap at <= 1–2 Hz if ever enabled in production.

#### 6. MEDIUM — Latent Concurrency, Protocol & Deadlock Risks
1. **`AdbTransportCoordinator.run()` & `TransferEngine.runAdb()` Two-Pipe Sequential Read Deadlock (`AdbTransportCoordinator.swift:151–152`, `TransferEngine.swift:792–814`):**
   - Both call `out.fileHandleForReading.readDataToEndOfFile()` *then* `err.fileHandleForReading.readDataToEndOfFile()` sequentially before `p.waitUntilExit()`. If `adb` fills the `stderr` pipe buffer (~64 KB) before closing `stdout`, the caller deadlocks; additionally, `start-server` can inherit open pipe FDs into the spawned daemon unless stdio is closed/redirected. Merge `stderr` into `stdout` or drain both asynchronously, and use `/dev/null` stdio when launching `start-server`.
2. **Android `ConnectionManager.sendPacket()` Unbounded `outQueue` on Half-Open Sockets (`android/.../ConnectionManager.kt:414–419, 428–433`):**
   - `MAX_QUEUED_FRAMES = 256` (`line 56`) only bounds `pendingText`/`pendingBinary` while disconnected (`active == null`). When `conn.isOpen == true` on a stalled half-open Wi-Fi link, `conn.send(...)` queues frames inside `java-websocket`'s `WebSocketImpl.outQueue` without limit.
3. **Observer Token Cleanup Across Singletons:**
   - `SmsStore.init()` (`SmsWindow.swift:43`), `NotificationHandler.activate()` (`NotificationHandler.swift:245`), and `HandoffHandler.init()` (`HandoffHandler.swift:40`) discard `NotificationCenter` / `NSWorkspace` observer tokens (`LinkKeepAlive.swift:41, 52` does the same for `DistributedNotificationCenter`). While these singletons live for process duration, storing tokens for symmetry/clean shutdown in `stop()` avoids accidental duplicate registration.
4. **Android `CameraStreamHandler.batteryReceiver` Main-Thread `stop()` (`CameraStreamHandler.kt:177–197`):**
   - Calls `stop()` directly inside `BroadcastReceiver.onReceive` on the main thread when battery <5%, while Camera2/MediaCodec teardown runs against `cameraHandler` and `audioScope`. Dispatch teardown safely and guard idempotent state cleanup.
5. **Disk Cache Pruning in Long-Lived Sessions:**
   - `TransferEngine.thumbCacheURL` (`~/Library/Caches/AndroidBridgeThumbs`), `PhoneFilesWindow` QuickLook cache, and `DragLatencyTracker`'s unbounded append-only `drag-latency.log` (`DragBridgeController.swift:1337–1378`) grow indefinitely between app restarts. Add periodic/LRU size caps in addition to `AppDelegate.cleanupPrivateCaches()`.

---

### C. Recommended Action Order for Guide AI
1. **Fix `TransferEngine.swift` (`readBuffer` + `trackerBuffer` offset/compaction, `= Data()` on reset, `16 MB` frame length guard, cap `pendingJSONFrames` & `thumb.buffer`)** — immediately eliminates the 5.12 GB RAM/swap leak.
2. **Fix `MenuBarView.swift` (`startPulse()` `.repeatForever` leak)** — immediately eliminates the 26.4% idle CPU + 66 MB Metal shader / `dispatch_group_t` churn.
3. **Fix `ABContinuousBackdropController` (`LiquidGlassStyle.swift`) observer leak + `WebRtcManager` socket lifecycle leak (`21` UDP + `2` TCP FDs).**
4. **Clean up temp notification/caller PNGs, cap `NotificationHandler.kt` `iconCache`, fix `DragOverlayHost` refused-staging cleanup in `BridgeAgentService.kt`, and fix `TransferEngine.runAdb` two-pipe deadlock.**

---

## 11. Re-Pairing Failure After Unpair (`4002` Loop + Pairing Code Lockout) (2026-12-16)

**Branch:** `arena/fe6407fb-androidbridge` (`327b0dd` + Android `ConnectionManager.kt` fix)

### Root Cause Observed on Live S24 + MacBook Hotspot
1. When **Disconnect / Unpair** was tapped on Android (`BridgeService.unpair()`), Android cleared `paired_mac_token` (`expectedEmpty=true`), while the Mac app (`macos/build/Release/AndroidBridgeMac.app`, pre-`0639d50` build because the user's Mac has Command Line Tools only and no Xcode) kept `paired_mac_token` in Keychain.
2. `ConnectionManager.swift` ignored WebSocket close code `4002` (`token rejected`) and `beginHandshake()` checked `KeychainManager.load()` before `pendingPairingCode`, so the Mac kept sending `auth` instead of `pair`.
3. On Android, `BridgePrefs.consumePairingCode` silently cleared the 6-digit code after 5 failed attempts or 5 minutes without notifying `MainActivity.refreshPairingCard()`, leaving a dead code displayed on screen.

### Fixes Applied
1. **`macos/AndroidBridgeMac/Connection/ConnectionManager.swift` (`327b0dd`):**
   - `pair(code:)` clears any existing `KeychainManager` token/fingerprint and sets `isPaired = false` before connecting so `beginHandshake()` sends `.pair`.
   - `SafeSocketEvent.closed(code: UInt16?)` clears `KeychainManager.delete()`, cached endpoint, and `isPaired = false` whenever Android closes with `4002` (`token rejected`) and `pendingPairingCode == nil`.
2. **`android/app/src/main/java/com/androidbridge/service/ConnectionManager.kt`:**
   - When `consumePairingCode` fails and `currentPairingCode` is now empty (expired or max-attempts reached), calls `BridgeService.newPairingCode(appContext)` and broadcasts `ACTION_CONNECTION_STATE_CHANGED` so `MainActivity.refreshPairingCard()` immediately displays the fresh valid code.

### Action Requested from Guide AI
- Please review both fixes (`ConnectionManager.swift` `327b0dd` and `ConnectionManager.kt`), and note that the user's Mac does not have Xcode installed—so please build/package an updated `AndroidBridgeMac.app` (including Section 10 swap fixes + `327b0dd`) if you are producing a Release artifact, and also check if **Unpair** on Mac should send an explicit `unpair` packet or if `4002` auto-clear is sufficient.



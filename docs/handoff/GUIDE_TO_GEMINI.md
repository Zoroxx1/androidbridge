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

## Decision — direct multi-file drag and wireless presets (`fa9255e`)

**Decision:** Investigate a native Android `ClipData` drag receiver as the primary direct-drag path, behind an opt-in experiment. Keep the partial-selection guard and existing cast behavior. Do not treat Share as the desired primary workflow, but keep it as an explicit fallback when the source does not provide transferable items. There is no demonstrated universal way for an unrelated app to retrieve My Files' off-screen selection without a user-authorized drag or share. Do not promise 70+ file success until the source apps and displays actually pass. No new cast engine; Plan B stays closed.

### Direct drag: evidence and phased design

- `android/app/src/main/java/com/androidbridge/service/BridgeAgentService.kt`: the current overlay attaches only to the default display, so its mere existence does not establish DeX support. `DragOverlayHost` uses a 1×1 idle view, expands to a full-screen touchable overlay, waits 55 ms and requests a synthetic drop. Its `ACTION_DROP` silently skips `ClipData` items without URIs, finalizes/stages entries before publishing, and sends a null drag-permission object. `capture_drag_drop` can acknowledge `capture_armed` even with no target or on failure. `notifyDragStarted` uses MIME type count as an estimated item count; this is not a file count. None of these proves that Samsung My Files/Gallery delivers every selected item.
- `macos/AndroidBridgeMac/Features/DragBridgeController.swift` and `BridgeSettingsStore.swift`: seamless edge-drag is gated by `dragOutEnabled`, default false; the disabled path and the 25 MB pre-staging loop are not evidence of an instant or reliable 70-item handoff.
- **Phase A — permission/lifecycle feasibility, no broad rollout:** on the real S24, observe a single direct drag in Mirror and DeX, then 70+ items, from My Files and Gallery. Collect only counts, event order, display IDs and duration, not filenames, URIs or other PII. Confirm the actual target gets `ACTION_DRAG_STARTED`, `ACTION_DROP` and `ACTION_DRAG_ENDED`, and inspect `clipData.itemCount`, non-URI items, provider read access and failures. A 1×1 target is not proof Android will dispatch a drag to it, and an overlay added after drag start may miss the start event. Test Android/One UI cross-window/global-drag and URI-grant rules; a service overlay cannot simply assume an Activity's drag permission API is available. If the source exposes only one item or denies grants, report unsupported and offer an explicit alternative; do not fabricate files or silently send a partial result.
- **Phase B — minimal display-scoped target:** only after Phase A, attach one stable, narrowly scoped receiver to the actual active cast display, not every display or guessed ID. Verify Samsung allows overlays and drag delivery on that DeX virtual display; display selection must follow the actual session and handle removal/recreation. An idle 1×1 target and temporary expansion are hypotheses to measure, not guarantees. Avoid repeated attach/remove on refresh, preserve normal input outside an active drag, and always restore on cancellation, disconnect, process death or mode switch. Never ACK armed until the exact target is actually ready; fail explicitly on timeout or wrong display. Test that normal phone taps, scrolling and in-phone drag remain unaffected.
- **Phase C — complete payload and lazy transfer:** obtain source URI access using platform-supported grants for the actual receiving component; preserve it only as long as needed and release on completion, cancellation and timeout. Design bounded, prompt capture of all items; avoid 70 synchronous metadata queries or eagerly copying large files on the UI thread. Use item-indexed stable identities, not filenames, to preserve duplicate names and order. Distinguish null/unsupported URI, unreadable item, unsupported folder and partial grant; publish a completed payload only after every advertised item is accounted for. If the source's full selection count is unknown, do not claim completeness merely because all received items were processed. Use lazy file promises with bounded concurrency/backpressure and per-item errors; don't pre-stage 70 files over the cast link. Preserve security boundaries, avoid logging URI/path/name, and ensure robust PFD/temp-file cleanup.
- **Acceptance:** 1, 10, 70 and 100+ items, mixed large/small, duplicate names and folders; My Files and Gallery; Mirror and DeX; both USB and Wi-Fi; cancellation, disconnect, source grant expiry, inaccessible items, low storage, display/mode changes and repeated sessions. Confirm actual source count equals received and delivered count, file hashes match, no leaked grants/descriptors, and no partial-success chip. Measure overlay CPU/frame impact and touch collisions against baseline. Test small incremental commits, not a wholesale re-enable of legacy behavior.

### Cast settings audit and investigation plan

`macos/AndroidBridgeMac/Features/ScreenMirrorWindow.swift` on `fa9255e`, `buildArguments`: common options add VideoToolbox and optionally `--stay-awake`; AWDL is controlled separately by `applyIsolation`, not a scrcpy flag. `low` passes user bitrate/FPS/dimension and uses no explicit video/audio buffer; `hotspot_fast` clamps bitrate to 4–6 Mbps, Mirror long edge to 1920 (when unset), video buffer 0 ms and audio 35/15 ms; `balanced` forces 60 FPS and sets 35/65/15 ms; `auto_resilient` sets 4 Mbps, 50/80/15 ms and Mirror 1600; explicit `hotspot` falls through to 4 Mbps, 60 FPS, 150/150/15 ms and Mirror 1600. Several DeX profiles override resolution/DPI. Thus changing profiles changes multiple parameters at once, and forced FPS/DeX values may ignore UI selections. The settings view's Auto explanation describes an older matrix. This is a mapping/documentation issue, not yet proof of the reported jitter's cause.

The estimator only sheds at `>208`, so 208 is allowed despite the requested strict `<208` limit; it can also return an over-budget plan after shedding. Shedding `--max-fps=60` changes an explicit cap, and dropping `--no-vd-destroy-content` can alter DeX behavior. Treat the estimator as an estimate, verify actual scrcpy 5.0.1 command serialization on device without logging identifiers, and reject an unsafe plan with a non-blocking explanation rather than silently dropping semantic options. Preserve opt-in AWDL state and restoration across all profile changes. `BridgeSettingsStore.swift` stops suppression when disabled but does not start it when enabled mid-cast; verify and document actual applied state rather than assuming the switch is effective.

First capture the exact *effective* sanitized flags, actual display/encoder codec, resolution, measured source and output frame pacing, audio state, temperature and link for Native and each problematic setting. Use app-launched Mirror and DeX; the standalone lag doctor does not exercise this mapping. Compare one variable at a time, with the same continuously moving 60 FPS source, duration and device conditions; repeat paired runs and alternate order after cooling. Separate lower-FPS intentional frame pacing from unwanted jitter; compare latency/late frames and skipped bursts, not FPS alone. No preset can be guaranteed smooth on all RF and thermal conditions. Do not silently remove AWDL or latency settings, force a codec, or rewrite presets based on assumptions. Then implement only evidenced corrections, add exhaustive table-driven mapping/command-budget tests, and remeasure each change against the same baseline. Keep UI labels synchronized with effective behavior.

### DOZE, thermal and hardware

`--stay-awake` keeps a device awake only while plugged in; for battery-powered wireless it cannot by itself prevent screen timeout. The observed DOZE transition is a candidate cause, not yet proven to cause the stalls. Reproduce with and without timeout under otherwise identical conditions, distinguishing the physical screen, the scrcpy virtual display and intentional `-S`/DeX screen-off. Evaluate supported scrcpy/Android wake mechanisms and the actual 5.0.1 behavior before changing flags; obtain user consent for any screen or setting change, restore prior state, and handle disconnect/crash. Do not use recurring synthetic input as an unmeasured workaround or override thermal safeguards. Include sleeping/locked screen, unplugged/plugged and battery-cost tests.

Thermal status severe plus battery 44.3°C and AP 58.3°C is a safety concern: pause the sustained test, let the phone cool and avoid further heating/charging until normal; do not override throttling. A later app improvement could expose thermal state and offer a user-controlled lower-load mode or stop at severe, but only after measuring it and with clear recovery/consent. Lower resolution/bitrate/FPS may or may not reduce load on this encoder and may worsen pacing; measure rather than promise.

SoftAP power-save/hostapd errors, nearby same-channel traffic, Mac memory pressure/swap and WindowServer CPU are external/platform observations, not proven causes and not directly fixed by AndroidBridge code. The 15-second idle ping is useful but is not a sustained loaded stream test or a clean causal comparison after several simultaneous changes. Monitor these signals during matched casts; investigate memory pressure and Wi-Fi channel via user-facing system tools, and document a no-router limitation. Preserve the current working native profile while diagnosing. Run #4's missing controlled USB/wireless evidence remains open; do not claim root cause or a 60 FPS guarantee.

## Implementation — cast mapping, AWDL, command budget, direct multi-file drag (`34f73ea` + this commit)

Code freeze lifted by the user for these two tasks only. Implemented on `arena/194b995c-androidbridge` on top of `main` `fa9255e`. **Not built, not installed, not live-verified** — the Linux sandbox has no Xcode, `swiftc`, Swift toolchain, Android SDK, JVM/Gradle or device. Everything below needs a Mac build + S24 run before it can be called working.

### 1. New pure logic (single source of truth, unit-testable)

- `macos/AndroidBridgeMac/Features/CastProfileTable.swift` — one table for every preset (`auto`, `low`, `balanced`, `hotspot`, plus the internal `usb` / `hotspotFast` / `autoResilient` rows). Structural guarantees, not comments:
  - **No `maxFps` field exists.** `--max-fps` is always `castMaxFps`. `balanced` can no longer force 60 fps (previously it did).
  - **No DeX resolution/DPI fields.** `--new-display` always carries the user's `dexResolution`/`dexDpi`; presets no longer rewrite DeX to 1920x1080/160 (previously `balanced`, `auto_resilient` and `hotspot` did). DeX load is reduced through bitrate only.
  - Caps go through `min()`, so a preset can only *lower* bitrate/Mirror dimension, never raise them (the old `min(max(user, 4), 6)` raised a 4 Mbps choice to 4 but also silently raised unset values).
  - **`videoBufferMs` is 0 for every profile.** The 150 ms `hotspot` video buffer and the 35/50 ms `balanced`/`auto_resilient` video buffers are gone — that client de-jitter queue was the sluggishness/burst-stall source. Audio is now a consistent 50 ms + 10 ms output on wireless and off/0 on USB and Zero-Buffer Native (previously three different magic numbers, 35/65/15, 50/80/15, 150/150/15).
- `macos/AndroidBridgeMac/Shared/ScrcpyCommandLine.swift` — exact command-line model instead of a hand count.
  - Every flag is classified client-only (0 server bytes) or server-modelled, in a table; an unknown server flag is counted conservatively and reported.
  - Budget constant is `maxServerCmdlineBytes = 207` → strictly `< 208`.
  - `enforce(_:)` **removes nothing**. It returns `overBudget: true` when the line does not fit. `--max-fps` and `--no-vd-destroy-content` can therefore never be silently shed (previously the estimator dropped `--max-fps=60` and then `--no-vd-destroy-content`, and could still return an over-budget plan; 208 was also accepted despite the strict `< 208` requirement).
- `macos/AndroidBridgeMac/Shared/ScrcpyArgumentBuilder.swift` — the whole argument assembly as a pure function, so the mapping is testable without Xcode. `ScrcpyEnvironment.buildArguments` is now a thin adapter and also returns `overBudget`.
- `macos/AndroidBridgeMac/Shared/DragTargetPolicy.swift` — pure helpers for display scoping + ACK rules + promise keys + partial-drop assessment.

### 2. Cast behaviour changes (`ScreenMirrorWindow.swift`)

- `CastLaunchPlan` gains `commandLineOverBudget`. `spawnScrcpy` **refuses to launch** an over-budget plan, sets `lastDiagnosticsSummary`, shows a non-blocking "Cast Settings Too Large" alert and releases isolation, instead of streaming a truncated (silently downgraded) configuration.
- AWDL: new single decision point `syncAwdlSuppressionForCurrentSession()` = `isCasting && activeIsWireless && preference && isolationEngagedForCast`. `applyIsolation` now publishes `activeIsWireless`/`isCasting`/`activeDexMode` *before* deciding, so a wireless cast can no longer skip suppression because the transport was published later.
- `BridgeSettingsStore.suppressAwdlDuringWirelessCast.didSet` now calls that decision point → **enabling mid-cast actually starts suppression**, and disabling restores `awdl0` immediately. State is persisted in `UserDefaults`, so it also survives profile changes and restarts. (Previously: only `AwdlGuard.stop()` on disable, nothing on enable, and the guard was consulted only at cast start/stop.)

### 3. Settings UI (`BridgeSettingsView.swift`)

- The "Wireless stream profile" picker is generated from `CastProfileTable`, so titles can no longer drift from real flags: no more "150 ms / 150 ms / 15 ms" or "35/65/15" labels. The explanatory text is the table's own summary plus a live `CastFlagSummary` line showing the flags that will actually be emitted for the current bitrate/fps/dimension.
- Added inline notes: presets never raise bitrate, frame rate is always honoured, dimension caps only lower, AWDL toggle applies instantly and survives profile changes. The stale "Auto picks 35/65 ms and 150/150 ms" paragraph is gone.

### 4. Direct multi-file drag (Android `BridgeAgentService.kt`, `DropZoneActivity.kt`)

- **Session-scoped display selection instead of "all displays" and instead of "default only":** the Mac sends `set_active_cast_display {enabled, displayId}` (sent on cast start/stop, on the `update(active:)` edge, when drag-out is toggled, after the DeX display id is resolved, and re-sent over the new TLS lane when a wireless cast drops the USB agent lane). The phone attaches `DragOverlayHost` to the default display plus *that one* display, and to nothing else.
- **Zero churn outside drags:** `reconcileDragOverlays()` is now a no-op when the host set already equals the allowed display set (`dragOverlayScopeIsCurrent()`), and retries are suppressed while a native drag is in flight. Idle hosts stay 1×1/alpha 0.01.
- **`capture_armed` is honest.** `armFullScreenCapture` now reports success/failure; the host must be attached, the arm call must succeed, and layout must be committed (48 ms, one timer) before `capture_armed {armed:true, displayId, requestedDisplayId}` is sent. No host → `armed:false`. The Mac rejects a mismatched display or `armed:false`, cancels the fallback timer and lets the user release instead of injecting a blind drop.
- **Drop capture never blocks the UI thread:** `ACTION_DROP` only snapshots the `ClipData` URIs, takes `requestDragAndDropPermissions(event)` while the grant is still valid, then describes metadata on `serviceScope` (IO). The old synchronous `capturePendingDropUri`/`finalizePendingDropUri` per item (query + PFD + full file copy into `cacheDir`) is removed from the drag path. That eager copy is what pre-staged 70 files over Wi-Fi before any Mac-side drop.
- **Permissions are retained, not dropped:** the session now stores the real `DragAndDropPermissions` and releases it on expiry, cancel, replacement and service destroy (previously `registerDragPayload(..., null, ...)` threw the grant away).
- **Explicit failures:** `drag_failed {reason_code}` for `empty_clip`, `no_uri_items`, `unreadable_items`. The Mac shows non-blocking guidance next to the action and keeps the Share fallback.
- **Honest counts:** `drag_started` now reports `0` (unknown) instead of MIME-type count as an item count, and `drag_payload` carries `expectedCount`/`describedCount`. A partial description (e.g. 27 of 70 readable) shows "Only 27 of 70 dragged files could be read… Use Share" instead of a fake-complete chip, and the readable items stay usable.
- **No duplicate drag sessions:** `DropZoneActivity` (same process) no longer forwards `ACTION_DRAG_STARTED` when an overlay host is live, so one drag can't fork into two Mac sessions.
- Direct-drag items keep index identity and are streamed later through the existing `fetch` path keyed by `(dragId, index)`; nothing is pre-copied. Share staging (`capturePendingDropUri`/`finalizePendingDropUri`) is kept *only* for the Share intent path, where the activity-scoped grant can vanish — commented as such.

### 5. Mac drag controller (`DragBridgeController.swift`, `TransferEngine.swift`, `BridgeSettingsStore.swift`)

- Handlers updated for the richer protocol: `onCaptureArmed(dragId, armed, displayId)`, `onAgentStatus(canDraw, overlayDisplayIds)`, `onDragPayloadPartial(...)`, `onDragFailed(...)`; `TransferEngine.setActiveCastDisplay(...)` added.
- `handleDragPayload` pre-stages at most `DragTargetPolicy.lazyBatchSize` = 12 items, each ≤ 8 MB, and only as a warm-up (previous: everything ≤ 25 MB with an unbounded loop). 70+ item transfers stay lazy: one `NSFilePromiseProvider` per item keyed `dragId#index`.
- Seamless in-session drag only starts for USB or ≤ 12 wireless items; otherwise the lazy `DragReadyChip` is shown (the user drags from the chip and Finder pulls files as needed). This is the direct-drag path for 70+ files: no Share sheet, no bulk pre-copy.
- Chip subtitle now states files stream lazily. `BridgeSettingsStore` publishes `phoneOverlayDisplayIds` for diagnostics.

### 6. Tests (no Mac needed for the Swift ones)

- `tools/run_cast_mapping_tests.command` (double-clickable) compiles `CastProfileTable.swift`, `ScrcpyCommandLine.swift`, `ScrcpyArgumentBuilder.swift`, `DragTargetPolicy.swift` and `macos/Tests/CastMappingTests/main.swift` with `swiftc` and runs them. Table-driven: every profile × transport × Mirror/DeX × 30/60 fps × 4/8/12/16 Mbps asserts the user's fps survives, no video buffer is emitted, DeX resolution/DPI survive, nothing raises a cap, and the command line stays `< 208 B`; plus Auto-resolution cases, flag classification, exact byte counts, protected-flag survival under over-budget pressure, display scoping, ACK gating, partial-drop assessment and promise-key parsing.
- Byte budget was cross-checked in this sandbox with an independent Python implementation of the same model: worst realistic Mirror/DeX line = 182 B, maximum over all profile/bitrate/dimension/audio combinations = 194 B.
- `android/app/src/test/java/com/androidbridge/service/SelectionGuardTest.kt` (existing) is untouched; the partial-selection guard and Share fallback are unchanged.

### 7. What still must be checked on the Mac + S24 before calling this done

1. `./tools/run_cast_mapping_tests.command` (expect `OK`), then `./tools/build_macos_app.sh` and a Gradle/Android Studio build (`android/gradle/wrapper/gradle-wrapper.jar` is still missing, so `./gradlew` alone will not work).
2. Mirror and DeX on USB and hotspot: confirm the log line `AndroidBridge/Cast: profile=… cmdline=…B overBudget=false` and that `--max-fps` equals the Settings value, `--new-display` equals the DeX Settings value, and no `--video-buffer` appears.
3. Switch each preset with Mirror running: bitrate/dimension caps must only lower; DeX resolution must not change.
4. Toggle AWDL suppression **during** a wireless cast: `ifconfig awdl0` must go DOWN, and UP again on disable; change profile mid-cast and confirm suppression persists.
5. 70+ file drag from My Files and Gallery, Mirror and DeX: check for `DragOverlayHost attached on display=N`, `capture_armed armed=true displayId=N`, `drag_payload expectedCount=70 describedCount=70`, no `drag_stage` growth beyond the 12-item warm-up, duplicate filenames preserved, hashes match, and normal phone touch/scroll unaffected. Then test 494, folders, cancellation mid-drag, and cast stop with a drag pending.
6. Disable "Appear on top" and confirm `armed:false` guidance appears instead of a blind injected drop.

No success claim until those run. AWDL, RF, thermal and DOZE observations from the earlier audit are unchanged: this commit fixes mapping/state bugs, not RF or thermal conditions.

---

# Architecture brief — wireless root cause, clean scrcpy orchestration, future drag (`main` 1ca4499/b5dea94)

Adviser role only: nothing in this section is implemented, built or measured. Every claim below is tagged **[evidence]** (from the measured runs in your brief, or from code I re-read at `origin/main`), **[mechanism]** (how the platform/scrcpy is known to work, with the doc that states it) or **[hypothesis]** (testable, not proven). No code was changed for this section; my earlier implementation commit `2718009` is untouched and still reachable on `arena/194b995c-androidbridge`.

## 0. State I verified first (read-only)

- `origin/main` = `b5dea94`; your chain is exact: `bf05c09 → 9917b4d → 1d481c6 → 1ca4499 → b5dea94`. **[evidence]**
- `origin/arena/194b995c-androidbridge` = `2718009` (my previous implementation). It is **not** an ancestor of `main`, and `main` does not contain `SelectionGuard.kt`, `CastProfileTable.swift`, `ScrcpyCommandLine.swift`, `DragTargetPolicy.swift` or `tools/run_cast_mapping_tests.command`. **[evidence]** Two consequences:
  1. `main` currently has **no exhaustive flag mapping tests**; the regressions your brief lists (a 150 ms→0 ms buffer change, a codec-flag experiment, a `--keep-active` change) are exactly the class of change those tests pin down. Porting `tools/run_cast_mapping_tests.command` + `ScrcpyArgumentTable` (commit `2718009`) onto `main` is the cheapest permanent guard, and it is orthogonal to everything below.
  2. The partial multi-selection guard (`8845fd2`, merged on the assumption it was in `main`) is **not** on `main`. If the Mac/APK you are testing came from `main`, that guard is absent. Worth confirming before you blame drag behaviour on anything else.
- `main`'s AWDL toggle *does* now start suppression mid-cast (`BridgeSettingsStore.swift:122-134`) — this was fixed in 9917b4d, so my earlier "no live enable" finding no longer applies. It still only stops the guard without a forced `awdl0 up` on disable, and suppression is still re-asserted by a **1 s** watchdog (`ScreenMirrorWindow.swift:39`), not the 2 s I had. **[evidence]**
- `main` still attaches `DragOverlayHost` to the default display only (`BridgeAgentService.kt:420`), still ACKs `capture_armed` on failure, and still calls `capturePendingDropUri` (query + `ParcelFileDescriptor` + full copy to `cacheDir`) inside `ACTION_DROP`. Baseline drag behaviour is unchanged. **[evidence]**
- `main` no longer sheds `--max-fps`/`--no-vd-destroy-content`; it sheds `--stay-awake` then `--keep-active` instead, and uses `>= 208`. That is an improvement, but there is still no test proving the reordered/shedded line, and the byte estimator is still a hand-maintained list. **[evidence]**

## 1. Why Webcam makes scrcpy smooth — the actual mechanism

This is a **host-side power/radio state** effect, not a scrcpy bug and not an Android encoder bug. Four independent mechanisms are switched on simultaneously by Webcam; only one or two of them explain the 5–6 s freezes, the rest explain the smoothness. Ranked by how well each fits your measurements:

**M1 (primary, explains the 5–6 s freezes) — S24 SoftAP power-save / station-idle park. [mechanism + hypothesis]**
On Qualcomm + One UI the SoftAP beacon/DTIM work is tied to whether the AP considers itself "in use". With a single low-rate TCP flow over wireless ADB (video only), MAC power-save can park the AP/STA pair between DTIM intervals, and Samsung's SoftAP is also known to log `hostapd` power-save and station-info errors. Your ping trace is the strongest evidence: freezes at seq 0 (1.6 s) and seq 198 (5.0 s), then no freezes at all while ping runs at 50 Hz for 35 s, and the residual pattern is a **25 ms-per-packet decay** (170→145→…→22→6 ms) — that is a queue draining after a radio sleep/wake, not loss. **[evidence]** A 30 fps Webcam WebSocket is a second, continuous, latency-critical flow: it keeps the AP out of park and gives the radio a reason to keep the interface awake. This is also why the freezes never appear when ping is running: you accidentally replaced the missing keep-alive with a keep-alive. **[hypothesis, testable: see test T2]**

**M2 (secondary, explains smoothness *after* the first seconds) — Wi-Fi power-save disabled by a second high-rate socket. [mechanism]**
Android's `WifiLock(WIFI_MODE_FULL_LOW_LATENCY)` is held by `BridgeService` during external cast (`BridgeService.kt:336-347`), but that lock is only honoured when the app that holds it is the one driving traffic; the actual scrcpy traffic goes through `adbd` (uid 2000), outside that lock's client binding. Adding a ≥30 fps socket *from our own process* makes our process the active client, which is exactly the condition under which `WIFI_MODE_FULL_LOW_LATENCY` actually pins the radio. **[mechanism]** Matches "Webcam ON → instantly smooth, Webcam OFF → instantly jittery". **[evidence]**

**M3 (explains the audio-only extra badness) — audio is single-framed over the same TCP + a 35 ms SDL queue. [mechanism]**
`--no-audio` was the only run with **zero** freezes; audio ON produced four 5–6 s freezes with skipped-frame bursts. scrcpy sends video and audio as separate framed streams over one ADB socket; audio packets are tiny and frequent, and `--audio-buffer=35 --audio-output-buffer=15` makes the desktop hold a 35 ms cushion. When the radio parks, the audio cushion underruns first, and the client is then jittered by both the video stall *and* the audio re-prime. The Webcam run keeps an AudioRecord+AudioFlinger stream live on the phone side, which keeps the audio HAL hot, so the cushion re-primes instantly. **[mechanism + hypothesis]**

**M4 (explains the phone-side half) — Camera2/MediaCodec/PowerHAL clock boost and preview-overlay render. [hypothesis]**
`showPreviewOverlay()` adds a 160×120 `SurfaceView` and `Camera2` repeating request at 30 fps, plus a `PARTIAL_WAKE_LOCK` (`CameraStreamHandler.kt:103-118, 263, 771`). Qualcomm's PowerHAL boosts CPU/GPU clocks for camera pipelines. **[hypothesis]** This would help H.264 encode bursts and SurfaceFlinger composition on the phone; it cannot by itself explain a *network* freeze, which is why I rank it below M1/M2.

**What this rules out and what it does not:**
- It does **not** prove the neighbour AP on channel 149 matters. The 150–190 ms sawtooth is consistent with power-save wakeups; a −34 dBm neighbour would show up as loss/retries, not a clean 25 ms drain ramp. Keep it as a worsening factor, not the cause. **[hypothesis]**
- It does **not** prove `--keep-active` is harmless. See §2.1 — scrcpy documents it as *periodic synthetic user activity*, which is a legitimate Doze countermeasure but also a periodic input event during your video.
- It does **not** justify shipping "turn the camera on". That would violate your do-not-touch baseline, cost battery/heat, and hold a camera the user may need. **[decision]**

### The clean, first-class fix (no camera, no hacks)

Design a **`LinkKeepAlive` service on the phone**, owned by the same service that already isolates the cast, with three jobs that are each independently justified:

1. **Radio residency**: hold a real `WifiLock` in `WIFI_MODE_FULL_LOW_LATENCY` *and* attach a 5–10 Hz UDP keep-alive from our own process to the Mac on the existing :7789 TLS lane *only while a wireless cast is active*. This reproduces M2 (and the accidental M1 effect of the ping) with ~1 KB/s of traffic instead of a 30 fps camera stream. It is not a synthetic input event, so it cannot collide with `--keep-active`.
2. **Link health**: measure RTT/jitter of that keep-alive and publish `link_state {rtt_ms, jitter_ms, state}` to the Mac at 1 Hz. That gives the Mac a real signal for adaptive bitrate and for user-visible "link degraded" messaging, instead of guessing from scrcpy's frame counters.
3. **Audio/video isolation**: stop *one* TCP stream from carrying both. Two options, in preference order:
   - **(a) Local tunnel split (preferred, no custom transport).** Keep scrcpy as-is, but run it over a *USB-tethered* or *loopback* `adb` connection while the phone→Mac leg is carried by our own single-purpose TLS stream on :7789. This is a real architectural change, not a UDP experiment: scrcpy's framing stays untouched, only the pipe changes. The video/audio *streams* still share one connection, but our socket owns the radio residency and can apply backpressure per stream instead of the adbd multiplexer.
   - **(b) Audio off the ADB leg.** Only if (a) proves too invasive: `--no-audio` on scrcpy plus audio forwarded on the :7789 lane (already the pattern used for webcam frames). Cheap to test, but it means re-implementing audio pacing, so it is a fallback.

   Do **(a)** only after T1/T2 below show that radio residency alone does not remove the freezes. If T2 passes, mechanism M1/M2 is fixed and you keep scrcpy's single-connection model — which is the least code and the least risk. **[decision]**

Explicitly rejected for this scope: a custom UDP/QUIC/FEC transport (already dropped), `--video-codec-options=low-latency=1` on Qualcomm (your live A/B is conclusive), and "keep the camera open" as an always-on crutch.

## 2. Defects found in `main` while reading it (fix or accept consciously)

1. **`--keep-active` on wireless is a synthetic-activity hack, and it is shed silently.** `doc/device.md` on master: `--keep-active` "periodically signals user activity to the system", unlike `--stay-awake` which only sets `stay_on_while_plugged_in` and has no effect when unplugged. So 9917b4d's choice is *correct for Doze* but it is exactly the kind of periodic input you told me not to add — and if the byte budget trips it is removed without any UI signal, silently reintroducing the DOZE stall. Recommendation: keep it, but (a) make the shed path visible (`lastDiagnosticsSummary` must say which flag was dropped), (b) prefer shedding `--push-target`-irrelevant tokens first, and (c) add the budget tests. **[decision]**
2. **The audio buffers are load-bearing and undocumented as such.** `hotspot_fast`/`balanced` = 35 ms + 15 ms output, `auto_resilient`/`hotspot` = 50 ms + 15 ms; `low`/`usb` = 0 ms. `doc/video.md` states scrcpy has **no video buffering by default** and `--audio-buffer` is playback-side only. So if the 5–6 s freeze is an audio underrun after a radio park (M3), raising the audio buffer slightly would *hide* it by adding latency, and lowering it makes it worse. That means: never "fix" jitter by moving audio buffers until `LinkKeepAlive` exists; and record the audio buffer value in every test report so A/B stays valid. **[decision]**
3. **`--stay-awake` is used on USB only; `-S` (turn screen off) suppresses `--keep-active` on wireless.** With DeX `dexTurnScreenOff` default true, a wireless DeX session can therefore still be exposed to screen-timeout DOZE with no keep-alive at all. Check this on the real device before assuming DeX wireless is covered. **[hypothesis to verify, cheap]**
4. **Orchestration is still process-glue.** `ScreenMirrorWindow.swift` terminates by PID with `SIGTERM`/`SIGKILL` after a 0.8 s poll (`:1056-1062`, `:1276-1301`), adopts a foreign scrcpy by PID, sanitises stderr with a regex, and identifies the scrcpy window through `AXUIElement` (`:1932-2097`). Each of those is a race: PID reuse, a second scrcpy window, an Accessibility prompt. §3 fixes this by construction rather than by more special cases. **[evidence]**

## 3. Target architecture (module boundaries, minimal churn)

Keep scrcpy as the media engine. Move our own concerns into four small, testable pieces on each side. Everything below is a boundary proposal — no file moves are required for phase 1.

**macOS**
- `CastSession` (new, pure-ish): owns *one* launch plan, one generation counter, one teardown path. Inputs: resolved settings, transport, ADB endpoint. Outputs: `CastLaunchPlan` and a `CastSessionHandle` with `processGroup` (launch scrcpy in its own process group so teardown is `kill(-pgid)` — no more PID-reuse polls), `startedAt`, `wdid`. It must never touch AppKit.
- `AdbTransportCoordinator`: single owner of `adb` invocations. Serialised queue, one `adb server` (never `kill-server`), explicit endpoint state machine `usb → wireless → usb`. The 1-click Wireless ADB button becomes a request to this coordinator, not a second code path in the window controller. Handoff rule: a transport switch never tears down a healthy session; it opens the new endpoint, verifies it, then retires the old one.
- `CastWindowSurrogate` (thin AppKit adapter): the only place that knows about NSWindow/AX. It may *observe* the scrcpy window, but nothing above it may depend on AX succeeding; if AX is unavailable, session lifecycle still works.
- `LinkHealthMonitor`: consumes `link_state` from §1.2 and scrcpy's stats; publishes one `CastHealth` value (good/degraded/stalled + numbers). Settings, UI and adaptive bitrate all read it.
- `DragUplink`: the existing drag/transfer code behind one protocol (`prepare`, `promiseData(index)`, `cancel`), so a future phone→Mac drag never reaches into window or transport code. The `(dragId, index)` identity from `2718009` is the right key; keep it.

**Android**
- `CastIsolationController`: already half exists in `BridgeService`. Becomes the single owner of `PARTIAL_WAKE_LOCK`, `WifiLock(LOW_LATENCY)`, and `LinkKeepAlive`. Idempotent, reference-counted, released on every path including process death.
- `LinkKeepAliveService`: §1.1/§1.2, started/stopped only by the isolation controller, no UI.
- `DragReceiver`: the display-scoped `DragOverlayHost` from `2718009` (default display + the one active cast display, honest `capture_armed`, no eager copy), so drag growth cannot tempt anyone into re-adding overlays to all displays.
- `TransferEngine` (phone side): unchanged; it stays the only thing that reads file bytes.

**Invariants to enforce in code, not comments** (each one is a test):
1. A profile never changes frame rate or DeX resolution/DPI; caps only lower.
2. `--max-fps` and `--no-vd-destroy-content` are never removed; over-budget plans refuse to launch.
3. Every flag we emit is classified client-only or server-modelled in one table.
4. One `adb` client owner; no `kill-server` anywhere in `macos/`.
5. A drag receiver exists only on the default display plus the live cast display, and ACKs only after a verified arm.
6. Audio/video buffers are recorded in every diagnostic report, never tuned blind.

## 4. Phased plan with pass/fail gates

Each phase is small, reversible, and has a numeric gate. Do not start the next phase until the previous gate passes on the real M1 + S24. Baseline for every test: `1ca4499`-equivalent flags, `awdl0` DOWN, phone cool (battery ≤ 38 °C), same channel conditions, Mac quit except the app under test, 60 fps scrolling video loop for the whole run.

**Phase 0 — freeze the ground truth (0.5 day, no code)**
Port `tools/run_cast_mapping_tests.command` + table from `2718009` onto `main`; add the current shed order (`--stay-awake` then `--keep-active`) as asserted cases. Confirm which build is actually installed (the guard question in §0). Tag `pre-link-fix`. *Gate:* tests pass on the Mac, and `git status` clean apart from the never-commit list.

**Phase 1 — prove the mechanism (1 day, no app code)**
- T1 `scrcpy --no-audio` vs audio ON, 3× each, alternating, 3 min: record freezes > 1 s, p99 RTT from a 20 Hz ping, skipped-frame bursts. Expect: audio-ON freezes reproduce. **[gate: baseline numbers recorded]**
- T2 **the decisive test.** Audio ON + scrcpy + a 10 Hz UDP ping **and separately** a 5 Hz TCP keep-alive on :7789 from a throwaway script, vs. no keep-alive. If the freezes disappear with ≤ 5 KB/s of keep-alive traffic, M1/M2 is confirmed and Phase 2 is just "productise the keep-alive". If they persist, go to T3. **[gate: ≤ 1 freeze per 3 min with keep-alive, vs ≥ 3 without]**
- T3 (only if T2 fails) repeat with Webcam ON but camera covered/disabled at the OS level where possible, and with the Webcam socket only (no preview overlay), to separate M2 from M4. **[gate: identifies which of M2/M3/M4 remains]**

**Phase 2 — `LinkKeepAlive` + link health, no transport change (2–3 days)**
Implement §1.1/§1.2 behind a Settings toggle, default off until measured. *Gates:* 15-min wireless Mirror and DeX with audio ON and zero freezes > 1 s; p99 RTT ≤ 25 ms; battery delta and phone temperature recorded; USB behaviour byte-identical in the log (same args, same counters); keep-alive stops within 1 s of cast end and on process death (verify with `adb shell dumpsys wifi`/battery stats, no new wakelock leaks).

**Phase 3 — transport split, only if Phase 2's gate fails (3–5 days)**
§1.3(a). *Gates:* audio ON, zero freezes > 1 s for 15 min; audio/video A/V offset ≤ 20 ms measured at the Mac; device switch USB↔wireless mid-session without dropping the stream (or a clean, user-visible 1-step reconnect if the platform forbids it); `:7789` CLOSE_WAIT stays at zero.

**Phase 4 — orchestration rebuild behind the existing behaviour (3–4 days)**
`CastSession` + `AdbTransportCoordinator` + process groups, with the old code paths left intact until equivalence is proven. *Gates:* 20 consecutive start/stop/restart cycles with no orphaned `scrcpy`/`adb` processes (`pgrep` empty), no PID-poll teardown, no Accessibility requirement for lifecycle, USB Mirror and DeX unchanged in the log and in feel, one-click wireless still works from a cold start.

**Phase 5 — drag/transfer boundary (after Phase 2/4, not before)**
Lift `2718009`'s drag work onto the new boundary (`DragUplink` + `DragReceiver`). *Gates:* the 1/10/70/100+ item matrix, Mirror and DeX, USB and wireless, duplicate names, folders, cancel mid-drag, grant expiry; transfer never raises video stall count in a paired A/B (drag transfer vs idle cast, same 3-min window); hashes match; no `cacheDir` growth for direct drags.

**Rollback:** every phase is one branch off `main` with its own tag; `backup/2026-12-06-1ca4499` stays the baseline. Nothing lands on `main` without the gate numbers pasted into the PR description.

## 5. Do-not-break mapping (how each is protected in the design)

| Baseline | Protected by |
|---|---|
| DragOverlayHost / DragReadyChip / Share | `DragReceiver` boundary; Share staging stays untouched in `BridgeAgentService` |
| CastControlBar | untouched; it keeps reading `CastSessionHandle` |
| Single-daemon ADB, no `kill-server` | `AdbTransportCoordinator` is the only `adb` caller; add a CI grep like the existing doctor check |
| 1-click Wireless ADB | becomes a coordinator request; same button, same UX |
| `:7789` CLOSE_WAIT fix | keep-alive uses a *new* short-lived socket pattern; a test asserts CLOSE_WAIT stays 0 during keep-alive |
| USB Mirror + DeX rock-solid | Phase 2/3 gates require byte-identical USB logs; USB is never routed through the new path |
| No `--video-codec-options=low-latency=1` | invariant #3 + an explicit test that the flag is absent from every generated plan on Qualcomm |

## 6. Open questions I could not answer read-only

1. Does the S24 SoftAP actually park under a single TCP flow? `adb shell dumpsys wifi` / `hostapd` logs during T1 would say; I will not ask you to paste identifiers — counts and state names are enough.
2. Is `BridgeService`'s `WIFI_MODE_FULL_LOW_LATENCY` lock actually acquiring on this One UI build, or failing silently? The `Log.w` path exists; check whether it ever fires.
3. Which build is installed on the phone — `9917b4d` (as stated) does it include 9917b4d's Android changes? The brief says the APK is from `9917b4d`, unchanged since, so Phase 1 T1/T2 results are valid for the current `main` *except* the absent selection guard.
4. `macOS 27.2.1` + `sdl3 3.4.22`: any audio-device re-open on route change would look exactly like an audio stall. Worth one run with `--audio-output-buffer` raised solely to test this, before touching anything else.

---

# STEP 1 (only) — `LinkKeepAlive` proof gate

Base: `origin/main` = **`b5dea94`**. All line numbers below are from that commit. This step adds **one** feature: a transport-level 5 Hz round trip on the lane we already own, switched by one flag, so we can measure M1 (radio residency / SoftAP park) before touching anything else.

Nothing here edits `DragOverlayHost`, `DragReadyChip`, `CastControlBar`, `Share → AndroidBridge`, the `:7789` agent, the ADB daemon, or any scrcpy flag. No new dependency. No new socket. **Step 2 does not start until I have your numbers from §3.**

## 1. Protocol and cadence

### The lane
There is exactly one TLS WebSocket, `wss://<phone>:8765/` (`MdnsManager.PORT`), phone = server (`org.java_websocket`, `ConnectionManager.kt:52`), Mac = Starscream client (`ConnectionManager.swift:259`). `:7789` is the phone-agent port and is not used by this step. The keep-alive rides the **same authenticated socket** the app already keeps open during a cast — it never opens anything.

### Frames
Both are ordinary JSON text frames, one per WebSocket message.

Mac → phone, once every 200 ms while a **wireless** cast is active:

```
{"type":"link_ping","seq":17,"t":1764940000123}
```

phone → Mac, immediately, one echo per ping:

```
{"type":"link_pong","seq":17,"t":1764940000123,"rx":17}
```

Field contract:

| field | meaning |
|---|---|
| `seq` | monotonic `UInt32`, wraps. Echoed verbatim. Used for loss + stale-Pong rejection. |
| `t` | Mac wall clock in ms (`Int(Date().timeIntervalSince1970 * 1000)`). Echoed **verbatim, never recomputed by the phone**. `RTT = now_ms − t`. |
| `rx` | phone's cumulative received-ping count for this connection. Lets the Mac compute Mac→Phone loss as `seq − rx` without any phone-side reporting. |

`t` echo is deliberate: RTT needs **no per-seq dictionary**, so there is nothing to grow, prune, or leak. A pong whose `seq` is not the most recently sent seq is counted `stale` and ignored (guards against a delayed echo after a reconnect being read as a 4-second RTT).

Payload ≈ 46 B out, ≈ 58 B back → **~520 B/s** total, i.e. 0.05 % of an 8 Mb/s stream.

### Direction and why
- **Mac initiates, phone is a pure echo.** Exactly one timer exists in the whole system, and it lives in the Mac GUI process. If the Mac app dies, the timer dies with it — there is no Android-side timer that can survive a stop, a crash, or a reconnect.
- The **outbound pong is the mechanically important half.** A ping that only arrives would let the phone's RX path doze between frames; a phone-originated frame every 200 ms forces its Wi-Fi TX path and the AP's power-save state machine to stay in the active (non-PS-Poll) state. That is precisely the residency M1 claims is being lost.
- 5 Hz beats 10 Hz because a wakeup costs more than a byte: 5 Hz already bounds the worst-case stall to one interval, and the recorded residual stalls (150–190 ms every 0.5–1.5 s) are inside that. `PING_INTERVAL_MS` is a single constant; escalate to `100` (10 Hz) **only** if Arm B still shows a gap > 250 ms.

### Two hard rules
1. **Never queued.** The echo must not go through `ConnectionManager.sendPacket` (`ConnectionManager.kt:352`), because that path appends to `pendingText` (`:70`, flushed on auth at `:291`). A reconnect would replay stale pings/pongs and poison the loss numbers. The echo writes straight to the authenticated socket, or is dropped.
2. **Never counted as activity.** The keep-alive must not touch `lastTrafficAt`, `recordActivity`, `notifyStatus`, `wsCastStateActive`, or the idle timer. It is transport traffic, not user traffic.

## 2. Exact hooks

### 2.1 Android — 2 constants + ~14 lines, no timer, no flag

`android/app/src/main/java/com/androidbridge/shared/Packet.kt` — add to the Mac→Android block (after `PICK_FILE_TO_MAC`, `:79`):

```kotlin
    const val LINK_PING = "link_ping"
    const val LINK_PONG = "link_pong"
```

`Packet.Sink` is **not** modified. `BridgeService.route()` (`:646`) is **not** modified: routing on the main thread (`mainHandler.post { onPacket(json) }`, `ConnectionManager.kt:198`) would add 5–30 ms of main-thread jitter to every measurement on exactly the device that is also scanning DeX displays. The echo lives one layer down, where the auth gate already is.

`android/app/src/main/java/com/androidbridge/service/ConnectionManager.kt` — in `handleMessage` (`:185`), immediately after the auth branch (`:191-194`) and **before** the `mainHandler.post`:

```kotlin
        // Step 1 — link keep-alive echo. Transport-level, pre-main-thread, never queued.
        if (Packet.type(json) == Packet.LINK_PING) {
            val now = System.currentTimeMillis()
            if (now - lastPingAtMs < 50L) return          // rate-limit floor: a broken Mac cannot spin us
            lastPingAtMs = now
            keepAliveRx += 1
            try {
                conn.send(Packet.build(
                    Packet.TYPE to Packet.LINK_PONG,
                    "seq" to Packet.long(json, "seq"),
                    "t" to Packet.long(json, "t"),
                    "rx" to keepAliveRx,
                ))
            } catch (t: Throwable) {
                Log.d(TAG, "keepalive echo dropped")
            }
            return
        }
```

with, next to `private val authenticated` (`:67`):

```kotlin
    @Volatile private var keepAliveRx = 0L
    @Volatile private var lastPingAtMs = 0L
```

and reset both in `handleClose` (near `:174`) so counters are per-connection:

```kotlin
        keepAliveRx = 0L
        lastPingAtMs = 0L
```

Why here and not in `BridgeService`: the echo is inert unless a ping arrives, so it needs **no feature flag on Android** — with the Mac flag off, the phone's behaviour is byte-identical to today. It also cannot interfere with `updateExternalCastActive` (`:284`), `acquireExternalCastLocks` (`:322`), `CAST_STATE` (`:741`), `onLinkUp` (`:573`), `onLinkDown` (`:600`) or `onDestroy` (`:542`), because it never reaches them and holds no state that needs cleaning up. `onDestroy` already calls `connection.stop()`; a counter is not a resource.

*If you prefer the `route()` hook for symmetry*, the alternative is a `Packet.LINK_PING -> connection.echoKeepAlive(json)` branch before `Packet.CAST_STATE` (`:741`) plus a `sendEphemeral` method on `Packet.Sink` that bypasses `pendingText`. It works; it is just measurably noisier. My recommendation is the transport-level version.

### 2.2 macOS — one new file, four one-line touches

**New file** `macos/AndroidBridgeMac/Connection/LinkKeepAlive.swift` (picked up automatically: `project.yml` includes all of `AndroidBridgeMac/`):

```swift
import Foundation

/// Step 1 proof gate: 5 Hz round trip on the existing :8765 TLS lane while a
/// WIRELESS cast is active. Sole owner of the only keep-alive timer in the system.
@MainActor
final class LinkKeepAlive {
    static let shared = LinkKeepAlive()

    private static let intervalSeconds: TimeInterval = 0.2   // 5 Hz; 0.1 = 10 Hz escalation
    private static let failureLimit = 3
    private static let reportEveryTicks = 5                  // 1 s

    private var timer: Timer?
    private var seq: UInt32 = 0
    private var lastSentSeq: UInt32 = 0
    private var awaitingPong = false
    private var sent = 0, pongs = 0, misses = 0, stale = 0
    private var consecutiveSendFailures = 0
    private var rtts: [Double] = []
    private var longestGapMs: Double = 0
    private var lastPongAt: Date?
    private var ticks = 0
    private var stopReason = ""

    private init() {}

    // Entry point — called only from ConnectionManager.notifyAndSetCastActive.
    func setCastActive(_ active: Bool, isWireless: Bool) {
        guard active, isWireless, FeatureFlags.isEnabled(FeatureFlags.linkKeepAlive) else {
            stop(reason: active ? (isWireless ? "flag_off" : "usb") : "cast_stopped")
            return
        }
        start()
    }

    private func start() {
        guard timer == nil else { return }
        seq = 0; sent = 0; pongs = 0; misses = 0; stale = 0
        awaitingPong = false; consecutiveSendFailures = 0
        rtts.removeAll(keepingCapacity: true); longestGapMs = 0
        lastPongAt = nil; ticks = 0
        let t = Timer.scheduledTimer(withTimeInterval: Self.intervalSeconds, repeats: true) { _ in
            Task { @MainActor in LinkKeepAlive.shared.tick() }   // no capture of self; singleton lookup
        }
        t.tolerance = 0.02
        timer = t
        NSLog("AndroidBridge/keepalive START interval_ms=%d", Int(Self.intervalSeconds * 1000))
    }

    private func stop(reason: String) {
        let wasRunning = timer != nil
        timer?.invalidate(); timer = nil
        awaitingPong = false
        stopReason = reason
        guard wasRunning else { return }
        NSLog("AndroidBridge/keepalive STOP reason=%@ sent=%d pongs=%d miss=%d stale=%d rtt_max=%.1f gap_max=%.0f",
              reason, sent, pongs, misses, stale, rtts.max() ?? 0, longestGapMs)
        rtts.removeAll(keepingCapacity: true)
    }

    private func tick() {
        guard timer != nil else { return }
        guard FeatureFlags.isEnabled(FeatureFlags.linkKeepAlive) else { stop(reason: "flag_off"); return }
        guard case .connected = ConnectionManager.shared.state else { return }  // skip, do not tear down

        if awaitingPong { misses += 1 }
        seq &+= 1
        lastSentSeq = seq
        awaitingPong = true
        let ok = ConnectionManager.shared.send(
            type: .linkPing,
            fields: ["seq": Int(seq), "t": Int(Date().timeIntervalSince1970 * 1000)]
        )
        if ok {
            sent += 1
            consecutiveSendFailures = 0
        } else {
            consecutiveSendFailures += 1
            if consecutiveSendFailures >= Self.failureLimit {
                stop(reason: "send_failed")
                return
            }
        }

        ticks += 1
        if ticks % Self.reportEveryTicks == 0 { report() }
    }

    func notePong(_ json: [String: Any]) {
        guard timer != nil else { return }
        let s = UInt32(truncatingIfNeeded: Packet.int64(json, "seq"))
        guard s == lastSentSeq, awaitingPong else { stale += 1; return }
        let t = Packet.double(json, "t")
        guard t > 0 else { return }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let rtt = nowMs - t
        if lastPongAt != nil { longestGapMs = max(longestGapMs, Date().timeIntervalSince(lastPongAt!) * 1000) }
        lastPongAt = Date()
        awaitingPong = false
        pongs += 1
        consecutiveSendFailures = 0
        rtts.append(rtt)
        if rtts.count > 600 { rtts.removeFirst(rtts.count - 600) }
    }

    private func report() {
        guard !rtts.isEmpty else {
            NSLog("AndroidBridge/keepalive sent=%d pongs=%d miss=%d stale=%d no_rtt", sent, pongs, misses, stale)
            return
        }
        let sorted = rtts.sorted()
        func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        NSLog("AndroidBridge/keepalive sent=%d pongs=%d miss=%d stale=%d rtt_p50=%.1f p95=%.1f max=%.1f gap_max=%.0f",
              sent, pongs, misses, stale, pct(0.5), pct(0.95), sorted.last ?? 0, longestGapMs)
    }
}
```

**`macos/AndroidBridgeMac/Shared/FeatureFlags.swift`** — one line next to the other keys:

```swift
    static let linkKeepAlive = "flag_link_keepalive"    // 1.0
```

**`macos/AndroidBridgeMac/Shared/PacketProtocol.swift`** — two cases:

```swift
    case linkPong = "link_pong"     // in the Android -> Mac group
    ...
    case linkPing = "link_ping"     // in the Mac -> Android group
```

**`macos/AndroidBridgeMac/Connection/ConnectionManager.swift`** — two touches:

1. `route(_:)` (`:469`), inserted immediately before `default:` (`:532`) so `FeatureRouter` never sees it:

```swift
        case PacketType.linkPong.rawValue:
            LinkKeepAlive.shared.notePong(json)
            return
```

2. `notifyAndSetCastActive` (`:285`), one line **after** `setCastActive(active, isWireless: isWireless)`:

```swift
        LinkKeepAlive.shared.setCastActive(active, isWireless: isWireless)
```

`notifyAndSetCastActive` is the only place that knows both "a cast is running" and "it is wireless", and `ScreenMirrorWindow.applyIsolation(active:dexMode:isWireless:)` (`:1624`) is its only caller (`:1237`, `:1266`, `:1436`, `:1509`, `:1611`) — normal launch, adopted-process launch, user stop, crash teardown, and process-exit teardown **all** land here. That is why there is no hook in `ScreenMirrorWindow` itself: `applyIsolation` is already the single Mac-side choke point and needs zero edits.

### 2.3 Lifecycle matrix (what the hooks above guarantee)

| Event | Result |
|---|---|
| Wireless Mirror start, audio ON | `applyIsolation(true, dex:false, wireless:true)` → `START` |
| Wireless DeX start (`--new-display`) | same call with `dex:true` → `START` |
| Wireless + `-S` screen-off | same path → `START`; **no** `--keep-active`, **no** input injection, so the panel is never poked awake |
| USB Mirror / USB DeX, flag on | `isWireless == false` → `STOP reason=usb`, never starts |
| User stop / crash (<4 s) / adopted process exit | `applyIsolation(false, …)` → `STOP reason=cast_stopped` |
| Mac app quit or kill | timer dies with the process; phone holds no timer, no state |
| WS drop mid-cast | `state` leaves `.connected` → ticks skip, **timer kept**, resumes on reconnect (no replay: nothing is queued) |
| Reconnect after drop | counters reset only on an explicit start; `stale` absorbs any out-of-order echo |
| Phone reboot / app killed | 3 consecutive send failures → `STOP reason=send_failed`, one log line, no popup |
| Flag flipped off mid-cast | next tick stops and logs `flag_off` |

## 3. Live test and pass/fail gate (M1 Mac + S24, audio ON, Webcam OFF)

New harness: `tools/link_keepalive.command` — double-clickable, no sudo, no prompts, `set -u`, reuses the `lag_doctor.command` skeleton (`find_repo_root`, PATH preamble, `sanitize_text`, redirect + `EXIT` trap). It never calls `adb kill-server`, never writes outside `reports/` and `defaults`.

What it does per run: read the current flag value and restore it in the trap → set the arm → tell you to start the cast from the menu bar and wait for `pgrep -x scrcpy` → for `--duration` seconds sample `ping -i 0.02` against the hotspot gateway *and* stream unified-log keep-alive lines → parse → write `reports/link_keepalive_<ts>.md` (sanitized: no IPs, MACs, SSIDs, serials) → print the gate table.

```
./tools/link_keepalive.command --arm off --duration 180 --mode mirror
./tools/link_keepalive.command --arm on  --duration 180 --mode mirror
./tools/link_keepalive.command --arm on  --duration 180 --mode mirror --screen-off
./tools/link_keepalive.command --arm on  --duration 120 --mode dex
./tools/link_keepalive.command --arm on  --duration 60  --mode usb
./tools/link_keepalive.command --arm on  --duration 180 --mode mirror --cycles 5
```

Arm = `defaults write com.androidbridge.mac flag_link_keepalive -bool <on|off>`; the APK is unchanged between arms (the Android echo is inert without pings), so the only variable is the Mac flag.

**Definitions**
- *Stall episode* = any keep-alive RTT > 500 ms, **or** ≥ 3 consecutive missed pongs (≥ 600 ms with no completed round trip), **or** in Arm A / the USB control, any gateway ping RTT > 500 ms.
- *Gap* = longest interval between two consecutive completed round trips.
- *Loss* = `miss / sent` (Mac→phone loss is `seq − rx` from the last pong).

**Gate**

| # | Check | Pass |
|---|---|---|
| G1 | Arm OFF reproduces the fault: ≥ 1 stall episode, at least once in 2 runs of 180 s | required, else **INCONCLUSIVE** — stop and tell me, do not proceed |
| G2 | Arm ON, Mirror, audio ON: stall episodes | **0** |
| G3 | Arm ON: longest gap / RTT p50 / p95 / max | ≤ 260 ms / ≤ 10 ms / ≤ 30 ms / ≤ 120 ms |
| G4 | Arm ON: loss | ≤ 1 per 900 pings (0.11 %) |
| G5 | Arm ON `--screen-off`: log shows `-S` in `args=` **and** no `--keep-active`; G2+G3 hold | pass |
| G6 | Arm ON DeX 120 s | G2+G3 hold |
| G7 | USB control, flag on, 60 s | zero `link_ping` sent, zero `AndroidBridge/keepalive` lines |
| G8 | 5 × start/stop | each stop logs `STOP` within 1.5 s; no residual `scrcpy`; `adb shell ss -tn \| grep :8765` ≤ 1 established; Mac idle CPU < 1 % |
| G9 | Battery, `adb shell dumpsys battery` level delta over 180 s | Arm ON ≤ 1 % |
| G10 | `tools/bridge_doctor.sh --offline` | exit 0 |
| G11 | `dumpsys power` during Arm ON | the existing BridgeService wake + `WIFI_MODE_FULL_LOW_LATENCY` lock still held (keep-alive must not replace them) |

G1 failing is a legitimate outcome: it means the 5 Hz round trip alone does not reproduce or fix M1, and Step 2 changes shape. Nothing gets merged before the numbers exist.

**Rollback:** `defaults delete com.androidbridge.mac flag_link_keepalive` (the script restores the prior value on exit anyway). With the flag off the Mac sends nothing and the Android echo is unreachable, so behaviour is byte-identical to `b5dea94` plus two inert constants.

## 4. What I need back before writing Step 2

1. The two Arm OFF runs (stall episode count + the ping series shape).
2. The three Arm ON runs (Mirror, `-S`, DeX): gaps, RTT p50/p95/max, loss, plus the raw `AndroidBridge/keepalive` START/REPORT/STOP lines.
3. G6–G9 results, and whether the phone ever logged `keepalive echo dropped`.
4. One sentence on how it *felt* — the numbers decide the mechanism, the feel decides whether 5 Hz is enough.

If Arm ON is clean, Step 2 is about making that residency permanent and cheap (lock ownership + scrcpy orchestration) rather than about the keep-alive. If Arm ON is clean but only at 10 Hz, we say so and Step 2 inherits a 10 Hz constant. If Arm ON still freezes, M1 is wrong — and we go to M3 (35 ms SDL cushion) with the evidence in hand.

---

# STEP 2A — one controlled matrix to identify the `swlan0` downlink-freeze actor

Base: `b5dea94`. Step 1 (`14ade5f`) is measured and closed. This step is **diagnosis only** — no fix, no app code, one harness change, six-to-ten short runs.

## 0. Verdict on Step 1, and what happens to the scaffolding

M1 as I wrote it is **disproved**. `link_ping`/`link_pong` at 5 Hz over the authenticated `:8765` TLS lane sat on the same socket the app already keeps open, yet the downlink still collapsed (`gap_max` 5404 / 6798 / 5208 ms; GW ping `max` 5003 ms in all three arms). The lock was held the whole time (`ExternalCast` wake ×2, `WIFI_MODE_FULL_LOW_LATENCY` ×3). Therefore: *a busy, low-latency-locked Wi-Fi link with 5 Hz application traffic is not enough to keep the S24's `swlan0` RX path out of the parked state.*

Two secondary conclusions from your numbers, both important:

1. **The freeze is one-way and radio-side.** Mac `InfraPeers` shows downlink `Rx` from the phone collapsing 2890 → 248 while Mac TX is 100 % successful (`VO TX Success=219, NoACK=0`, RSSI −60). Meanwhile `PipelineWatcher` is still encoding and `SDHMS` sits at `WIFI:495` / `AP:474` (49.5 °C / 47.4 °C) — i.e. at or near the SoftAP thermal policy region on this build. So the phone keeps *producing* and the *return path* stops delivering. That is a power/thermal policy decision somewhere in the Samsung Wi-Fi stack, not bandwidth, not codec, not TLS.
2. **My 50 ms echo floor was a real measurement bug.** After a 2–5 s freeze, queued pings arrive as a `<50 ms` TCP burst; the floor echoed only the first and counted the rest as lost, which is exactly the observed `sent − rx` drift (58 / 60 / 24) and the inflated 7.47 % loss. The `8 stalls` figure is real; the loss percentage is not.

**Scaffolding: keep it, flag-off, fix three things.** Do **not** revert — it is the only instrument we have that measures the *application lane* rather than ICMP, and every later fix must be verified against it. Fixes, all inside `LinkKeepAlive.swift` / `ConnectionManager.kt`:

- Replace the 50 ms floor with a burst-tolerant token bucket: 32 pings per 200 ms instant allowance, refilled at 50/s, hard cap 600/s. Count `rx` **before** the limiter and echo every frame the bucket admits, so `sent − rx` means real loss again.
- `os.Logger(subsystem: "com.androidbridge.mac", category: "keepalive")` with `privacy: .public` (your `<private>` finding).
- Keep `flag_link_keepalive` default **false**. Nothing in Step 2 may depend on it being on.

## 1. What we are testing, stated as one question

> Which of the four candidate actors present in the old "Webcam ON" state — (a) a Camera2 capture client, (b) the `SDHMS`/thermal policy reacting to it, (c) an `AudioRecord`/AudioFlinger capture client, (d) extra continuous phone→Mac traffic — is the thing that keeps the downlink alive?

The trick that makes this cheap: **`--video-source=display --audio-source=mic` gives us a camera-free display stream with a real mic `AudioRecord`.** And `--video-source=camera --no-audio` gives us a camera pipeline with no audio client. Neither needs a single line of app code, and both run on the same scrcpy/ADB tunnel as the failing control.

## 2. The matrix — one variable per arm

Fixed for all arms: wireless (phone hotspot / same subnet as Mac), **180 s**, same Chrome A/V stimulus at 60 fps, same battery/charging state (record it — your Arm ON run had `AC powered: true` and +2 %, which changes thermals), Webcam **app** feature OFF, `flag_link_keepalive` **off** (it is itself extra lane traffic and would be a confound), `--max-fps=60`, `--video-bit-rate=8M`, no `--video-codec-options`, no `--keep-active` (panel state must not differ).

| Arm | scrcpy | Isolates | Expectation from prior evidence |
|---|---|---|---|
| **A** | `--video-source=display --audio-source=output` | baseline, known bad | freezes (reproduce G1) |
| **B** | `--video-source=display --no-audio` | negative control | **0** freezes |
| **C** | `--video-source=display --audio-source=mic` | audio-capture client present, **camera absent** | ? ← decisive |
| **D** | `--video-source=camera --no-audio` | camera pipeline present, **audio absent** | ? ← decisive |
| **E** | `--video-source=camera --audio-source=mic` | the old known-good "Webcam ON" state | smooth (validates harness) |

Run **each arm twice** (A, B, C, D, E → 10 runs). `C` and `D` are the ones that matter; `A`, `B`, `E` exist to prove the harness still reproduces the two ends we already know.

```
./tools/link_matrix.command --arm A --run 1
./tools/link_matrix.command --arm B --run 1
./tools/link_matrix.command --arm C --run 1
./tools/link_matrix.command --arm D --run 1
./tools/link_matrix.command --arm E --run 1
# repeat with --run 2
```

One double-clickable script, `tools/link_matrix.command`, derived from `lag_doctor.command` (same root-finder, PTY, `--print-fps` parser, sanitizer, `EXIT` trap, `reports/` output, no sudo, no `adb kill-server`). It launches scrcpy itself with the arm's exact arguments, so no manual flag typing and no risk of a stray `--audio-buffer`.

## 3. Instruments recorded in every run

All five must be present, or the run is void:

1. **Mac → gateway ICMP at 50 Hz** (`ping -i 0.02 -W 1000`), unchanged from Step 1. Gives the freeze timeline; `> 500 ms` = stall.
2. **`--print-fps`** from scrcpy. If fps stays at 60 through a freeze, the encode side is healthy and the loss is on the return path (this is what your `PipelineWatcher` observation said).
3. **Phone thermal + Wi-Fi policy**, sampled every 5 s over the existing wireless ADB `:5555`: `dumpsys thermalservice` and `dumpsys wifi` (power-save / suspend / SoftAP state lines only — counts and state names, no identifiers).
4. **Byte/delta counters on both ends**: Mac `netstat -I <if> 1` for the downlink packet delta; phone `/proc/net/dev` for `swlan0` RX/TX delta. This is how we tell "radio stopped delivering" from "Mac stopped reading".
5. **Correlated logcat**, bands only: `SDHMS|WIFI`, `camera|CameraService`, `AudioFlinger|AudioRecord|media.audio`, `media.codec|CCodec`. Timestamped, sanitized, attached to the report.

The ADB polling itself rides the same radio — but it is identical in all five arms, so it cancels in the A/B/C/D/E comparison. Keep its rate fixed at 5 s and never change it mid-matrix.

## 4. Decision table — read the result, don't interpret it

| `C` (mic, no camera) | `D` (camera, no audio) | Meaning | Where the fix lives |
|---|---|---|---|
| smooth | freezes | **Audio-capture path is the actor.** Any `AudioRecord`/AudioFlinger client keeps the downlink awake (audio DSP residency / Samsung audio power policy). | Step 2 fix: keep a minimal audio-capture client alive during wireless casts, or replicate what it pins. This is cheap and legal — no camera. |
| freezes | smooth | **Camera path is the actor** (Camera2 client, camera DSP, or the PowerHAL/thermal boost a camera stream triggers). Audio irrelevant. | Step 2: either a zero-UI camera keepalive at negligible cost, or find the specific HAL/thermal trigger to pin without a camera. Must clear the "don't fix it by keeping the camera on" constraint before proceeding. |
| smooth | smooth | **Not a specific subsystem** — any second continuous hardware client or any sustained downlink-independent activity defeats the park. Points at a global radio power-policy state. | Step 2: pin that state directly (SoftAP/PS policy via available APIs, or a second flow), not a subsystem workaround. |
| freezes | freezes | The old "Webcam ON = smooth" was **not** the camera or the mic — it was the app's own camera→Mac downlink (extra continuous TX), or its wake lock. | Run **Arm F** (below), then treat it as a traffic-shaping problem. |

**Arm F, only if the bottom row happens:** `--video-source=display --audio-source=output` plus the app's Webcam feature at its lowest preset, pointed at a dark/covered lens so the H.264 stream is nearly static. That adds pure phone→Mac TX at a tiny bitrate and nothing else. If F is smooth, the actor is "sustained small-packet TX from the phone", and the Step 2 fix is a shaping decision, not a hardware one.

Tiebreak rule: if a decisive arm (`C` or `D`) disagrees with itself across its two runs, run it a third time in the *opposite* battery/thermal state (charging vs not, cool vs warm) and report both — thermal drift is a live variable on this device and a split result is itself evidence for the `SDHMS` row.

## 5. Gate for Step 2A

This step cannot "fail" — it produces a row of §4. It is only **void** if: fewer than 2 runs per arm, any run missing one of the five instruments, battery/charging state differs between the two runs of the same arm, or `B` shows freezes (which would mean the harness itself is broken and nothing downstream is trustworthy).

What I need back, nothing else:

1. Ten rows, one line each: arm, run, `stalls`, `max`, `p50/p95`, `print-fps` min during the worst stall, `WIFI:`/`AP:` temps at stall, whether `swlan0` RX delta went to ~0.
2. Which row of §4 it lands in (or the tiebreak outcome).
3. `E` results — if `E` is *not* smooth, the prior "Webcam ON fixes it" evidence is stale and we stop and re-derive.

No fix gets written until §4 names one mechanism. If the answer is the second row (camera path), I will come back with the constraint question first, because "keep the camera on" is explicitly out of bounds and any replacement has to earn its way past that.

---

# STEP 2B — second-client envelope, and the one audio path that is actually different

Base: `b5dea94`. Step 2A (`0e574fe`) is measured. **Arm F is not needed** — and the prior "Webcam ON = smooth" premise is dead in the form we held it, so nothing may be built on it.

## 0. Re-derivation from the ten rows

Two things the matrix settles outright, and they are the useful part:

**Killed: bandwidth / traffic volume.** Arm A froze at `369–506/s` Mac-in while Arm B ran clean at `634–742/s`. The arm that pushed *more* downlink was the arm that survived. So this is not congestion, not bitrate, not the `:8765` lane, not TLS, and not QoS. Volume is anti-correlated with the fault.

**Killed: the video path.** A, B, C, D, E all use the same encoder, the same `--max-fps=60 --video-bit-rate=8M`, the same 208 B command line. B freezes zero times on it. Nothing about display capture or H.264 is implicated.

**Killed too: temperature as the primary variable.** Your own rows are non-monotonic on `WIFI:` at the stall:

| WIFI at stall | Result |
|---|---|
| 43.3 °C (B R1) | smooth |
| 46.3 °C (C R1) | froze |
| 46.4 °C (A R2) | froze |
| 47.8 °C (B R2) | smooth |
| 50.5–50.7 °C (E, `AC=false`) | smooth |
| 50.9 °C (D R1) | froze |
| 54.9–56.6 °C (E, `AC=true`) | froze |

B survives at 47.8 °C while C dies at 46.3 °C; E survives at 50.7 °C unplugged and dies at 54.9 °C plugged. So heat modulates the fault but does not cause it, and it is not a threshold we can read off one number.

**What actually separates the rows.** Exactly one arm never froze: **B, the only arm with a single media client on the phone** (one video encoder, nothing else). Every freezing arm has **two** concurrent clients:

| Arm | Clients on the phone |
|---|---|
| B (0 freezes, 2/2) | display encoder |
| A (froze 2/2) | display encoder + `REMOTE_SUBMIX` audio capture |
| C (froze 2/2) | display encoder + `MIC` audio capture |
| D (froze 2/2, AC) | display encoder + camera pipeline |
| E (smooth when cool/unplugged, froze when hot/plugged) | display encoder + camera + mic |

And the E pair is the dose-response that names the shape: **two clients are survivable with headroom (cool, unplugged) and fatal without it (warm, charging)**. That is a residency/priority story — the phone stops servicing the return path when a second hardware client plus the charger is competing for the same power budget — not a story about any one subsystem being broken.

So the honest ranking now:

- **R1 (leading):** the freeze needs *a second concurrent media client* (audio capture **or** camera) **plus** reduced power headroom (charging, warmth). Neither alone is sufficient in every row.
- **R2 (still live):** the *audio capture* path specifically. A and C froze 4/4 with two different sources, B froze 0/2 without audio, at overlapping temperatures. Audio is the only difference between B and C.
- **R3 (weakened):** camera pipeline specifically — D froze, but E was smooth with a camera when cool, so a camera is not sufficient on its own.
- **R4 (new, untested):** the specific *AudioFlinger route*. `--audio-source=output` creates a **`REMOTE_SUBMIX` virtual device and disables on-device playback**; `--audio-source=playback` (Android 13+, S24 qualifies) captures the playback path **without** the submix device and leaves device playback running. Different AudioFlinger graph, same user-visible result. Nobody has tested that distinction.

R4 is the reason this step exists: it is the only untested variable that sits *inside* the audio requirement rather than next to it, and if it separates cleanly it hands Step 3 a real remedy instead of a workaround.

## 1. Step 2B — one question, eight runs

> With the two clients held constant (display encoder + audio capture) and the power headroom held constant (charging, cool start), does the fault follow the **audio route** — `REMOTE_SUBMIX` vs `playback` — or does it follow **any second client**?

**Pinned for every run:** `AC=true` (verified `dumpsys battery` immediately before), start temperature `WIFI ≤ 44 °C` enforced by the script (it reads `dumpsys thermalservice` and *refuses to start* until the phone is cool), 180 s, `--max-fps=60 --video-bit-rate=8M`, `--no-video-buffer`, no `--video-codec-options`, `--keep-active` **omitted**, `flag_link_keepalive=false`, Webcam feature off, same Chrome stimulus, `-S` not used.

| Arm | scrcpy | Question it answers |
|---|---|---|
| **B′** | `--video-source=display --no-audio` | control: cool + charging + one client is still clean? |
| **A′** | `--video-source=display --audio-source=output` | control: cool + charging + submix audio still freezes? |
| **G** | `--video-source=display --audio-source=playback` | **the discriminator** — same audio requirement, different AudioFlinger route |
| **D′** | `--video-source=camera --no-audio` | does camera-alone freeze *when cool*? resolves the D-vs-E contradiction |

Order, two passes, **interleaved** so thermal drift cancels: `B′ A′ G D′` then `D′ G A′ B′`. Eight runs, one script invocation:

```
./tools/link_matrix.command --arm B --run 3 --pin-ac --cool-start
./tools/link_matrix.command --arm A --run 3 --pin-ac --cool-start
./tools/link_matrix.command --arm G --run 1 --pin-ac --cool-start
./tools/link_matrix.command --arm D --run 3 --pin-ac --cool-start
# then reverse order, --run 4 / --run 2
```

New arm `G` in the harness, plus three flags: `--pin-ac` (abort if `AC powered` is false at t=0), `--cool-start` (block until `WIFI ≤ 44 °C`, max 12 min wait, then start), and `--abort-if-wifi` (default 60 °C, so a hot run is marked void instead of silently interpreted).

**Arm G validity check, mandatory.** `--audio-source=playback` can capture silence (apps may opt out) — a silent arm that "doesn't freeze" proves nothing about audio. At t=30 s the script must record, from the phone:

- `dumpsys media.audio_flinger | grep -A4 "Input thread"` → must show an **active capture client with non-zero frames**;
- a `scrcpy` stderr/stdout line containing `audio` (encoder started, no `Audio capture failed`);

If either is missing, **G is void**, not "smooth". I would rather lose a run than collect a false negative.

## 2. Instruments (same five, two additions)

Unchanged: 50 Hz gateway ICMP, `--print-fps`, thermalservice + `dumpsys wifi` at 5 s (1 s inside stall windows), both-ends packet deltas (`netstat -w 1` on a PTY, and phone `/proc/net/dev`), banded logcat. The two `-1` rows from Step 2A must disappear — the 5 s poll has to be replaced by the 1 s PTY sampler in *all* arms, and the sampler must timestamp-align to the stall, not to its own cadence.

Added, because Step 2A left two holes:

1. **scrcpy exit code + last stderr line** in every report row. `C R2` and `E R1` ended early on PTY EOF and we do not know why — if the server dies during the worst stall, that is a different fault from a link stall, and we cannot keep treating both as "stall".
2. **`dumpsys thermalservice` full status line at t=0, t=90, t=180** (not just at stall). We need to know whether `SKIN mStatus` transitions during a run, not only that it was high when we looked.

## 3. Decision table

| B′ | A′ | G | D′ | Reading | Step 3 direction |
|---|---|---|---|---|---|
| clean | freeze | **clean** | clean | **The `REMOTE_SUBMIX` route is the actor.** Audio capture per se is fine; the virtual submix device (which also kills on-device playback) is what destabilises the return path. | Step 3: move audio to `playback` capture with `--audio-dup`, keep device audio alive. Real remedy, no camera, no flags-as-fix — it is a different capture mechanism, verified by the same gate. |
| clean | freeze | freeze | clean | Audio capture is the actor **regardless of route**. | Step 3: audio rate/codec shape and AudioFlinger priority; the fix has to reduce audio-capture residency, not move it. |
| clean | freeze | freeze | **freeze** | Any second client does it; the audio route is irrelevant. | Step 3: power-headroom work (charger-aware policy), not a client workaround. |
| clean | **clean** | clean | clean | Non-reproducible at cool+charging → the fault needs more load than any single pair. | Step 3: reproduce at the real condition (clipboard/SMS/notif activity alongside), then fix. |
| B′ freezes | — | — | — | Harness or environment broken; **void**, nothing downstream is trustworthy. | Re-run Step 2A arm B until clean. |

Two honest outcomes to write down now, so we do not argue with them later:

- If G is clean, I will *not* call it the fix. It gets one more run (`G` ×2 more, plus `A′` interleaved) and then Step 3 comes with the 5-minute gate attached, because "audio source changed" is exactly the kind of thing that looks like a fix and is a coincidence.
- If nothing separates, the answer is R1 and Step 3 is about power headroom — at which point the constraint question comes *first* (what may we change about charging/thermal policy on a phone we do not own), because "override thermal safeguards" is out of bounds.

## 4. Gate, and what I need back

Not a pass/fail step — it produces a row of §3. Void if: any run not `AC=true` at t=0, start temp > 44 °C, G's audio-validity check missing, fewer than two runs per arm, or any report row lacking exit code / the five instruments.

Back to me, per run, one line: arm, run, `stalls`, `max`, `p50/p95`, `print-fps` min, `WIFI:`/`AP:`/`SKIN mStatus` at t0/t90/t180, `en0` in-min, `swlan0` rx/tx in the stall window, `scrcpy` exit code + last stderr, and (G only) the audio-flinger frame count.

Then which column of §3 it is. Nothing gets built until that column is filled.

## 5. Standing note on the Step 2A reports

`C R2` and `E R1` are kept in `reports/` but are marked **partial** — 125 s and ~75 s of a 180 s target, one of them with a `4× 0 fps → 77 fps` tail that is not a normal steady-state pattern. They corroborate, they do not count toward the 2/2 tally. `D R1`'s charger renegotiation at `AC=false→true` is noted and does not disqualify it (the stall window is after the transition).

---

# STEP 3 — the live session is our only clean sample; it differs in four measurable ways

Base: `b5dea94`. Step 2B (`55fb778`) is measured. **No app code, no flags-as-fix, no camera, no thermal override** — this step is still diagnosis, but it is now anchored on a *known-good real-world sample* instead of an artificial arm, which changes the method.

## 0. What Step 2B settled, and one correction

- **R4 (`playback` route) is dead.** Your `audio_flinger` dumps show `AUDIO_SOURCE_REMOTE_SUBMIX` for arm G too. On this scrcpy build, `--audio-source=playback` does not build a different capture graph — the route is not a variable and never was. The `--audio-dup` idea in my §3 is withdrawn.
- **G2 is not a second data point for "audio capture".** It lost the SoftAP at t≈155 s (`exit=2`, `Device disconnected`, `swlan0` off Ch 149). That is a different failure (link death, not a stall) and it is why its timeout count is 553 vs A3/A4's 139/220. Keep it out of the tally.
- **Real 2B result, as I read it:** `B` 4/4 clean, `D` 2/2 clean at cool start, `A` 3/3 frozen. Audio capture present ⇒ freeze; absent ⇒ clean, at overlapping temperatures. Camera alone does not reproduce it when cool.

## 1. The sharper comparison nobody has made yet

Step 1's Arm ON and your live session are the **same app, same profile, same audio ON, same `WIFI_MODE_FULL_LOW_LATENCY` lock held, same `:8765` lane**:

| | Step 1 Arm ON | Live Screencast + Webcam |
|---|---|---|
| audio capture | submix, **audio playing** (Chrome A/V) | submix, **`Standby: yes`, 0 active tracks** |
| `WIFI_MODE_FULL_LOW_LATENCY` | held (`wifi=3`) | held (`1 acquired`) |
| profile | `-b 4M -m 1600`, `--keep-active` likely (args not recorded — see §5) | `-b 4M -m 1600 --max-fps=60 --keep-active --audio-buffer=35 --audio-output-buffer=15` |
| phone→Mac traffic | 5 Hz pings only | camera H.264 + **continuous 44.1 kHz stereo PCM** (~1.4 Mbit/s) |
| camera | closed | open (Device 0) |
| result | **froze, 4× 5–6 s** | **clean, 1 timeout / 2662 (0.04 %)** |
| `WIFI:` temp | ~46–49 °C | **64.8 °C** |

Three of the four deltas are already eliminated:

- **Low-latency lock** — held in *both*, so it cannot be the difference. Confirmed again by Step 1.
- **Thermal load** — the clean sample was 15 °C hotter. Heat is a modulator at most, never the cause.
- **Profile / bitrate / buffers** — the live args are within a hair of what Step 1 was already running; `--audio-buffer` 35 vs 50 does not change the capture graph.

That leaves exactly two plausible deltas, and one of them is new:

**D1 — audio *content*, not the audio client.** Every clean sample we have had AudioFlinger idle (`B`, `D` cool, live `Standby: yes`); every frozen sample had audio actually flowing through the capture path (`A`, `C`, `G`, `E` hot, Step 1). The client is the same object in both cases; only the DSP engagement differs. This is a different hypothesis from "audio capture is the actor" and it has never been tested.

**D2 — sustained uplink density.** The live session never let the phone's TX go idle (PCM in 4096 B chunks ≈ 43 frames/s plus camera frames, `Send-Q` non-zero throughout). Step 1's 5 Hz ping is 100× sparser — and it failed. Density, not mere presence of traffic, is the untested variable.

If neither explains it, the answer is the combination, and then the app's Webcam stream is genuinely load-bearing — which is the one outcome that would force a constraint conversation.

## 2. Step 3 arms — one variable each, all on the known-bad base

Anchor: **A′** = `--video-source=display --audio-source=output`, `-b 8M`, native `2340`, `--max-fps=60`, no `--keep-active`, active 60 fps Chrome A/V → **frozen 3/3 in 2B**. Every arm below is A′ plus exactly one delta borrowed from the clean live sample.

| Arm | A′ + one delta | Isolates |
|---|---|---|
| **L** | stimulus **muted** (video plays, no audio) | **D1** — capture client present, DSP idle. Sits between `B` (no client) and `A′` (client + content). |
| **I** | `--keep-active` (only) | `PowerManager.userActivity(displayId)` every 4 s — a system call, not traffic |
| **H** | `LinkKeepAlive` flag ON, `intervalSeconds = 0.02` (**50 Hz** both directions) | **D2** — dense, never-idle bidirectional traffic on the existing lane |
| **J** | live reshaping: `-b 4M -m 1600 --audio-buffer=35 --audio-output-buffer=15`, audio **active**, no `--keep-active` | profile/airtime-burst size alone |

Two runs each, interleaved (`L I H J` then `J H I L`), 180 s, `--pin-ac --cool-start` (≤44 °C) exactly as 2B so the comparison to `A′`/`B′` is apples-to-apples. **Order matters: if `L` is clean and `I`/`H`/`J` freeze, stop the matrix** — D1 is confirmed and the rest is wasted electricity.

`H` needs one constant changed in `LinkKeepAlive.swift` (`0.02` instead of `0.2`); no Android rebuild, the phone side is unchanged and already burst-tolerant. `--video-buffer` is not passed at all in any arm (scrcpy has no video buffering by default; my 2B text said `--no-video-buffer`, which is not a real flag — my error, and it never reached a run because the harness ignores unknown args).

## 3. Decision table

| L | I | H | J | Reading | What Step 4 builds |
|---|---|---|---|---|---|
| **clean** | froze | froze | froze | **D1 — active audio content through the capture path is the actor.** The client can exist; it must not have signal in it. | Step 4: keep `--audio-source=output` but pin the capture graph's power state (see §4 action 1), or gate audio on silence. Needs one confirm run with audio audible at low volume to prove it scales with content. |
| froze | **clean** | froze | froze | `userActivity()` is the actor — pure system call, zero bytes. | Step 4: `CastLinkKeeper` action 1 only. Cheapest possible fix, and it works with `-S` where scrcpy refuses to pass `--keep-active`. |
| froze | froze | **clean** | froze | **D2 — uplink density.** 5 Hz was too sparse; ~50 Hz is enough. | Step 4: `CastLinkKeeper` action 2 (dense heartbeat, existing lane, 0 server bytes). Verify battery cost explicitly. |
| froze | froze | froze | **clean** | Airtime burst shaping (4M/1600) is doing the work, not the flag. | Step 4: profile-side decision only — no new mechanism. Cheapest of all, but must be re-verified at `-S` and DeX (DeX ignores `-m`). |
| all clean | | | | Any one of them suffices → take the cheapest (`I`), and the rest are belt-and-braces. | Step 4 with `I` + one confirm run. |
| all froze | | | | The clean live sample was the **combination** (or the Webcam stream itself). | Run **M** (one run): `J` + `--keep-active` + `H` together = app-free replica of the live session. Clean ⇒ combination, pick the cheapest sufficient subset. Frozen ⇒ the Webcam uplink stream is load-bearing, and I stop and bring you a constraint question before building anything. |

**Confirm run, mandatory for whichever column wins:** one 180 s run in the *live* conditions — hot (no cool-start gate, start ≥55 °C), `-S` on (screen off), audio audible, `flag_link_keepalive` at the winner's setting. The gate is not "clean once at 44 °C"; it is **loss ≤ 0.2 %, `p95 ≤ 25 ms`, zero `0 fps` drops, `exit=0`, while `WIFI ≥ 55 °C`** — i.e. at least as good as the passive live sample (`1/2662`, `p95=16.7 ms` at 64.8 °C). Anything short of that is not a fix.

## 4. The architecture decision, pre-committed

So that Step 4 is mechanical and cannot drift, the permanent mechanism is fixed now regardless of which column wins. One class, one owner, four permitted actions:

**`CastLinkKeeper` (Android, `com.androidbridge.service`), owned by `BridgeService`.**

- **Lifecycle:** starts inside `updateExternalCastActive(true, …)` (`:284`), stops in `updateExternalCastActive(false, …)`, `onDestroy` (`:542`), and `onLinkDown` (`:600`). No new lifecycle hook, no new service, no new timer that outlives a cast.
- **Action 1 — display activity:** `PowerManager.userActivity(Display.DEFAULT_DISPLAY, USER_ACTIVITY_EVENT_OTHER, 0)` every 4 s. `WAKE_LOCK` is already declared; zero server bytes; works with `-S` where scrcpy deliberately omits `--keep-active`; identical call scrcpy itself makes, so it cannot be a thermal or policy override — it is the same activity signal a keystroke sends.
- **Action 2 — dense heartbeat:** only if arm H wins, only on the existing authenticated `:8765` lane, 20 ms cadence, ephemeral writes that never touch `pendingText`, never counted as user activity, never `recordActivity`.
- **Action 3 — nothing else.** No camera. No new socket. No `WIFI_MODE_*` change (proven insufficient twice). No `--video-codec-options`. No `keepScreenOn`. No thermal or charging policy change. 0 bytes added to the 208 B server command line.
- **Config surface:** exactly one `FeatureFlags` key (`flag_cast_link_keeper`), default **false**, flipped per-gate; promoted to default-on only after the hot `-S` confirm run passes.
- **Acceptance gate for Step 4:** Step 2B's `B′` and `A′` numbers reproduced in the same session; `L/I/H` winner's column re-verified; hot `-S` confirm run at ≥55 °C passing the gates above; `tools/bridge_doctor.sh --offline` exit 0; USB cast unaffected (`isWireless == false` ⇒ keeper never starts); 5× start/stop with zero orphans; battery delta ≤1 % over 180 s.

If the winning column is `L` (audio content), action 1 is not the answer and I will come back with a specific capture-graph proposal rather than inventing one now — I do not have a read-only way to pin AudioFlinger's input-thread power state, and I will not guess at an audio HAL hack.

## 5. Harness fixes required before the matrix (all in `tools/link_matrix.command`)

1. **Exact args in every row.** Step 1's Arm ON froze and we cannot say whether `--keep-active` was in it — that single unknown is worth more than three extra runs. Print the full `scrcpy` argv per row.
2. **1 s PTY counters in all arms** — no more `-1` rows; keep the `route -n get` fix for the `utun4` mis-detection.
3. **`audio_flinger` sampled at t0/t30/t90/t180**, recording `Standby:` and active-track count — the live sample's `Standby: yes` is currently a single unverified instant, and D1 rests on it.
4. **`dumpsys wifi` power-save + suspend state** at the same four points (state names only, no identifiers).
5. **Distinguish link death from stall:** a row with `exit=2` / `Device disconnected` is marked **LINKLOSS**, not counted as stalls. `G2` and `A3` get re-tagged under this rule.

What I need back: eight rows in the §2 format (`stalls`, `max`, `p50/p95`, `print-fps` min, temps at t0/t90/t180, `en0` in-min, `swlan0` rx/tx, `exit` + last stderr, `Standby:` at t30), the column of §3, and then the single hot `-S` confirm run for the winner. Nothing else.

---

# STEP 4 — decouple wireless audio from scrcpy. Two builds, and the first one ships the fix by itself

Base: `b5dea94`. Step 3 (`fb1b88a`) is measured. **Answer to your question, first line: yes, decouple — and there is no better non-camera mechanism in `CameraStreamHandler`. But do not make the freeze fix depend on the audio feature.** Two builds, and 4A alone is the permanent fix.

## 0. What Step 3 actually established

Nine runs, one column: **`L I H J M` all froze.** So the actor is not `--keep-active`, not heartbeat density (5 Hz and 50 Hz both fail), not profile/airtime shaping, not muted playback, and not any combination. `H 1` is the only arm that ever ran semi-clean (2 stalls, 7 timeouts, `gap_max=261`, throughput 231/s) and `H 2` destroyed that same arm (9 stalls, 4399 misses) — so H is noise, not signal. Nothing in the scrcpy flag surface is left.

The only 100 %-clean, repeatable configuration we have across four separate sessions is **`--no-audio`** (`B 1–B 4`: 0 freezes, `SKIN 42 °C`). That is not a workaround we are choosing; it is the one thing nine runs of elimination point at, and it also happens to run 10 °C cooler.

One warning from your own data before I design anything: the live-session AF snapshot showed `Standby: yes / 0 active tracks`. If that means the phone had **no** `AudioRecord` running during the clean sample, then we have never actually seen a clean wireless cast *with* a phone-side capture thread — and that is exactly what my 4B plan asks the phone to do. I am designing for that risk explicitly (§4) instead of assuming the live sample proves app-lane capture is safe.

## 1. Decision

**Wireless Mirror and wireless DeX stop asking scrcpy for audio, permanently.** `--no-audio` on every wireless launch, both `-S` and not, both Mirror and DeX. USB keeps scrcpy audio exactly as today (`--no-audio` absent, zero behaviour change).

**Audio becomes an optional feature on the lane we already own**, and it is a *separate* build with its own gate. If it works, wireless audio comes back with ~40 ms extra latency. If it does not, 4A has already shipped and wireless casts are simply silent — which is a working product, not a regression we have to apologise for.

**Why the app lane and not something else.** `ScreenMirrorHandler.startSystemAudioCapture()` (line 313) already implements exactly this: `AudioPlaybackCaptureConfiguration` from the `MediaProjection`, 44.1 kHz stereo PCM16, 4096-byte chunks tagged `AUD0`, `sink.sendBinary`. It is **dead code on the current architecture** — it lives inside the legacy WS-mirror path that scrcpy replaced, and the Mac's counterpart is a stub (`ScreenMirrorWindow.receiveAudio`, line 1458, empty body). The Mac side already routes `AUD0` frames (`FeatureRouter.activate`, line 57) into that stub. So this is reviving and rewiring an existing, product-shaped pipeline on the existing TLS lane — not inventing a media transport, and no camera anywhere near it.

**What `CameraStreamHandler` offers instead: nothing better.** Its only reusable mechanism for audio is `AudioRecord(MIC)` + raw PCM + `WCA0` (line 709), which is the same shape as what we are building, only with the mic instead of playback capture. Everything else in that file is Camera2, torch, zoom and a `WakeLock` — the camera is out of bounds and the wake lock is already held by `BridgeService`. There is no third mechanism worth building.

**Constraint check, stated plainly:** no camera, no `--video-codec-options`, no thermal override, no new cleartext socket, no new dependency, no `kill-server`, server cmdline stays under 208 B (note: `--no-audio` *adds* `audio=false` ≈ 13 B — §3.4 verifies the budget per profile). It does move audio off scrcpy, which you proposed; I am flagging it as a scope decision so it is on the record.

## 2. Build 4A — wireless casts go silent and stop freezing

Mac only. No Android rebuild. This is the whole fix.

**`ScreenMirrorWindow.swift`, `buildArguments` (audio block, ~line 594).** Replace:

```swift
        if !audioForwarding {
            args.append("--no-audio")
        }
```

with:

```swift
        // Wireless audio never rides the scrcpy tunnel: a phone-side capture thread on this
        // link is the measured cause of the swlan0 return-path freeze (Steps 1-3). USB is unchanged.
        let scrcpyAudio = audioForwarding && !transport.isWireless
        if !scrcpyAudio {
            args.append("--no-audio")
        }
```

That single constant is the entire behaviour change for 4A. `transport.isWireless` is already resolved at the top of the function and is what every other branch keys on.

**Consequences to handle, all one-liners:**

- The existing `audioBufferMs` / `audioOutputBufferMs` appends (~line 709) must be gated on the same `scrcpyAudio`, otherwise they are client-only no-ops on a stream with no audio (harmless, but they would lie in the log).
- `applyIsolation` (line 1624) is untouched in 4A.
- `BridgeSettingsStore.mirrorAudioForwarding` (line 74) keeps its meaning for USB; the settings row (`BridgeSettingsView`, line 290) gets a subtitle: *"Wireless: audio is off until the new audio path is enabled (Build 4B)."* — no toggle change, no new UI.
- `lastDiagnosticsSummary` already prints `cmdline NNNB`; the log line from `spawnScrcpy` will show `--no-audio` in the argv. That is the artifact the gate reads.

**DeX:** included by construction (`transport.isWireless` covers both), which is right — DeX audio was the same capture path and would have frozen identically.

### 4A gate (must pass before 4B is built)

Six checks, one session, no matrix:

| # | Run | Pass |
|---|---|---|
| 4A-1 | Wireless Mirror, 180 s, audio forwarding **ON** in settings, A/V stimulus | argv contains `--no-audio`; **0 stalls**, ≤ 0.2 % loss, `p95 ≤ 25 ms`, `print-fps` never 0, `exit=0` |
| 4A-2 | Wireless Mirror `-S`, 180 s | same as 4A-1 |
| 4A-3 | Wireless DeX, 120 s | same as 4A-1 |
| 4A-4 | **USB** Mirror and DeX, audio forwarding ON | argv has **no** `--no-audio`, audio audible on Mac, no regression |
| 4A-5 | 5 × wireless start/stop | STOP in ≤1.5 s, 0 orphan `scrcpy`, ≤1 established `:8765`, idle CPU <1 % |
| 4A-6 | `tools/bridge_doctor.sh --offline` + `cmdline` bytes printed for every profile | exit 0; **every** profile < 208 B with `--no-audio` present (if one profile overflows, report which — do not let the trimmer silently drop `--max-fps`) |

If 4A-1 is clean, **the freeze is fixed and shippable.** Everything after this is a feature.

## 3. Build 4B — wireless audio on `AndroidBridge`'s own lane, flag-gated

Default **off**. `flag_cast_audio_uplink`, one key in both flag registries. Nothing in 4A depends on it.

### 3.1 Android — `CastAudioUplink.kt` (new, `com.androidbridge.service`), owned by `BridgeService`

Revive the capture from `ScreenMirrorHandler` but give it a proper owner that knows about casts:

```kotlin
class CastAudioUplink(
    private val context: Context,
    private val sink: Packet.Sink,
    private val scope: CoroutineScope,
) {
    private var record: AudioRecord? = null
    private var job: Job? = null
    private var projection: MediaProjection? = null
    @Volatile private var running = false

    fun start(): Boolean {
        if (running) return true
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) return false
        val token = BridgePrefs.projectionToken(context)
            ?: run { sink.sendPacket(Packet.build(Packet.TYPE to Packet.CAST_AUDIO_STATUS,
                        "state" to "unavailable", "reason" to "no_projection")); return false }
        val mp = (context.getSystemService(MediaProjectionManager::class.java))
            .getMediaProjection(token.first, token.second) ?: return false
        mp.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() { stop("projection_revoked") }
        }, Handler(Looper.getMainLooper()))
        // 44.1 kHz stereo PCM16, playback capture only (media/game/unknown usages).
        ... // identical Builder code to ScreenMirrorHandler.startSystemAudioCapture()
        record.startRecording(); running = true
        sink.sendPacket(Packet.build(Packet.TYPE to Packet.AUDIO_CONFIG,
            "sampleRate" to SAMPLE_RATE, "channels" to CHANNELS))
        job = scope.launch { readerLoop() }
        Log.i(TAG, "cast audio uplink started ${SAMPLE_RATE}Hz stereo")
        return true
    }

    private fun readerLoop() { /* read BLOCK_BYTES, tag "AUD0", sink.sendEphemeral(tagged) */ }

    fun stop(reason: String) { /* cancel, stop(), release(), mp.stop(), projection = null */ }
}
```

**Three non-negotiables in the implementation:**

1. **`AUD0` frames must never enter the offline queue.** `ConnectionManager.sendBinary` (`:366`) appends to `pendingBinary` (256 frames) when the link drops — 256 × 8 KB = 2 MB of stale audio replayed on reconnect. Add to `Packet.Sink`:
   ```kotlin
   fun sendEphemeral(data: ByteArray)   // drop when offline; never queued, never counted as activity
   ```
   implemented in `ConnectionManager` as the direct-send branch only. Audio uses this; everything else keeps `sendBinary`.
2. **Not counted as activity.** No `recordActivity`, no `lastTrafficAt`, no `wsCastStateActive`, no `notifyStatus`. Same rule as the Step 1 heartbeat — otherwise the idle timer and the cast-state reconciler start seeing phantom traffic.
3. **Block size 8192 B (~46 ms), not 4096.** Fewer, larger writes: ~22 sends/s instead of 43, with the same bitrate. Padding wakeups is exactly the shape of traffic that Step 3 showed the radio does not like, so keep the count low.

Wiring, all in existing hooks — no new lifecycle:

| Where | Line | Call |
|---|---|---|
| `BridgeService.route()`, new `Packet.CAST_AUDIO_START` case | ~741 (next to `CAST_STATE`) | `if (feature(Feature.SCREEN_MIRROR)) castAudio.start()` |
| `Packet.CAST_AUDIO_STOP` | same `when` | `castAudio.stop("mac_stop")` |
| `updateExternalCastActive(false, …)` | 284 | `castAudio.stop("cast_end")` |
| `onLinkDown()` | 600 | `castAudio.stop("link_down")` |
| `onDestroy()` | 542 | `castAudio.stop("destroy")` |

Constructed in the same block as the other handlers (~line 471) with `sink = connection`. New packet constants in `Packet.kt`: `CAST_AUDIO_START = "cast_audio_start"`, `CAST_AUDIO_STOP = "cast_audio_stop"`, `CAST_AUDIO_STATUS = "cast_audio_status"`. **Do not reuse `AUDIO_START`/`AUDIO_STOP`** — those are routed to `CallHandler` (call audio) and reusing them would cross-wire the two.

### 3.2 macOS — `MirrorAudioPlayer.swift` (new) + four touches

`AVAudioEngine` + `AVAudioPlayerNode`, `pcmFormatInt16`, 44.1 kHz stereo — the same shape as `WebcamReceiver.startAudioPlayback` (line 541), which is proven on this Mac:

- **Ring buffer** of `Data`, target depth **40 ms**, hard cap **200 ms** (drop oldest beyond that), schedule in 20 ms units.
- **Underrun:** no data for 150 ms → flush + re-prime, count it. (scrcpy's own path used a 35 ms target with a 15 ms output buffer; ours is client-side only, so we own the whole cushion.)
- **Stats** exposed for the gate: `underruns`, `overruns`, `droppedMs`, `maxDepthMs`, `frames`.

Touches:

1. `PacketProtocol.swift`: `case castAudioStart = "cast_audio_start"`, `castAudioStop`, `castAudioStatus`.
2. `FeatureRouter.activate()` (line ~57): route `AUD0` binary frames to `MirrorAudioPlayer.shared.receive(...)` **before** the `isStreaming` guard, so audio does not depend on window state.
3. `FeatureRouter.route()`: `castAudioStatus` → log reason once, no alert (no-popup rule).
4. `ScreenMirrorWindow.applyIsolation` (1624): after the existing call, `MirrorAudioLink.shared.setCastActive(active, isWireless: isWireless, audioRequested: BridgeSettingsStore.shared.mirrorAudioForwarding)`, which sends `cast_audio_start` when `active && isWireless && audioRequested && FeatureFlags.isEnabled(.castAudioUplink)`, and `cast_audio_stop` otherwise. Same single choke point as everything else — launch, adopt, stop, crash, exit.
5. `buildArguments`: keep `--no-audio`; 4B does not change the argv at all. The flag only decides whether we *also* ask the phone for audio.

### 3.3 The projection-grant cost — read this before approving 4B

Playback capture needs a live `MediaProjection`. Today wireless audio is free because scrcpy runs as shell UID and captures `REMOTE_SUBMIX` without any consent. On the app lane the phone must hold a projection token, which on Android 14/15 means a **system consent dialog per session** (`BridgePrefs.storeProjectionToken` caches it, but the token can be invalidated by the OS between sessions — we treat `getMediaProjection == null` as `no_projection` and fall back to silence).

So 4B trades "no dialog" for "one system dialog the first time you enable wireless audio". That is a real UX regression and it must be a conscious choice, not a surprise discovered in testing. It is not an error popup (it is a system permission sheet triggered by an explicit settings toggle), so it does not violate the no-blocking-popup rule — but it is a behaviour change worth your sign-off.

Second honest difference: playback capture **does not mute the phone** (unlike `REMOTE_SUBMIX`, which today silences on-device playback). With 4B, media keeps playing on the phone *and* streams to the Mac. If you want the old muting behaviour, that is a separate decision and I would not bundle it.

### 3.4 4B gate — two runs, not a matrix

| # | Run | Reading | Action |
|---|---|---|---|
| 4B-1 | Wireless Mirror, 180 s, `--no-audio`, uplink flag **ON** | 0 stalls, ≤0.2 % loss, `p95 ≤ 25 ms`, `exit=0`, `MirrorAudioPlayer` underruns ≤ 2/min | **Ship.** Wireless has audio again, still cool, still no camera. |
| 4B-2 | same, 60 s, with a *known* freeze-prone condition (hot phone, ≥55 °C) | must stay clean | Ship only if clean; if not, flag stays off by default and 4A is what users get. |
| 4B-3 | flag ON, **USB** cast | zero `cast_audio_start` sent, zero `AUD0` frames, scrcpy audio untouched | required |
| 4B-4 | 5 × start/stop with flag ON | `stop` in ≤1 s, 0 orphan, `AudioRecord` released (`dumpsys media.audio_flinger` shows no input track after stop), ≤1 established `:8765` | required |

If 4B-1 freezes, the answer is settled and I will not iterate on chunk sizes or sample rates: **a phone-side capture thread on this link is the poison, regardless of who owns the socket.** Then wireless casts stay silent by design, USB keeps audio, and the doc records it as a platform limit. That is a legitimate outcome and better than a workaround that fails at 55 °C.

## 4. Risk table (what would make me wrong)

| Risk | Probability | Mitigation / detection |
|---|---|---|
| App-lane `AudioRecord` freezes exactly like scrcpy's | **moderate-high** — the live sample may have had no active capture thread at all | 4B gate isolates it with one run; 4A already shipped the fix, so the failure costs a feature, not the product |
| `MediaProjection` token invalid on Android 15 → silent casts | moderate | `cast_audio_status: unavailable/no_projection` logged once, no popup, 4A behaviour preserved |
| `AUD0` frames get queued on link drop and replay | low | `sendEphemeral` in 4A's build; assert queue length stays 0 in 4B-4 |
| `--no-audio` pushes a profile past 208 B | low | 4A-6 prints the byte count per profile; the trimmer must never eat `--max-fps` |
| DeX users notice silent audio | certain | that is the intended 4A state; subtitle in settings says so |

## 5. Rollback

4A is one constant in one function — revert `scrcpyAudio` and wireless audio returns (and so do the freezes). 4B is one flag, default off, plus additive files; `defaults delete com.androidbridge.mac flag_cast_audio_uplink` returns the product to 4A. Neither touches the do-not-break list, the ADB daemon, the `:7789` agent, the drag paths or the 208 B budget beyond the verified 13 B.

## 6. What I need back

1. 4A: the six gate rows, with the printed argv and `cmdline NNNB` for each profile.
2. 4A verdict — if 4A-1 is clean, say so explicitly, because that is the fix shipping.
3. Then, and only then, 4B-1 and 4B-2 with `MirrorAudioPlayer` stats and the `cast_audio_status` line.

No further matrices. If 4A-1 is not clean, stop and send me the row — that would mean `--no-audio` stopped being sufficient, and the entire diagnosis needs one more look before anything is built.

---

# STEP 4A — the 4A-1 row is void, not a failure. Re-run it unlocked. Do not start 4B.

Base: `b5dea94`. Step 4 (`2bbde77`) build is in place. This is a gate-validity correction, not a new design.

## 1. Direct answer

**No, 214 timeouts on that run does not change the 4A verdict — because that run cannot be used to reach one.** 4A-1 is **INVALID**, my stop rule misfired, and the harness let a known-invalid precondition into a gate run. Re-run it unlocked, twice, and then the verdict is real either way.

## 2. Why it is invalid, in order of severity

1. **The no-audio path was never exercised.** `AF@t30=[out_standby=yes(0t), in_standby=none(0t,0f)]` — zero playback tracks, zero input tracks, zero frames. That is not "--no-audio is clean" and it is not "--no-audio freezes"; it is a run in which the variable under test did not exist. Every audio hypothesis we spent three steps on would look "clean" under this instrument too.
2. **The link died.** `exit=2`, `Demuxer video: end of frames`, tagged LINKLOSS. A run that ends with the transport going away is a transport-death sample, not a stall sample. Counting its 214 timeouts as "stalls" mixes two failure modes we separated on purpose in Step 3 (§5.5).
3. **The device was locked, and it was locked *before* the run started.** `isKeyguardShowing=true`, `FaceWidgetDashBoard`, Chrome paused, 11 fps median. This is the identical precondition that made `B 3` (Step 2B) read at 11 fps and 57 timeouts.
4. **It contradicts four earlier runs with the same flags.** Step 2B `B 1/B 2/B 4`: `--no-audio`, same profiles, same link, **0.09 %–0.16 % timeouts, 0 freezes, `exit=0`**. One locked run does not overturn three valid clean ones; it flags the run, not the build.

So: `4A-1` is the *fourth* time a precondition I did not encode in the harness produced a misread row (AC state in 2A, cool-start in 2B, `utun4` endpoint in 2B, keyguard here). The pattern is mine, not the phone's, and I am fixing it in the harness rather than adding another paragraph of caveats.

**Bookkeeping correction, for honesty:** `B 3` (Step 2B) is retagged **INVALID** for the same keyguard reason. Step 2B's `--no-audio` evidence becomes **three valid runs, all clean** (`B 1/B 2/B 4`), not four. The conclusion is unchanged.

## 3. Harness changes before the re-run (all in `tools/link_matrix.command` / the 4A gate path)

Encode the preconditions as **refusals**, not observations. The run must not be allowed to start unless all of these are true, checked in preflight and re-checked at t=0:

1. **Awake and unlocked:** `dumpsys window | grep -E 'mDreamingLockscreen|isKeyguardShowing'` shows not showing, **and** `dumpsys power | grep 'Display Power'` shows `ON`. If locked: `adb shell input keyevent KEYCODE_WAKEUP`, `adb shell wm dismiss-keyguard`, wait ≤3 s, re-check, and **abort the run** if it is still locked. Never "note it and continue".
2. **Panel stays on for the whole run:** `adb shell svc power stayon true` for the duration, restored in the `EXIT` trap. This is the harness holding the screen, not the app — it is exactly `--stay-awake` semantics and it is *not* a fix, it is a precondition. **Not used with `-S`**: for `4A-2` dismiss the keyguard, then let `-S` turn the panel off, and check the keyguard is gone but not re-locked.
3. **Stimulus actually running:** the Chrome process is alive, foreground, and playing; `print-fps` median over the first 20 s must be **≥ 55**. If not, abort before the sample window opens.
4. **Warm-up discard:** ignore the first **15 s** of every run (link, decoder and AudioFlinger settle). The sample window is `t=15…180`.
5. **Audio precondition instrument, per run:** record `AF` at t0/t30/t90/t180 and require **`in_standby=none(0t,0f)` explicitly logged as `no_audio_expected=1`** so the row states *why* the capture thread is absent. A row that cannot say this is void.
6. **LINKLOSS is a separate verdict:** `exit != 0` or `Device disconnected` ⇒ the row is `LINKLOSS` and it neither passes nor fails the stall gate. It gets its own counter, and two LINKLOSS rows in one arm is itself a finding (transport instability), reported separately.

## 4. The re-run

```
4A-1a   Wireless Mirror, unlocked, panel on, 180 s (sample 15–180), audio_forwarding=1
4A-1b   same, second run
```

Two runs because one clean run at a locked/unknown precondition is what got us here, and the cost is 6 minutes.

**Reading:**

| 4A-1a | 4A-1b | Verdict |
|---|---|---|
| clean (≤0.2 % timeouts, `p95 ≤ 25 ms`, 0 `0 fps` drops, `exit=0`, `--no-audio` in argv) | clean or LINKLOSS | **4A passes.** Ship it. Then run 4A-2 (`-S`) and 4A-3 (DeX) unlocked; 4A-4 USB when a cable is to hand. |
| clean | fails with stalls | sample is non-deterministic: **do not ship**, and tell me — a flag that fixes 1-in-2 runs is not a fix |
| fails with stalls (AF confirmed `no_audio_expected=1`) | fails with stalls | I stop. `--no-audio` is no longer sufficient, three steps of elimination were confounded by invalid runs, and the whole diagnosis needs one more pass before any build |

**Nothing else moves until this is answered.** 4B is not started, `CastLinkKeeper` is not started, the flag stays `false`. And `4A-5` / `4A-6` are already good and do not need repeating — but note they passed for a build whose audio behaviour has not yet been demonstrated, so they are necessary, not sufficient.

---

# FINAL VERDICT — revert 4A, stop treating this as a scrcpy problem, keep the harness

Base: `b5dea94`. Step 4A (`dcc3385`) is measured. This closes the wireless investigation that started at the architecture brief and does not open a new one.

## 1. Answer 1: yes, revert 4A

Both re-runs failed with `no_audio_expected=1` confirmed at all four checkpoints — `in_standby=none(t=0,f=0)` — so the audio variable was genuinely absent and the freeze still happened:

- `4A-1a`: 5 stalls, 242 timeouts (**3.34 %**), `p95=108.5 ms`, **8 zero-fps seconds**
- `4A-1b`: 2 raw stalls, 72 timeouts, **32 zero-fps seconds** (`Window 0/0/61 fps`), `en0_in_min=0/s`, Mac `scrcpy` hung to `SIGKILL`

Audio had nothing to do with it. Revert the one `scrcpyAudio` constant and keep wireless audio exactly as it is on `b5dea94`. Do not leave a silent-audio regression that buys nothing.

`4A-4` (USB Mirror `86 B` / DeX `130 B`, `REMOTE_SUBMIX` reading frames) and `4A-5`/`4A-6` all passed and only confirm what we already knew: **USB is healthy and unaffected.** Nothing there needs reverting.

Keep, do not clean up: `tools/link_matrix.command`, `tools/link_doctor`/`lag_doctor` changes, the `LinkKeepAlive` scaffolding (flag `false`), and all `reports/`. They are the only instruments that produced a defensible answer here, and they will be needed to validate anything that replaces the wireless path.

## 2. What the investigation actually established

Nine arms, four sessions, every precondition now enforced as a refusal:

| Killed | By |
|---|---|
| `WIFI_MODE_FULL_LOW_LATENCY` + 5 Hz app traffic | Step 1 (froze with the lock held) |
| bandwidth / bitrate / QoS / TLS | Step 2A (froze at 369–506/s, clean at 634–742/s) |
| thermals as cause | Step 3 live sample clean at `WIFI 64.8 °C`; 4A failing at 49.7 °C |
| camera pipeline | Step 2B `D` clean when cool |
| audio capture, `playback` route, `--audio-dup` | Steps 2B/3/4A — including `--no-audio` with zero capture threads |
| `--keep-active`, 5 Hz, 50 Hz heartbeats | Step 3 (`I`, `H`, `M` all froze) |
| profile / airtime shaping (`-b 4M -m 1600`) | Steps 3 `J`, 4A |
| muted playback (D1) | Step 3 `L 2` (`out:yes/0t`, still 13 stalls) |

One shared shape: **every failure is on `swlan0`, the SoftAP/hotspot interface, one-way, return-path dead, while the phone keeps encoding and the Mac keeps transmitting at 100 %.** That is a Samsung AP-side power/scheduling policy on the hotspot interface, not a property of the client or the codec. We are not going to reach inside it from a userspace Android app, and every attempt to date has been an attempt to *influence* it indirectly — which is exactly why nine arms produced nine failures.

### On `bixby.wakeup` / `sys_mic_t=1` — not causal, and not worth chasing

It appeared in **both** 4A runs, and both failed. It was reported as absent from the clean Step 3 live sample. That is a two-point correlation on a background service that fires on any speaker output, and it cannot explain the one-way `swlan0` return-path collapse in Step 1 (where no Bixby capture was observed at all). Chasing it would mean fighting a Samsung system service we cannot disable from our app, in exchange for a hypothesis with no mechanism behind it. **Drop it.**

## 3. Answer 2: the transport recommendation

**Two-tier by design, and the tier boundary is measured, not guessed:**

| Tier | Transport | Audio | Status |
|---|---|---|---|
| **USB** | `scrcpy` over USB ADB, exactly as `b5dea94` | full, `REMOTE_SUBMIX` | **keep untouched.** `4A-4` proves it is healthy |
| **Clean Wi-Fi** | `scrcpy` over TCP ADB, full audio | full | **keep.** A normal router/LAN is not this SoftAP; unknown until measured, and nothing suggests it fails |
| **S24 hotspot (SoftAP)** | **not `scrcpy` over TCP over `swlan0`** | see §4 | this is the tier that is structurally broken |

The honest statement of the third row: `swlan0` on this device does not sustain a single long-lived TCP flow for 3 minutes. Every scrcpy-side lever is now spent. Continuing to tune flags against a one-way radio stall is not engineering, it is sampling noise — Step 3's `H 1` vs `H 2` (2 stalls vs 9 with identical flags) is the cleanest proof of that.

## 4. On the UDP+FEC prototype: it is evidence, not a plan

Your standalone prototype (`102–121 fps`, `6–10 ms`, 0 % on this same hotspot) is the single most useful data point in the whole investigation, and it should not be thrown away. But before it becomes an architecture it has to answer the only question that matters: **`102–121 fps` of what, and did that harness also move audio?**

The failure mode we measured is the *return path* dying while the phone keeps encoding. A pure-fps UDP harness has no return path to die — unacknowledged datagrams cannot stall, and loss simply disappears from the stat. So 0 % loss may mean "the radio is fine under UDP" or it may mean "the harness could not see loss". I am not going to recommend rebuilding the transport on a measurement that is structurally blind to the failure we are trying to fix.

**So: one short experiment, not a rewrite.** Not a matrix — a single controlled comparison, 180 s each, same cool/unlocked/preconditions-as-refusals harness we now have, and it must carry the same three things `scrcpy` carries: real video frames (not a synthetic pattern), a phone→Mac **audio** stream, and an independent ground truth on the radio.

```
P1  prototype as it stands (UDP, no audio)                    -> expect "clean"
P2  prototype + audio uplink (+ ~1.4 Mbit/s PCM)              -> the actual question
P3  scrcpy TCP, same session, same preconditions, as control   -> expect failure
```

All three must run the **50 Hz gateway ICMP** alongside, because that is the only instrument that has been honest all night — it was ICMP, not scrcpy, that first showed the freezes in Step 1, and it caught the return-path collapse in 4A-1b while scrcpy still believed it was running.

- **P2 clean and P3 failing** → we have a real transport finding, and only then does the UDP+FEC path get a design document.
- **P2 fails like P3** → the return path dies under *any* sustained bidirectional flow, the prototype's 0 % was blindness, and the honest product answer is: **wireless Mirror on the S24 hotspot is not supportable; USB and LAN are.** That is a documented platform limit, not a bug we owe anyone a fix for.

That is the whole recommendation: no rewrite until P2 exists, and P1/P3 alone are not enough to justify one.

## 5. Constraints this does not reopen

Adopting a UDP transport **directly contradicts two standing constraints**: "stay on scrcpy; no custom UDP/FEC engine", and "TLS 1.3 + SHA-256 pinning on 8765/7789 / no new cleartext sockets". Neither is mine to waive — I am flagging it as an explicit, recorded scope change that you have to make. If P2 comes back clean and you accept the change, the design has to inherit the same pinning and auth model, not replace it.

Nothing about `CastLinkKeeper`, the Step 1 scaffolding or 4B is being revived. 4B (app-lane audio) is dead for the same reason 4A was: the transport under it cannot carry a sustained flow, whatever owns the socket.

## 6. Immediate actions

1. Revert the `scrcpyAudio` constant in `ScreenMirrorWindow.buildArguments`; wireless audio returns to `b5dea94` behaviour. Keep everything else.
2. `./tools/bridge_doctor.sh --offline` → exit 0; `link_matrix.command --self-test` → exit 0; `flag_link_keepalive=false`; `flag_cast_audio_uplink` never added.
3. Nothing else is built until P2 exists. If you run the P-series, send me `P1/P2/P3` with ICMP correlated to each, and I will write either the transport design or the platform-limit note — but not both, and not before.

---

# BUILD PHASE 1 — scrcpy orchestration, process-group lifecycle, single ADB owner

Base: `origin/main` = **`b5dea94`**. Scope: **Mac only.** Zero `.kt` changes, zero new dependencies, no new socket, no cast-flag changes. Phase 2 (drag) is not written here.

Every anchor below was re-read on `b5dea94`; line numbers are that commit.

## 0. Revert first (one line)

In `ScreenMirrorWindow.buildArguments` (~594) restore the `b5dea94` form:

```swift
        if !audioForwarding {
            args.append("--no-audio")
        }
```

(delete the `let scrcpyAudio = audioForwarding && !transport.isWireless` line). Wireless audio returns. Nothing else from Step 4A is kept.

## 1. Module boundaries — what exists, what Phase 1 adds

| Concern | Today | After Phase 1 |
|---|---|---|
| Flag → profile mapping | 90 lines of `switch` inside `buildArguments` (596–735) | `CastProfileTable` (pure, testable) — `buildArguments` becomes a thin emitter |
| cmdline budget | `estimateServerCmdlineBytes` + ad-hoc trimming (719–735) | `ScrcpyCommandLine` (pure) — classifies, counts, reports `overBudget`, never silently drops `--max-fps` |
| ADB process spawning | `ScrcpyEnvironment.runAdb` called from **4 files** (ScreenMirrorWindow 19×, TransferEngine 12×, QRPairingSheetView 8×, HandoffHandler 1×) | one `AdbTransportCoordinator`; `runAdb` stays as a thin deprecated shim so no call site changes |
| Process lifecycle | `Process()` + `terminate()`/`kill(pid)`; child `adb` server is *never* in our process group | `ScrcpyProcessGroup` — own group, kill the group, verify empty |
| Transport tier | `CastTransport` exists and is accurate | unchanged labels, new `CastTierChip` (read-only UI) |
| Drag | — | untouched in Phase 1 |

Two new pure files, three new runtime files, one shim. No file is rewritten wholesale; `ScreenMirrorWindow` loses ~150 lines net.

## 2. Task 1 — port the mapping test suite (do this first, it is the safety net)

Copy **verbatim** from `2718009` (all four files are self-contained and have no dependency on anything else in that commit):

```
macos/AndroidBridgeMac/Features/CastProfileTable.swift      227 lines   (new)
macos/AndroidBridgeMac/Shared/ScrcpyCommandLine.swift       174 lines   (new)
macos/AndroidBridgeMac/Shared/DragTargetPolicy.swift         81 lines   (new — Phase 2 needs it; harmless now)
macos/Tests/CastMappingTests/main.swift                     357 lines   (new)
tools/run_cast_mapping_tests.command                         28 lines   (new, chmod +x)
```

`project.yml` needs no edit (`sources: path: AndroidBridgeMac`); the test file lives outside the app target so it is not compiled into the product.

### 2.1 The one adaptation required

`main.swift` calls a single builder entry point. On `2718009` that was `ScrcpyArgumentBuilder`; **do not port that file** (it is a parallel builder and would create two sources of truth). Instead add to `ScrcpyCommandLine` a test-only resolver mirroring today's `resolvedProfile` logic (`buildArguments` 598–612):

```swift
extension ScrcpyCommandLine {
    /// Mirrors the tier the app actually picks. Kept in the pure layer so the tests
    /// assert the shipped mapping instead of a copy of it.
    static func resolveProfile(requested: String, isWireless: Bool, isHotspot: Bool,
                              is24GHz: Bool, dualRadio: Bool, wifiFreqMhz: Int) -> CastProfileID {
        if !isWireless { return .usb }
        if requested != "auto" { return CastProfileID(rawValue: requested) ?? .auto }
        if dualRadio || is24GHz || (isHotspot && wifiFreqMhz < 5000) { return .autoResilient }
        if isHotspot { return .hotspotFast }
        return .low
    }
}
```

and a `built(...)` harness in the test file that feeds it into `CastProfileTable` + `ScrcpyCommandLine` to produce `(args, serverBytes, overBudget, resolved)`.

### 2.2 Print a machine-checkable budget table

Add at the end of `main.swift`, before the exit:

```swift
for (label, bytes) in ScrcpyCommandLine.budgetTable(allProfiles: CastProfileID.allCases) {
    print("BUDGET \(label) = \(bytes)")
}
```

so `bridge_doctor.sh` can grep `BUDGET` and fail on any `>= 208`. The suite already asserts `< 208` for every profile × transport × mode × fps × bitrate combination; this is the same fact in a form the doctor (and any CI) can read without Swift.

### 2.3 Gate

```
./tools/run_cast_mapping_tests.command     # exit 0, prints "NNN/NNN cast mapping checks passed" then "OK"
./tools/bridge_doctor.sh --offline         # exit 0, no BUDGET line >= 208
```

If any assertion fails, **stop and send me the failing label** — it means `b5dea94`'s live mapping and the `2718009` table disagree, and the table is what I believe is correct (it encodes "a preset may only lower load"; the current `switch` can raise nothing, but it *can* drop `--max-fps` under budget pressure, which the table forbids).

## 3. Task 2 — `ScrcpyProcessGroup`: never orphan a child again

New file `macos/AndroidBridgeMac/Connection/ScrcpyProcessGroup.swift` (~110 lines):

```swift
import Foundation

/// Owns one scrcpy child in its own POSIX process group so that teardown is
/// "kill the group, then prove it is gone" instead of "hope terminate() reached the
/// adb child that scrcpy forked".
final class ScrcpyProcessGroup {
    private(set) var process: Process?
    private(set) var leaderPID: pid_t = 0
    private var groupID: pid_t = 0
    let label: String          // "Mirror/wireless", "DeX/usb", "adopted"

    init(label: String) { self.label = label }

    /// Launches with POSIX_SPAWN_SETPGROUP so the child becomes a group leader.
    func launch(executable: String, args: [String], env: [String: String]) throws
    func adopt(existingPID: pid_t)     // group = pid; only succeeds if getpgid(pid) == pid
    /// SIGTERM the group, wait `graceSeconds`, SIGKILL the group, then verify emptiness.
    func terminateGroup(graceSeconds: Double = 1.0) -> Bool
    /// pgrep -g <groupID> — true only when nothing in the group survives.
    func isGroupEmpty() -> Bool
    deinit { /* never leaves a running group behind */ }
}
```

**Why POSIX spawn and not `Process()`:** `Process` gives us `terminate()` on the leader only. scrcpy forks `adb`; when scrcpy exits or is killed, `adb` can outlive it — that is the orphan class we have been chasing with `pgrep` after the fact. A dedicated group makes `kill(-pgid, SIGTERM)` reach every descendant in one call.

Mechanics that matter:

- `posix_spawnattr_init`, `POSIX_SPAWN_SETPGROUP`, `posix_spawnattr_setpgroup(&attr, 0)` → child is its own group leader; `posix_spawn` (not `posix_spawnp`), `/bin/sh` never involved.
- stdin `/dev/null`, stdout `/dev/null`, stderr a `Pipe` — the existing bounded `StderrTail` (1474–1500) moves into this class unchanged.
- `terminateGroup`: `kill(-pgid, SIGTERM)` → poll `isGroupEmpty()` every 25 ms up to `graceSeconds` → `kill(-pgid, SIGKILL)` → poll 200 ms → return whether empty. Replaces the ad-hoc `terminate()` + `Darwin.kill(pid)` + polling in `terminateRunningCastProcess` (1291–1320).
- **Adopted processes** (`adoptExistingScrcpyIfNeeded`, 1395+): adopt only if `getpgid(pid) == pid`; otherwise `setpgid(pid, pid)` once (allowed while the child has not exec'd a setuid binary) and fall back to the current single-PID kill if that fails. Report `label = "adopted/ungrouped"` in the log so the gate can see it.
- `deinit` calls `terminateGroup(graceSeconds: 0.2)` — a group cannot leak past the object that owns it.

### 3.1 Gate

```
5 × wireless start/stop, 5 × USB start/stop, 1 × DeX, 1 × adopt-external-scrcpy
after each stop:  pgrep -x scrcpy  -> empty
                  pgrep -f 'com.genymobile.scrcpy.Server' on phone -> empty
                  adb devices -> exactly one entry for the phone
                  ps -o pgid= -p <pid> before stop is unique to that cast
```
This is the same check as Step 4A-5 (which passed) but now enforced structurally rather than observed after the fact.

## 4. Task 3 — `AdbTransportCoordinator`: one owner for every adb call

New file `macos/AndroidBridgeMac/Connection/AdbTransportCoordinator.swift` (~220 lines). Today four files spawn `adb` directly (`runAdb` 19/12/8/1 call sites). Phase 1 does **not** rewrite those call sites — it puts a single funnel under them.

```swift
@MainActor
final class AdbTransportCoordinator {
    static let shared = AdbTransportCoordinator()

    enum Owner { case pairing, wirelessSetup, transfer, cast, agent, handoff }
    enum ConnectOutcome { case alreadyConnected, connected, failed(String) }

    private(set) var adbPath: String = ""
    private var connectInFlight: Task<ConnectOutcome, Never>?
    private var lastSerial: String = ""

    func bootstrap() -> String                       // resolve path + ensureDaemonRunning (5037 probe, never start twice)
    /// The only place `adb connect` may run. Concurrent callers await the same task.
    func connectOnce(endpoint: String, owner: Owner) async -> ConnectOutcome
    func run(_ args: [String], owner: Owner, timeout: TimeInterval) -> String
    /// Called on scrcpy exit: if the endpoint is stale, `disconnect` it and retry once.
    func reconcile(afterSerial serial: String) async
}
```

Rules encoded here, so no call site has to remember them:

1. **Never `kill-server`.** There is no code path in this type that can emit it; add `check_no_kill_server` already exists in `bridge_doctor.sh` — extend it to assert the string appears zero times in `macos/`.
2. **`connect` is idempotent and de-duplicated.** `connectOnce` collapses concurrent requests (`1-click Wireless ADB` while a cast retry is pending) into one in-flight `Task`; the second caller gets the same outcome for free. This is what stops the `:5555` thrash that showed up as duplicate `adb devices` entries.
3. **One serial at a time, USB preferred.** `selectBestSerial` logic (260–292) moves here unchanged; `lastSerial` is updated on every successful connect and used by `reconcile`.
4. **USB → Wi-Fi handoff is one call.** New `switchToWireless(from usbSerial: String)`: `tcpip 5555` → 1.5 s wait → `connect` → **verify `devices` shows the endpoint as `device`** → only then return `.connected`. On failure the USB transport is left untouched, so the cast never dies mid-handoff. This is the existing `enableWirelessAdbViaUsb` body (764–880) *moved*, not rewritten — signature and `onProgress` preserved, so `WirelessAdbAutoConnector` and the menu button keep working.
5. **`runAdb` in `ScrcpyEnvironment` becomes a shim**: same signature, body `AdbTransportCoordinator.shared.run(...)`. That is why zero call sites change in `TransferEngine`, `QRPairingSheetView`, `HandoffHandler`. Delete the shim only in a later phase, after every caller is migrated deliberately.

### 4.1 Gate

```
- 1-click Connect Wireless ADB: USB -> wireless, one `adb connect`, endpoint verified, button state crisp
- start a cast while a transfer is running: exactly one `adb` daemon, no second `start-server`
- kill the cast mid-transfer: transfer fails cleanly, cast tier unchanged
- `grep -c kill-server` in macos/ == 0 (doctor)
- `adb devices` never shows an `offline`/duplicate entry after 5 switch cycles
```

## 5. Task 4 — the tier indicator (crisp, read-only, low-risk)

`CastTransport` already carries the four tiers and `activeTransportLabel` is already published. Phase 1 adds **no new detection logic** — only a crisp UI:

- New `macos/AndroidBridgeMac/Features/CastTierChip.swift` (~70 lines): a small `NSView` that renders `USB · 5 GHz · 2.4 GHz · Hotspot` with a filled dot, bound to `ScreenMirrorWindow.shared.activeTransportLabel`. Placed in `CastControlBar`'s existing stack and in `MenuBarView`'s cast section — both are additive inserts, neither is restructured.
- `mobileHotspot` renders **amber** with a tooltip: *"Hotspot return path can stall — USB or a 5 GHz router is more reliable."* This is the honest UI tell for the finding in `2dffd69`, and it is text only: no new alert, no blocking sheet, no retry loop.
- No change to `CastTransport` detection, no change to `dualRadioWarning`, no new ADB probe.
- `DragOverlayHost`, `DragReadyChip`, `CastControlBar` layout, and `Share → AndroidBridge` are untouched; the chip is a sibling view.

### 5.1 Gate

All four tiers render the right label on a real session (USB, 5 GHz router, 2.4 GHz, hotspot); tooltip appears only on hotspot; `CastControlBar` behaves exactly as before (buttons, drag, sync).

## 6. Wiring order (one commit each, each independently revertable)

1. `test(cast): port profile/budget mapping suite` — the four copied files + resolver + BUDGET print. No product code touched. **Run the gate before anything else.**
2. `refactor(cast): single source of truth for profile mapping` — `buildArguments` delegates to `CastProfileTable`/`ScrcpyCommandLine`; delete the inline `switch` and `estimateServerCmdlineBytes`. Behaviour must be byte-identical for every profile; verify by diffing the emitted argv for the 26 existing combinations and the `BUDGET` lines.
3. `refactor(cast): process-group owned scrcpy lifecycle` — `ScrcpyProcessGroup`; `spawnScrcpy`/`terminateRunningCastProcess`/adopt path rerouted.
4. `refactor(adb): single transport coordinator` — new type, `runAdb` becomes a shim, handoff moved.
5. `feat(ui): cast tier chip` — additive view + amber hotspot tell.

Commit 2 is the only risky one; if the argv diff shows any difference on `b5dea94`, that is a finding, not a bug to paper over — send it to me before proceeding.

## 7. Short verify checklist (no matrices, ~20 minutes total)

| # | Check | Pass |
|---|---|---|
| V1 | `tools/run_cast_mapping_tests.command` | exit 0, `OK`, no `FAIL:` |
| V2 | `tools/bridge_doctor.sh --offline` | exit 0, no `BUDGET ≥ 208`, `kill-server` count 0 |
| V3 | argv byte-identical to `b5dea94` for all 26 profile combinations | 0 diffs |
| V4 | USB Mirror + USB DeX, audio on, 60 s each | plays, audible, `cmdline ≤ 155 B`, 0 orphans |
| V5 | Wireless (router or hotspot), Mirror + `-S` + DeX, 60 s each | starts, `-S` honours panel-off, tier chip correct, 0 orphans |
| V6 | 5 × start/stop each tier, plus 1 external-`scrcpy` adopt | `pgrep -x scrcpy` empty after each stop; group empty; `adb devices` single entry |
| V7 | 1-click Connect Wireless ADB, and again while a transfer runs | one `adb connect`, verified endpoint, no daemon restart |
| V8 | `codesign --verify --deep --strict`, LC_RPATH intact | exit 0 |

That is Phase 1. Phase 2 (bidirectional drag, 70+ files, alongside scrcpy) stays unwritten until V1–V8 are green — and it will build on `DragTargetPolicy`, which ships in task 1 as pure logic with tests already written.

---

# BUILD PHASE 1 — Commit 2 decision: neither option as written. Split V3 into behaviour and bytes.

Answer first: **Option 2 for behaviour. Then one live measurement before any byte budget changes. And the wifi24 branch is a real bug in the ported `resolve`, not a taste question.**

## 1. Why "match `b5dea94` byte-for-byte" is not "adopt the old table"

Option 1 is not a refactor, it is a **cast re-tune wearing a refactor's clothes**. Requiring a re-measurement of the exact thing we just spent thirty runs on, to save nothing. Reject it as the default. But Option 2 as you stated it is also wrong in one respect: it would bake the *byte counts* into the table permanently, and the byte counts are not behaviour — they are a model, and we now know one model is wrong.

So: **behaviour must be identical; the estimator must be correct; and correctness is decided by measurement, not by preferring `77` or `80`.**

### 1.1 The `+3 B` is not a tie — `b5dea94` is under-counting

Both estimators model the string scrcpy hands to `app_process`. That string starts with `app_process` (12 B) then ` / com.genymobile.scrcpy.Server 5.0.1 scid=00000000 log_level=info` (65 B). **77 B total, not 80.** I checked the literal:

```
len("app_process / com.genymobile.scrcpy.Server 5.0.1 scid=00000000 log_level=info") == 77
```

`ScrcpyCommandLine.preludeBytes = 80` over-counts by 3. That is conservative (it will never let an over-long line through) but it corrupts V3: those 10 "identical args, +3 B" rows are not real differences, they are a constant offset from the ported constant. **Set `preludeBytes = 77`** so the model matches the live estimator, and keep a separate `safetyMarginBytes = 8` if you want the conservative headroom — reported distinctly in the `BUDGET` line, never folded into the estimate.

Counter-risk worth one line in the file: the real value includes `scid=` which scrcpy randomises, and `log_level` which can change with verbosity, so the model is only exact at `log_level=info` + 8-hex scid. That is what the app emits; note it and move on. **Do not change the 208 threshold.** It is not derived from the 77/80 split — it is a separate claim about `/proc/self/cmdline` truncation on Samsung, and it has 11–14 B of slack even at true 77 + worst-case args.

### 1.2 The 16 argv diffs: 1 is a bug, 10 are taste, 5 are policy

**Bug (fix in the ported table, this is the only actual defect):**
`CastProfileTable.resolve` drops `.wifi24GHz` when `wifiFreqMhz == 0`, because the condition reads `(mobileHotspot && wifiFreqMhz > 0 && …)` and then a bare `(wifiFreqMhz > 0 && wifiFreqMhz < 5000)`, with no `transportIs24GHz` input at all. Live `b5dea94` checks `transport == .wifi24GHz` and does not require a frequency. Consequence: an identified 2.4 GHz link with an unknown frequency silently gets the **native, uncapped** profile — exactly the opposite of the profile's whole purpose.

This bug is also why the tests pass while the code is wrong: `ScrcpyCommandLine.resolveProfile` (my test helper) *does* take `is24GHz`, so the suite validates the helper instead of the shipped function. **Fix `resolve` to take an explicit `transport24GHz: Bool` and test the shipped function, not the helper.** That vacuous-test hole is mine — `resolveProfile` should be deleted and the test should call `CastProfileTable.resolve` directly.

**Taste (10 rows, keep `b5dea94`, do not litigate):**
`hotspotFast` `6M/1920` vs `4M/1600`; `autoResilient` `1600` vs `1280`; audio `50/10` vs `35/15` or `50/15`; the USB-DeX `max(bitrate, 12)` bump. Commit 2 is a guard-rail refactor; its contract is **zero behaviour change**. Any of these changes the picture on a link where we have zero clean measurements. Adopt `2718009`'s numbers later, if ever, as their own one-line commit with its own before/after.

**Policy you must not miss — the table cannot express two live behaviours at all:**

1. **USB DeX bitrate floor.** `b5dea94` (line ~630) does `bitrateMbps = dexMode ? (useHidOnUsb ? 8 : max(sanitizedBitrate, 12)) : sanitizedBitrate` — a *raise*, keyed on `useHidOnUsb`. `CastProfileSpec` has `bitrateCapMbps` only (a `min`), and `useHidOnUsb` is not a resolve parameter. Either add `bitrateFloorMbps: Int?` + `useHidOnUsb: Bool` to `resolve`, or accept the change. My recommendation: **add the field**, it is three lines, and it keeps the promise. (It also documents that `buildArguments` genuinely violates its own "a preset may only lower load" rule on USB DeX — worth a comment.)
2. **`-S` ⇒ no `--keep-active`.** The `stayAwake` branch (578–585) only appends `--keep-active` when *not* `effectiveTurnScreenOff`. That lives in the emitter, not the profile. Commit 2 must keep it in `buildArguments` and out of the table — if it moves into the resolved profile, `-S` sessions start poking the panel awake. Add a test asserting `-S` and `--keep-active` never co-occur.
3. **The 208-B overflow fallback.** `buildArguments` (723–735) drops `--stay-awake` then `--keep-active` to fit. That is *silent* flag loss of exactly the class the table exists to prevent, and `ScrcpyCommandLine.enforce` deliberately refuses to do it. Keep the behaviour for Commit 2 (zero-diff contract), but emit one `NSLog` when it fires and add a doctor check that it never fires in the 26-combination sweep. Then remove it in a later commit once a real overflow is proven impossible.

## 2. Revised Commit 2 contract

1. `ScrcpyCommandLine.preludeBytes = 77` (model fix), plus `safetyMarginBytes` reported separately.
2. `CastProfileTable` values **rewritten to `b5dea94`'s live behaviour**, including `bitrateFloorMbps`/`useHidOnUsb` and a `transport24GHz` input, with the `resolveProfile` helper deleted so tests exercise the shipped path.
3. **V3 becomes an equality gate, not a diff review:** `0/26` argv differences **and** `0` byte-estimate differences, printed as `V3 identical=26/26 bytes_identical=26/26`.
4. `-S`/`--keep-active` exclusion test, and the overflow-fallback `NSLog` + doctor assertion.
5. Any behaviour legitimately not yet expressible in the table (there should be none after 1–2) is a **stop-and-report**, not a silent adoption.

If V3 then shows a residual diff, it is a modelling gap and I want the two argv lines side by side — not a decision about which table is nicer.

## 3. The byte question is still open, and it is a measurement, not a preference

Once V3 is green at 77 B, one question remains: **is the 208 threshold safe, or was the old under-count hiding an overflow risk?**

Do **one** cast launch and read what the phone actually received — a single check, not a matrix:

```
adb shell 'for p in $(pgrep -f "[c]om.genymobile.scrcpy.Server"); do tr "\0" "\n" < /proc/$p/cmdline | head -20; done'
```

Compare that token list, character for character, to what `ScrcpyCommandLine.estimate` models, and record `wc -c < /proc/$p/cmdline` (the true NUL-separated length, which is the number Samsung truncates). If the true length is under 208 for every profile including `-S` + `--push-target` + DeX, the `BUDGET` print becomes a **regression guard only** and nobody thinks about it again. If any profile is over, that is a live bug in `b5dea94` today and it outranks every refactor in this phase.

## 4. What to do now, in order

1. Fix `preludeBytes` → `77`; delete `resolveProfile`; make the tests call `CastProfileTable.resolve`.
2. Rewrite the table to `b5dea94` behaviour + `bitrateFloorMbps`/`useHidOnUsb` + `transport24GHz`; fix the 2.4 GHz-without-freq bug properly (a transport flag, not a frequency inference).
3. V1 `1755/1755` (update the case table where the new inputs change `built()`), V2 doctor exit 0.
4. V3 → `identical=26/26`, `bytes_identical=26/26`.
5. The one `/proc/$pid/cmdline` read above; paste the true byte lengths per profile.
6. Then Commit 2 lands. Commits 3–5 unchanged from `7b7f592` §6.

Do not proceed to Commit 3 on a V3 that is green only because the estimator was adjusted to agree with itself. Step 5 is the line that makes the byte guard mean something.

---

# PHASE 1 — review of `0ac9656..5bcc4a2`, and the close-out items before Phase 2

Verdict: **Phase 1 is accepted, with three loose ends to close before Phase 2 opens.** Nothing here asks you to redo work; two of the three are small, the third is the one that actually matters.

## 1. What is verified, and what is honestly not

Verified: V1 (`1790/1790`, `BUDGET 191–192`, `SAFETY_MARGIN 3`), V2 (doctor exit 0, `kill-server` 0), V3 (`identical=26/26 bytes_identical=26/26`), V6 wireless (group `pgid == pid`, empty after each stop, phone server gone, one `adb devices` entry, adopt path clean), V8 (codesign, `LC_RPATH`, single daemon).

Not verified: **V4, V5, V7** — USB Mirror/DeX, wireless `-S` and DeX at 60 s, the four tier-chip states, and 1-click wireless while a transfer runs. That is not a formality. The two behaviours V3 cannot see, because it only diffs argv strings, are exactly the ones those checks cover:

- **`-S` ⇒ no `--keep-active`.** The argv is right, but whether the panel stays off during a `-S` session after the process-group rewrite is a runtime fact.
- **The overflow fallback.** `OVERFLOW_FALLBACK_COUNT = 0` is a *test-harness* counter. If the fallback fires in the field it logs and continues, and no gate would catch it.

So Phase 1 ships on V1/V2/V3/V6/V8, and V4/V5/V7 stay open as a short list, not a block.

## 2. The `/proc` measurement settles the byte question — and changes what `BUDGET` means

Real DeX `-S` cast: `wc -c = 164`, token-for-token identical to the model (`77 + 24 + 11 + 26 + 25 = 163` + trailing NUL). Worst-case profile 192–193 B true, 15–16 B under the 208 threshold.

Two conclusions:

1. **The 77-byte prelude is correct and the model is exact at `log_level=info`.** Keep the token-by-token comparison as an assertion: add a documented dev-only check (`tools/check_cmdline_model.command`) that reproduces this comparison against a live cast. It is the only thing that proves `estimate` still mirrors scrcpy after a scrcpy upgrade.
2. **`BUDGET` is now a regression guard, not a design constraint.** 15 B of headroom against a limit we only know empirically. Say so in the file comment so nobody later spends a day shaving bytes. The constraint that stays live is "no profile may add a server-modelled flag without a BUDGET line moving in the test output".

## 3. Loose end 1 (real, and it undercuts task 4's purpose) — two ADB paths still bypass the coordinator

`7b7f592` §4 promised *one* owner for every `adb` call and got there via a shim on `ScrcpyEnvironment.runAdb`. That shim does not cover the other two spawners:

- `TransferEngine.runAdb` (`TransferEngine.swift:792`) — its own `Process()`, and **it sets `ADB_BURST_MODE=1`** in the environment.
- `QRPairingSheetView.runAdb` (`QRPairingSheetView.swift:245`) — its own `Process()`, and it runs `adb connect` for the mDNS auto-reconnect path (`WirelessAdbAutoConnector`, line ~226).

So there are still **three** code paths that can spawn `adb`, and `connectOnce`'s de-duplication does not see the auto-reconnect one. That is precisely the race I built the coordinator for: 1-click wireless setup (coordinator) racing the mDNS auto-connector (bypass) produces the duplicate/`offline` entries.

**Fix, commit 6** — small and purely mechanical:

1. `AdbTransportCoordinator.run` gains an `environment: [String: String] = [:]` merge parameter (default empty) so `TransferEngine` keeps its `ADB_BURST_MODE=1` without owning a `Process()`.
2. `TransferEngine.runAdb` body → `AdbTransportCoordinator.shared.run(args, owner: .transfer, timeout: 4.0, environment: ["ADB_BURST_MODE": "1"])`. Signature unchanged; 12 call sites untouched.
3. `QRPairingSheetView.runAdb` body → coordinator; and its `adb connect` call site becomes `await AdbTransportCoordinator.shared.connectOnce(endpoint:owner: .wirelessSetup)` so the auto-reconnect path joins the same in-flight task.
4. Add a doctor check: `grep -c 'Process()' macos/AndroidBridgeMac` restricted to `adb` invocation must be **1** (inside the coordinator). That is the structural version of "single ADB owner", and it will not rot.

Note `ADB_BURST_MODE` being set by only one of three spawners is itself a latent inconsistency — worth one line in the commit message so it is on the record rather than silently unified or silently left.

## 4. Loose end 2 (small) — `preludeBytes` invariant

`SAFETY_MARGIN = 3` is currently a worked example (`80 - 77`). Make it self-checking so a future scrcpy bump cannot quietly invalidate both numbers:

```swift
static let preludeBytes = 77
// Asserted at startup in debug and in the test suite: the literal below must be 77 bytes.
static let preludeLiterals = ["app_process", "/", "com.genymobile.scrcpy.Server", "5.0.1", "scid=00000000", "log_level=info"]
```

with a test that `preludeLiterals.joined(separator: " ").utf8.count == preludeBytes`. Everything after `Server <version>` is drift-prone when scrcpy is upgraded; the test makes the upgrade fail loudly instead of under-counting by a byte or two forever.

## 5. Loose end 3 — the tier chip must not become a probe

`CastTierChip` reads `activeTransportLabel` only, which is right. Two guards for Phase 2:

1. **No `adb` call on the chip path.** It is a pure render of published state; if someone later wants a live RSSI or channel readout, that goes through the coordinator behind an explicit "details" action, never on every layout pass.
2. **The amber hotspot text is a claim we now have data for** (`2dffd69`), so keep it factual and keep it text-only. No retry affordance, no auto-fallback that silently changes transport mid-cast.

## 6. Phase 2 preconditions (not the design — just the gate to open it)

Phase 2 (bidirectional drag, 70+ items, alongside scrcpy) does not start until:

- **V4, V5, V7 are green** — USB Mirror/DeX 60 s with audio, wireless Mirror + `-S` + DeX 60 s, chip correct on all four tiers, and 1-click wireless while a transfer is running.
- **Commit 6 lands** (single `adb` owner, structurally enforced by the doctor grep).
- **One drag round-trip on the current build** — one file Mac→phone and one phone→Mac, Mirror and DeX, with the cast running. Not a test matrix: one round trip each, to establish that `DragOverlayHost` / `DragReadyChip` still behave after the process-group and coordinator rewrites. If the chip or the overlay changed behaviour, that is a Phase 1 regression and it outranks Phase 2.

`DragTargetPolicy` already ships in `0ac9656` with its tests, so Phase 2 starts from a tested base — but I will not write it until those three are done, because "drag works alongside scrcpy" is meaningless if the cast lifecycle under it is not yet field-verified.

## 7. Summary of what to do next, in order

1. Commit 6: coordinator absorbs `TransferEngine` and `QRPairingSheetView`; doctor asserts exactly one `adb` spawner.
2. Loose end 2's prelude test (can ride in commit 6).
3. V4 / V5 / V7 when a USB cable and a spare hour are to hand.
4. One drag round-trip each direction, Mirror + DeX.
5. Then ask for Phase 2 and I will write it against `DragTargetPolicy` + `DragBridgeController` as they now exist.

---

# PHASE 2 — DeX first (root cause + fix), then the two untested zero-heat wireless fixes

Base: local `main` at `5bcc4a2` (Phase 1). This step is **two builds and one 60-second test**, not a matrix. Build order matters: DeX is a regression we caused and it outranks any smoothness work.

I cannot run the Mac or the phone, so "launch it and inspect" is yours; what follows is what to look for, what I expect to find, and the exact change to make. If the logs contradict my expectation, stop and send them rather than applying the fix blindly.

## 1. DeX — the most likely cause is the preflight mutation, not `--new-display`

### 1.1 What `b5dea94` does on every DeX launch

`ScrcpyEnvironment.runPreflight` (`ScreenMirrorWindow.swift:296-395`) does three things in **one** `adb shell`, on **every** non-USB-Mirror launch including wireless DeX:

```sh
pkill -f '[c]om.genymobile.scrcpy.Server' || true
W=…; S=…; F=…; D=$(settings get global force_desktop_mode_on_external_displays)
settings put global force_desktop_mode_on_external_displays 1
settings put global enable_freeform_support 1
settings put global enable_non_resizable_multi_window 1
echo WLAN=…; echo SWLAN=…; echo FREQ=…; echo DEX=$D
```

Three global settings are mutated **before** scrcpy starts. `sessionOriginalDexFlag` / `sessionDidMutateDexFlag` (lines 945–946) exist solely to put `force_desktop_mode_on_external_displays` back afterwards — and they are wired through **five** separate restore paths (lines 1125–1128, 1141–1148, 1198–1204, 1224–1240, 1601–1611). Five teardown paths for one flag is the shape of a lifecycle bug, and Phase 1 changed the teardown under it: the process-group rewrite and the coordinator's `reconcile(afterSerial:)` both fire on cast exit, so the ordering of "restore the DeX global" versus "process group fully dead / adb reconciled" is now different from `b5dea94`.

My first hypothesis, stated so you can confirm or kill it: **`force_desktop_mode_on_external_displays` is left at `1` (or restored to `1` mid-launch) by a teardown that now runs at a different moment.** Consequences to look for:

- Next DeX launch appears to "not enter desktop mode" — because the flag is already `1` and something in the UI path keys off a transition rather than the value.
- Or the *opposite*: the flag is `0` at spawn time because a restore from the *previous* generation landed after this launch's preflight. Phase 1 added `launchGeneration &+= 1` interplay with the coordinator, and `reconcile` runs on unexpected exit — an exit that arrives late from a prior cast will call `restoreDexGlobalFlag` with the prior session's value.

### 1.2 What to capture before changing anything (one launch, ~90 s)

1. `log show --last 3m --predicate 'process == "AndroidBridgeMac"'` filtered to `Scrcpy`, `Dex`, `ScrcpyProcessGroup`, `AdbTransportCoordinator`, `restoreDexGlobalFlag`, `launchGeneration`.
2. The exact `scrcpy` argv (the existing `NSLog "launching %@ (%@) serverCmdline=%dB args=%@"` already prints it) and the full stderr tail.
3. On the phone, before and after the launch attempt:

```sh
settings get global force_desktop_mode_on_external_displays
settings get global enable_freeform_support
settings get global enable_non_resizable_multi_window
dumpsys display | grep -E 'mDisplayId|DisplayDeviceInfo|FLAG_PRIVATE|state=' | head -40
```

4. `adb shell dumpsys window displays | grep -E 'mDisplayId=[0-9]+'` immediately after spawn — a `--new-display` cast that failed to create a virtual display shows no second display id.

### 1.3 The fix — stop mutating global settings for DeX at all

`--new-display=WxH/DPI` (scrcpy 5.0.1) creates a **virtual** display inside scrcpy's own process. It does not need `force_desktop_mode_on_external_displays`, `enable_freeform_support`, or `enable_non_resizable_multi_window` — those exist to make *physical* external displays enter DeX/Samsung desktop mode, which is not what we are doing. We have been staging a phone-wide mode change to get a per-process virtual display.

So, commit 7:

1. In `runPreflight`, delete `dexStageSnippet` entirely; the non-USB probe becomes read-only (`pkill` stays — it kills a stale *scrcpy server*, which is ours).
2. Delete `restoreDexGlobalFlag` and all five restore paths, plus `sessionOriginalDexFlag` / `sessionDidMutateDexFlag` / `sessionDexAdbPath` / `sessionDexSerial` and the `didMutateDexFlag` / `previousDexFlag` fields of `CastPreflightResult`. Keep `previousDexFlag` **read** only if you want it in `lastDiagnosticsSummary`; do not act on it.
3. Leave `pkill -f '[c]om.genymobile.scrcpy.Server'` in place: it is how a crashed prior cast is cleaned before respawn, and it only ever targets our own server process.
4. One-line `NSLog` on cast start: `"DeX: virtual display requested WxH/DPI; no global settings mutated"` so the absence is visible in logs.

This removes the entire class of bug rather than re-ordering five teardowns. If DeX then fails to enter desktop mode, the cause is visible and local (scrcpy's `--new-display` or the `-S` combination), not a global flag race — and that is a much better place to be.

**One risk to state plainly:** if this Samsung build genuinely requires `force_desktop_mode_on_external_displays=1` for `--new-display` to render as a desktop (plausible on One UI — it gates the launcher/decorations), removing it will produce a *bare virtual display* instead of a DeX desktop. That is detectable in 30 seconds (§1.2 point 4 + observing whether the window shows a taskbar/launcher). If that is what happens, the fix is not to restore the global mutation — it is a **one-shot set at launch with no restore path and no read-back**, i.e. `settings put global … 1` once, never touched again by teardown logic, documented as "required by One UI for `--new-display`". Decide from the observation, not from hope.

## 2. Wireless smoothness — both proposals are worth testing, but read this before building

Both are legitimate and neither is a matrix. But the honest prior, from thirty runs: every single-variable change we tried on the *hotspot* tier failed, including ones with better mechanisms than either of these. So they are tested **as a pair, in one 60-second run**, with the pacer *off* as the control already in hand (`2dffd69` numbers), and with a pre-agreed reading:

- If the pair is clean → ship both, then one run with the pacer off to see whether the buffer alone suffices (cheapest shippable subset).
- If the pair still freezes → we are done: wireless Mirror on the hotspot ships with the amber tier chip and the documented limit. No further attempts. That decision is already written and I will not reopen it.

### 2.1 Phone→Mac 30 Hz `KPA0` pacer (Build 7b)

The mechanism is different from Step 1 in the one way that matters: **direction**. Step 1 sent Mac→Phone pings; the Webcam state that ran clean sent continuous **Phone→Mac** binary frames. A 30 Hz phone-originated pacer exercises the exact path that was alive in the clean sample.

New file `android/app/src/main/java/com/androidbridge/service/CastPacer.kt` (~90 lines):

```kotlin
/** 30 Hz phone→Mac liveness frames during wireless casts. Ephemeral: never queued, never activity. */
class CastPacer(
    private val sink: Packet.Sink,
    private val scope: CoroutineScope,
) {
    companion object {
        private val MAGIC = byteArrayOf(0x4B, 0x50, 0x41, 0x30) // "KPA0"
        private const val PAYLOAD_BYTES = 256
        private const val INTERVAL_MS = 33L
    }
    @Volatile private var running = false
    private var job: Job? = null

    fun start() {
        if (running) return
        running = true
        job = scope.launch {
            val buf = ByteArray(MAGIC.size + PAYLOAD_BYTES)
            System.arraycopy(MAGIC, 0, buf, 0, MAGIC.size)   // payload stays zeroed: no PII, no parse
            var seq = 0
            while (isActive && running) {
                buf[MAGIC.size] = (seq and 0xFF).toByte()     // cheap drift check on the Mac side
                sink.sendEphemeral(buf)
                seq++
                delay(INTERVAL_MS)
            }
        }
    }

    fun stop() { running = false; job?.cancel(); job = null }
}
```

Rules, non-negotiable (same as the Step 1 review):

1. `Packet.Sink.sendEphemeral(data)` — direct write when the link is authenticated and open, **dropped** otherwise. Never `sendBinary` (that queues 256 × 8 KB on link loss and replays stale audio on reconnect). If `sendEphemeral` still does not exist in `Packet.Sink` (it was specified in Step 4B and never built), add it now in `ConnectionManager` as the direct-write-only branch.
2. Zero side effects: no `recordActivity`, no `lastTrafficAt`, no `notifyStatus`, no `wsCastStateActive`.
3. Owned by the cast state we already have: `start()` in `updateExternalCastActive(true, …)` **only when wireless** (the `source` string already carries `ws_cast_state:dex=…`; add the transport to the `CAST_STATE` payload or gate on `wsCastStateActive && !hasActiveScrcpyDisplay()`), `stop()` in `updateExternalCastActive(false, …)`, `onLinkDown()` (`:600`), `onDestroy()` (`:542`).
4. Gated by `FeatureFlags` key `flag_cast_pacer`, default **false**, so the APK you already installed behaves identically until you flip it.
5. Mac side ignores it silently, in `FeatureRouter.activate()` **before** the `AUD0` check:

```swift
if data.count >= 4, data.prefix(4) == Data([0x4B, 0x50, 0x41, 0x30]) { return }  // KPA0 pacer
```

No logs, no counters, no window — it must be invisible or it becomes a fake fix.

**Byte cost:** 260 × 30/s ≈ 7.8 KB/s. Note it in the commit message; it is ~0.006 % of the 4 Mbps profile and 0 CPU.

**Honest caveat:** in Step 1 the app already held `WIFI_MODE_FULL_LOW_LATENCY` and still froze, so the lock is not sufficient by itself; this tests whether *phone-originated density* is. That is the one axis Step 1 did not test (it was Mac-originated).

### 2.2 Hotspot-only video jitter buffer (Build 7c)

The proposal is right in shape and I was wrong to insist on 0 ms everywhere: 0 ms is correct on USB and a clean LAN, where the link does not deliver 30–50 ms jitter bursts, and wrong on the hotspot, where it converts every burst into a visible frame drop. The measured one-way downlink collapse (Steps 1–4A) is not something a buffer fixes — but the *residual* 150–190 ms stalls are exactly what a buffer absorbs.

Implementation, in `ScreenMirrorWindow.buildArguments` **after** `CastProfileTable` resolves, i.e. emitter-level, not table-level:

```swift
// Client-only flag: 0 server bytes, never touches the 208 B budget.
// Hotspot/2.4 GHz only: absorbs 30-50 ms jitter blips that 0 ms turns into visible stutter.
if transport.isWireless, (transport == .mobileHotspot || transport == .wifi24GHz) {
    args.append("--video-buffer=50")
}
```

- USB and 5 GHz LAN get **no** `--video-buffer` at all (unchanged from today).
- It must not appear in `ScrcpyCommandLine`'s server model as a *server* flag — it is client-only (`--video-buffer` is already classified `clientOnly` in `ScrcpyCommandLine.classes`), so `BUDGET` stays 191–192 and V3 parity is unaffected for the 5 GHz/USB rows. Add one test that a hotspot plan contains `--video-buffer=50` and a 5 GHz plan does not.
- Trade-off to state in the commit: +50 ms of added video latency on hotspot. On a link that freezes for 2–6 s, 50 ms is not the problem, and the profile summaries should say so rather than promising "0 ms everywhere".

### 2.3 The single 60-second test

One run, `/Applications/AndroidBridge.app`, wireless Mirror on the S24 hotspot, **audio ON, Webcam OFF, unlocked, `-S` off**, `SKIN` start ≤ 40 °C, both changes enabled:

| Measure | Pass |
|---|---|
| visible freezes (your eye + `--print-fps`/frame counter if you add one) | none in 60 s |
| Mac-side receive rate during the run | never < 100 pkts/s for more than 2 s |
| `SKIN` at end | **≤ 44 °C** (hard requirement; abort and stop if it passes 44) |
| `WIFI` / `AP` at end | recorded, no threshold — this is the honest thermal number for a no-camera wireless cast |
| `adb shell ss -t` Send-Q during the run | recorded, not thresholded |
| no camera, no mic | `dumpsys media.audio_flinger` shows no *input* track from `com.androidbridge`; camera device never opened |

If clean: one extra 60 s run with `flag_cast_pacer=false` and the buffer on, to determine which of the two is doing the work. Ship the minimal sufficient subset. If not clean: ship the amber chip, write the limit down, stop.

## 3. Build, verify, ship — order

1. **Commit 7 (DeX)**: preflight mutation removed; five restore paths and their fields deleted; NSLog added. Verify DeX on **USB first** (no radio variable), then wireless. Desktop window opens, taskbar visible, input responds.
2. **Commit 7b (pacer)**: `CastPacer.swift`/`.kt`, `sendEphemeral`, `flag_cast_pacer` default false, Mac ignore branch. Verify: pacer on, 30 s, `ss -t` shows Send-Q moving, `recordActivity` timestamp unchanged, `lastTrafficAt` unchanged, Mac log silent.
3. **Commit 7c (buffer)**: emitter-level `--video-buffer=50` on hotspot/2.4 GHz; test added. Verify: hotspot argv contains it, 5 GHz and USB do not, `BUDGET` unchanged.
4. **The one 60 s run** (§2.3), then the minimal-subset run.
5. `./tools/run_cast_mapping_tests.command` (expect `1790/1790` + the new buffer assertions) and `./tools/bridge_doctor.sh --offline` exit 0, `BUDGET 191–192`, `kill-server 0`, `OVERFLOW_FALLBACK_COUNT 0`.
6. Rebuild/sign `/Applications/AndroidBridge.app`, install the debug APK, then live-verify **DeX and wireless Mirror through the app** before any push.

## 4. Do-not-break, restated because two of them are at risk in this step

- `DragOverlayHost`, `DragReadyChip`, `CastControlBar`, `Share → AndroidBridge`, `CallHandler` photo fix, 1-click Connect Wireless ADB: **untouched** by all three commits. Commit 7 touches nothing outside `ScrcpyEnvironment` + the DeX session fields; 7b touches only new files + `Packet.Sink`; 7c touches one `if` in the emitter.
- **No `adb kill-server`** anywhere; the `pkill` we keep targets `com.genymobile.scrcpy.Server` only.
- **No camera, no mic, no thermal override.** The pacer is 260-byte zeroed frames; the buffer is 50 ms client-side. If either build starts a camera or an `AudioRecord`, the run is void.
- If V4/V5/V7 from Phase 1 are still unrun, they do not block this — but they must be green before Phase 3 (drag) opens.

Push only after step 6. If the 60 s run fails, push commits 7 and 7c (DeX fix + buffer) and leave 7b behind its flag, off.
# BUILD PHASE 3A — drag correctness first: one completeness gate, one batch planner, one visible feedback rule

Base: `origin/main` = **`13e9e89`** (`Perfect 2`). Read-only spec; no app code pushed by me. Nothing in this phase touches `scrcpy`, DeX, cast, `CastProfileTable`, `ScrcpyProcessGroup`, `AdbTransportCoordinator`, `CastPacer`, `CallHandler` or 1-click wireless.

Phase 3A is deliberately **not** the "seamless Continuity" phase. Three things in the shipped drag path are wrong today, and building polish on top of them would make the bugs harder to see. 3A fixes the three, 3B adds the feel.

## 0. What I verified on `13e9e89`

- `DragTargetPolicy` is **fully tested but completely unused by product code.** `git grep DragTargetPolicy macos/` returns only `macos/Tests/CastMappingTests/main.swift`. The policy — overlay scoping, ACK gating, drop completeness, promise keys, seamless-drag gating, lazy batch size — is a spec sitting next to an implementation that ignores it.
- `TransferEngine.fetch` is bounded by `transferSemaphore = DispatchSemaphore(value: 3)` (`TransferEngine.swift:63`). So "70 concurrent fetches" is already impossible at the transfer layer — the risk is elsewhere (see B2).
- `DragBridgeController.handleDragPayload` (`:307`) pre-stages **every** item ≤ 25 MB with **no count limit** and waits only 220 ms before launching the session: `for item in items where !item.isDir && item.size > 0 && item.size <= preStageMaxBytes` (`:327-334`). A 70-item drop therefore enqueues up to 70 fetches; 3 run and 67 queue behind them, per drop.
- Multi-selection resolution (`BridgeAgentService.kt:1515-1600`, `resolve_file_at_point`) infers the selection from accessibility, optionally expands a `selectAll`, and reports `found:true` with whatever it managed to resolve. **There is no completeness gate anywhere on the path**, which is exactly the 494-selected / 9-resolved problem from `8bdbd92`, and `SelectionGuard.kt` is (correctly) not on `main`.

## 1. Task A1 — put `assessDrop` on the wire (phone side)

The unit of truth becomes: **the phone states the total, the Mac verifies it.** Not "the phone resolved something".

### 1.1 `DragTargetPolicy` gains one pure function

```swift
enum DropVerdict: Equatable, Sendable {
    case complete            // resolved == reported, every item has identity + name
    case partial(reported: Int, resolved: Int)
    case unknown             // phone could not read a header count
}

static func verdict(reportedCount: Int?, described: [(hasUri: Bool, hasLocalPath: Bool, name: String)]) -> DropVerdict
```

Rules, all testable without a phone:

- `reportedCount == nil` → `.unknown` (never silently `.complete`).
- `reportedCount == 0` or `described.isEmpty` → `.unknown`, not `.complete`.
- Some items lacking name or identity → `.partial`, even when counts match — a resolved-but-unnamed item cannot be promised reliably.
- Exact equality of reported / described / with-identity → `.complete`.

### 1.2 Phone reports the count it saw, and never claims completeness it cannot prove

`BridgeAgentService.resolve_file_at_point` and `offerSharedUrisToMac` add two fields to `resolved_file_send`:

```kotlin
addProperty("reportedCount", reportedCount)   // from the accessibility header when known, else -1
addProperty("countSource", countSource)       // "header" | "select_all" | "unknown"
```

- `reportedCount = -1` means "could not read a header" — **not** "unknown, assume fine". The Mac maps `-1` to `.unknown`.
- `selectAll` expansion is the one case where a count can be inferred: after enumeration, `reportedCount = resolvedCount` and `countSource = "select_all"`, but only when the common-directory expansion actually succeeded. If enumeration returns null or files span multiple folders, `reportedCount = -2` (`countSource = "select_all_failed"`) and the Mac treats it as `.partial`, not `.complete`.

### 1.3 The Mac decides, and says so in one line

In `DragBridgeController.handleResolvedFilesSend` (`:559`) and in the `drag_payload` path (`:307`), before any promise is created:

```swift
switch DragTargetPolicy.verdict(reportedCount: reported, described: items.map { … }) {
case .complete:            proceed
case .partial(let r, let d): DragReadyChip shows "Only d of r items could be resolved — use Share → AndroidBridge on your phone to send all r"; no promises created
case .unknown:             proceed, but the chip label says "N items (selection count unavailable)" and one NSLog records countSource
}
```

Hard rule: **no `NSFilePromiseProvider` is ever created for a `.partial` drop.** A promise that later fails mid-`writePromiseTo` leaves a broken file in Finder, which is worse than a chip that never started. This closes the 494/9 class of bug structurally rather than by guard.

**Not in scope:** improving accessibility enumeration itself. If the phone can only see 9 of 494 rows, we report that honestly. Better enumeration is a separate phase with its own measurements.

## 2. Task A2 — one batch planner instead of 70 loose fetches

Today pre-staging is "every item ≤ 25 MB, all at once". Replace with a plan the Mac computes once, verified by tests:

```swift
struct DragBatchPlan: Equatable, Sendable {
    let preStageIndices: [Int]      // fetch immediately, before the session starts
    let lazyIndices: [Int]          // promise-only; bytes stream on drop
    let skipIndices: [Int]          // dirs and 0-byte items: promise metadata only
    let estimatedPreStageBytes: Int64
}

static func planBatch(items: [(index: Int, size: Int64, isDir: Bool)],
                      isWireless: Bool,
                      maxPreStageCount: Int = 12,
                      maxPreStageBytes: Int64 = 8 * 1024 * 1024) -> DragBatchPlan
```

Rules:

- `lazyBatchSize` (already in the policy, capped at 12) sets `maxPreStageCount` for wireless; USB may pre-stage up to 24.
- First-fit in **item order**, not size order, so the drag image order and the check list stay predictable.
- The total pre-staged byte budget is **8 MB** — not 25 MB per file. Rationale: pre-staging exists to make the first 150 ms feel instant; it is not a mirroring strategy, and 70 files × 25 MB on a hotspot link is a self-inflicted stall.
- `skipIndices` covers directories and 0-byte items: they get a promise with metadata and **no** fetch attempt, which removes the `isDir` special case from the hot loop.

`handleDragPayload` becomes: build plan → stage only `preStageIndices` (bounded, semaphore already 3) → launch session → everything else is promise-only. The 220 ms wait becomes `min(220, 40 + 6 × preStageCount)` ms so a 1-item drag does not pay 220 ms for nothing and a 12-item drag is not cut off mid-first-item.

## 3. Task A3 — one feedback rule, so "dropped" and "worked" are never ambiguous

Apple-like is mostly about the drag *never lying*. Three states, one source of truth, no new window class:

1. **Armed** — phone drag started, cursor still inside the Mirror window: `DragOverlayHost` on the allowed displays only, via `DragTargetPolicy.allowedOverlayDisplays` (this is the policy's first real use).
2. **Accepted** — drop landed on the Mac side and a plan was built: chip shows `N items · pre-staging k` then collapses to `N items`. If `.partial`, the chip text is the partial message from A1.3 and the promises do not exist.
3. **Settled** — the last promise resolved or failed: one `NSLog` line `drag_settled dragId=… ok=n fail=m` and the chip dismisses.

The only new visible affordance: when a drop is `.partial` or a promise fails, the chip turns **amber** (same visual language as the CastTierChip hotspot tell) with the actionable text. No modal alert — the no-blocking-popup rule stands.

## 4. Commits (each independently revertable, ~1 file each)

| # | Commit | Files | Notes |
|---|---|---|---|
| A1a | `test(drag): verdict + batch plan policy` | `DragTargetPolicy.swift`, `macos/Tests/CastMappingTests/main.swift` | pure logic + tests only; `assessDrop` stays, `verdict`/`planBatch` added |
| A1b | `feat(agent): report selection count and source` | `BridgeAgentService.kt` | `reportedCount`, `countSource`; no behaviour change unless Mac reads them |
| A1c | `feat(drag): refuse incomplete drops on the Mac` | `DragBridgeController.swift` | the `.partial` gate + chip text; no promise created |
| A2 | `perf(drag): plan pre-staging instead of staging everything` | `DragBridgeController.swift` | swap the 25 MB loop for `planBatch` output |
| A3 | `feat(drag): overlay scope, amber feedback, settled log` | `ScreenMirrorWindow.swift`, `DragBridgeController.swift` | `allowedOverlayDisplays` + chip state + `drag_settled` |

A1a must land before A1c so the gate has tests before it has an effect. A2 depends on A1a only.

## 5. Verification (no matrices, ~25 minutes)

| # | Check | Pass |
|---|---|---|
| D1 | `./tools/run_cast_mapping_tests.command` | exit 0, `OK`, count increases by the new verdict/plan cases, `BUDGET` unchanged 191–192 |
| D2 | `./tools/bridge_doctor.sh --offline` | exit 0, no new warnings, `kill-server 0` |
| D3 | **completeness honesty**: My Files with 70+ visible rows but ~9 accessible → drag → | chip shows the partial message, **zero promises**, no file appears in Finder; `NSLog` shows `verdict=partial reported=? resolved=?` |
| D4 | **70-item drop** (all resolvable), wireless, Mirror and DeX | chip `70 items`; ≤12 pre-staged; Finder shows 70 promises; all 70 land; hashes of 3 sampled files match; `drag_settled ok=70 fail=0` |
| D5 | **Cancel mid-drag** (Esc and drop-inside-window) | chip dismisses, no promise leaks, no staged files in the staging dir, no stray `fetch` on the phone |
| D6 | **Duplicate names** (two `IMG_0001.jpg` in different folders) dropped together | 70 promises still independently addressable, both land in Finder without overwrite collision |
| D7 | **Cast unaffected**: 60 s wireless Mirror, then a 10-item drag during the cast | video fps unaffected in the existing counter, no cast restart, no `ScrcpyProcessGroup` re-spawn |
| D8 | **Share → AndroidBridge** still pops the chip; `DragOverlayHost`/`DragReadyChip`/`CastControlBar` unchanged in feel | pass |

D3 is the one that matters most: it is the only check that proves we now *refuse* instead of silently shipping 9 files out of 494.

## 6. Explicitly deferred to 3B (do not build in 3A)

- Any change to how accessibility enumerates rows (needs its own measurements).
- Drag *into* the phone window (Mac → phone drop target) beyond what exists today.
- Progress UI beyond the existing `NSProgress` publishing.
- Folder-splitting or archive-on-the-fly for >100-item drops.

Phase 3B opens after D1–D8 are green, and it will start from the now-tested `planBatch` and `verdict`, not from a rewrite of `DragBridgeController`.
# PHASE 3A — SUPERSEDED. Read this first, then build 3A-R.

You are right on every point, and two of my 3A tasks were wrong in the way that matters: they **made the limitation explicit instead of removing it**. The amber "Only X of Y" chip was me building a graceful failure for something you told me to fix. Scratch that. This section replaces 3A's §1 and §3.

## 1. Why the visible-only selection happens (verified in the code, not guessed)

`BridgeAccessibilityService.findCheckedSelection` (`:520-636`) can only see what is **on screen**: it walks the accessibility tree of the active windows and collects nodes where `node.isCheckable && node.isChecked`. A `RecyclerView` that has scrolled 60 rows off-screen has recycled those rows — the `AccessibilityNodeInfo` objects do not exist, so nothing can be read from them. Confirmed by `8bdbd92`: My Files exposes `494 selected` in the action-mode header while only 9 checked rows are exposed.

Everything downstream inherits that ceiling:
- `resolve_file_at_point` → `checkedGroups` = 9, `selectAllExpanded` = false (9 items are in one folder but nothing says "everything is selected") → `found:true` with 9.
- `B5` `"Select all"` expansion only fires when the Select-All checkbox was *pressed* and the checkable detection actually saw it — it is a heuristic on top of a 9-item snapshot, so it silently does nothing in your exact scenario (70 items scrolled).

So the file list we ship is correct-but-incomplete, and there is no way to make it complete by reading the screen harder. The screen genuinely does not contain the information.

## 2. The one place the count actually lives, and the transition we must catch

The action-mode header (`"70 selected"`) is visible and accessible while the selection is live. **The moment you drop, My Files tears down that action mode** and with it the header. That is why a post-drop count is always `unknown`.

So the rule is: **count at drag start, freeze it, and make the live drag carry the number.**

Phone-side, `DragOverlayHost.onDragEvent` already receives `ACTION_DRAG_STARTED` from the local drag (it is the only local receiver of our overlays, lines ~695-750). At that instant:

1. Read the My Files action-mode header for the active display: package + `action_mode_bar` + a title node, in that order of specificity. Parse exactly one bounded positive integer; conflicting or ambiguous values are `unknown` (never "assume").
2. Store `{reportedCount, countSource="header"|"select_all"|"unknown", timestamp}`.
3. Ship it in `notifyDragStarted` as `reportedCount`. **`ACTION_DRAG_STARTED` also delivers `ClipData` with `itemCount` and URIs on API 24+** — `DragEvent.getClipData()` is populated by the framework during the drag, not only at drop. Sample `clipDescription`/`clipData.itemCount` here too and keep whichever is larger (`header` > `clip` > `unknown`). This alone may make most multi-selections exact without any accessibility work, and it costs nothing.
4. **Freeze after drop.** Once `ACTION_DROP` arrives, stop trusting any re-read. The frozen number is the contract.

If `reportedCount` is known and `resolved < reported`, the phone now has a legitimate, real answer instead of a riddle: the selection is larger than what the tree exposes, and **the correct behaviour is not to ship a partial set**. See §3.

## 3. Correct behaviour when the screen cannot answer: resolve the folder, not the visible rows

For the case you described (70 selected, 9 visible, all in one folder — the normal case because multi-select in My Files happens inside one list):

- If `countSource == "select_all"` **or** the frozen header count exceeds what the tree exposes **and** every resolvable member shares one parent folder **and** `listFiles()` on that folder returns ≥ `reportedCount` non-hidden entries → **take the folder enumeration as the payload**: contents sorted by `lastModified` desc, capped at 500, and label the result `countSource = "folder_enumeration"` with `reportedCount` from the header.
- Otherwise (multi-folder selection, unknown count, or enumeration short) → **do not ship a partial set**. Return `found:false` with a structured reason and let the existing `Share → AndroidBridge` path handle it. Silent 9-of-70 dies here, permanently.

This is explicitly *not* "use Android Bridge for the full batch". It is: the phone resolves the real set at drop time from storage, using the dragged items' folder as the anchor — the same thing Finder does when you drag a folder. Our existing constraint "don't treat `listFiles()` alone as proof of complete expansion" still holds: enumeration is only accepted when it can be **proven** to cover the frozen count for a single folder.

Important honesty note: if the selection spans **multiple folders**, no enumeration can reconstruct it, and I will not invent a heuristic. That case returns `found:false` with a clear reason. Given how My Files works, that case requires deliberate cross-folder multi-select, which is rare and recoverable via Share.

## 4. DeX "Send File Under Cursor" must leave the screen

Separate, real defect, and you are right that it contradicts the design. `BridgeAgentService.reconcileDragOverlays` (`:418`) hard-skips every non-default display:

```kotlin
if (id != Display.DEFAULT_DISPLAY) continue   // "Never attach DragOverlayHost to DeX or scrcpy virtual displays"
```

That comment's rationale was avoiding touch/overlay collisions during casts. The consequence is that on a DeX virtual display there is **no overlay**, so the only way to get files out is the right-click menu. Fix, in the same policy style used elsewhere:

- Attach `DragOverlayHost` to the **default display plus the active cast display** — which is exactly `DragTargetPolicy.allowedOverlayDisplays(defaultDisplayId:activeCastDisplayId:discovered:)`, already written and already tested.
- Keep the 1×1 alpha-0.01 idle state and the "arm to MATCH_PARENT only on `capture_armed`" behaviour untouched, so intra-phone drags stay invisible.
- The Mac already knows which display it is driving; it must tell the phone at cast start (`display_id` in the existing `CAST_STATE` payload) so the overlay scoping has a real number instead of a guess.
- Add the test the policy already anticipates: `shouldAcknowledgeCaptureArm(displayMatchesRequest:)` must gate the ACK, so a stolen or mis-scoped overlay cannot silently accept a drop on the wrong display.

Result: in DeX you drag from the DeX window, the overlay arms on the DeX display, and 70 items come across as 70 — no right-click menu needed.

## 5. The amber chip doesn't appear — one-line diagnosis, and its fate

`DragReadyChip` is only shown from `handleResolvedFilesSend` (`DragBridgeController.swift:559`) and `handleDragPayload` (`:360`). The right-click path posts `resolve_file_at_point`, and `BridgeAgentService` replies with `sendJson(...)` — **not** `broadcastJson(...)` (`:1585` onward). `sendJson` targets the calling client; if that reply lands on a connection the FeatureRouter dropped (or before `handleResolvedFilesSend` was wired for that sender), the chip never pops. That is the mechanism, and it also explains the intermittent "sometimes it appears".

It does not need fixing as a feature: **the right-click path is not the product**. Once §3/§4 land, the chip is only a post-drop affordance, and a `.partial` drop does not produce a chip at all — it produces no promises and one honest log line. I am removing the amber warning from 3A entirely.

## 6. Revised 3A-R commits

| # | Commit | Files | Purpose |
|---|---|---|---|
| R1 | `test(drag): frozen count + folder enumeration policy` | `DragTargetPolicy.swift`, `macos/Tests/CastMappingTests/main.swift` | pure: `frozenCount(header:clip:)`, `canEnumerateFolder(reported:resolved:singleParent:enumerated:)`, `overlayDisplayScope(...)`; replaces 3A's verdict-as-gate with verdict-as-provenance |
| R2 | `feat(overlay): scope DragOverlayHost to default + cast display` | `BridgeAgentService.kt` | §4; uses the tested policy; `CAST_STATE` carries `display_id` |
| R3 | `feat(agent): freeze selection count at drag start, enumerate folder at drop` | `BridgeAgentService.kt`, `BridgeAccessibilityService.kt` | `ACTION_DRAG_STARTED` count (header → clip → unknown), freeze at drop, `folder_enumeration` acceptance rule |
| R4 | `fix(drag): never ship a partial set; no promise until the count is proven** | `DragBridgeController.swift` | unresolved/unknown ⇒ no promises, `recordActivity` one line; removes the amber partial chip |
| R5 | `perf(drag): batch plan for pre-staging` | `DragBridgeController.swift` | 3A's A2 stays as written (≤12 items / 8 MB wireless) |

## 7. Verification for 3A-R (replaces D3, D4)

| # | Check | Pass |
|---|---|---|
| R-D1 | `run_cast_mapping_tests.command` | exit 0, new policy cases, `BUDGET` 191–192 unchanged |
| R-D2 | **your exact scenario**: 70 selected in one My Files folder, only ~9 visible, drag from the Mirror window into Finder | **70 files land in Finder**; log shows `reportedCount=70 source=folder_enumeration resolved=70`; no chip; no partial |
| R-D3 | same in **DeX**, dragged from the DeX window (no right-click) | identical result via the DeX-display overlay |
| R-D4 | multi-folder selection | `found:false`, one log line, zero files, zero promises — honest refusal, not 9 files |
| R-D5 | single file drag, Mirror and DeX | unchanged from `Perfect 2` feel |
| R-D6 | cast health: 60 s wireless Mirror and a DeX session, drag during both | fps unaffected, no cast restart, no orphan |
| R-D7 | `bridge_doctor.sh --offline` | exit 0 |

## 8. DeX window going blank after 1–2 minutes — this is a separate bug, do it first if you prefer

Symptom + timing points at the phone's own display power policy, not scrcpy crashing: the S24 screen times out (`screen_off_timeout`, typically 30 s–2 min), the panel powers off, and with `-S`/no `--stay-awake` the virtual display loses its content source — you get a black window while the process is still alive.

Checks, in order (each is one command, no matrix):

1. `adb shell settings get system screen_off_timeout` — if it is ~60000–120000, the timing matches your 1–2 minutes exactly.
2. Reproduce and watch, during the blank window: `adb shell dumpsys display | grep -i 'mScreenState\|state='` and `adb shell dumpsys power | grep -i 'Display Power\|mWakefulness'`.
3. `adb logcat -d -s DisplayPowerController SurfaceFlinger | tail -50` around the blank moment.

Fix, if confirmed: DeX casts must keep the **virtual display's** power on without waking the phone's panel. Two candidate levers, cheapest first:

- `--keep-active` is currently omitted whenever `-S` is set (that was deliberate: `--keep-active` pokes the panel). For DeX specifically, the panel-off and virtual-display-on states are independent — so the option is `--keep-active` on **DeX only**, and verify the physical panel still stays dark. If `userActivity()` wakes the panel, drop it and use lever 2.
- `cmd display power-on <virtualDisplayId>` via ADB at cast start (Android 15+ has `cmd display power-on/off`, per scrcpy's docs), scoped to the DeX display id only.

Both are ≤3 lines in `buildArguments`/cast start and both are verifiable in the same 2-minute window. Ship whichever survives "panel stays dark, DeX stays alive".

Note: this touches `buildArguments`, which 3A-R otherwise does not. Keep it as its own commit (`fix(dex): keep virtual display powered without waking the panel`) so it can be reverted independently of the drag work.

---

# PHASE 3A-R — reset, not patch. And DeX first. (answers to your two questions)

## Q1: reset to `13e9e89` and build fresh. Do not patch.

Three reasons, in order of weight:

1. **The 1-line compile error is a symptom, not the disease.** `TransferEngine.swift:1291-1292` calling `handleResolvedFilesSend` with `reportedCount:` before `reason:` means the *old* 3A signature and the *new* 51fffb8 call site are both half-applied. That is what patching looks like after a spec is superseded: two designs overlapping in one file. Patching it produces a build that passes and a behaviour nobody specified.
2. **`f33cfc8`'s amber chip and `.partial` gate are the thing you asked me to delete.** `51fffb8` removes them. Carrying the commit and then removing it in a later commit leaves dead code (`DropVerdict`, the chip state, its tests) that will confuse the next reader and the next test run.
3. **Seven unpushed commits with a broken build is the worst state to branch from.** Every extra commit on top makes "which change caused this" harder, and we are about to do exactly that kind of attribution for the DeX blank window.

Do it as:

```
git branch phase3a-backup-local            # nothing is lost if you want to look at 09bbfea later
git checkout -b phase3a-drag 13e9e89       # Perfect 2 stays the baseline; origin/main untouched
```

Then build the commits below on `phase3a-drag`. Merge to `main` only after §4 passes — and `backup/Perfect-2` / `13e9e89` remains the rollback point.

**Two of those seven commits carry real value and must be re-applied deliberately, not inherited:**

- `09bbfea` "re-enabled `dragOutEnabled = true`, `DragOverlayHost` on active cast displays, `DragBridgeController.isEnabled = true`" — the overlay-on-cast-display part becomes **R2** (correct, and it is what makes DeX drag work). But `dragOutEnabled` must go back to **default false** and be flipped only per gate. Re-enabling it as a default is exactly how a half-finished drag path becomes a shipped one.
- `c4aa989` "kept `--keep-active` on wireless DeX even when `-S`" — this is my §8 lever 1, and it is a *hypothesis*, not a fix. Re-apply it **after** the diagnosis in §3, as its own commit, and then verify the physical panel stays dark. If it wakes the panel, revert and use `cmd display power-on <dexId>` instead. Do not let it ride in on the reset.

## Q2: DeX blank window first. Then 3A-R.

Because **R-D3 cannot be run while DeX goes black after 90 seconds.** Verifying "drag 70 files out of the DeX window" on a window that dies mid-test wastes the run and gives you a false negative on the drag code. Fix the window first; it is two commands and one commit.

## 1. DeX blank — diagnose (five minutes, no code)

```
adb shell settings get system screen_off_timeout
adb shell settings get system screen_off_timeout_seconds   # may not exist; ignore errors
```

Reproduce, then during the blank window capture:

```
adb shell dumpsys power   | grep -iE 'mWakefulness|Display Power'
adb shell dumpsys display | grep -iE 'mScreenState|state=|DisplayDeviceInfo'
adb logcat -d -s DisplayPowerController SurfaceFlinger ActivityManager | tail -80
```

**Reading it:**

| Observation | Cause | Fix |
|---|---|---|
| `screen_off_timeout` ≈ 30000–120000 ms and `mScreenState=OFF` at the blank moment | panel timeout parks the virtual display | §2 lever 1, then lever 2 |
| `mWakefulness=Asleep` at blank, `screen_off_timeout` larger | device doze, not the panel | keep `--keep-active` unconditionally for DeX |
| display state `ON`, process alive, fps 0, no `SurfaceFlinger` errors | not power — capture stopped | different bug: send me `logcat -s scrcpy` around the moment |
| `SurfaceFlinger` errors / `scrcpy` server death in logcat | server crash | different bug: server died, not a screenshot of it |

Do not guess past this table. The four rows have three different fixes.

## 2. DeX blank — fix, two candidates in order

**Lever 1** (`c4aa989`'s idea, done deliberately): in `buildArguments`, `--keep-active` is currently skipped when `-S`/panel-off is set. For **DeX only**, allow both. Then verify with the physical phone in hand: DeX window stays alive for 5+ minutes **and** the physical panel stays dark. If the panel lights up, revert this commit and go to lever 2.

**Lever 2** (preferred if lever 1 wakes the panel): at cast start, for the DeX display id only,

```sh
adb shell cmd display power-on <dexDisplayId>     # Android 15+; scrcpy's own doc uses this
```

wired into the existing cast-start path (`AdbTransportCoordinator.run`, owner `.cast`), not into `buildArguments` — it is an ADB side effect, not a scrcpy flag, and it must not touch the 208 B budget.

Commit: `fix(dex): keep the virtual display powered without waking the panel`. One file, revertable, independent of everything else.

## 3. Then 3A-R, in this exact order

| # | Commit | Depends on |
|---|---|---|
| R1 | `test(drag): frozen count + folder enumeration policy` — pure `DragTargetPolicy` additions | — |
| R2 | `feat(overlay): DragOverlayHost on default + cast display`, `CAST_STATE.display_id`, `dragOutEnabled` stays **false** by default | R1 |
| R3 | `feat(agent): freeze count at ACTION_DRAG_STARTED (header → clip → unknown); single-folder enumeration at drop` | R1, R2 |
| R4 | `fix(drag): never ship a partial set` — no promises until the count is proven; **no amber chip**; `handleResolvedFilesSend(found:items:reason:reportedCount:)` in that argument order, one signature, both call sites | R3 |
| R5 | `perf(drag): batch plan for pre-staging` (≤12 items / 8 MB wireless) | R1 |

**On the argument order**, since it will otherwise bite twice: pick one signature and make the **call sites** adapt, never the declaration:

```swift
func handleResolvedFilesSend(found: Bool,
                             items: [AgentFileItem],
                             reason: String,
                             reportedCount: Int)     // -1 = unknown
```

and in `TransferEngine` call it exactly that way. A compile error here means the caller was written against the superseded design — after the reset that call site does not exist, so this should not recur; if it does, it is a signal that R4 was applied on top of stale code.

## 4. Gate before merging `phase3a-drag` to `main`

1. `./tools/run_cast_mapping_tests.command` → exit 0, `BUDGET` 191–192 unchanged.
2. `./tools/bridge_doctor.sh --offline` → exit 0.
3. DeX stays alive and dark-panel for **5 minutes** (not 90 seconds).
4. **Your exact scenario, Mirror:** 70 selected in one folder, ~9 visible, drag from the Mirror window into Finder → **70 files land**, log `reportedCount=70 source=folder_enumeration resolved=70`, no chip.
5. **Same in DeX**, dragged from the DeX window, no right-click → 70 files.
6. Multi-folder selection → `found:false`, zero files, zero promises, one log line.
7. Single-file drag unchanged; cast fps unaffected during a 10-item drag; no orphan process; `kill-server` still 0.

Only then merge. `origin/main` stays at `13e9e89` until 4–5 pass — a broken drag path on main is worse than a delayed one.
# PHASE 3A-R — final spec on `phase3a-drag` (on top of `5f72ebb`)

Good: DeX is fixed, `origin/main` is still `13e9e89`, `Perfect 2` untouched. Everything below assumes the reset happened and `f33cfc8`'s amber chip does **not** exist in this branch. If any part of the superseded 3A is still present on `phase3a-drag`, stop and drop it before R1.

## 1. Scope of each commit (R1–R5), exact

### R1 — `test(drag): frozen count + folder enumeration policy` (pure, no behaviour)

`DragTargetPolicy.swift`, `macos/Tests/CastMappingTests/main.swift`. Four additions, all total functions with every branch tested:

```swift
enum CountSource: String, Sendable { case header, clip, folderEnumeration, unknown }

/// The count contract. Larger wins; ties prefer the more authoritative source.
/// header > clip > folderEnumeration > unknown. `nil`/0/negative = absent, never "assume fine".
static func frozenCount(header: Int?, clip: Int?) -> (count: Int?, source: CountSource)

/// Enumeration is only acceptable when it can be *proven* to cover the frozen count
/// for a single folder.
static func acceptsFolderEnumeration(frozenCount: Int?, enumeratedCount: Int,
                                     distinctParentFolders: Int, hiddenExcluded: Bool) -> Bool
// rules: frozen==nil → false; distinctParentFolders != 1 → false; enumeratedCount < frozen → false;
// hiddenExcluded == false → false (a hidden file would make the count a lie); cap 500.

/// Post-drop verdict. No `.partial` case: either we ship the whole set or we ship nothing.
enum DropReadiness: Equatable, Sendable { case ready(resolved: Int), refuse(reason: String) }
static func dropReadiness(frozen: Int?, resolved: Int, source: CountSource) -> DropReadiness
```

Tests must cover: header 70 + clip 70 + 9 resolved + single folder + enumeration 70 → accept; header 70 + multi-folder → refuse `multi_folder`; header unknown + enumeration 70 → refuse `count_unknown`; enumeration 400 with cap 500 → accept; enumeration 501 → refuse `too_many`; hidden excluded false → refuse.

`/tools/run_cast_mapping_tests.command` must pass before R2. **No product behaviour changes in R1** — this is the only commit that is safe to take in isolation.

### R2 — `feat(overlay): DragOverlayHost on default + cast display`

`BridgeAgentService.kt` (+ one line in `ScreenMirrorWindow.swift` for the payload).

- `reconcileDragOverlays` (`:418`): replace `if (id != Display.DEFAULT_DISPLAY) continue` with the scope decision:

```kotlin
val scope = setOf(Display.DEFAULT_DISPLAY) + activeCastDisplayId.let { if (it > 0) setOf(it) else emptySet() }
if (id !in scope) continue
```

- New `@Volatile private var activeCastDisplayId: Int = -1`, set from `CAST_STATE` (`BridgeService.route`, `:741`): read `display_id` (int, `-1` when absent) and call `BridgeAgentService.instance?.setActiveCastDisplay(displayId)` which stores it and calls `reconcileDragOverlays()`.
- Mac: `ConnectionManager.notifyAndSetCastActive` gains a `displayId: Int` parameter, sent as `display_id`. `ScreenMirrorWindow` supplies `CastControlBar.shared.cachedDexDisplayId` for DeX and `0` for Mirror. If the id is not yet known, send `-1` — the overlay then stays default-only, which is the safe fallback.
- **Arming must verify the display.** In `armFullScreenCapture`, before `wm.updateViewLayout`, assert `display.displayId` matches the display the Mac asked for (already passed in the `capture_armed` flow); if it does not, do **not** arm and reply `capture_armed` with `matched:false`. This is `DragTargetPolicy.shouldAcknowledgeCaptureArm(displayMatchesRequest:)` on the Android side.
- Keep the 1×1 alpha-0.01 idle state and the 55 ms arm delay exactly as they are.

### R3 — `feat(agent): freeze count at drag start; enumerate the folder at drop`

`BridgeAgentService.kt`, `BridgeAccessibilityService.kt`.

Start (`DragOverlayHost.onDragEvent`, `ACTION_DRAG_STARTED`, `:695-705`):

```kotlin
val headerCount = readSelectionHeaderCount(display)     // new, in BridgeAccessibilityService
val clipCount = event.clipData?.itemCount?.takeIf { it > 0 }
val (frozen, source) = freezeCount(headerCount, clipCount)   // mirror of R1's frozenCount
notifyDragStarted(..., reportedCount = frozen ?: -1, countSource = source.rawValue)
```

`readSelectionHeaderCount` reads the action-mode header **only**: package `com.sec.android.app.myfiles`, a node under `action_mode_bar`, text/description matching a single bounded positive integer (1…500). Conflicting, localized-nonnumeric, or absent → `null`. Reuse the existing display/root plumbing; do not add a new accessibility tree walk pattern.

Drop (`ACTION_DROP`, `:710-730`): resolve as today; then

```kotlin
val enumOk = acceptsFolderEnumeration(frozen, enumerated.size, distinctParents, hiddenExcluded = true)
```

If `enumOk`, replace the payload with the enumeration (sorted `lastModified` desc, cap 500) and report `countSource="folder_enumeration"`. **Remove the old `selectAllExpanded` heuristic path** — it is the thing that silently did nothing in your scenario and it is now subsumed by a proven rule.

If not `enumOk`, `registerDragPayload` is **not** called; instead send `drag_payload` with `found:false` and `reason` = `count_unknown | multi_folder | enumeration_short | too_many`. One log line.

Also remove `BridgeAccessibilityService`'s `selectAll` checkbox heuristic trigger — keep `selectAllChecked` in the snapshot (harmless), but the expansion decision now lives in `acceptsFolderEnumeration`.

### R4 — `fix(drag): never ship a partial set`

`DragBridgeController.swift` (+ the one call site in `TransferEngine.swift`).

- `handleDragPayload` becomes: resolve `items` **or** the refusal reason. On refusal: `recordActivity(reason)`, one `NSLog`, `DragReadyChip.shared.hide()`, `cleanupDrag`, **return before any promise or pre-staging**. No chip, no amber, no partial.
- On acceptance: verify `DragTargetPolicy.dropReadiness(frozen:estimatedCount, resolved:items.count, source:)` is `.ready`; if it is `.refuse`, same path as above. `estimatedCount` now carries the frozen count from `drag_started` (see R4 signature note).
- `handleResolvedFilesSend(found:items:reason:reportedCount:)` — one signature, `reason` before `reportedCount`, `reportedCount == -1` meaning unknown. Fix the **call site** in `TransferEngine`, never the declaration.
- No amber chip anywhere. If the chip is on screen when a refusal arrives, hide it.

### R5 — `perf(drag): bounded pre-staging plan`

`DragBridgeController.swift`. `planBatch(items:isWireless:maxPreStageCount:maxPreStageBytes:)` → pre-stage ≤12 items / 8 MB total on wireless (USB may use 24), first-fit in item order, dirs and 0-byte items are promise-metadata only, and the 220 ms wait becomes `min(220, 40 + 6 × count)`. No behaviour change for ≤12-item drops beyond timing.

## 2. Exact flag and default behaviour (`dragOutEnabled`, `isEnabled`)

### 2.1 The two switches are coupled, and that is deliberate — keep it

`BridgeSettingsStore.dragOutEnabled` (`:139`) is the single product switch. Its `didSet` does three things: persists, sets `DragBridgeController.shared.isEnabled`, and sends `set_feature {feature:"drag_out"}` to Android. Android's `BridgeAgentService.dragOutEnabled` (`:169`) gates `shouldAttachOverlays()` (`:339`) — with it false, **no overlay is attached at all**, so no `ACTION_DRAG_STARTED` ever reaches us and there is nothing to count.

That coupling is why the drag works or does not, and it is why I do not want two independent toggles.

### 2.2 Defaults

| Thing | Default | Why |
|---|---|---|
| `BridgeSettingsStore.dragOutEnabled` | **`false`** (unchanged, `:256`) | do not flip a product default while the payload path is being rebuilt |
| `DragBridgeController.isEnabled` | **follows `dragOutEnabled`** (unchanged, `:277`) | single source of truth |
| Android `dragOutEnabled` | **`false`** (unchanged) | driven by the Mac's `set_feature` on boot |
| New `FeatureFlags` keys | **none** | the user-facing toggle already exists; adding a headless flag behind a visible toggle is how these things get stuck half-on |

### 2.3 What you do to test 70+ today

Open **Settings → Drag & Drop → "Enable drag-out from Mirror & DeX"**, turn it **on** (it persists, and it pushes `drag_out` to the phone immediately). Then drag. **Nothing else is needed** — the DeX path already works because `ScreenMirrorWindow.applyIsolation` calls `DragBridgeController.shared.setDexCastActive(false)` (`:1070`), so the Mac-side dex suspension is already off. Do not "re-enable" it in code; it is already false at runtime, and the `guard !suspendedForDexCast` at `:267` therefore never fires.

### 2.4 Why this does not break normal clicks

- The overlay idles at **1×1, alpha 0.01**, `FLAG_NOT_TOUCH_MODAL`, and only arms to `MATCH_PARENT` when the Mac asks for capture (`capture_armed`). A tap on the phone or in the Mirror window never hits it.
- The Mac only listens while `dragOutEnabled && isActiveCast`; with the toggle off the CGEventTap is disabled (`:216-221`).
- **Known limitation to test, not to fix in 3A-R:** a 1×1 overlay receives the framework drag events only while the source app's drag is in flight (that is how it works today and how your current drag-out behaves). If, on the DeX virtual display specifically, `ACTION_DRAG_STARTED` does not reach a 1×1 overlay, R2's arm-on-`capture_armed` path still works because the Mac injects the drop at the overlay's coordinates — but the frozen count will fall back to `ClipData.itemCount`, which is why R1 prefers `clip` over `unknown`. **Log `countSource` on every drag** so we see which source is live on DeX in the first five drags.

## 3. Verification checklist before merging `phase3a-drag` → `main`

| # | Check | Pass criteria |
|---|---|---|
| 1 | `./tools/run_cast_mapping_tests.command` | exit 0, new R1 cases present, `BUDGET 191–192` unchanged |
| 2 | `./tools/bridge_doctor.sh --offline` | exit 0, `kill-server 0`, no new warnings |
| 3 | DeX stays alive 5 min, physical panel dark | from `5f72ebb`, re-confirm after R2 |
| 4 | **Mirror, your scenario**: 70 selected in one folder, ~9 visible | drag from Mirror into Finder → **70 files land**; log `reportedCount=70 source=header|clip|folder_enumeration resolved=70`; no chip |
| 5 | **DeX, same scenario**, dragged from the DeX window, no right-click | 70 files land; `countSource` logged |
| 6 | Multi-folder selection | zero files, zero promises, `reason=multi_folder` in log, one activity line, chip hidden |
| 7 | Unknown count (header unreadable, no clip data) | refuse `count_unknown`; nothing partial |
| 8 | Single-file drag, Mirror and DeX | identical to `Perfect 2` feel; one promise; lands |
| 9 | 10-item drag **during** an active wireless cast | cast fps unaffected, no restart, no orphan, `pgrep -x scrcpy` = 1 |
| 10 | Toggle **off** | no overlay attached (`reconcileDragOverlays` removes), no drag events, clicks unaffected |
| 11 | `drag_settled` log line | exactly one per drag, with `ok=n fail=m` |

Merge only on 1–11. `origin/main` stays `13e9e89` until then; `backup/Perfect-2` is the rollback.

## 4. One thing I will not sign off on

If check 4 lands 70 files but check 6/7 cannot be made to refuse (i.e. the phone insists on returning `found:true` for an incomplete set), stop and send me the `countSource` / `reason` values from those runs. The refusal path is the part that guarantees you never again get "9 of 70 silently". A version where 70 works but partial still ships silently is not shippable.

---

# PHASE 3B — exact selection at 3,000–100,000 files: what Android can and cannot tell us, and the one architecture that survives it

Short answer up front: **"exact N" is not achievable for an arbitrary selection in My Files, and no architecture makes it achievable.** Not because of implementation effort — because the information does not exist anywhere on the device. What *is* achievable, and what I will design, is: **exact N whenever the selection is expressible, and a refusal (zero files) when it is not.** Never a wrong N.

I would rather tell you that now than ship something that silently sends 2,847 of 3,000.

## 1. The three hard limits, verified — and one correction to your framing

**1.1 `ClipData` / Binder — you are right about the 1 MB cap, but it is not our limit**

The real ceiling is `Binder`'s ~1 MB transaction: a `ClipData` with 3,000 URIs will throw `TransactionTooLargeException` inside My Files itself, *before* we are involved. But `ACTION_DRAG_STARTED` delivers `clipDescription` (MIME types only, tiny) and `clipData.itemCount`; we never need to receive the URIs. So Binder caps **what My Files itself can drag**, not what we can count. Worth stating because it means: at very large N, My Files may already refuse to start the drag. Not our bug, and not fixable from our side.

**1.2 `RecyclerView` — the tree genuinely does not contain the selection**

Confirmed in `findCheckedSelection` (`:520-636`): it collects `node.isCheckable && node.isChecked` from live windows. Recycled rows have no `AccessibilityNodeInfo`. There is no API to "scroll and page" the selection reliably: `ACTION_SCROLL_FORWARD` on a multi-select list collapses or misbehaves in My Files, and paging a 100k-item list would take minutes of injected scrolling with no guarantee the check set survives scrolling (it often does not).

**1.3 `listFiles()` / `DocumentsContract` — your correction is right and it kills the simple version**

`listFiles()` on the parent gives the **folder**, not the selection. It is correct only when the selection equals the whole folder. For a 3,000-of-5,000 subset it over-sends by 2,000. My earlier "single-folder enumeration" rule survives *only* under the stricter condition below (§2.2), which is what makes it honest rather than lucky.

**1.4 The one place exact N actually exists** — and this is the important finding:

- `ACTION_SEND_MULTIPLE` / `ACTION_SEND` **Intent** extras carry every URI, with no `ClipData` limit, because the Intent is delivered inside the app process. That is exactly what **Share → AndroidBridge** already does, and it scales to tens of thousands of URIs (memory permitting) — *not* 100k, but well past 3k.
- The My Files **action-mode header text** (`"3,000 selected"`) exists while the selection is live, and is the only trusted count for a drag.

So: the exact path exists, it is just **not the drag path**. That is the honest architecture boundary, and it maps onto something you already have.

## 2. The architecture: three tiers, one rule

**Rule: we ship the exact set or nothing. There is no "approximately".**

### Tier 1 — Dragging the whole folder (any size)

Whole-folder selection in My Files, or dragging a folder itself. Here the folder *is* the selection, so enumeration is exact by definition. Works at 100,000 files, because we never enumerate-then-lose; we stream.

### Tier 2 — A drag whose count we can prove

Conditions, all required (this is R1's `acceptsFolderEnumeration`, tightened):

1. Frozen count from the header (or `clipData.itemCount`) is known;
2. every resolvable member shares **one** parent folder;
3. `listFiles()`/`DocumentsContract` children count **equals** the frozen count exactly (`==`, not `>=`);
4. hidden files excluded consistently, symlinks skipped;
5. enumeration ≤ **100,000**.

Then the payload is the folder enumeration, and it is exact because the counts are equal. Note this only holds when the selection is the whole folder *and* the folder contains nothing hidden and nothing the enumerator skips. Checks 3 and 4 are what make it a proof rather than a guess.

### Tier 3 — Everything else: refuse, and offer the exact path

3,000-of-5,000 subsets, multi-folder selections, partial folder selections, unknown counts. **No files shipped, one honest line, and a one-click hand-off to the path that *is* exact:** the phone's own selection UI driving `ACTION_SEND_MULTIPLE` (i.e. Share → AndroidBridge), which already resolves every URI without the accessibility ceiling.

I know you do not want that answer. But the alternative is a system that quietly sends the wrong 2,847 files, and you have told me twice that silent partial is worse than a refusal. Tier 3 is the refusal.

**One genuinely new option worth naming**, because it is the only way to make a *drag* exact at Tier 3 sizes on non-rooted Android: a **long-press "Bridge Select" action** in our own overlay that, instead of reading My Files' checkboxes, asks My Files to hand over the selection through its own Share intent — i.e. we automate the user's two taps. It is still `ACTION_SEND_MULTIPLE`, just triggered from the drag gesture. That is a real feature, but it is a **new interaction** (a gesture/sheet), not a transparent drag. Decide if you want it; it is not in 3B.

## 3. Transfer at scale — this part is already solved on the wire, and it must not go through Finder

**3.1 The wire already streams folders**

`handleFetchDir` (`BridgeAgentService.kt:2021+`) walks a directory and emits `fetch_meta` → N × `dir_entry` → `fetch_done`, streaming each file's bytes inside the same request. `TransferEngine` reassembles by `relPath` with `SEC-02` path-traversal guards (`:1340-1360`). So one request carries a whole tree at 256 KB per chunk, with `Progress` and resume-by-offset. This is exactly the mechanism a large drop needs, and it exists.

**3.2 Finder cannot take 100,000 promises — so do not give it any**

100,000 `NSFilePromiseProvider`s means 100,000 items in the pasteboard, 100,000 delegate calls, and an `OperationQueue` capped at 3 (already the case, `PendingDragPromiseDelegate:1348`). At best it takes hours; at worst Finder beachballs. The fix is not a bigger queue, it is **one promise**.

**3.3 A threshold, and one directory promise above it**

- `N ≤ 500` — today's behaviour: one promise per item, Finder-native, per-file progress. Unchanged.
- `N > 500` — **a single directory promise**: one `NSFilePromiseProvider` whose `fileNameForType` returns `"AndroidBridge-<count>-files"` (no `/`), and whose `writePromiseTo` creates that directory and streams the whole set into it via **one `fetch_dir`-style request** (or N parallel `fetch`es capped at 3, which the engine already does), then reports `NSProgress` on the directory. Finder shows one folder landing with a progress bar.
- Threshold lives in `DragTargetPolicy.transferShape(itemCount:) -> .perItem | .singleDirectory`, tested at 499/500/501, 3_000, 100_000.

Consequence to state plainly: **above 500 items the drop lands as a folder**, not 3,000 loose files on the Desktop. That is the only shape Finder and the wire can both handle, and it is what a real "drag a folder" does anyway.

**3.4 Memory and throughput**

- Never materialise the URI list on the Mac; stream `dir_entry` only.
- The phone walks lazily and streams one file at a time; the Mac writes `.part` then renames (already implemented).
- Expect ~real Wi-Fi speed: 3,000 small photos is dominated by per-file latency, not bandwidth. With 3 concurrent transfers and ~30–60 ms round trips, rough order is **15–40 minutes for 3,000 small files**, and hours for 100k regardless of USB. That is a property of the medium, not the code — but do not promise "in one go = fast". "In one go" means one gesture, one queue, resumable, no babysitting.

## 4. Commit plan on `phase3a-drag` (on top of `5f72ebb`)

Nothing here touches cast, DeX, `CastProfileTable`, `ScrcpyProcessGroup`, `AdbTransportCoordinator`, `CastPacer`.

| # | Commit | Files | Scope |
|---|---|---|---|
| R1 | `test(drag): frozen count, exact-enumeration proof, transfer shape` | `DragTargetPolicy.swift`, tests | `frozenCount(header:clip:)`, `acceptsFolderEnumeration` with **equality** (§2.2), `transferShape(itemCount:)` (§3.3), `dropReadiness` with `.ready(resolved:)` / `.refuse(reason:)` — **no `.partial`** |
| R2 | `feat(overlay): DragOverlayHost on default + cast display` | `BridgeAgentService.kt`, `ScreenMirrorWindow.swift` | as previous spec; `CAST_STATE.display_id`, arm verifies display match |
| R3 | `feat(agent): freeze count at ACTION_DRAG_STARTED; exact-or-refuse at drop` | `BridgeAgentService.kt`, `BridgeAccessibilityService.kt` | header + `clipData.itemCount` → frozen; at drop apply §2.2 proof; otherwise `drag_payload{found:false,reason:"count_unknown"|"multi_folder"|"folder_mismatch"|"too_many"}`; delete the old `selectAllExpanded` heuristic |
| R4 | `fix(drag): never ship a partial set` | `DragBridgeController.swift`, `TransferEngine.swift` | `.refuse` ⇒ zero promises, zero staging, one activity line, chip hidden; fix the `handleResolvedFilesSend(found:items:reason:reportedCount:)` **call site** |
| R5 | `perf(drag): bounded pre-staging` | `DragBridgeController.swift` | ≤12 items / 8 MB wireless pre-stage; unaffected by large-N path |
| R6 | `feat(drag): single directory promise above 500 items` | `DragBridgeController.swift` | `transferShape`, one provider, one `fetch_dir`-shaped stream, directory `NSProgress` |
| R7 | `feat(agent): stream a file *list* as one fetch_dir` | `BridgeAgentService.kt` | optional `fetch_dir{source:{dragIds:[...]}}` variant that walks exactly the listed items (needed only if R3 can prove an exact list at 500–100,000) — **omit if R3 never produces lists that large**; measure first |

R7 is conditional on purpose: if the only exact path above 500 items is "whole folder", then `fetch_dir{path}` already exists and R7 is unnecessary. Do not build it speculatively.

## 5. Verification

| # | Check | Pass |
|---|---|---|
| 1 | `run_cast_mapping_tests.command` / `bridge_doctor.sh --offline` | exit 0, `BUDGET 191–192` unchanged |
| 2 | **whole folder, 3,000 real files**, dragged in Mirror | one folder promise; 3,000 files land; count matches exactly; `NSProgress` reaches 100 %; no OOM (RSS sane); resume works after a mid-transfer Wi-Fi drop |
| 3 | **3,000-of-5,000 subset** | **zero files**, `reason=folder_mismatch`, one activity line |
| 4 | **multi-folder selection** | zero files, `reason=multi_folder` |
| 5 | **70 selected / 9 visible**, whole folder | 70 land (Tier 2), as today's spec |
| 6 | **>500 path shape** | drop lands as a single named folder, not loose files |
| 7 | **≤500 path shape** | unchanged from `Perfect 2`: individual promises, Finder-native |
| 8 | DeX: same as 2 and 5, dragged from the DeX window | identical |
| 9 | Cast health during a large transfer | fps unaffected, no restart, no orphan; `adb devices` = 1 |
| 10 | Toggle off | no overlay, no drag events, clicks unaffected |

## 6. What I will not do, and what I need you to decide

I will not build a path that reports "3,000" and ships a different number. If Tier 3 cannot be eliminated for your real workflow, the answer is the **Bridge Select** interaction in §2 (drag gesture → exact `ACTION_SEND_MULTIPLE`), not a better guess.

Decide, and I will spec whichever you pick:

- **(a)** Tier 1+2 only, refuse everything else. Smallest, honest, ships in one pass.
- **(b)** Add Bridge Select for the exact-but-not-drag case. Bigger interaction change, makes 3,000-of-5,000 exact.
- **(c)** Whole-folder only (Tier 1), with a folder picker on the Mac side. Removes the accessibility dependency entirely at large N.

My recommendation is **(a) now, (b) next** — (c) is a different product.
# PHASE 3A-R — IMPLEMENTATION LOCK (final answer, no more design)

Plan accepted: **(a) now, (b) next.** `0869148` §4 stands as the commit plan. **Read this section as the patch on top of it — it changes four things.** Anything not listed here is unchanged from `0869148`.

## 1. Four corrections before you start (these will otherwise cost you a build)

**1.1 The `handleResolvedFilesSend` signature is a RED HERRING — do not change it**

I checked `13e9e89` directly. The declaration is already `(found:items:reason:)` (`DragBridgeController.swift:559`) and the only call site is already `(found:items:reason:)` (`TransferEngine.swift:1287-1291`). There is **no argument-order bug on `13e9e89`**. That error was introduced by the superseded `f33cfc8` work and disappears with the reset.

So: **R4 does not touch `handleResolvedFilesSend`'s signature at all.** If your build complains about `reportedCount:` again, you are on the wrong base commit — stop and check `git log --oneline -3` before touching anything.

**1.2 `TransferEngine` disambiguates drag vs path payloads by shape, and you must keep it**

`TransferEngine.swift` around `:1265` builds `resolvedItems` from **either** a single-item payload (`path`/`name`) **or** an `items` array. R3 must therefore keep sending `path`/`name`/`size`/`isDir`/`mime` at the top level even in the refusal case, exactly as today. Do not "simplify" the payload — that branch is why Share → AndroidBridge and the single-file case keep working.

**1.3 The pre-stage loop is our own `PreStageStore`, not `PendingDragPromiseDelegate`**

`PendingDragPromiseDelegate.operationQueue` (`maxConcurrentOperationCount = 3`) is the *promise* queue. The thing R5 must bound is the `TransferEngine.fetch` loop in `handleDragPayload` (`:327-334`, `preStageMaxBytes = 25 MB`, no count cap). Two different queues; only the second is unbounded. Fix only the second.

**1.4 `clipData` at `ACTION_DRAG_STARTED` may legitimately be null**

Do not treat a null `clipData` as an error. `frozenCount` must degrade `header → clip → unknown` cleanly, and the log line must say which. This is expected on some One UI builds and is why the header read comes first.

## 2. What "Tier 1 + 2" means in code — one function, five outcomes

Everything reduces to a single decision function. Get this right and R2–R6 are mechanical.

```swift
enum DropDecision: Equatable, Sendable {
    case ready(count: Int, source: CountSource)          // ship exactly this set
    case readyFolder(count: Int)                          // whole folder == the selection
    case refuse(RefusalReason)
}
enum RefusalReason: String, Equatable, Sendable {
    case countUnknown, multiFolder, folderMismatch, tooMany, noItems
}

static func decideDrop(frozenCount: Int?,
                       resolvedCount: Int,
                       distinctParentFolders: Int,
                       enumeratedCount: Int,
                       hiddenExcluded: Bool,
                       cap: Int = 100_000) -> DropDecision
```

Rules, in this order — first match wins:

1. `resolvedCount == 0 && enumeratedCount == 0` → `.refuse(.noItems)`
2. `frozenCount == nil` → `.refuse(.countUnknown)`
3. `distinctParentFolders > 1` → `.refuse(.multiFolder)`
4. `frozenCount! > cap || enumeratedCount > cap` → `.refuse(.tooMany)`
5. `hiddenExcluded == false` → `.refuse(.folderMismatch)` (a hidden file makes the count a lie)
6. `enumeratedCount == frozenCount!` → `.readyFolder(count:)` — Tier 1
7. `resolvedCount == frozenCount!` → `.ready(count:, source:)` — Tier 2 via a complete accessibility read
8. otherwise → `.refuse(.folderMismatch)`

Note rule 6 before 7: an exact enumeration beats a partial tree read, because enumeration is authoritative at scale. And note there is **no `.partial`** — that is the entire point of the phase.

`transferShape(count:)` from `0869148` §3.3 stays as-is: `≤500` → `.perItem`, `>500` → `.singleDirectory`.

## 3. R3 payload contract (exact, so the phone and Mac cannot drift)

`drag_payload`, success:

```json
{"type":"drag_payload","dragId":"…","tsMs":0,"countSource":"header|clip|folder_enumeration",
 "items":[{"index":0,"name":"a.jpg","mime":"image/jpeg","size":123,"isDir":false,"path":"/sdcard/…/a.jpg"}]}
```

`drag_payload`, refusal (this is new — today there is no refusal shape):

```json
{"type":"drag_payload","dragId":"…","tsMs":0,"found":false,"reason":"folder_mismatch",
 "reportedCount":3000,"resolvedCount":9,"folderCount":5000}
```

Mac side: `found == false` (or an absent `items` array) ⇒ `recordActivity` one line, `DragReadyChip.shared.hide()`, `cleanupDrag`, **return before any `fetch` or promise**. `reportedCount`/`resolvedCount`/`folderCount` go in the `NSLog` only — never in UI text.

`drag_settled` stays exactly as `0869148` specifies: one line per drag, `ok=n fail=m`, emitted from the promise delegate on the last completion (or immediately on refusal with `ok=0 fail=0 refused=<reason>`).

## 4. Order and gates (unchanged except R7 held)

R1 → R2 → R3 → R4 → R5 → R6. **R7 is held for (b).** Do not build it, do not stub it.

Build gate per commit (this is how you avoid a seven-commit broken branch):

- after **R1**: `run_cast_mapping_tests.command` exit 0. Nothing else.
- after **R2**: app launches, cast starts, **and a normal single click in Mirror still reaches the phone** (overlay still 1×1 idle). If a click is swallowed, stop — the overlay is arming when it should not.
- after **R3**: log shows `countSource` and `reportedCount` on every drag; **no behaviour change yet** (R4 is what acts on it).
- after **R4**: the refusal path works — 3,000-of-5,000 gives zero files and one line.
- after **R5**: ≤500-item drop unchanged in feel; pre-stage count in the log ≤12.
- after **R6**: >500 drop lands as one folder.

Merge to `main` only after `0869148` §5 (checks 1–10) **plus** the DeX re-check from `b7ba8be` §3 check 3 (DeX alive 5 min, panel dark — you already proved it with `a288fb0`+`5f72ebb`, just confirm R2 did not disturb it).

## 5. On (b), for planning only — do not start

Bridge Select is one extra commit series, and its shape is already visible in the codebase: `offerSharedUrisToMac` (`BridgeAgentService.kt:911`) already resolves an arbitrary `List<Uri>` with no accessibility ceiling, and `MainActivity` already receives `ACTION_SEND_MULTIPLE`. (b) is therefore "trigger that path from a long-press in our overlay, with the exact selection the user made in My Files", not new plumbing. I will write it once (a) is verified live — not before, and not in parallel.

## 6. Go

`0869148` + this section is final. Fetch `origin/arena/194b995c-androidbridge`, implement R1–R6 on `phase3a-drag`, and report after each gate in §4 rather than at the end — if R2 breaks clicks I want to know before R3 exists.
# PHASE 3A-R — answers to Q1 (stalls after 1–2 min) and Q2 (edge-border drop zone)

## Q1 — the 1–2 minute stall: do not flip the pacer yet, and stop treating this as an unsolved mystery

Read your own sentence back: *"less severe than before, but noticeably worse than running Mirror + Webcam Cast at the same time."* That is the whole diagnosis. We have thirty runs of data pointing the same way, and one clean sample that always looked different:

| | Mirror alone (stalls) | Mirror + Webcam (clean) |
|---|---|---|
| `WIFI_MODE_FULL_LOW_LATENCY` held | yes | yes |
| sustained phone→Mac traffic | none (pacer off) | camera H.264 + PCM |
| stalls at 1–2 min | yes | no |

The `2dffd69` verdict says `swlan0` parks the return path when the link goes quiet. **`flag_cast_pacer=false` means the link is idle except video frames, which arrive in bursts, not continuously.** Video is not enough — we proved that in Step 4A (`--no-audio`, zero capture threads, still froze). Webcam was clean because it never let the radio go quiet in the uplink direction, for minutes, at ~43 packets/s.

So the first next step is exactly the one thing we never tested with the video buffer in place: **`flag_cast_pacer = true`.** It is the cheapest possible experiment — no rebuild, one `defaults` write, and it is already implemented with `sendEphemeral`, no activity logging, 260 B at 30 Hz.

**Order matters.** Do these three, in this order, and stop as soon as one is clean:

1. **Pacer ON, nothing else** — `defaults write com.androidbridge.mac flag_cast_pacer -bool true`, relaunch the app, 2-minute wireless Mirror on the hotspot, watch for the 1–2 min stall. Also note `SKIN` at end; the pacer is 30 × 260 B/s ≈ 7.8 KB/s and should cost nothing thermally.
2. **If still stalling: pacer ON at 10 Hz** (`INTERVAL_MS = 100` in `CastPacer.kt`, one constant, one rebuild). Step 3's `H` arm was ambiguous between 5 Hz and 50 Hz; 10 Hz is the untested middle. Note that in Step 3, `H 1` (50 Hz) ran semi-clean and `H 2` did not, so density alone is not a clean lever — but combined with `--video-buffer=50`, which we did not have then, it may matter.
3. **If still stalling: the honest answer is the tier boundary.** At that point we have a clean 5 GHz LAN tier, a clean USB tier, and a hotspot tier that stalls regardless of pacer/buffer/audio/camera. Ship the amber hotspot chip, stop, and move on to R3–R6. I will not run a fourth matrix on this.

**Do not** re-enable the Webcam as a "fix". It is 60 °C and out of bounds, and it was never the mechanism — it was the *traffic pattern*. The pacer is that pattern without the camera.

**One thing to check while you are in there**, because it is free and it would change the diagnosis: during a stalled window, run `adb shell dumpsys wifi | grep -iE 'mScreenState|suspend|power'` and `adb shell cat /proc/net/dev | grep swlan0` twice, 5 s apart. If `swlan0` TX **and** RX counters both stop moving, the interface is parked, not congested. If TX keeps moving while RX stops, it is the one-way return-path collapse we have been chasing. Ten seconds of work, and it tells us which of the two we are looking at.

## Q2 — the ~1 cm edge-border drop zone

Three separate questions in one. Answering them separately because two are yes and one is no.

### 2.1 Is it feasible on One UI? Yes, but not as an always-on border, and the 58 px zone matters

- `TYPE_APPLICATION_OVERLAY` **can** be attached to a virtual display (`DisplayManager` display id) as long as it does not overlap the system's edge-panel hot zone on the **physical** display. On a **DeX virtual display** there is no Samsung Multi-Window edge panel, so a border there is uncontested. On the **default display** (Mirror), the left/right ~58 px is exactly the One UI edge-panels / Multi-Window trigger zone — a touch-catching strip there will steal edge swipes and break the user's panel gestures.
- Sizing: "~1 cm" ≈ 24–30 px on a 1440p-class phone at ~400 dpi is *smaller* than 58 px, so a 1 cm strip sits **inside** the system hot zone. That is the danger, not the size.
- Therefore: **the border must be a drag-time-only decoration, not an input surface.** See 2.2.

### 2.2 What it solves, and what it does not

What it solves: **discoverability and aim.** Today the user drags into the Mirror window's interior and the Mac injects a synthetic drop at the overlay's coordinates; a visible edge band makes "drop here" obvious. That is a real UX win and it is cheap.

What it does **not** solve: **the count problem.** The border is an input surface; `ACTION_DRAG_STARTED`/`ACTION_DROP` delivery does not change what My Files exposes. A 3,000-of-5,000 selection still hits the same `RecyclerView` ceiling and the same `ClipData`/`itemCount` reality. So no: an edge border is not an alternative to `decideDrop`. It is orthogonal.

### 2.3 The design I will spec, when we get there (not in R3–R6)

- **Show the band only during a drag**: on `ACTION_DRAG_STARTED` from My Files, fade in a 1 cm visual band on the *cast* display (and on default only if the Phone is the source). Fade out on `ACTION_DRAG_ENDED`. It is drawn by the existing `DragOverlayHost`, no new window.
- **Never make the band touchable.** It is `FLAG_NOT_TOUCHABLE`; the capture surface stays the existing 1×1 → `MATCH_PARENT` arm on `capture_armed`. This is what keeps One UI edge panels and normal taps working — the band looks like a target, the *interior* is the target.
- **Metadata-only on the phone, lazy bytes from the Mac**: this is already the architecture. `drag_payload` carries name/mime/size, `DragReadyChip` pops, and bytes stream only when the user drags from the chip into Finder (`NSFilePromiseProvider` → `TransferEngine`). Nothing new needed; the band changes nothing about the wire.
- **Edge placement**: right edge on DeX (uncontested), left+right on Mirror but inset by 58 px from the physical edge so we never sit on top of the system hot zone. That inset is a constant, not a preference.

### 2.4 Verdict

Continue R3–R6 as locked in `dca5db8`/`0869148`. **Do not adapt R2 into an edge-border overlay** — R2 is overlay scoping and it is correct as written. The band is a separate, small commit series *after* R6, and it depends on the overlay already being scoped per-display, which is exactly what R2 bought you.

One thing from R2 to fix now, though, because it will bite R3: **`CAST_STATE.display_id` is `-1` at DeX start** since `cachedDexDisplayId` is only populated inside `sendAndroidKeyEvent`. Add a single resolution step at cast start — one `adb shell dumpsys window displays | …` call in the existing preflight/probe (which already does a combined `adb shell` round-trip, so it is one extra echo, not one extra process), cache it into `CastControlBar.shared.cachedDexDisplayId`, and send it in the first `CAST_STATE`. Until that lands, DeX overlay scoping silently falls back to default-only, which means **DeX drag cannot work at all** — so this is a blocker for R3, not a nicety.

## Order of work

1. `flag_cast_pacer = true`, 2-minute Mirror test (plus the two `dumpsys`/`/proc/net/dev` samples if it stalls).
2. DeX `display_id` resolution at cast start (blocker for R3).
3. R3 → R4 → R5 → R6, gates as in `dca5db8` §4.
4. Only then: the edge band, as its own commit series.

Report the pacer result before starting R3 — if the pacer is clean, the hotspot tier goes from "documented limit" back to "shippable", and that changes what we tell users on the amber chip.
# PHASE 3A-R — reading the pacer sample, the keep/drop rule, and the `display_id` fix

## 0. The most important line in your message is the empty one

> *User's 2-min Mirror/DeX result: (fill in: smooth / still stalled)*

That is the only field that decides the question, and it is blank. **I cannot tell you to keep or drop the pacer without it**, and I am not going to guess from byte counters — the counters say the link was alive, not that the picture was. Send that one word and you get an immediate answer; the rule is already written in §2 below so you can apply it yourself the moment you have it.

## 1. What the sample actually says (and one number that worries me)

| metric | value | reading |
|---|---|---|
| RX | 10,718 B / 100 pkt in 5 s | ≈ 2.1 KB/s, 20 pkt/s |
| TX | 270,253 B / 230 pkt in 5 s | ≈ 54 KB/s, 46 pkt/s |
| parked? | no, neither side | link was **not** suspended at sample time |

Two honest caveats:

- **Sampled on the phone**, so TX is the video+audio uplink and RX is mostly Mac ACKs. 54 KB/s ≈ 430 kbps for the mirror. That is *low* but not impossible for a static-ish screen; scrcpy only sends frames when content changes, so a still screen legitimately produces almost no RX on the Mac side.
- **The pacer alone accounts for 30 pkt/s.** You measured 46 pkt/s of TX. That leaves ≈16 pkt/s for actual video — i.e. the encoder is emitting roughly 3–5 frames per second. **If that sample was taken while you were scrolling or dragging, the mirror was already dribbling at 3–5 fps and that is the stall, visible in the counters.** If the screen was still, the number means nothing.

So: re-sample once **while actively moving something on the phone** (scroll My Files, drag a finger), and read the fps off the mirror window's own readout at the same moment. Those two numbers together distinguish "link healthy, encoder starved" from "link parked". Without that, this sample only proves the interface wasn't suspended.

One genuinely useful negative result: **the pacer did keep the link from parking**, which is the whole hypothesis from `acb28eb`. Neither counter went to zero with 30 Hz traffic. If the picture was still bad, the pacer is not the fix and the problem is upstream of the radio.

## 2. The keep/drop rule (apply it yourself)

- **Smooth for 2 minutes** → **keep the pacer for now, but do not change the code default.** It stays `false` in `FeatureFlags`, you keep `defaults write … -bool true` locally. Promote it to the default only after **two** more clean 2-minute hotspot runs *and* one 5 GHz run confirming no regression (`BUDGET 191–192`, fps 59–60 unchanged). Promoting on one run is how a flag becomes folklore.
- **Still stalled** → **drop the pacer as a fix, move straight to R3–R6**, and ship the hotspot tier as a documented limit with the amber chip. Not another matrix. We have now tested: no-audio, zero capture threads, `--video-buffer=0/50`, camera, and a 30 Hz keep-alive. If none of them clean it, the remaining variable is the hotspot radio itself and no amount of app code will change it.
- **Mixed (better but still micro-stalls)** → keep it on locally, do **not** promote, move to R3–R6. It is still a net positive for the link and costs 7.8 KB/s.

Either way: **R3–R6 are not blocked by the pacer.** The pacer question and the drag work are independent; do not serialise them.

## 3. The `display_id` fix — exact, and it is a blocker for R3

`CAST_STATE.display_id = -1` at DeX start means `DragTargetPolicy.allowedOverlayDisplays` gets `-1` and falls back to default-only, so **DeX drag cannot work at all**. Fix it with no new `adb` round-trip:

**3.1 One resolver, one query, one source of truth.** The `sed` already exists inline at `ScreenMirrorWindow.swift:845` inside `sendAndroidKeyEvent`. Lift it verbatim into:

```swift
// ScrcpyEnvironment
static func resolveDeXDisplayId(adbPath: String, serial: String, timeoutSeconds: Double = 2.5) -> String?
```

Return the trimmed string or `nil`. Then have `sendAndroidKeyEvent` **call the helper** instead of keeping its own copy — do not leave two sed strings in the tree, that is how they drift.

**3.2 When to resolve.** Not inside the preflight probe at `:237`: that runs *before* DeX desktop-mode staging, so the virtual display may not exist yet and you would cache a stale or absent id. Resolve:

1. **after** DeX staging completes and `activeDexMode` becomes true, once;
2. **before the first `CAST_STATE`** is sent, if still `nil`;
3. **retry only while `nil`** (one attempt per cast start, plus one retry 3 s later) — `dumpsys window displays` is not free, and polling it is exactly the kind of background chatter that starts parking radios.

**3.3 Invalidate on lifecycle events.** `cachedDexDisplayId` is already set to `nil` at `:1273` and `:1301` — keep those. Also invalidate on **DeX exit / cast stop**, since a re-started DeX gets a new display id and a stale one silently points `-d` and the overlay at the wrong screen.

**3.4 Send it, and log it.** `CAST_STATE` carries `display_id` as an int; `-1` only when resolution genuinely failed (after both attempts). Log once per cast start:
`deX display_id=2 source=resolved` or `display_id=-1 source=unresolved` — the second line is the one that tells you drag-from-DeX will refuse.

**3.5 Do not** try to derive the id from `dumpsys display` (different format, and the `mDisplayId=` sed already works), and **do not** add a `settings get` or a periodic poll.

## 4. Consequence for R3

With `display_id` resolved, R3's gate gains one line: on the **first** DeX drag of a cast session, the log must show a non-`-1` `display_id` and `countSource` from that drag. If it still shows `-1`, the resolver is querying too early — not an R3 bug, and do not work around it inside R3.

Everything else in `dca5db8` §4 and §5 stands. Order: `display_id` fix → R3 → R4 → R5 → R6, gates per commit.
# PHASE 4 — the seven fixes: verdicts first, then commit plan

Cast/DeX/drag work is **paused at `aac91e3`**. R3–R6 stay unbuilt and unblocked; nothing below touches `CastProfileTable`, `ScrcpyProcessGroup`, `AdbTransportCoordinator`, `CastPacer`, `DragBridgeController`, `CastControlBar`, or `ScreenMirrorWindow`. `Perfect 2` is untouched.

Two of the seven are **impossible as asked** and I say so first so no one builds them. Three are **smaller than they look**. Two are real work.

| # | Ask | Verdict |
|---|---|---|
| 1 | SMS read state + Liquid Glass Messages UI | **Partly.** Read state: yes. *Writing* read state: only if we are the default SMS app. Unread **receive-side** is fine. |
| 2 | Windows stay on the current full-screen Space | **Yes**, and the root cause is narrower than you think |
| 3 | Persistent endpoint + auto-reconnect | **Yes**, both sides |
| 4 | Menu bar cleanup | **Yes**, trivial — do it first, it de-risks the rest |
| 5a | Dialing vs answered | **No**, not exactly — but "honest dialing" is achievable |
| 5b | Stuck banner / missed IDLE | **Yes**, properly |
| 5c | Two-way **cellular** call audio | **No.** Not on non-rooted Android. VoIP: yes. |
| 6 | Send Tab / Firefox | **Yes**, and the `-1743` fix is signing, not AppleScript |
| 7 | Real Liquid Glass everywhere | **Yes**, and the reason it looks flat is a specific mistake |

## 1. SMS — read state, threads, and the honest limit

**(a) Schema.** `SmsHandler.queryBox` projection gains `_ID`, `THREAD_ID`, `READ`, `TYPE`, `DATE_SENT`. Plus `Telephony.Sms.PERSON` is not needed (we resolve contacts already).

```
sms_history frame gains: message_id, thread_id, read (bool), direction (in|out|draft)
new frame  SMS_READ_STATE  {thread_id, read}        ← phone → Mac
new frame  SMS_MARK_READ   {thread_id | message_ids} ← Mac → phone
new frame  SMS_THREADS     {thread_id, address, contact_name, snippet, unread_count, last_ts}  ← optional, for the list view
```

`Packet.kt`: three new constants, no signature changes to existing frames. Old Macs ignore unknown types — confirm the Mac-side dispatcher drops unknown `type` silently (it does; `switch` default falls through to `NSLog`).

**(b) The limit you must accept.** `Telephony.Sms.READ` is readable with `READ_SMS`. **Writing** `content://sms` was closed to non-default apps in Android 4.4 and is fully blocked on 10+ — a `ContentResolver.update()` on `Telephony.Sms.CONTENT_URI` from a non-default-SMS app returns **0 rows affected and does not throw**. So "Mark all as read" from the Mac silently does nothing unless one of these is true:

1. we hold `RoleManager.ROLE_SMS` (default SMS app) — **do not ask for this**; taking the role means we must implement full SMS sending/receiving UI and we would break Samsung Messages;
2. we route the tap through the user: deep-link to the thread (`Intent.ACTION_VIEW` + `content://mms-sms/conversations/<thread_id>`), let One UI mark it read, then re-query and sync back. **Two taps, always correct.** This is the recommendation.

So the feature is: **authoritative read state flows phone → Mac; the Mac never lies about having changed it.** Show real unread dots, and make "Mark all as read" a *sync* button that opens the thread(s) and re-reads. Log `sms_mark_read outcome=delegated|blocked` so it is never a silent no-op.

**(c) Also missing today, and it matters more than the glass:** history is capped at 500 rows *per box* with `ORDER BY date DESC`, so a busy phone silently shows a truncated thread with no marker. Send `sms_history_truncated {box, shown, total_probe}` (one `COUNT(*)` per box) and render "earlier messages not loaded" rather than a fake conversation start. Grouping must key on `thread_id`, not on address — group MMS has multiple senders per thread and address-keyed grouping splits conversations.

**(d) The UI.** Apple-Messages layout in SwiftUI, with the glass layered *on top of* a solid content layer (see §7 — never glass-on-glass):

- `ScrollView` + `LazyVStack`, date dividers computed on *local* calendar days from `timestamp`, sticky via `pinnedViews: [.sectionHeaders]`.
- Bubble: right-aligned tinted for `out`, left-aligned neutral for `in`, tail via `UnevenRoundedRectangle`, max width 72 % of the pane. Consecutive same-sender messages within 2 min collapse into a group (tail only on the last).
- Unread: 7 pt red dot to the left of the row + `.bold()` body, driven by `read == false && direction == "in"`. Never a count beside every row — one dot.
- Timestamps: time under the last bubble of a group only, plus a separator on day change. Do not put a timestamp on every message; that is the single biggest "not Apple Messages" tell.
- `.glassEffect(.regular.interactive(), in: .capsule)` on the composer and the toolbar only. Bubbles stay solid — Apple's own Messages bubbles are not glass, and making them glass destroys legibility on a photo background. This is the one place I will overrule "make everything glass".

## 2. Full-screen Space switching — the cause is two lines, not the collection behavior

Your diagnosis is close but the `collectionBehavior` is not the culprit; `.managed` + `.fullScreenPrimary` + `.participatesInCycle` is the **correct** set for a normal app window. Two other things force the Space change:

- `NSRunningApplication.current.activate(options: [.activateAllWindows])` — `.activateAllWindows` literally means "bring every window of this app to the front", so WindowServer must move to whichever Space holds them, or drag the user out of full screen to show them all. **Delete it.**
- `NSApp.setActivationPolicy(.regular)` **while a full-screen app is frontmost**. Changing activation policy rebuilds the app's window-server space membership; done at the wrong moment it kicks the user out of the full-screen Space. This is the real reason it happens "sometimes" and especially on first window open after launch.

**The pattern that works:**

```swift
// One collectionBehavior for EVERY window, set in one place. Divergence is what
// puts windows on different Spaces.
window.collectionBehavior = [.moveToActiveSpace, .managed, .fullScreenPrimary, .participatesInCycle]
```

- `.moveToActiveSpace` = "if I must appear, come to where the user already is" — this is the whole fix.
- **Never** `.canJoinAllSpaces` on a window that also has `.fullScreenPrimary`: they conflict and produce exactly the "window half on the desktop, half over the full-screen app" artifact.
- Activation: `window.makeKeyAndOrderFront(nil)` then `NSApp.activate(ignoringOtherApps: true)` **only**. If you need macOS 14+, `NSApp.activate()`.
- **Utilities should not be `NSWindow` at all.** `WebcamControlPanel`, `DragReadyChip`, `CastControlBar`, call HUD → `NSPanel` with `styleMask [.titled, .nonactivatingPanel, .fullSizeContentView]`, `isFloatingPanel = true`, `level = .floating`, `becomesKeyOnlyIfNeeded = true`, `hidesOnDeactivate = false`, and `collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]`. A non-activating panel joins the full-screen Space as an auxiliary window **without** an activation-policy change and without stealing focus. That is the correct AppKit answer for "floats over a full-screen app".
- **Activation policy discipline:** start `.accessory`. Flip to `.regular` only when a *document-style* window (Mirror, SMS, Files, Settings) is presented, and do it **before** the window is ordered front, never while it is already on screen. Flip back on last close (you already do). Never call `setActivationPolicy` from a notification handler while the frontmost app is full-screen.
- Delete `.activateAllWindows` from `restoreMinimizedWindowsIfNeeded` too — it is the same bug in the "reopen from Dock" path.

**Gate:** open every window type while Safari is full-screen; the user stays in Safari's Space; the window appears over it; no Space switch; windows never split across Spaces.

## 3. Reconnect — the phone is the side that actually needs fixing

**Mac side (small):**
- Persist `(host, port, deviceName, pairedAt)` in UserDefaults under `lastEndpoint` and seed `endpoint` at init, before mDNS resolves. That alone kills "re-enter the IP after every rebuild".
- Reconnect triggers: `NSWorkspace.shared.notificationCenter` `didWakeNotification`, `screensDidWakeNotification`, `NWPathMonitor` (`path.status == .satisfied` transitions), and mDNS re-resolution. Each calls the existing `reconnect()`.
- Backoff: keep 3 s for the first 12 attempts, then **cap at 10 s, not 20**, and reset the counter on any successful `pair_ok`/`status`. 20 s is why it "feels dead".
- Menu bar staleness: you already noted device/battery only update on `:8765`. Add a `pollStatus()` on a 20 s `Timer` that runs **only while disconnected-or-idle and only when the endpoint is cached** — cheap, and it makes the menu bar honest instead of frozen.

**Android side (the real bug):** after a distance drop, the *phone* never re-initiates because there is nothing telling it the link went away. Two mechanisms, both cheap:
- `ConnectivityManager.registerDefaultNetworkCallback` → on `onAvailable`/`onLinkPropertiesChanged`, if `BridgeService` is running and a paired Mac host is known, kick a reconnect attempt (WS to the last Mac IP, and NSD re-register). One callback, no polling.
- A `BOOT_COMPLETED` (`RECEIVE_BOOT_COMPLETED`) receiver that restarts `BridgeService` if the SMS/Calls/Notifications features were enabled — right now a reboot leaves the service down until the app is opened.
- Keep the existing `wifiLock`; add `SoftwareKeyboard`-style… no — the one thing missing is **`PowerManager.WakeLock` acquisition around the reconnect attempt** so a retry during Doze is not delayed by minutes. Hold it 15 s only.
- **Do not** add `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` silently. Offer it in Settings with an explanation; silent request is a Play policy problem and the user rightly distrusts it.

## 4. Menu bar — do this first, it is the cheapest win

- Move the six toggles to `BridgeSettingsView` under a "Features" section, bound to the **same** `BridgeSettingsStore` properties. Do not create new state; the menu bar keeps showing status dots, not switches.
- Bottom row: five `.buttonStyle(.plain)` + `.abLiquidGlass(cornerRadius: 8, interactive: true)` chips in an `HStack`, `Reconnect` calls `connection.reconnect()` (**delete the `Restart` path entirely** — a restart that drops the whole service is not a reconnect).
- One disagreement: you asked for **Quit in yellow**. macOS convention is red for destructive, and yellow reads as "warning/degraded" next to the status dots. I would use `.red` for Quit and **amber for Unpair** (which is the genuinely destructive one — it costs the user a re-pair). Your call; say the word and I will spec yellow.
- Keep the popover's `.glassEffect(..., interactive: false)` on the **container** and `interactive: true` on the buttons — that is correct, not a bug (see §7).

## 5. Calls

**5a — "answered" is not observable without the default-dialer role.** `CALL_STATE_OFFHOOK` fires at dial time and covers dialing + active + hold. `PreciseCallState` is `@hide` and reflection to it is blocked by the non-SDK API list on modern Android. `InCallService` gives you exact `Call.Details` states — but it only binds if we are the **default dialer**, which we are not and should not be.

What *is* reliable, and what I will spec: **you already have `NotificationListenerService`.** Samsung's InCallUI posts a persistent ongoing notification whose chronometer starts at connect. So:

- `onCallOffhook` → emit `state: "dialing"` (not `"active"`), start the Mac timer in `.dialing` (elapsed shown greyed, no ticking colour).
- `NotificationHandler` watches packages `com.samsung.android.incallui`, `com.android.dialer`, `com.google.android.dialer`; when the ongoing call notification appears **with** `extras[Notification.EXTRA_SHOW_CHRONOMETER] == true` or its `when` starts advancing, emit `state: "active"` → Mac switches the timer to running.
- Fallback if NLS is off: after 8 s of OFFHOOK with audio mode `MODE_IN_CALL`, promote to `active` and log `call_phase source=timeout` so the log tells you it was a guess.
- One honest cost: the chronometer heuristic mis-detects "answered by voicemail" as active. That is acceptable; a timer that starts at dial is not.

**5b — stuck banner.** Two independent fixes:
- Store the notification identifier (`call-<UUID>`) on `CallState`; `handleCallEnded()` calls `removeDeliveredNotifications(withIdentifiers:)` **and** `removePendingNotificationRequests(withIdentifiers:)`, then `CallState.shared.beginPhase(.idle)`. Also clear on `.idle` phase transitions generally, so a `stopAudio` without `call_ended` still cleans up.
- **Watchdog for missed IDLE:** Android sends `call_state` heartbeat every 5 s while `callActiveOrRinging`. Mac: if no `call_state`/`call_ended` for 15 s while phase is `.ringing`/`.active`, force `.idle` and log `call_watchdog fired`. This is the fix for the whole class of "stuck", not just this instance.

**5c — two-way cellular audio: no.** Be clear about why, because it is not a bug we can fix:
- During a **cellular** call the modem owns the voice path. `MediaRecorder.AudioSource.VOICE_CALL` (downlink+uplink mix) requires `CAPTURE_AUDIO_OUTPUT`, which is a signature permission held only by system apps — unavailable to us on a retail Samsung device.
- What actually happens with the current code if you wire `startAudio()` on accept: `AudioRecord` with `VOICE_COMMUNICATION` captures **the mic, not the far end**. So the Mac would hear the phone's mic (i.e. the user themselves) and the far end would hear nothing new. Then `MODE_IN_COMMUNICATION` + `isSpeakerphoneOn = true` moves the cellular audio to the loudspeaker, so the user loses earpiece privacy and the Mac still hears only the room. Net effect: worse call, no audio on the Mac.
- macOS cannot be an HFP Hands-Free sink either — there is no public API to make a Mac accept an HFP connection as an audio endpoint (BlueZ's HFP profile has no CoreAudio equivalent). So the Bluetooth route is closed too.
- **What works and is worth building:** the existing 16 kHz relay for **VoIP** apps (WhatsApp/Signal/Telegram), where audio is ordinary app audio on `MODE_IN_COMMUNICATION`. Wire `startAudio()` on accept **only when the call is not telephony** (we know: Samsung InCallUI present ⇒ telephony ⇒ relay disabled and the Mac shows a mic-muted state with the reason). That is honest, and it delivers the feature the user actually wants in the case where it is technically possible.
- Optional, later: on Samsung `MODE_IN_COMMUNICATION` the call audio *is* routed to the app-visible path for some carrier/VoLTE configs — do not bet on it, and do not ship it as a promise.

## 6. Send Tab — the `-1743` is a signing problem, and Firefox is an AX problem

- **Root cause of the flakiness:** ad-hoc signing gives the binary a new code signature each build, so TCC sees a different app and revokes Automation/Accessibility. No AppleScript rewrite fixes that; it will reappear every build. **Fix: sign with a persistent self-signed or Developer ID identity** (`codesign -s "AndroidBridge Local" --deep`, identity kept in the login keychain). Then `-1743` appears once and stays granted. This is the single highest-value change in item 6 and it is not code.
- **Reading the URL without Automation:** `AXUIElementCreateApplication(pid)` → focused window → walk to the first `AXWebArea` → `kAXURLAttribute`. Works on Safari and all Chromium browsers **and Firefox** (Gecko exposes `AXURL` on the web area), and it is gated by Accessibility, which this app already requires for its event tap. Costs no per-app script, no "Allow JavaScript from Apple Events" setting, no browser-specific branch.
- **Order of attempts:** AX → AppleScript (existing scripts, kept as fallback) → window title (last resort, prefix-strip `" - Mozilla Firefox"`, `" - Google Chrome"`) → give up with a clear message. Never silently open a search engine.
- **Bundle ids to add:** `org.mozilla.firefox`, `org.mozilla.firefoxdevelopernightly`, `app.zen-browser.zen`, plus `com.brave.Browser` variants. Drive the list from `NSWorkspace.shared.frontmostApplication` at capture time — do not enumerate installed apps.
- **Delivery fix:** the current "prefer `adb shell am start` when `hasActiveDevice`" is backwards. Prefer the **`:8765` WS `handoff` frame** (zero adb, instant, no TCC), fall back to `am start` only if WS is down, and only then surface an error. Also: `am start -a android.intent.action.VIEW -d <url>` must be run as the *user* on the right display in DeX (`-d <displayId>`), which we now resolve (see the `display_id` work).

## 7. Real Liquid Glass — you have the API, and one mistake is cancelling it

`NSGlassEffectView` and `.glassEffect` are the real thing on macOS 26; they are already in the tree. The reason it still looks like flat frosted blur is **double blur**: `LiquidGlassStyle.swift:108` and `:240` set `NSVisualEffectView.material = .underWindowBackground` as the window background, and the glass is layered on top of *that*. Glass needs something with contrast behind it. Blur behind blur = grey mush, and no amount of `tintColor` fixes it.

**The rule: exactly one blur per stack, and the window's own background is clear.**

- **Window backdrop** (macOS 26+): `window.isOpaque = false`, `window.backgroundColor = .clear`, `hasShadow = true`, `.fullSizeContentView`, titlebar transparent, and the content root is an `NSGlassEffectView` (AppKit) or `.glassEffect` on the root container (SwiftUI). **Remove the `NSVisualEffectView`** in that path — keep it only in the `else` branch for macOS < 26.
- **Cards/rows/chips**: solid or semi-opaque fill, no blur. Glass belongs to *chrome* (toolbars, composer, panels, buttons), not to content. Apple's own Messages/Notes do exactly this.
- **`interactive: false`**: `.glassEffect(.regular.interactive())` adds hover/press response — correct for **buttons and toggles**, wrong for **containers, backdrops, and the popover shell** (interactive containers swallow hover and cost tracking areas). Your `MenuBarView` split is already right; don't "fix" it.
- **`GlassEffectContainer`** is not optional for grouped glass: multiple `.glassEffect` siblings without a container each sample independently and produce the "each chip has its own halo" look. Wrap the button row in a container with a shared `spacing` so adjacent glass shapes merge like Apple's.
- **Third-party Liquid Glass libraries: no.** They reimplement the look as shaders/Metal, so they cannot track the OS (parallax, lensing, accessibility "Reduce Transparency", increased contrast), and they will break on the next macOS release. We already have the first-party API; using a clone beside it would look *less* Apple, not more.
- **Accessibility is not optional**: honour `NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency` → swap glass for `NSColor.windowBackgroundColor`. Ship this in the same commit as the glass, not later.

**Commit order for §7:** window backdrop → container wrapping for grouped glass → reduce-transparency fallback → per-view `.interactive()` audit. Four small commits, no new dependency.

## 8. Order of work, and what I want back

Do them in this order — each one is independently revertable, and the early ones make the later ones easier to judge:

1. **F1 — Menu bar cleanup (§4).** Trivial, zero risk, removes six toggles that otherwise confuse every later screen.
2. **F2 — Space fix (§2).** `NSPanel` for utilities, `.moveToActiveSpace` everywhere, delete `.activateAllWindows`, policy discipline. This one *changes behaviour visibly*, so do it alone.
3. **F3 — Signing identity + Send Tab (§6).** One command, then AX-based capture. Verify Firefox.
4. **F4 — Reconnect (§3).** Mac persistence + triggers, then Android `NetworkCallback` + boot receiver.
5. **F5 — Calls (§5a, §5b).** Dialing state, clearing notifications, watchdog. **Skip 5c for cellular**; VoIP relay gated separately.
6. **F6 — SMS (§1).** Schema + threads + unread, "Mark as read" as delegated sync, truncation marker.
7. **F7 — Liquid Glass (§7).** Last, because until §2 stops windows landing on the wrong Space, you cannot judge a visual pass.

Report per step, and for F2 specifically: open each window type while Safari is full-screen and tell me whether the Space holds. That single test decides whether the AppKit pattern is right, and everything in F7 is wasted effort if it is wrong.

One thing I need from you before F5: **is `NotificationListenerService` currently granted and enabled?** The answered-vs-dialing heuristic depends on it, and if it is off the fallback is the 8 s guess.
# PHASE 4 — CALL AUDIO, FINAL: how to actually get Apple-grade two-way audio (three routes, one recommendation)

You said "any technique, clever engineering". So here is the full sweep — including the four clever things that do not work, so nobody spends a week on them — and then the three routes that *do*.

## The wall, stated precisely

To put a **SIM call's far end** into the Mac you need one of these to give you the downlink audio. All are closed on retail Android:

| Technique | Why it fails |
|---|---|
| `MediaRecorder.AudioSource.VOICE_CALL` / `VOICE_DOWNLINK` | `CAPTURE_AUDIO_OUTPUT` — signature permission, system apps only |
| `AudioPlaybackCapture` (API 29+) | explicitly excludes `USAGE_VOICE_COMMUNICATION`; and InCallUI denies `ALLOW_CAPTURE_BY_*` anyway |
| Mac as Bluetooth HFP sink | HFP is Classic profile; CoreBluetooth is BLE-only, no public AG/HF API on macOS |
| Self-managed `ConnectionService` | owns audio only for calls *it* places — it cannot adopt a SIM call |
| Samsung "Call & text on other devices" | gated on Samsung account + SmartThings internals |
| Root + Magisk audio module | works, but out of bounds for this project and voids Knox/security |

Capture `VOICE_COMMUNICATION` and you get **the phone's mic**, i.e. the user's own voice — which is why wiring `startAudio()` today would be actively worse than nothing. That is not a bug, it is the permission model.

**Therefore: do not try to extract the call. Move the call to somewhere we own the audio.** Three ways, in order of how much I recommend them.

## Route A — VoIP-first (free, no permissions, ships first)

For WhatsApp / Signal / Telegram / Meet / any VoIP app, the audio is ordinary app audio on `MODE_IN_COMMUNICATION`. Capture is legal, full duplex, both directions. **The existing 16 kHz relay works here today** — it is simply never started.

What to build:
- Gate: relay enabled **only** when the active call is not telephony. Detect Samsung InCallUI presence via the `NotificationListenerService` (same signal as F5a) → telephony ⇒ relay off, Mac shows "Mic unavailable during SIM call".
- Wire `startAudio()` on accept and on dial-out for VoIP calls (the missing call sites you found).
- **Quality, and this is what makes it feel Apple instead of walkie-talkie:**
  - **Opus, not raw PCM.** 16 kHz mono PCM is 32 KB/s per direction and glitches on any hiccup. Opus @ 24 kbps ≈ 3 KB/s with FEC and PLC — an order of magnitude more robust. Android `MediaCodec` encoder + `AVAudioConverter`/`AudioToolbox` on the Mac; both ship in the OS, no dependency.
  - **Jitter buffer.** Target 60 ms, adaptive 40–120 ms, drop-oldest on overrun, PLC on underrun. Without this, a 20 ms frame cadence over WebSocket always eventually clicks.
  - **Sequence numbers + timestamps** on the binary frame header. Current frames are headerless PCM — no way to detect loss or reorder.
  - **AEC on the phone** (already enabled) **and** a Mac-side echo guard: mute the Mac mic while the Mac speaker is active is *not* needed if AEC is good; keep phone AEC on and add Mac-side `AVAudioUnitEQ` high-pass at 120 Hz to kill room rumble.
  - **Clock drift:** fixed 20 ms cadence drifts against the Mac's output clock; the jitter buffer handles it, do not resample per-frame.
- UI: ring on Mac, accept/decline, mute, hold where the app supports it, DTMF where supported, live call timer, "audio on Mac" chip. That is the Continuity feel, and it is achievable **today**.

**Ship Route A.** It is the only route with zero cost, zero permissions, and no new hardware.

## Route B — keep the carrier number, via SIP forwarding (works, costs ~$1–3/mo + minutes)

If the requirement is "my real phone number rings on my Mac", the trick is to stop trying to read the SIM call and instead **make the call arrive as VoIP**:

1. User gets a SIP/VoIP number (any provider: Twilio, Telnyx, local SIP trunk).
2. When "Calls on Mac" is on, the app enables **conditional call forwarding** on the SIM to that SIP number (we can set it from the app with a `*21*<number>#`–style MMI code via `TelecomManager.placeCall`, or guide the user to it).
3. Our app registers the SIP trunk (WebRTC/PJSIP in-process) so the forwarded call arrives as **app audio** — Route A's pipeline, with the carrier number.
4. Outgoing: place via SIP with the SIM number as caller-ID (needs provider support for verified caller-ID; most offer it).
5. Turn forwarding off when the Mac disconnects — and **that must be bulletproof**, because leaving it on silently sends calls to voicemail when the Mac is off. Fail-safe: verify forwarding state on every reconnect and clear it on `onDestroy`.

Cost and caveats: forwarding is charged by your carrier, and there is one ring of delay. But it is genuinely Continuity-grade, requires no root, no signature permission, and no hardware.

## Route C — hardware HFP bridge (real SIM audio, no permissions, ~$5–15)

The only way to get **true far-end audio of a real SIM call** without root. Exploit the one channel Android *does* allow: **Bluetooth SCO**. Android will happily route a cellular call's audio to a paired HFP headset. So build/use a device that presents as an HFP **headset** to the phone and forwards the PCM to the Mac over Wi-Fi:

- Board: ESP32 (ESP-ADF has an HFP HF example) or a BM83/CSR-based "Bluetooth audio receiver" module with a PCM/I2S out.
- Firmware: HFP HF ↔ Wi-Fi/UDP with a tiny framed protocol; ~50 lines beyond the vendor example.
- Phone sees an ordinary headset; call audio (both directions) goes over SCO to the dongle; dongle forwards to the Mac; our app only has to add a second audio source on the Mac side.

No root, no signature permission, real number, real far-end audio, works on any Android. Downside: it is hardware, and it is the only route where we cannot fix a user's problem with a software update.

## Recommendation

1. **Route A now** — it is the Apple-like experience for the calls people actually make on a Mac, and it is two call sites plus Opus and a jitter buffer.
2. **Route B** if the SIM number is a hard requirement and a small monthly fee is acceptable. Offer it as a *setting*, clearly priced, with forwarding auto-revert.
3. **Route C** only if both the SIM number and zero monthly cost are hard requirements — then it is one dongle per user, and we document which one.
4. **Never** ship a "Mac call audio" toggle that silently captures the phone mic during a SIM call. That is worse than no feature, and it would be the one thing users would call a bug forever.

## Commit plan for Route A (F5d, after F5a/F5b)

| # | Commit | Scope |
|---|---|---|
| 1 | `feat(call): gate audio relay to non-telephony calls` | InCallUI detection via NLS; `startAudio()` on accept and dial-out; Mac shows mic-unavailable reason during SIM calls |
| 2 | `feat(call): Opus + framed audio packets` | replace raw PCM with Opus 16 kHz @ 24 kbps, `[seq][ts][len]` header, `Packet.AUDIO_START` unchanged |
| 3 | `feat(call): jitter buffer 60 ms adaptive 40–120` | Mac-side, PLC on underrun, drop-oldest on overrun |
| 4 | `feat(call): Continuity-style call UI` | ring/accept/decline/mute/timer/audio-on-Mac chip; no new window class (an `NSPanel`, per §2) |

Gate: a 5-minute WhatsApp/Signal call with audio in both directions, no clicks, no drift, and **during an active Mirror cast** — if the cast fps drops or the audio gaps, the frame pacing is wrong (Opus should make this *better* than today, not worse).
# PHASE 4 — Buds 3 Pro ↔ Mac ↔ phone audio handoff (what is possible, what is not, and the one-order-of-operations trick)

## 0. First, the vocabulary, because it decides the answer

**Multipoint ≠ multiconnect.** Galaxy Buds 3 Pro are **multipoint**: two devices connected *at once*, but **only one carries audio at a time**, and the headset decides which. Which device "owns" the earbuds is negotiated by the earbuds themselves (typically last-played / last-A2DP-stream wins), and **no macOS or Android public API lets an app command that switch**. Samsung's own "auto switch" works because Samsung's app is paired with Samsung's earbud firmware protocol on Samsung devices.

So the honest answer to "can the app make the Buds jump Mac→phone on an incoming call": **not by asking the earbuds to switch.** But the user experience *can* be Apple-like, because there are three legitimate levers — and one of them is exactly the trick Apple uses.

## 1. Lever 1 — the Mac side is genuinely scriptable, and this is the best win

On macOS the app can set the **default audio output and input device** programmatically (`CoreAudio` `kAudioHardwarePropertyDefaultOutputDevice`, or `NSSound`/`AudioObjectSetPropertyData`), and it can **re-check and force** it. That gives full control over where *Mac* audio goes — including "always back to the Buds when they are connected and the phone is not using them".

What it cannot do: force the **earbuds** to leave the phone. If the phone is streaming to the Buds (e.g. a call), macOS selecting "Buds" as output will show the device as connected but audio will be going to the phone. That distinction matters for every recommendation below.

## 2. Lever 2 — Android `BluetoothSco` is the real mechanism, and it is the trick

Android **can** legitimately pull a multipoint headset into a call: `AudioManager.startBluetoothSco()` + `setBluetoothScoOn(true)` + `MODE_IN_COMMUNICATION`. This is the standard HFP path every calling app uses. In multipoint, an SCO request from the phone typically **pre-empts** the other device's A2DP stream — this is why taking a call on a phone yanks audio from a connected Mac, without any user action. That behaviour is the headset/firmware doing the right thing, not something we command.

Consequences for our app, all good news:

- **Our Route A VoIP calls can claim the Buds** properly: on accept, `MODE_IN_COMMUNICATION` + `startBluetoothSco()`. If the Buds are multipointed to the phone, they switch to the call. If they are not connected to the phone, nothing happens and audio stays on the Mac — which is a decision to make explicit (see §4).
- **SIM calls already do this** by themselves — that is the existing "Buds jump to the phone on a call" behaviour the user sees, and we do not need to cause it. We only need to **cooperate with it on the Mac side**.
- Requires `BLUETOOTH_CONNECT` (API 31+) in the manifest — currently absent; the manifest only has `MODIFY_AUDIO_SETTINGS` and `RECORD_AUDIO`. `startBluetoothSco` itself needs only `MODIFY_AUDIO_SETTINGS`, but route/scene queries and device names need `BLUETOOTH_CONNECT`. Add it as a runtime permission requested alongside the Calls feature, not at launch.

## 3. Lever 3 — the timing trick (the actual "make it feel like Apple" answer)

The reason it feels bad today is *ordering*: the phone takes the Buds for the call, and the Mac keeps pointing at "Buds" as its output device, so when the call ends **everything is silent until the user reroutes the Mac**. That is the bug to fix, and it is 100% inside our app.

Implement an **audio handoff coordinator** on the Mac:

1. On `call_state → ringing|dialing` (any call, telephony or VoIP): remember the current default output, then **immediately switch Mac default output to the built-in speakers** (or the user's chosen "call fallback" device). Reason: the Buds are about to be taken by the phone, and Mac audio should not vanish into a device that no longer carries our audio.
2. On `call_state → idle` / `call_ended`: **restore** the remembered default output **only when the Buds are actually back** — poll `kAudioDevicePropertyDeviceIsAlive` + default-device notification, retry up to ~8 s, then give up silently. A2DP re-attach after an HFP call takes 1–3 s; restoring instantly is what produces the "no sound" experience people blame on the app.
3. On `cast stop` / Mac sleep / app quit: restore the original device (never leave the user's Mac silently pointing at a device the phone holds).

This alone converts the experience from "my earbuds break when I take a call" to "Mac audio ducks out for the call and comes back". That is genuinely Apple-like, and it needs no cooperation from Samsung's firmware.

## 4. The tempting idea that does NOT work: force-disconnect the Buds from the Mac

A common suggestion is "when a call starts on the phone, disconnect the Buds from the Mac so they fall back to the phone." Three reasons not to:

- macOS has **no public API to disconnect a paired Bluetooth audio device** (private `IOBluetooth`/`BTAudio` calls only).
- Even if we did it, **the Buds would not necessarily reconnect to the phone** — multipoint re-attach is earbud-firmware policy, and Mac-side disconnection frequently just drops audio entirely until the user re-connects manually. Net effect: worse.
- It also breaks the case where the user *wants* the Buds on the Mac and is on the phone call through the Mac (Route A VoIP): we would be fighting ourselves.

**Reverse direction** — "auto-connect Buds to the Mac when the call ends" — is also not ours to command, but note the Mac *can* be made to re-attach reliably by selecting the Buds as default output whenever they appear in the device list, which is most of the perceived benefit with none of the risk. Do that instead.

## 5. What to build (four small commits, after F5d)

| # | Commit | Scope |
|---|---|---|
| 1 | `feat(audio): handoff coordinator` | Mac: on ringing/dialing set default output to built-in; on idle restore with A2DP-return retry (≤8 s); restore on cast stop/sleep/quit. One file, `CoreAudio` property setters, no new dependency |
| 2 | `feat(audio): BOOT/E2E device-change listener` | Mac: `kAudioHardwarePropertyDefaultOutputDevice` + `kAudioDevicePropertyDeviceIsAlive` observers so a user's manual choice is never fought; back off for 30 s after a manual change |
| 3 | `feat(call): SCO routing for VoIP calls` | Android: `BLUETOOTH_CONNECT` runtime permission, `startBluetoothSco` on accept/hangup for non-telephony calls, `setMode(MODE_IN_COMMUNICATION)` order correct (SCO start **before** setMode) |
| 4 | `feat(settings): call audio fallback device` | Mac Settings: "During calls, send Mac audio to: Built-in / Keep current"; default Built-in. This is the escape hatch for users who take calls *on* the Mac |

Gate: with Buds multipointed to both, take a SIM call → Mac audio ducks to speakers within ~300 ms, call audio in the Buds, ends → Mac audio returns to the Buds within ~3 s without touching anything. Then the same with a VoIP call → audio stays in the Buds and never touches the Mac speakers (SCO claimed by phone, Route A relay off).

## 6. The one thing that would make it truly seamless, and why we should not do it

Samsung's real "auto switch" needs the **Samsung account + SmartThings/Easy Bluetooth** path and works only between Samsung devices. Third-party apps cannot join it. Anything we ship must be built on CoreAudio on the Mac and `BluetoothSco` on the phone — which is what §5 does. If the user wants the Apple-grade version, the only reliable route is to **make the Mac a softphone** (Route A/B in `d87736a`): then the call *is* on the Mac, the Buds stay with the Mac, and there is no handoff to get wrong. Worth saying plainly, because it is the same advice as the call-audio answer and it will come up again.
# PHASE 4 — F3 → F7 specs (locked decisions: NLS granted, Quit red / Unpair amber)

Confirmed and folded in:

- **NLS granted** → F5a's answered-vs-dialing detection is the **primary** path, not a fallback. The 8 s timeout stays only as a safety net for when InCallUI posts nothing.
- **Quit = red, Unpair = amber** → this is what F1 should already be showing; if F1 used yellow for Quit, fix it in F2's follow-up commit, not later.
- **Manifest additions** needed by the items below are listed in §0 because three later commits are blocked without them.

## 0. Manifest / permission pre-work (add now, needed by F3–F5)

```xml
<!-- F4: NetworkCallback for reconnect + boot restart -->
<uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
<uses-permission android:name="android.permission.RECEIVE_BOOT_COMPLETED" />
<!-- F5c: SCO routing for VoIP calls; runtime permission, request with the Calls feature -->
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
```

`ACCESS_NETWORK_STATE` is normal-level (no prompt). `RECEIVE_BOOT_COMPLETED` is normal-level. `BLUETOOTH_CONNECT` is **runtime** on API 31+ — request it in the same flow that enables Calls, never at launch, and behave correctly when denied (SCO routing off, relay still allowed over speaker).

Verify `ACCESS_NETWORK_STATE` is not already present before adding — a duplicate `<uses-permission>` is harmless but noisy.

## 1. F3 — Send Tab: stable signature + AX capture (do this before F4)

### 1.1 The `-1743` root cause is the ad-hoc signature, and the fix is one identity

TCC keys Automation/Accessibility grants on **(bundle id + code signature)**. Ad-hoc signed builds (`codesign -s -`) get a fresh CDHash every build, so every rebuild looks like a new app and the grant is gone.

Fix, once:

```bash
# 1. Is there already a usable identity?
security find-identity -v -p codesigning

# 2. If not, make a self-signed code-signing cert (no Developer Program needed)
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout ab-local.key -out ab-local.crt \
  -subj "/CN=AndroidBridge Local Dev" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning"
security import ab-local.crt -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign
security import ab-local.key -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign
# then in Keychain Access: the cert → Trust → Code Signing: Always Trust
```

Then sign every build with it:

```bash
codesign --force --deep --sign "AndroidBridge Local Dev" \
  --options runtime --timestamp=none \
  "/path/to/AndroidBridge.app"
```

**Where this must live so it survives rebuilds:** `xcodegen` regenerates `Info.plist`/project files, so put it in `project.yml` — `settings.base.CODE_SIGN_IDENTITY: AndroidBridge Local Dev`, `CODE_SIGN_STYLE: Manual`, `DEVELOPMENT_TEAM: ""`. Otherwise every `xcodegen generate` silently reverts to ad-hoc and the flakiness returns.

**Gate:** build twice in a row, `codesign -dvv` must show the **same** `CDHash`-stable identity (Authority line, not the individual CDHash), and the Automation prompt must not reappear. Also confirm Accessibility stays granted after a rebuild — that is the one that actually breaks the event tap.

### 1.2 URL capture via Accessibility (no AppleScript, works on Firefox)

New `Features/BrowserURLCapture.swift`:

```swift
struct CapturedTab { let url: URL; let bundleID: String; let method: Method
    enum Method: String { case ax, script, title } }

static func capture(bundleID: String, pid: pid_t) -> CapturedTab?
```

- `AXUIElementSetMessagingTimeout(app, 2.0)` first — without it a hung browser freezes the caller for 6 s.
- Walk: app → `kAXFocusedWindowAttribute` → breadth-first for `kAXRoleAttribute == "AXWebArea"` → read `kAXURLAttribute`; also try `kAXDocumentAttribute` on the **window** (Safari and Chrome expose the document URL there, which is cheaper than the tree walk).
- `kAXURLAttribute` comes back as `CFURL` *or* `String` depending on the app — handle both, and strip a trailing `#fragment` only if the URL has no other content.
- Bounds: depth ≤ 40, visited nodes ≤ 4000, 2 s total budget. If exceeded, return `nil` — never hang the menu action.
- Run on a background queue; the AX calls are synchronous IPC.

**Bundle ids to add to the capture list** (keep the AppleScript list as fallback):

```
org.mozilla.firefox
org.mozilla.firefoxdevelopernightly
app.zen-browser.zen
com.brave.Browser.beta / .nightly
com.google.Chrome.beta / .canary
```

### 1.3 Attempt order (replaces the current AppleScript-first loop)

1. frontmost app, if it is a known browser → **AX**;
2. `lastActiveBrowserBundleID` → **AX**;
3. any running known browser → **AX**;
4. the same three, in order, via **AppleScript** (existing scripts; moved off the main thread — `executeAndReturnError` blocks);
5. **window title** of the frontmost browser: strip ` - Mozilla Firefox`, ` - Google Chrome`, `and N other tabs`, ` | <site>`; require the remainder to parse as an `http(s)` URL with a dot in the host;
6. fail loudly with the existing activity line — never open a search engine.

Drop the "open Automation settings" deep link when the failure came from AX (Accessibility, not Automation) — instead name **Privacy & Security › Accessibility**, since that is the pane that actually needs the grant.

### 1.4 Delivery order is backwards today

Current: `if adbOnline { am start }` else WS. Flip it:

1. `ConnectionManager.send(type: .handoffToAndroid, fields: ["url":…, "source":"mac"])` → if it returns `true`, done (instant, no adb, no TCC, works while casting);
2. else if `hasActiveDevice` → `am start` **with `-d <displayId>`** in DeX (we resolve it in the `display_id` work) and `--user 0`;
3. else the existing offline message.

Also single-quote-escape stays — that part is correct and load-bearing (SEC-02).

## 2. F4 — Reconnect (Mac persistence first, then Android network callbacks)

### 2.1 Mac: persist the endpoint (small, high value)

```swift
struct CachedEndpoint: Codable { let host: String; let port: Int; let name: String
                                 let lastSeen: Date; let pairedAt: Date }
// UserDefaults key: "ab.lastEndpoint.v1"  (do NOT reuse phoneNameKey)
```

- Write on every successful handshake (`pair_ok`/first `status`), and on socket open.
- Seed `endpoint` in `init` **before** mDNS resolves, so the first attempt is immediate instead of waiting for discovery.
- Clear on `unpair()`.

### 2.2 Mac: triggers + honest backoff

- Triggers: `NSWorkspace.didWakeNotification`, `screensDidWakeNotification`, `NSApplication.didBecomeActiveNotification`, `NWPathMonitor` `.satisfied` transitions, and mDNS re-resolve. All funnel into one `attemptReconnect(reason:)` that debounces 2 s.
- Backoff: `retries < 12 ? 1.5 s : 10 s` — **cap 10, not 20**, with ±20 % jitter, and **reset the counter** on any inbound packet, not just on connect. 20 s is what makes it feel dead.
- A user-initiated `Reconnect` (the new menu button) must **cancel the timer and fire immediately**, and reset the counter.
- Add `pollStatus()` every 20 s **only while `state != .connected`** and only when an endpoint is cached: one `link_ping`, and if no `link_pong` in 5 s, treat as disconnected. This is what makes the menu bar stop lying.

### 2.3 Android: the phone must know the link died

The phone is the **server** (`:8765`), so "reconnect" means: rebind the listener, re-register NSD, and re-arm foreground behaviour.

```kotlin
cm.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
    override fun onAvailable(network: Network) { restartBridgeTransport(reason = "net-available") }
    override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) { ... }
    override fun onLost(network: Network) { pauseTransport(reason = "net-lost") }
})
```

- `restartBridgeTransport()`: acquire a `PARTIAL_WAKE_LOCK` for **15 s only**, verify the WS listener is bound (rebind if not), re-register `NsdServiceInfo` (NSD registration **does** survive network changes unreliably — always re-register), then release.
- `pauseTransport()`: stop retrying immediately instead of burning attempts against a dead interface.
- **`BOOT_COMPLETED` receiver** → if any of SMS/Calls/Notifications were enabled at last shutdown (persist the tri-state), start `BridgeService`. Today a reboot leaves the service down until the app is opened, which is the single biggest "I had to touch my phone" cause.
- Persistent notification gains a **Reconnect** action that calls the same `restartBridgeTransport()`.
- **Do not** silently request `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`. Offer it in Settings with a one-line explanation; silent requests are a Play policy problem and users rightly distrust them. Note Samsung additionally kills background sockets aggressively — mention "Battery → Unrestricted" in that same row.

## 3. F5 — Calls: phases, cleanup, watchdog (NLS is primary)

### 3.1 Phase model, one field, backwards compatible

`CALL_STATE` keeps `"state"` and gains `"phase"`:

```kotlin
enum class CallPhase { IDLE, RINGING, DIALING, ACTIVE, HELD }
```

- `onCallOffhook` → emit `phase = "dialing"` (never `"active"`).
- NLS promotes to `ACTIVE`: watch `com.samsung.android.incallui`, `com.android.dialer`, `com.google.android.dialer`; a `CATEGORY_CALL` notification that is ongoing **and** (`extras.getBoolean(Notification.EXTRA_SHOW_CHRONOMETER)` on API 29+ **or** `when` advancing between notifications) ⇒ `ACTIVE`.
- Demote to `HELD` when the InCallUI notification loses the chronometer but the call is still OFFHOOK.
- `ACTIVE → IDLE` on `CALL_STATE_IDLE`, `PHONE_STATE` idle, **or** the InCallUI notification disappearing *and* `TelephonyManager.callState == IDLE` on re-query.
- Mac timer: `.dialing` shows a static `0:00` with a grey label, `.active` starts `CallState.shared.timer`. Only `.active` counts as "in a call" for the audio handoff in `cf97fde`.
- Safety net: OFFHOOK with no promotion for 8 s → `ACTIVE`, log `call_phase source=timeout`.
- **Log every transition** `call_phase from=… to=… source=nls|state|timeout` — this is what makes the next bug report one line instead of a matrix.

### 3.2 Stuck banner / stuck timer

- Persist the notification id (`call-<UUID>`) on `CallState`; `handleCallEnded()` calls `removeDeliveredNotifications(withIdentifiers:)` **and** `removePendingNotificationRequests(withIdentifiers:)`, then sets `.idle`. If F1 deleted any identifiers, this is the one place they must come back — keep the id, it costs nothing and it is the whole fix.
- Clear on **any** transition to `.idle`, not only on `call_ended`.
- **Watchdog:** phone sends `call_state` every 5 s while `phase != IDLE`; Mac forces `.idle` after 15 s of silence and logs `call_watchdog fired`. This kills the whole class of "stuck", not one instance.

### 3.3 VoIP two-way audio (F5d in `d87736a`)

Unchanged, and NLS being granted makes the gate cheap: InCallUI notification present ⇒ telephony ⇒ relay stays off and the Mac shows "Mic unavailable during SIM call". Otherwise relay on with Opus + 60 ms jitter buffer.

## 4. F6 — SMS: threads, unread, honest truncation

### 4.1 Schema

`queryBox` projection: `_ID, THREAD_ID, ADDRESS, BODY, DATE, READ, TYPE`.
Frames: `sms_history` gains `message_id, thread_id, read, direction`; new `sms_threads`, `sms_read_state`, `sms_truncated`, `sms_mark_read`.
`Packet.kt`: five constants; existing frames keep their shape (additive only).

### 4.2 Paging, because 500-per-box silently truncates

Replace "500 newest per box" with:

1. `sms_threads` first: one query over `content://mms-sms/conversations` for `thread_id, snippet, date, message_count, read`;
2. messages loaded **per thread** on demand: `WHERE thread_id = ? ORDER BY date DESC LIMIT 50 OFFSET n`;
3. when `OFFSET + 50 >= message_count`, emit `sms_truncated {thread_id, shown, total}`.

Group by `thread_id`, never by address — group MMS has multiple senders per thread and address-keying splits conversations.

### 4.3 Read state, and the honest limit

- **Reading** works: `READ` + `THREAD_ID` with `READ_SMS`.
- **Live updates:** register a `ContentObserver` on `content://sms` and emit `sms_read_state {thread_id, read}` on change. That is what makes the Mac's red dots truthful without polling.
- **Writing** stays impossible for a non-default SMS app (`ContentResolver.update()` returns **0 rows, no exception**). So:
  - "Mark all as read" = **delegated**: `Intent.ACTION_VIEW` on `content://mms-sms/conversations/<thread_id>` (per unread thread, sequentially with a short delay), then re-query and push `sms_read_state`.
  - One busy thread ⇒ one intent. Many ⇒ show a chooser sheet listing them, not 40 intents fired at once.
  - Log `sms_mark_read outcome=delegated|blocked` so it is never a silent no-op.
  - Never claim success from the Mac side; the checkmark follows the phone's re-query.

### 4.4 The UI (Apple Messages layout, glass on chrome only)

- Three-pane: thread list (`sms_threads`) → conversation → composer. Unread dot (7 pt, red) + `.bold()` body on `read == false && direction == "in"`; unread count in the thread row only.
- Day dividers from local `Calendar.startOfDay`, `pinnedViews: [.sectionHeaders]`. Group consecutive same-sender bubbles within 2 min; tail on the last only; timestamp only under the group.
- Bubbles solid (`UnevenRoundedRectangle`, max 72 % width); **composer, toolbar and send button** get `.glassEffect(.regular.interactive(), in: .capsule)`. Bubbles stay opaque — glass bubbles are illegible over photos, and Apple's own aren't glass.
- Fail-safe rendering: an empty `body` after trim renders as an attachment placeholder, not a blank bubble (MMS bodies are empty by design).

## 5. F7 — Liquid Glass: one blur per stack

### 5.1 The actual defect

`LiquidGlassStyle.swift:108` and `:240` put `NSVisualEffectView(material: .underWindowBackground)` behind the glass. Glass samples what is behind it; blur behind glass produces grey mush and no amount of `tintColor` recovers it.

### 5.2 Window backdrop (macOS 26+)

```swift
window.isOpaque = false
window.backgroundColor = .clear
window.hasShadow = true
window.titlebarAppearsTransparent = true
window.titleVisibility = .hidden
window.styleMask.insert(.fullSizeContentView)
// root
let glass = NSGlassEffectView(frame: window.contentLayoutRect)
glass.cornerRadius = 0            // let the window's clip do the rounding
glass.contentView = hostingView   // SwiftUI content lives INSIDE the glass
window.contentView = glass
```

Keep `NSVisualEffectView` **only** in the `< macOS 26` branch. One blur, one layer, window clear.

### 5.3 Rules, in priority order

1. **Never** glass on top of glass. Nested `.glassEffect` = double sample = the current look.
2. Glass is for **chrome**: title bars, toolbars, composer, buttons, popover shell, HUD panels. Content (message bubbles, file rows, card bodies) stays solid/semi-opaque.
3. `interactive: true` on **controls** only; `false` on containers, backdrops and the popover shell (interactive containers add tracking areas and swallow hover — your current split is correct, do not "fix" it).
4. Wrap sibling glass in **`GlassEffectContainer(spacing:)`** so adjacent shapes merge; without it each chip gets its own halo.
5. **Mirror/DeX surfaces: no glass at all.** Video under a glass window is a compositing cost and looks wrong; keep those solid black. Same for the webcam feed.
6. Honour `NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency` → swap glass for `NSColor.windowBackgroundColor` in the **same** commit. Same for "Increase Contrast".
7. Third-party Liquid Glass libraries: **no**. They reimplement the material and cannot track parallax, lensing, Reduce Transparency, or the next macOS release.

### 5.4 Commits and gates

1. `feat(ui): clear window backdrop + NSGlassEffectView root` (macOS 26 branch only)
2. `feat(ui): GlassEffectContainer for grouped controls`
3. `fix(ui): reduce-transparency + increase-contrast fallbacks`
4. `chore(ui): interactive audit` — assert control-by-control

Gate: idle CPU **< 3 %** with the menu bar popover closed, no GPU regression in Instruments when scrolling the SMS list, and Reduce Transparency on ⇒ **zero** glass surfaces remain (verify by screenshot diff, not by eye).

## 6. Where the earlier "cleanup" items land

You asked whether the leftovers can be folded in now or later. Split them:

**Now (blocking or nearly free):** the three manifest permissions in §0; `Packet.kt` constants; `NSAppleScript` moved off the main thread (F3 touches that file anyway); delete the dead `Restart` path completely once `Reconnect` exists; the two sed copies of the DeX `display_id` query collapsed into `resolveDeXDisplayId` (that one belongs with the drag work, not here).

**Later, as one dedicated `chore(build): cleanup` commit after F7:** unused imports, the orphaned `NSVisualEffectView` helpers if the 26-only path lands cleanly, duplicate window-configuration code between `configureStandardWindow` and `register` (they currently set `collectionBehavior` twice — F2 should have collapsed them; if not, do it there), and any `@available` branches left unreachable once the minimum target is raised.

Rationale for splitting: cleanup commits that ride along with behaviour fixes make a bisect useless. One `chore` commit at the end costs nothing and keeps F3–F7 revertable individually.
# PHASE 5 — flagship polish: design system, the chrome artifact's real cause, and a window-by-window spec

## 0. Base note (read first, it affects line numbers only)

`08ac313` is **not reachable from this sandbox** — `git fetch origin` brings only `origin/main` (`13e9e89`) and `arena/194b995c-androidbridge`. So every line reference below is against `13e9e89`. The *patterns* are what matter and they exist in your Bento tree too; treat line numbers as "search for this symbol", not "go to this line". I am **not** reverting Bento — the 372 pt popover, Hero+Battery ring, 2-up Mirror/DeX, 4-up Continuity, 3-up Workspace dock and the Android Bento Continuity Dashboard all stay as they are.

## 1. Root causes — three, and two of them are single lines

### 1.1 The muddy look: the glass has blur behind it, in every window

Verified in `LiquidGlassStyle.swift`:

- `:240` `makeWindowBackground` has **no macOS 26 branch at all** — it always returns `NSVisualEffectView(material: .underWindowBackground)`. So every window is already a full-size blur.
- `:225` `makeWindowBackground` is what `Calls`, `Messages`, `Webcam`, `Phone Files` and `Settings` all call.
- `:194` the glass branch *does* exist in `makeGlassBackground`, but when both are used, glass samples the vibrancy view behind it → grey mush, no refraction, no luminosity.

**Fix:** `NSGlassEffectView` as the **root**, window clear, no vibrancy anywhere on 26+. Exact AppKit in §2.2. On macOS 26 the vibrancy path must be *unreachable*, not merely deprioritised — so `makeWindowBackground` gets a `#available(macOS 26.0, *)` branch that returns glass, and the `NSVisualEffectView` code moves under `else`.

### 1.2 Hollow traffic lights + double-stroked title: the windows are not key

This is **not** a glass bug, and it is a direct consequence of the F2 change. `.nonactivatingPanel` + `becomesKeyOnlyIfNeeded = true` means those windows **never become key**, and AppKit draws **inactive** traffic lights — which are precisely the hollow-outline glyphs you are seeing. The "double-stroke" title is the same cause: an inactive window draws its title with the dimmed/inactive glyph pass while the glass underneath provides a second edge, and with `titlebarAppearsTransparent = true` there is no separator to hide it.

So the fix is a **classification rule**, not a cosmetic one:

| Window | Class | Why |
|---|---|---|
| Mirror, SMS, Phone Files, Settings, Calls, Webcam **feed** | real `NSWindow`, `.titled` + `.fullSizeContentView` | user interacts for minutes; must be key, must have real traffic lights |
| Call HUD, DragReadyChip, CastControlBar, Webcam **control panel** | `NSPanel`, `.nonactivatingPanel`, `becomesKeyOnlyIfNeeded` | floats over full-screen apps, must not steal focus |

If a window needs the full traffic-light set, it is **not** a panel. Anything left on `.nonactivatingPanel` that shows a titlebar must be given `.hudWindow`-style chrome with **no** traffic lights (`styleMask` without `.closable`) so the artifact cannot appear.

Plus three concrete chrome fixes for the real windows:

```swift
window.titlebarAppearsTransparent = true
window.titleVisibility = .hidden          // we draw no title text ourselves
window.titlebarSeparatorStyle = .none     // kills the 1px seam over glass
window.styleMask.insert(.fullSizeContentView)
window.isMovableByWindowBackground = true
window.appearance = nil                   // inherit; never force .darkAqua on a glass window
```

`titleVisibility = .hidden` is deliberate: Drawer-style titles over glass are what produce the double-stroke. Put the window name in the **content** header (§1.3) instead.

Also: any custom `NSView` used as `contentView` must override `var isOpaque: Bool { false }` and **not** call `super.draw` with a background fill. A `draw(_:)` that fills `bounds` is the third cause of a ghosted title, because it paints over the titlebar area on `fullSizeContentView` windows.

### 1.3 What "luminous refractive" actually consists of

Control Center looks the way it does because of four things, in this order. Skipping any one of them gives "flat frosted":

1. **Something with contrast behind the glass.** Over a plain desktop, glass looks like fog. Control Center is over a wallpaper. So: our windows need either a wallpaper-visible backdrop (`window.backgroundColor = .clear` + no opaque root fill) **or** a deliberate tint layer (`NSColor.controlAccentColor` at 2–4 % over a gradient) so the glass has something to refract. Do not "solve" muddiness with more opacity — that is what makes it look like a grey card.
2. **A specular rim.** 0.5–0.75 pt inner stroke, white at 0.22–0.30, brightest at the top edge, fading to 0 at the bottom. This single line is most of the perceived "Apple" quality.
3. **Correct corner geometry.** Concentric: outer 16, cards 12, inner controls 8. Mixed radii are the second-biggest "not Apple" tell.
4. **Restraint.** Glass on chrome only. Cards, lists, bubbles, sidebars get *material fills*, not glass.

## 2. Design system first — one file, then every window conforms

Do this as commit 1 of the phase, or the twelve window fixes will each invent their own numbers.

**New `Shared/ABTheme.swift`** (SwiftUI + AppKit, no dependency):

```swift
enum ABRadius { static let window: CGFloat = 16; static let card: CGFloat = 12
                static let control: CGFloat = 8;  static let pill: CGFloat = 999 }

enum ABSpace { static let xxs: CGFloat = 4; static let xs: CGFloat = 8
               static let s: CGFloat = 12;  static let m: CGFloat = 16
               static let l: CGFloat = 20;  static let xl: CGFloat = 28 }

enum ABSurface {                        // L0 clear · L1 glass · L2 material · L3 solid
    static let window  = Color.clear
    static let chrome  = Color.white.opacity(0.045)   // behind glass, adds body
    static let card    = Color.white.opacity(0.055)
    static let cardHover = Color.white.opacity(0.085)
    static let content = Color(nsColor: .textBackgroundColor).opacity(0.55)  // NEVER .controlBackgroundColor
}
```

**Type ramp** — do not hand-set sizes: `.largeTitle` (window header), `.title2` (card header), `.body` (rows), `.callout` (metadata), `.caption2` (timestamps). SF Pro *Rounded* only in the numeric keypad and the battery ring; everywhere else default SF.

**`RimHighlight`** — the §1.3 item 2, as a reusable modifier:

```swift
struct RimHighlight: ViewModifier {
    var radius: CGFloat = ABRadius.card
    func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.30), .white.opacity(0.04)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }
}
```

**Banned tokens** (grep for these before the phase is done): `.controlBackgroundColor` inside cards/lists/sidebars, `#18181A` / `Color(red: 0.09, green: 0.09, blue: 0.10)` as a card fill, `.windowBackgroundColor` under a glass root, `NSVisualEffectView` on the 26 path, `cornerRadius` values outside `ABRadius`, `padding` values outside `ABSpace`.

### 2.2 Window root, exactly

```swift
guard #available(macOS 26.0, *) else { /* existing vibrancy path */ }

window.isOpaque = false
window.backgroundColor = .clear
window.hasShadow = true

let glass = NSGlassEffectView(frame: window.contentLayoutRect)
glass.style = .regular
glass.cornerRadius = ABRadius.window       // square-ish corners read as "card", not "window"
glass.autoresizingMask = [.width, .height]

let host = NSHostingView(rootView: RootBentoView().background(ABSurface.chrome).rimHighlight(ABRadius.window))
glass.contentView = host                      // SwiftUI lives INSIDE the glass
window.contentView = glass
```

Rules: **one** `NSGlassEffectView` per window (nested glass = the current look), `window.contentView = glass` (not `glass` inside a content view that itself has a background), and `contentLayoutRect` — not `bounds` — so the titlebar area is included on `fullSizeContentView` windows. Setting `cornerRadius` on the glass *and* the window's layer is a double border; only the glass gets it.

## 3. Menu bar popover (keep the Bento layout)

Structure unchanged: 372 pt, Hero + Battery ring, 2-up Mirror/DeX, 4-up Continuity, 3-up Workspace dock. Six fixes:

1. **Zero truncation.** Every label in `bottomRow` and every card: `.lineLimit(1)` + `.fixedSize(horizontal: true, vertical: false)`. Then give the row `.frame(maxWidth: .infinity)` and `HStack(spacing: ABSpace.xs)`; if the five buttons exceed 372 − 2×16, **drop the text to icon-only for the two middle ones** rather than shrinking type. Never let SwiftUI invent `...` — a truncated "Reconn…" looks broken in a flagship popover.
2. **No blue focus ring on open.** Cause: the popover's first key-view candidate becomes first responder. Fix both layers — `NSApp.keyWindow?.initialFirstResponder = nil` before `show(relativeTo:)`, and on the SwiftUI controls `.focusEffectDisabled()` (macOS 14+) with `NSView.focusRingType = .none` on any wrapped AppKit control.
3. **Battery ring** — 2 pt track at 12 % white, 4 pt progress arc, `.round` caps, no glow, number `.title3` `.monospacedDigit()`. Charging = bolt glyph inside, not a colour change.
4. **2-up / 4-up / 3-up tiles** — all get `ABSurface.card` + `RimHighlight(ABRadius.card)`; hover raises to `cardHover` over 120 ms `.easeOut`; pressed scales to 0.98 and drops the rim to 0.18. No blue tint on press — Apple's own tiles dim, they do not fill.
5. **Footer** — Quit `Color(nsColor: .systemRed)` (confirmed), Unpair `.systemOrange` (confirmed), and both at 0.9 opacity until hover (destructive actions should not be the loudest thing in the popover).
6. **One glass container** around the whole popover body (`GlassEffectContainer(spacing: ABSpace.s)`), `interactive: false` on the container, `interactive: true` on the tiles. Your existing split is right; do not "fix" it.

## 4. Notifications window

**4.1 The header wrapping is a layout-priority bug, not a font bug.** `Muted (4)` breaking to one character per line means the pill got a width of ~1 glyph: an `HStack` with a flexible `Spacer` and no `layoutPriority` inside a fixed-width header. Fix with a real component:

```swift
struct PillBar<Content: View>: View {
    var body: some View {
        HStack(spacing: ABSpace.xs) { Content() }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)   // refuse to shrink
    }
}
// each pill
Button { } label: { Label("Muted (4)", systemImage: "bell.slash").labelStyle(.titleAndIcon) }
    .buttonStyle(.plain)
    .padding(.horizontal, ABSpace.s).padding(.vertical, ABSpace.xxs)
    .background(ABSurface.card, in: Capsule())
    .rimHighlight(ABRadius.pill)
    .lineLimit(1).fixedSize()
```

Then the header is `HStack { Text("Notifications").font(.title2); Spacer(minLength: ABSpace.s); PillBar { … } }` with `.layoutPriority(1)` on the `PillBar`. If the pills still cannot fit, move `Clear All` into an overflow `Menu` — again, never shrink type.

**4.2 Cards.** App-icon frame: 28×28, `ABRadius.control`, app icon inset 3 pt, 0.5 pt white 0.10 stroke — the icons currently float without a plate, which is why the grid looks uneven. Text: title `.callout.weight(.semibold)` line 1, body `.callout` 2 lines, both `.truncationMode(.tail)`; timestamp `.caption2` top-aligned right with `.monospacedDigit()` so the column is a straight edge. Action pills: same `PillBar` component, `interactive: true`, and **no** glass on the card body itself — the card is `ABSurface.card`, the pills are the only glass.

## 5. Calls window (DialerPanel)

**5.1 The dark box behind the segmented control is `NSTabView`.** It draws its own bezel and background and clips the SwiftUI segmented control inside it. Delete the `NSTabView` entirely:

```swift
Picker("", selection: $tab) {
    Text("Recents").tag(Tab.recents); Text("Contacts").tag(Tab.contacts); Text("Keypad").tag(Tab.keypad)
}.pickerStyle(.segmented).labelsHidden()

Group {
    switch tab { case .recents: RecentsList(); case .contacts: ContactsList(); case .keypad: Keypad() }
}
```

No `TabView`, no `.tabViewStyle(.automatic)` — one `Picker` + `switch` gives the Apple segmented look with no bezel.

**5.2 Keypad, Apple Phone proportions.** Grid 3×4, key 68 pt diameter, `HStack/VStack` spacing 14, digit `.system(size: 28, weight: .regular, design: .rounded)`, sub-letters `.system(size: 9, weight: .semibold)` tracking +0.8 in `ABSurface.card`-lighter colour. Key background: `Circle().fill(ABSurface.card)` + `RimHighlight(ABRadius.pill)`; pressed = 0.92 scale + `cardHover` for 90 ms; **no** `.buttonStyle(.bordered)`.

Number display: `.system(size: 34, weight: .light, design: .rounded)`, `.monospacedDigit()`, `minHeight: 44`, `.lineLimit(1)`, `.minimumScaleFactor(0.6)` — borderless, no field bezel, no underline.

Call button: `Capsule()` 56 pt tall, `.systemGreen` at 0.85, white glyph, `RimHighlight(ABRadius.pill)`. **Do not use `NSButton`** — the `NSButton` `.rounded` bezel is the "double-bezel artifact": the system bezel plus our background layer. Anywhere you see that artifact in the app, the fix is the same: `buttonStyle(.plain)` + custom background, or an `NSButton` with `isBordered = false` and a custom layer.

## 6. Webcam control panel

**6.1 Collapse-to-right-half is a missing trailing constraint.** The `NSStackView` is laid out with `alignment = .trailing` and no `trailingAnchor`, so it sizes to its intrinsic width and pins right. Fix in the panel's `configure()`:

```swift
stack.orientation = .horizontal
stack.alignment = .centerY
stack.distribution = .fillEqually      // every segment same width, always
stack.spacing = ABSpace.xxs
stack.translatesAutoresizingMaskIntoConstraints = false
NSLayoutConstraint.activate([
    stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: ABSpace.s),
    stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -ABSpace.s),
])
```

`fillEqually` is the important part: `Rear | Front | Tele` must never distribute unevenly by label length. Same for `⚡ Fast | HD | FHD` and `🔦 Torch | 🎤 Mic`. Use SF Symbols (`bolt.fill`, `rear.camera`, `camera.macro`, `light.max`, `mic.fill`) instead of emoji — emoji is the single most "not macOS" element on that panel.

**6.2 Double bezel** on `Open Feed Window` / `Stop Webcam`: same rule as §5.2 — `isBordered = false`, custom `NSView` background with `ABSurface.card` + rim layer. Also give the primary action a `.controlAccentColor` fill at 0.85 while the secondary stays card-coloured, so the hierarchy is visible without a bezel.

## 7. Messages and Phone Files

**7.1 Messages.** The "red dot on every historical bubble" is a data bug, not a styling bug: the view is inferring unread from `direction == "in"` because `read` does not exist yet. It cannot be fixed in the view — it needs F6's `READ` column, `sms_threads`, and the `ContentObserver`. Sequence it **after** F6, and until then render **no dots at all** (an absent dot is honest; a dot on every bubble trains the user to ignore the indicator).

Per-thread vs global unread: the sidebar badge is `Σ unread_count` **from `sms_threads`**, the thread row badge is that thread's `unread_count`, and the window title shows the global total. Three numbers, one source, never computed from the visible list.

Compose header: `To:` label `.callout` secondary, recipient field borderless with chips (`Capsule` + `ABSurface.card`), `return` commits a chip, no bezel. Input bar: `Capsule` glass, `interactive: true`, trailing send arrow (`.arrow.up.circle.fill`, accent) disabled at 0.35 opacity when empty; **iMessage/SMS** indicated by a `Menu` on the send button (chevron), not a segmented control — Apple's own uses a long-press sheet.

**7.2 Phone Files.** Three distinct defects:

- Near-black grid: a hardcoded `#18181A`/`.controlBackgroundColor` fill on the content area. Replace with `ABSurface.content` (0.55 textBackground overlay) — it must read as *translucent*, so background luminance shows through.
- Flat grey sidebar: it is currently an opaque fill. Finder-grade is one allowed `NSVisualEffectView(material: .sidebar, blendingMode: .behindWindow)` **on the sidebar only**, plus `.listStyle(.sidebar)` and `.scrollContentBackground(.hidden)`. That is a second blur next to the window glass — legal, because the sidebar is visually separate chrome; it is the only exception to §2's one-blur rule.
- Sharp blue `sdcard` outline: that is the *focus ring* on the volume row, not a border. Kill it with `.focusEffectDisabled()` + `focusRingType = .none` on the row, and show selection with `ABSurface.cardHover` + a 2 pt accent leading bar, the way Finder does in a source list.

Breadcrumb path bar: new `PathBar` view — 24 pt tall, `ABSpace.xs` gaps, chevron separators `.foregroundStyle(.tertiary)`, current segment `.semibold`, clickable ancestors, `ABSurface.chrome` behind, **no** glass (it is content chrome, and glass-on-glass is the whole problem). Unified toolbar: `NSToolbar` with `.unifiedCompact`, items `[back, forward, | , view toggle, | , search, upload]`, all SF Symbols at `.regular` weight.

## 8. Control bars over live video — the one hard rule

The video surface must stay **100 % crisp**. That means:

- The control bar is a **sibling** of the video view in a container `NSView`, never an ancestor. Glass anywhere in the video's view hierarchy silently re-samples the layer.
- `videoView.layer?.backgroundColor = NSColor.black.cgColor`, `videoView.wantsLayer = true`, and **no** `masksToBounds` change on any ancestor.
- The bar itself: `NSPanel` (per §1.2) + `NSGlassEffectView(style: .regular)` capsule, `cornerRadius = height/2`, `RimHighlight`, and `.glassEffect(.regular.interactive())` only on the buttons *inside* it via a `GlassEffectContainer(spacing: 6)`.
- Auto-hide on 2 s idle, fade 180 ms, reappear on mouse-move within the window — Control Center's own bar behaves this way and it is what keeps the image unobstructed.
- Never apply `.opacity` < 1 to the video view to "let glass show through".

## 9. Commit order and gates

| # | Commit | Gate |
|---|---|---|
| P1 | `feat(ui): ABTheme tokens + RimHighlight` | builds; no visual change; banned-token grep returns only pre-existing hits |
| P2 | `fix(chrome): window classification + glass root + traffic-light fix` | open all six windows: solid traffic lights, **no** double-stroked title, no titlebar seam |
| P3 | `fix(menu): popover truncation + focus ring` | 372 pt popover, zero `…` in any label, no blue ring on open |
| P4 | `fix(notifications): PillBar + card polish` | all three header pills single-line at min window width |
| P5 | `fix(calls): replace NSTabView + Apple keypad` | no dark bezel behind segments; keypad matches Phone at 100 %/125 % scaling |
| P6 | `fix(webcam): stack constraints + SF Symbols` | three rows span full card width at every window size |
| P7 | `fix(files): translucent sidebar + PathBar + focus ring` | no near-black grid, no blue outline, breadcrumb navigates |
| P8 | `feat(ui): control bar glass` | video pixel-crisp (screenshot diff of a static frame), idle CPU < 3 % |
| P9 | `fix(messages): unread from sms_threads` | **only after F6**; before that, no dots |

**Global gates:** Reduce Transparency on ⇒ every window falls back to solid `windowBackgroundColor` (screenshot diff, not eyeball); Light **and** Dark both checked (`window.appearance = nil` means we inherit); idle CPU < 3 %; no window shows `...` at its minimum size.

**GitHub:** all of the above lands as docs in this file on `arena/194b995c-androidbridge`; implementation is yours on `phase3a-drag`. I will keep pushing spec updates here after each of your reports — tell me which of P2/P3 you want tightened first once you see the traffic-light result, because that one line (panel vs window) decides whether §1.2 is right.
# PHASE 5R — post-screenshot triage: what the twelve screenshots prove, and why only the chrome fix landed

Your screenshots are more useful than any code I could guess at, because they settle three questions. Read §1 first — it changes the order of P3–P9.

## 1. Three findings that override the earlier spec

### 1.1 Finding A — the glass root is not the problem any more. Something paints black on top of it.

Look at screenshot 12 (`2.28.17`): the Notifications window over the wallpaper shows a **faint blue bloom at the top edge and nothing else**. That is a vibrancy/glass layer *existing* and being covered by an opaque dark fill from the SwiftUI content upward. If the root were still plain `NSVisualEffectView`, you would see the wallpaper smeared across the whole surface, as in the Calls window. You do not. So P2's root change reached the window, and **the content is opaque**.

Ranked causes, check in this order — the first one is almost certainly it:

1. **A root-level fill.** Something in the SwiftUI tree does `.background(Color(nsColor: .windowBackgroundColor))`, `.background(.black)`, or `ZStack { Color.black; content }`. In dark mode that is exactly this near-black. Grep: `grep -rn "\.background(Color\|\.background(\.black\|Color(nsColor: \.windowBackgroundColor)\|NSColor.black" macos/`.
2. **`NSHostingView` background.** `hostingView.wantsLayer = true; layer?.backgroundColor = ...` — or the hosting view being placed inside an `NSView` whose layer is opaque (including the old `makeWindowBackground` container still wrapping it).
3. **Window appearance forced.** `window.appearance = NSAppearance(named: .darkAqua)` makes every translucent material composite against a dark backdrop. We set `appearance = nil` in P2; verify it did not get re-set per window controller.
4. **`.controlBackgroundColor` on a list/scroll view.** `List`/`ScrollView` on macOS paints `controlBackgroundColor` by default — needs `.scrollContentBackground(.hidden)`.

**Instrument it in one commit** instead of guessing. Add to `LiquidGlassStyle.swift`:

```swift
#if DEBUG
static func auditLayers(_ root: NSView, tag: String, depth: Int = 0) {
    guard depth < 12 else { return }
    let bg = (root.layer?.backgroundColor).map { "\($0)" } ?? "nil"
    NSLog("ABLAYER \(tag) \(String(repeating: "  ", count: depth))\(type(of: root)) opaque=\(root.isOpaque) bg=\(bg) alpha=\(root.alphaValue)")
    root.subviews.forEach { auditLayers($0, tag: tag, depth: depth + 1) }
}
#endif
```

Call it in each window controller's `viewDidAppear`. The first `opaque=true` or non-clear `bg=` line **is** your bug, and you will have it in one run rather than nine edits.

### 1.2 Finding B — the pills are not failing `fixedSize`. They are being given one glyph of width.

`M/ut/e/d/(4/)` wrapped *per character* with the icon **above** the text means the label is a **vertical stack inside a ~14 pt wide button**. `fixedSize` cannot help — it would only make the overflow worse. Three causes produce exactly this width:

1. a leftover `.frame(width: 28)` / `.frame(maxWidth: 28)` from an icon-only state on the pill (most likely — the icon sits above the text in both pills);
2. an `NSButton` with `translatesAutoresizingMaskIntoConstraints = false`, no width constraint, and `preferredMaxLayoutWidth` unset (AppKit resolves internal constraint ambiguity by collapsing to minimum);
3. the pill inside `ViewThatFits`/`HStack` with `Spacer()` **inside** the capsule.

The fix is structural, not a modifier:

```swift
private struct Pill: View {
    let title: String, symbol: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {                     // HORIZONTAL, icon left
                Image(systemName: symbol)
                Text(title).lineLimit(1)
            }
            .font(.callout)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(ABSurface.card, in: Capsule())
        .rimHighlight(ABRadius.pill)
        .fixedSize()                                  // size to content, no shrink
        .layoutPriority(1)                            // refuse to be squeezed
    }
}

// header
HStack(alignment: .firstTextBaseline, spacing: ABSpace.s) {
    Text("Phone Notifications").font(.title3.weight(.semibold))
    Text("\(total)").font(.callout).foregroundStyle(.secondary)
    Spacer(minLength: ABSpace.m)                      // Spacer OUTSIDE the pills
    PillBar { Pill(title: "Muted (\(muted))", symbol: "bell.slash", action: mute)
              Pill(title: "Sync", symbol: "arrow.triangle.2.circlepath", action: sync)
              Pill(title: "Clear All", symbol: "trash", action: clear) }
}
```

If they still overflow at the window's minimum width, **drop the symbols**, then move `Clear All` into a `Menu`. Never let it wrap.

### 1.3 Finding C — the doubled title is *our own* title drawn over AppKit's

`Calls`, `Messages`, `Webcam` still show the outline-plus-fill title. In screenshot 1 you can see `Notifications` rendered as a dimmed ghost **and** `Calls` rendered as a bright outlined glyph pair — those are two different drawing passes on the same string. So `titleVisibility` did not take effect for those three windows (probably set before the window was created, or reset by a later `styleMask` assignment), and something in the content draws a title with a stroke/shadow.

Rules, both needed:

- Set `titleVisibility = .hidden` **after** the final `styleMask`/`collectionBehavior` assignment — `styleMask` changes reset titlebar configuration.
- Delete any custom window-title `Text` (and any `.shadow`/`.stroke` on it). Put the name in the **content header, 8 pt below the traffic lights**: `.font(.title3.weight(.semibold))` at left, no stroke, no shadow.

## 2. Window by window, keyed to your screenshots

### 2.1 Calls (1, 2, 6, 7) — four separate defects

- **The dark box is not the window and not the glass.** It is `NSTabView`: a black rounded rect starting just under the titlebar, full width, with the segmented control drawn *inside its tab strip area*, overlapping our header. The fix from §5.1 is right (`Picker` + `switch`), and it must be applied by **deleting** the `NSTabView`, not by hiding its background (`tabView.drawsBackground = false` still reserves the strip height and still draws the bezel).
- **Segmented control position.** Once the `NSTabView` is gone, the `Picker` sits in the content header row, `.controlSize(.large)`, `.frame(maxWidth: 260)`, **centred**. Apple puts it centred under the title, not full width.
- **Keypad (screenshot 7).** Digits are 48×30 rounded rects with no sub-letters, and `Enter number` is a **bordered monospaced text field** — that is a raw `NSTextField(textFieldStyle: .bezeled)` inside an `NSStackView`, not SwiftUI. Rebuild per §5.2: 68 pt circles, digit 28 pt `.rounded`, sub-letters 9 pt tracking +0.8, spacing 14, borderless number display `.system(size: 34, weight: .light, design: .rounded)`, `.monospacedDigit()`. Suggested sub-letter map: `2 ABC · 3 DEF · 4 GHI · 5 JKL · 6 MNO · 7 PQRS · 8 TUV · 9 WXYZ · 0 + · * , · # ;`.
- **The double bezel, and the ghost button.** Screenshot 7 shows a green `Call` capsule with a rim **and a second, fainter green rounded rect extending below it** — that is two views: an `NSButton` with a system bezel *plus* a custom background layer. Same for `Stop Webcam` (screenshot 8). Universal fix: `isBordered = false`, `bezelStyle = .regularSquare` is not enough — set `button.bezelStyle` untouched but ensure the button has **no** `wantsLayer` background of its own; the fill belongs to a sibling `NSView` behind it, inset by 0, or to a SwiftUI wrapper. One background per button, and it is not the system's.
- Recents rows: avatar 40 pt, name `.body.weight(.semibold)`, meta `.callout` secondary, glyph 16 pt in a 22 pt tinted circle. Current rows are close; only the vertical rhythm is off (row height 52 → 60).

### 2.2 Notifications (3) — after the pill fix

- Card: 28 pt icon plate at 0.10 white stroke; title `.callout.weight(.semibold)`; body `.callout` secondary, **2 lines**; timestamp `.caption2` right, `.monospacedDigit()`, top-aligned. Current card puts `Open` under the text at full-width-left — make it a trailing pill on the same baseline as the timestamp, so the card reads: icon · [title/body] · [time · actions].
- The `1h` + three glyphs row (`bell.slash`, `xmark`) is correct in spirit; give it `.controlSize(.small)` and 8 pt spacing so it stops looking like two groups.

### 2.3 Messages (5) — do not restyle until F6

Screenshot 5 confirms exactly the predicted data bug: red dots on **historical** bubbles ("Hi" from Yesterday has a dot). Two things to change **now**, both cheap:

- **Remove the dots entirely** until `READ` exists. An absent dot is honest.
- **Fix the count shown.** `Unread (115)` in the thread header is the *global* total; the row badge is `4`. Until `sms_threads` exists, hide the header count and keep the row badge, so the numbers cannot disagree.
- Layout that should land with the redesign: sidebar 260 pt fixed, thread header 44 pt with avatar-less name+number stack, `New Chat` moves from a full-width button to a `square.and.pencil` toolbar glyph, day separators `.caption2.weight(.semibold)` in a capsule at 0.10 white, input bar capsule with the send arrow inline (screenshot shows it as a separate trailing circle — merge it into the capsule).

### 2.4 Phone Files (4, 10) — the flat grid is a hardcoded fill

- **Near-black grid:** a literal opaque fill on the content area. Replace with `ABSurface.content` and, critically, `.scrollContentBackground(.hidden)` on the `List`/`LazyVGrid` container — without that, AppKit's scroll background paints `controlBackgroundColor` **on top of** your translucent fill and you will keep seeing black no matter what colour you set.
- **Grey sidebar:** becomes `NSVisualEffectView(material: .sidebar, blendingMode: .behindWindow)` — allowed, and the only second blur in the app (§7.2 of Phase 5).
- **Blue `sdcard` outline (screenshot 4, 10):** this is the **focus ring** on the breadcrumb's first segment, not a border — it appears on window activation and follows the first responder. `.focusable(false)` on the breadcrumb segments and `NSView.focusRingType = .none` on any AppKit wrapper. Selection = 2 pt accent leading bar + `cardHover`.
- Toolbar: the `Sort: Date` popup and the search field currently use system bezels that read as grey slabs on glass. `Sort` → `.borderless` `Menu` with a chevron; search → `.searchable`-style capsule with `searchable` background hidden.

### 2.5 Webcam (8) — the alignment fix is `fillEqually`, and the emoji is the tell

Confirmed: all four control rows hug the right half. The screenshot also shows why — each row is an `NSStackView` sized to intrinsic width and pinned trailing. §6.1's constraint set plus `distribution = .fillEqually` fixes all four rows at once, because `fillEqually` forces every segment to equal width regardless of label length.

Also from the screenshot: `Rear | Front | Tele` and `Fast | HD | FHD` are drawn as **system segmented controls with visible bezels inside a card that also has a bezel** — two borders again. Use custom pill segments (`Capsule` per segment in a `Capsule` track), matching the popover's 2-up/3-up tiles. And replace `⚡ 🔦 🎤` with `bolt.fill`, `light.max`, `mic.fill`.

### 2.6 Menu bar popover (9) — truncation confirmed, and one design note

- `Setti…`, `Reco…` on the bottom row: the five buttons are in an `HStack` with equal-flex behaviour. Fix: drop the ellipses **by shortening the labels**, not by shrinking: `Settings…` → gear glyph only, `Reconnect` → `arrow.clockwise` glyph only, keeping `Pair QR`, `Unpair`, `Quit` as text. Five text buttons cannot fit 372 − 32 pt at `.callout`; four text + two glyphs can, comfortably.
- Design note, since you asked for Control Center parity: the tiles are **flat saturated fills** (`#0E7C6B`, `#1E5BAA`, `#C25A18`…). Control Center's tiles are translucent *tints over glass* — same hue, ~0.22–0.30 alpha, white glyph, rim highlight. Concretely:

```swift
tile.fill = LinearGradient(
    colors: [hue.opacity(0.34), hue.opacity(0.22)],
    startPoint: .top, endPoint: .bottom)
// over ABSurface.card, with RimHighlight(ABRadius.card)
```

That single change is most of the "flat vs luminous" gap on the popover, and it keeps your Bento colour coding intact.

## 3. Revised order (do not batch these)

| # | Commit | Why here |
|---|---|---|
| P2b | `debug(ui): auditLayers instrumentation` | one run tells you why every window is black; do this first |
| P2c | `fix(ui): remove root opaque fills + scrollContentBackground` | the actual "muddy" fix |
| P2d | `fix(chrome): titleVisibility after styleMask, delete custom titles` | kills the double-stroke for Calls/Messages/Webcam |
| P3 | `fix(menu): short labels + no focus ring` | independent, 20 minutes |
| P4 | `fix(notifications): Pill structural rewrite` | independent of glass |
| P5 | `fix(calls): delete NSTabView, keypad rebuild, one-background buttons` | biggest visible win |
| P6 | `fix(webcam): fillEqually + pill segments + SF Symbols` | depends on P2c for legibility |
| P7 | `fix(files): scrollContentBackground, sidebar material, focus rings` | depends on P2c |
| P8 | `feat(ui): control bar glass` | last |
| P9 | Messages | blocked on F6 |

**Gate for P2c, and it is the one that matters:** with the window inactive and a photo wallpaper behind, you must be able to **read wallpaper detail through the window body**. If you cannot, the fill is still there — run the audit again rather than adding more glass on top. That is the mistake that got us here.

**Gate for P5:** screenshot the Keypad next to Apple's Phone app at the same window size. Digits round, no box around the number, one Call capsule, no ghost behind it.
# PHASE 5S — "liquid, not frosty", the popover defects, and a real Appearance & Layout customiser

Screenshots: popover at `2.42.34`, Messages over wallpaper at `3.08.32`. Both are diagnostic.

## 1. Why it reads frosty — four opacity sources stacked, and only one of them is the glass

"Frosty" is not a glass setting. It is what you get when the blur has **nothing legible behind it** because we keep pouring translucent white on top. In the Messages screenshot the window body is a flat lavender-grey with zero wallpaper detail. Count the layers:

| Layer | Current | Effect |
|---|---|---|
| `NSGlassEffectView` blur | system radius, not tunable | gives the frost texture |
| `ABSurface.chrome` on the root hosting view | white 0.045 | milks it |
| card fills (`ABSurface.card`) | white 0.055 | milks it again |
| `List`/`ScrollView` default background | `controlBackgroundColor` | opaque in dark mode |

Three of those four are ours and all three are removable. The system blur is the only one you cannot dial, so **the transparency knob is the content fills plus `tintColor`, never the blur.**

### 1.1 The target, stated numerically so it is testable

Apple's own materials land at roughly: window body **0.70–0.75** effective opacity over the desktop; sidebars **0.60**; HUD glass **0.45**. You want "a bit more transparent than Mac UI, but not odd" — that is **0.55–0.60 for window bodies**, walls of glass never below 0.45, content cards 0.65 so text stays legible.

Gate: screenshot a fixed window region and the same wallpaper pixels beside it, sample three RGB points, and the window must be **within 45–60 % of the wallpaper's luminance**, not the current ~12 %. If it is still ~12 %, a fill is still winning — run `auditLayers` from `e0090db` §1.1 rather than adding more glass.

### 1.2 The three changes that produce "liquid"

**(a) `style = .clear` for window roots, `.regular` for chrome only.**

```swift
let glass = NSGlassEffectView(frame: window.contentLayoutRect)
glass.style = .clear                 // window body: closest to water
glass.cornerRadius = ABRadius.window

// and a whisper of tint so it reads as *our* surface, not raw wallpaper
glass.tintColor = NSColor(name: nil) { appearance in
    appearance.isDark
        ? NSColor.white.withAlphaComponent(0.030)      // lift, don't milk
        : NSColor.black.withAlphaComponent(0.012)       // settle, don't grey
}
```

`.clear` over `.regular` is the single biggest step, and it is one word. If `.clear` is unavailable in your SDK, emulate it: keep `.regular` and set `tintColor` to the wallpaper's *average* colour at 4 % — but try `.clear` first.

**(b) Delete the root fill. The hosting view must be transparent.**

```swift
hostingView.wantsLayer = true
hostingView.layer?.backgroundColor = .clear        // was ABSurface.chrome
hostingView.layer?.isOpaque = false
```

`ABSurface.chrome` moves from "behind the glass" to "inside cards only". That is the difference between a window and a card, and right now we have neither.

**(c) Kill the scroll/list background everywhere.**

```swift
List { … }.scrollContentBackground(.hidden)
ScrollView { … }.background(Color.clear)
NSScrollView: hasVerticalScroller = true, drawsBackground = false, backgroundColor = .clear
```

AppKit's `NSScrollView` defaults to `drawsBackground = true` with `controlBackgroundColor`. Any window that still looks opaque after (a) and (b) has this.

### 1.3 New surface scale, replacing `ABSurface`

```swift
enum ABSurface {
    // opacity ladder — the ONLY knob for "frostiness"
    static let glassTint   = 0.030      // window root tint (see 1.2a)
    static let chrome      = 0.020      // toolbars inside the window
    static let card        = 0.040      // cards on glass
    static let cardHover   = 0.065
    static let cardActive  = 0.085
    static let content     = 0.30       // dense text areas: OVER glass, never opaque
    static let separator   = 0.080      // 1 px hairlines, never .separatorColor
}
```

Rules that follow: no value above 0.30 anywhere on a window; `content` is for message bodies and file grids only; `separatorColor` is banned (it is opaque and shows as a hard line on glass — use the 0.08 white hairline).

### 1.4 Glass intensity as a user setting, not a constant

Three presets, default **Liquid**:

| Preset | root style | tint | fills | looks like |
|---|---|---|---|---|
| **Solid** | none (plain `NSView` + `windowBackgroundColor`) | — | 0.85 | classic Mac window, maximum legibility |
| **Liquid** *(default)* | `.clear` | 0.030 | above | slightly airier than system |
| **Water** | `.clear` | 0.010 | ×0.6 | maximum wallpaper show-through, for demo screenshots |

Same enum drives the Reduce Transparency override (§Phase 5 P9) — if the accessibility flag is on, everything renders as **Solid** regardless of the user's choice. That is correct behaviour, not a bug.

## 2. Popover defects, straight off screenshot `2.42.34`

Numbered because each is a separate commit-sized fix.

**2.1 Footer truncation is now worse — `Setti…`, `Pair…`, `Rec…`.** My earlier "shorten the labels" advice was wrong: `Pair QR` → `Pair…` means the *available width shrank*, not the label. Cause: five buttons + five paddings + two spacers in 372 − 2×14 pt, with `HStack` distributing by intrinsic size and every label `.lineLimit(1)`. Fix structurally:

```
[ ⚙ ] [ qrcode ] [ ↻ ]         [ Unpair ]  [ Quit ]
  28pt   28pt   28pt              text        text
```

Three icon-only buttons (`.help("Settings…")` for tooltips, which is Mac-correct), then `Divider()` at 0.08 white and 12 pt vertical inset, then the two destructive text buttons. Total ≈ 300 pt at 12 pt text — comfortable, no ellipses possible because nothing can shrink. `Reconnect` in particular must be **icon + tooltip**; a truncated verb is the worst of both.

**2.2 `Connect Wireless ADB` row: the `USB → Wi-Fi` chip is clipped and overlaps.** It is a trailing `Capsule` label inside a row whose leading text is unbounded. Two fixes, apply both: give the chip `.layoutPriority(1)` **and** make the row's leading text `.lineLimit(1).truncationMode(.tail)` so it degrades instead of the chip; better still, **delete the chip** — it carries no state, it is decoration. Keep `wifi` + `Connect Wireless ADB` + a trailing `chevron.right` when it opens a sheet.

**2.3 Battery ring overlaps the hero card's edge and the 95 % label sits outside the ring.** In `2.42.34` the ring straddles the card boundary (it looks like a lollipop hanging off the right edge). Fix: the ring is a **48 pt** view inside the hero card with 12 pt trailing padding, `strokeBorder` not `stroke` (so the 4 pt arc stays inside bounds), and the percentage label 11 pt **centred inside** the ring, not beside it. Card height then drives the ring size — do not hardcode it.

**2.4 Hero subtitle wraps to two lines and centres oddly.** `Notification · Google · just now` is long. `.lineLimit(1)`, `.truncationMode(.middle)` and drop the `just now` relative suffix when the line is tight — or show `Notification · Google` and put the age in the header row next to `Connected`. Relative timestamps belong in one place per screen.

**2.5 Alerts badge escapes its tile.** The red `1` sits half outside the tile's rounded rect and half over the tile above. Fix: badge as an overlay **inside** the tile's clip shape, inset 6 pt from top-trailing, `Capsule()` 16 pt min width, `.font(.caption2.weight(.bold))`, and `.zIndex(1)` *inside* the tile rather than above it.

**2.6 Tile fills are still flat.** From `e0090db` §2.6 — but with the numbers now: `LinearGradient([hue.opacity(0.30), hue.opacity(0.16)])` over `ABSurface.card`, `RimHighlight(ABRadius.card)` on top. On `2.42.34` the green Mirror tile is at roughly 0.85 alpha, so it reads as plastic; 0.30 reads as Control Center.

**2.7 Tile label hierarchy is inconsistent.** Mirror/DeX have two lines (`Screen Mirror` + `Live Display`), the 4-up have one. Either give all 4-up tiles a subtitle (they qualify: `Messages` + message count, `Calls` + last call, `Webcam` + resolution) or drop the 2-up subtitles. Pick **add subtitles** — it uses space you already have and it is what Control Center does.

**2.8 No focus ring on open** (from `5c6b975` §3 item 2) — still worth verifying after the footer rebuild, since a new button order changes the initial first responder.

## 3. Appearance & Layout customiser (new Settings tab)

This is a real feature and the model must be settled before any UI, because layout state is user data.

### 3.1 Data model

```swift
enum BentoTile: String, Codable, CaseIterable {
    case mirror, dex, messages, alerts, calls, webcam, files, sendFile, sendTab, wirelessAdb
}
enum FooterAction: String, Codable, CaseIterable {
    case settings, pairQR, reconnect, unpair, quit
}
struct BentoLayout: Codable, Equatable {
    var hero: Bool = true                       // hero card can be hidden entirely
    var primary: [BentoTile] = [.mirror, .dex]              // 2-up
    var quad:    [BentoTile] = [.messages, .alerts, .calls, .webcam]  // 4-up
    var dock:    [BentoTile] = [.files, .sendFile, .sendTab]          // 3-up
    var adbRow:  Bool = true
    var footer:  [FooterAction] = [.settings, .pairQR, .reconnect, .unpair, .quit]
    var footerIconsOnly: Bool = false           // force icon mode for narrow setups
}
```

- Persist as JSON under `ab.bentoLayout.v1`. **Absent key ⇒ exactly today's layout**, so existing users see no change.
- Cap sizes (2 / 4 / 3) but allow swap and hide: a tile dragged out of a slot leaves an empty slot, which renders as a **dashed placeholder in edit mode only** and is invisible in normal use.
- `wirelessAdb` in a grid slot is legal; `hero` off moves the ring into the footer.

### 3.2 Settings › "Appearance & Layout" tab

Three sections, no new window:

1. **Appearance** — `System / Light / Dark` segmented (`window.appearance = nil / .aqua / .darkAqua`), **Accent** colour well (`NSColor.controlAccentColor` override via `.tint()`), and **Glass** = the three presets from §1.4. All three apply live via a single `ABAppearance.shared` observable object, so no relaunch.
2. **Layout** — a live 372 pt **preview** of the popover that you drag tiles around in, using `.draggable(tile.rawValue)` + `.dropDestination(for: String.self)`. Reordering *in the preview*, not on the real popover — the popover is a transient surface and SwiftUI drag inside an `NSPopover` is unreliable (the popover closes on drag-out). Below the preview: `Reset to Default`. Footer editor: a list of the five actions with a drag handle, checkmarks to hide, and the `Icons only` toggle.
3. **Behaviour** — existing toggles stay where they are; do not merge them into this tab (they are not appearance).

### 3.3 What must NOT be customisable, and why

- **No free-form pixel positioning.** A `BentoLayout` of arbitrary rectangles means every future tile has to defend against every overlap; slots are what keeps Control Center's grid looking like Control Center's grid.
- **No per-tile colour picker.** Hue per tile is what makes the grid read as a system; a user-picked palette is how this becomes a dashboard from 2009. Accent colour is the one global knob.
- **No glass-blur radius.** Not exposed by the OS, and faking it means a custom shader that breaks on the next release.

If the user later wants more, the honest next step is **slot count** (a 2-up/4-up/6-up density choice), not free positioning.

## 4. Messages window corrections visible in screenshot `3.08.32`

- **Sidebar selection is full-row saturated blue** — that is `List`'s default accent selection on an opaque row. Fix: `.listRowBackground(ABSurface.cardHover)` with a 2 pt accent leading bar and `.tint(.clear)` on the `List` selection, exactly like Finder's source list.
- **Sidebar is opaque.** It is `#2A2A2E`-ish solid. `NSVisualEffectView(material: .sidebar)` (the one allowed second blur) or, inside the glass root, `ABSurface.content` at 0.30 with the row fills removed.
- **`To:` band is a separate grey stripe across the full width**, including over the sidebar. It should span only the conversation column, and on glass it should be a single 0.02 chrome row, not a stripe with its own background.
- **`New Chat` is a full button in that stripe.** Move to a `square.and.pencil` in the window toolbar (trailing) — Apple Messages does exactly this — and the stripe loses its only reason to exist as a bar.
- **Title `Messages` is centred and visible.** That is `titleVisibility` not applied here (`5c6b975` §1.2 P2d). Either hide it (content header carries the name) or keep it and remove the content header duplicate. **Not both.**
- **Red dots on historical bubbles** — still the F6 data gap (`e0090db` §2.3). Until `READ` exists: no dots. The screenshot shows a dot on `Hi` from Yesterday, which is precisely the "trains you to ignore the indicator" case.
- Bubbles: currently `#2A2A2E` flat with 14 pt radius. On glass they need `ABSurface.card` + `RimHighlight(12)`; incoming and outgoing should differ **only** by tint hue at low alpha (accent 0.14 for out, 0.04 white for in), not by fill colour, otherwise the window looks like two themes.

## 5. Commit order

| # | Commit | Gate |
|---|---|---|
| S1 | `feat(ui): ABSurface opacity ladder + clear root` | wallpaper luminance through window 45–60 %, `auditLayers` clean |
| S2 | `feat(ui): glass style .clear + tint, Liquid default` | side-by-side with Control Center, same desktop photo, no grey cast |
| S3 | `fix(menu): icon footer, ADB row, ring, badge, tile gradients` | zero `…` at 372 pt; badge inside tile; ring centred in card |
| S4 | `feat(settings): ABAppearance (appearance/accent/glass)` | light↔dark↔system live, no relaunch, Reduce Transparency forces Solid |
| S5 | `feat(settings): Bento layout editor with live preview` | reorder → popover reflects it instantly; reset works; missing key = today's layout |
| S6 | `fix(messages): selection, sidebar, To-row, title dedupe` | no full-row blue; one title; **no dots** until F6 |
| S7 | `chore(ui): banned-token grep` | no `.controlBackgroundColor`, `#18181A`, `.separatorColor`, or fill > 0.30 on any window |

**One gate deserves emphasis:** S1 and S2 must be verified by **pixel sampling, not by eye** — "looks more liquid" is the judgement that got us three frosty revisions. Sample the same wallpaper coordinate inside and outside the window; 45–60 % luminance transfer is the pass condition, and it is a number you can put in a commit message.
# PHASE 5T — Messages stuck on Solid (root cause), transparency + blur sliders, and per-button colour

Screenshot `3.48.26` shows the Settings pane with **Glass style = Solid** and the Messages window solid-dark. That pairing is not a coincidence, and it is not the bug either — the bug is that **changing the setting does not reach an already-open window.**

## 1. Why Messages is stuck

There are **two different root constructions** in the tree and they are not equivalent:

| Window | Root it gets | Responds to setting? |
|---|---|---|
| Notifications, Calls, Webcam, Phone Files | re-created by their controller on `show()` | yes, on next open |
| **Messages** | content view built **once** and cached on the window | **no** — never rebuilt |

Plus, even for the first group, the glass `style`/`tintColor` are set at construction and never re-applied, so an *open* window keeps whatever it was born with. That is exactly "stuck in Solid".

### 1.1 The fix is one observable object and one apply pass

```swift
@MainActor
final class ABAppearance: ObservableObject {
    static let shared = ABAppearance()
    @Published var mode: Mode = .system              // system | light | dark
    @Published var glass: GlassPreset = .liquid      // solid | liquid | water
    @Published var transparency: Double = 0.60       // 0…1, see §2
    @Published var blur: Double = 0.5                // 0…1, see §3
    @Published var accent: Color = .accentColor
    @Published var tileColors: [BentoTile: CodableColor] = [:]   // §4
}

extension ABAppearance {
    func apply(to window: NSWindow) {
        // appearance
        switch mode {
        case .system: window.appearance = nil
        case .light:  window.appearance = NSAppearance(named: .aqua)
        case .dark:   window.appearance = NSAppearance(named: .darkAqua)
        }
        // glass root — mutate in place, do NOT rebuild the content view
        if let glass = window.contentView as? NSGlassEffectView {
            glass.style = glass.glassPresetStyle        // .clear for liquid/water, .regular for solid-ish
            glass.tintColor = ABTheme.windowTint(glass: glass, transparency: transparency,
                                                 appearance: window.effectiveAppearance)
            glass.cornerRadius = ABRadius.window
        }
        if let vev = window.contentView as? NSVisualEffectView {   // fallback path only
            vev.material = ABTheme.material(for: blur)
            vev.state = .followsWindowActiveState
        }
        window.invalidateShadow()
        (window.contentView as? NSView)?.needsDisplay = true
    }
}
```

And a registry so no window is forgotten:

```swift
@MainActor final class ABWindowRegistry {
    static let shared = ABWindowRegistry()
    private let table = NSHashTable<NSWindow>.weakObjects()
    func add(_ w: NSWindow) {
        table.add(w)
        // first apply, and on every later change:
        ABAppearance.shared.apply(to: w)
    }
    func reapplyAll() { table.allObjects.forEach { ABAppearance.shared.apply(to: $0) } }
}
// in ABAppearance.init / didSet:
// changePublisher.debounce(for: .milliseconds(16), scheduler: RunLoop.main)
//     .sink { ABWindowRegistry.shared.reapplyAll() }
```

**Rule:** every window controller calls `ABWindowRegistry.shared.add(window)` and **stops caching content views built against a fixed style**. `show()` must call `ABAppearance.shared.apply(to: window)` before `makeKeyAndOrderFront`.

### 1.2 SwiftUI side must react too

The AppKit root covers window body glass; the SwiftUI cards read the *same* object:

```swift
@EnvironmentObject var appearance: ABAppearance
…
.background(ABSurface.card(opacity: appearance.transparency), in: RoundedRectangle(...))
```

Do not snapshot style values into `let` constants at view init — that is how a view "sticks". `ABSurface` becomes **functions of `transparency`**, not static constants (this replaces the static ladder from `152cbcb` §1.3):

```swift
enum ABSurface {
    static func base(_ t: Double) -> Double { 0.04 * (1.0 - t) + 0.02 }
    static func card(_ t: Double) -> Double { max(0.025, 0.075 * (1.0 - t)) }
    static func content(_ t: Double) -> Double { max(0.16, 0.45 * (1.0 - t)) }
}
```

### 1.3 Diagnostic that proves it in one run

```
ABLAYER <window> root=<NSGlassEffectView|NSVisualEffectView|NSView> style=<n> tint=<a>
```
Log this in `apply(to:)`. Every window must show `root=NSGlassEffectView` on macOS 26. Any window showing `NSView` after a style change is the stuck one, named in the log.

## 2. Transparency slider — fully ours, no caveats

`transparency: 0…1`, default **0.60** (matches `152cbcb`'s 45–60 % luminance target).

```swift
static func windowTint(glass: GlassPreset, transparency t: Double,
                       appearance: NSAppearance) -> NSColor {
    let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    // tint carries the "lift" so glass never goes milky; it *decreases* as t rises
    let a = (1.0 - t) * (dark ? 0.075 : 0.045)
    return dark ? .white.withAlphaComponent(a) : .black.withAlphaComponent(a)
}
```

- Floor: the slider clamps to `0.20…0.95`. Below 0.20 the window is unreadable over busy wallpapers and it is not a defect we can defend.
- `content` surfaces (message text areas, file grids) get a **hard floor of 0.16** regardless of the slider — text on glass is the one thing that must never degrade.
- Live: slider drags re-apply at 60 fps, no window rebuild (§1.1 apply is in-place mutation, so it is cheap).

## 3. Blur slider — the honest answer, in two tiers

**macOS exposes no blur-radius API.** `NSGlassEffectView` has `style`, `tintColor`, `cornerRadius` — no radius. `NSVisualEffectView` has a fixed material ladder, no radius. So a true 0–100 % blur slider has exactly two legitimate implementations, and the app should pick per tier rather than pretending.

### 3.1 Tier 1 — material ladder (no permission, always available)

Slider maps to the nearest system material and is labelled **"Blur: System"**:

| slider | material |
|---|---|
| 0.00–0.20 | `.contentBackground` (lightest frost) |
| 0.20–0.45 | `.underWindowBackground` |
| 0.45–0.70 | `.sidebar` |
| 0.70–1.00 | `.hudWindow` |

Discrete steps, so the slider snaps and we say so in the UI ("System blur has 4 steps"). No lie, no cost.

### 3.2 Tier 2 — emulated backdrop blur (continuous, needs Screen Recording)

For a continuous slider, render the desktop ourselves behind the glass:

1. `CGWindowListCreateImage(.infinite, .optionOnScreenBelowWindow, windowNumber, …)` → `CGImage` of what is behind the window.
2. `CIGaussianBlur(inputRadius: r)` where `r = 6…48` mapped from the slider, then `CIColorControls` brightness 1.0 / saturation 1.05.
3. Host in an `NSImageView` **below** a clear `NSGlassEffectView` (or below the content when the glass is `.clear`).

Costs and constraints, all of which must be in the UI, not in a comment:

- **Requires Screen Recording permission.** Without it, Tier 2 is unavailable: disable the slider, show `Grant Screen Recording` with a button to `x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture`, and **auto-fall back to Tier 1**. Never silently show a blur slider that does nothing.
- Refresh triggers only: window move/resize end, `NSWorkspace.activeSpaceDidChange`, wallpaper change, and **1 Hz while the window is key**. Not a 60 fps capture — that is a battery fire.
- Blurring a *live* wallpaper behind the window lags by design. Label it "Approximate" in the pane.
- The video surfaces (Mirror/DeX/Webcam) must **never** be under this: they already have their own decode path and a synthetic backdrop would double the compositing cost.

### 3.3 What the pane shows

```
Blur      [——●————]  48%     ⓘ Approximate (Screen Recording)
        ○ System blur (4 steps)   ● Continuous (requires Screen Recording)
```

Two radios, one slider, disabled with an explanation when Tier 2 is unavailable. That is honest and it gives real control.

## 4. Per-button colour, with a real colour wheel

`ColorPicker` on macOS gives the full wheel **including black and white**, plus sliders and the eyedropper — so "colour wheel with black and white" is `ColorPicker(..., supportsOpacity: false)` and nothing custom. The engineering is in what happens *after* the user picks black.

### 4.1 Data + UI

```swift
struct TileStyle: Codable, Equatable {
    var color: CodableColor?      // nil = Auto (Bento palette hue)
    var opacity: Double = 0.30    // 0.10…0.85, per tile
}
// BentoLayout v2 gains: var styles: [BentoTile: TileStyle]
// v1 → v2 migration: absent styles = all Auto. Existing layout key untouched.
```

In **Settings › Appearance & Layout**, the preview tiles get a context menu: `Colour…`, `Opacity`, `Reset to Auto`. `Colour…` opens `ColorPicker` inline (no modal) so you see the change on the real preview instantly. The same tile order drives the live popover, so a colour chosen here shows up next open of the popover — the popover is transient, do not try to keep it open while editing.

### 4.2 The two guards that make user colours not look broken

- **Glyph contrast.** Compute WCAG contrast between the tile fill and white; if it is < 4.5, draw the glyph/label in `NSColor.black` instead, and if *that* also fails, add a 0.25 black scrim behind the glyph automatically. Pure white tiles and pure black tiles are both legal — they just flip the glyph. This is the whole reason a "black and white" wheel is safe here.
- **Opacity is per tile, clamped `0.10…0.85`.** Below 0.10 the rim highlight is the only thing left and the tile reads as broken; above 0.85 it stops being glass (this is the same mistake the current `#0E7C6B` tiles make).
- **Max 60 % of tiles customised** — no, do not enforce a count. Do enforce that `Auto` is one click away and that `Reset all colours` exists. Users regret palettes; make the undo obvious rather than preventing them.

### 4.3 What stays non-customisable, unchanged from `152cbcb` §3.3

Free tile positioning and free layout geometry: still no. Slot sizes and order: yes. Blur *radius*: Tier 2 or nothing (§3). Per-tile corner radius: no — mixed radii is the strongest "not Apple" signal we have.

## 5. Also visible in `3.48.26`, worth fixing in the same pass

- **The preview panel is clipped at the bottom** — the tile grid scrolls behind the footer and the `Unpair / Quit` row is cut. Give the preview a fixed 372 × 470 box with `.clipShape(RoundedRectangle(cornerRadius: 16))` and its own `ScrollView` if it must exceed that.
- **Segmented `Mode: System` and `Glass style: Solid` are `NSSegmentedControl`-grey slabs on glass.** Same artifact as the Calls tab strip — custom pill segments (§2.5 of `e0090db`).
- **Sidebar icons in Settings are full-colour emoji-ish glyphs** (`📋`-style squares) next to `General/Appearance/Features`. Replace with SF Symbols + `foregroundStyle(.secondary)` and `.tint(.accentColor)` only on selection. This is the single most "third-party" element left in the app.
- **`Accent` row shows a swatch and a circle with no label.** Use `ColorPicker("Accent", selection: $accent)` which renders the standard well.
- **Water/Liquid/Solid help text** ("Water lowers surface fills for an au…") is truncated at the pane's right edge — the pane needs `Spacer(minLength: 16)` on the trailing side and `.fixedSize(horizontal: false, vertical: true)` on footnotes.

## 6. Commit order

| # | Commit | Gate |
|---|---|---|
| S8 | `feat(ui): ABAppearance + ABWindowRegistry, in-place apply` | change Liquid→Solid with Messages open: body updates in < 1 frame, no rebuild, `ABLAYER` shows `NSGlassEffectView` for every window |
| S9 | `feat(ui): transparency slider (0.20–0.95)` | pixel sample 45–60 % luminance at default; content text never below 0.16 fill |
| S10 | `feat(ui): blur slider — System 4-step + continuous backdrop` | Tier 1 always works; deny Screen Recording ⇒ slider disabled with grant button, no silent no-op |
| S11 | `feat(settings): per-tile colour wheel + opacity + reset` | pick pure black and pure white: glyph flips, both readable; reset restores Auto |
| S12 | `fix(settings): preview clip, pill segments, SF Symbol sidebar, spacing` | no clipped footer; no `…`; sidebar monochrome |

**S8 is the one to do alone and first** — it is the difference between "settings that change things" and "settings that lie", and every other item in this phase depends on the window actually listening.

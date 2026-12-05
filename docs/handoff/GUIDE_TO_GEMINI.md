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

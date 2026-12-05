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

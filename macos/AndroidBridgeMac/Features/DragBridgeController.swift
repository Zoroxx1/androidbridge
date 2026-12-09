import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// Part 1 — Seamless Single-Gesture Mac Drag Bridge Controller.
///
/// Flow (zero pills, zero chips on the happy path):
/// 1. Phone reports `drag_started` with the normalized coordinates `(dropNormX, dropNormY)` of its
///    nearly-invisible top-center `TYPE_APPLICATION_OVERLAY` drop target.
/// 2. While `phoneDragActive` and the physical left mouse button is still down, we track `mouseDragged`.
///    The instant the cursor exits the Mirror/DeX video bounds:
///    - Inject a synthetic `leftMouseDragged` + `leftMouseUp` directly to `scrcpyPID` (`CGEvent.postToPid`)
///      at the overlay's exact coordinates (no `adb shell input swipe`, no cursor jump, no Multi-Window trigger).
///    - Store the latest `mouseDragged` event and wait for `drag_payload` (< 150ms target; 400ms placeholder fallback).
/// 3. On `drag_payload`, immediately pre-stage items < 5 MB and invoke `NSView.beginDraggingSession`
///    while the user's physical mouse button is still down, with one `NSFilePromiseProvider` per item
///    and a custom drag image showing icon, filename, and multi-select badge.
/// 4. In `writePromiseTo:`, stream real bytes via `TransferEngine` with published `NSProgress`
///    so Finder displays a native progress bar on the drop destination.
/// 5. Esc or re-entering / dropping inside the Mirror window cancels and cleans up.
/// 6. Logs millisecond timestamps for: `drag_started`, `cursor_exit`, `injected_drop`,
///    `drag_payload_received`, and `begin_dragging_session` to both `NSLog` and the private cache log.
@MainActor
final class DragBridgeController: NSObject {

    static let shared = DragBridgeController()

    private var hostWindow: NSWindow?
    private var hostView: DragBridgeSurfaceView?
    private var dragMonitor: Any?
    private var rightClickMonitor: Any?
    private var keyMonitor: Any?
    private var lastContextMenuAt: CFAbsoluteTime = 0
    private var lastContextNormPoint: (x: Double, y: Double) = (0.5, 0.5)
    private var lastContextScreenPoint: NSPoint = .zero

    private var serial: String = ""
    private var isDexMode: Bool = false
    private var isActiveCast: Bool = false
    private var scrcpyPID: pid_t = 0
    private var currentVideoRect: NSRect = .zero
    private var currentCGVideoRect: CGRect = .zero

    private var phoneDragActive = false
    private var activeDragId: String = ""
    private var activeDisplayId: Int = 0
    private var dropNormX: Double = 0.5
    private var dropNormY: Double = 0.08
    private var phoneDisplayWidth: CGFloat = 0
    private var phoneDisplayHeight: CGFloat = 0
    private(set) var phoneCanDrawOverlays: Bool = true
    private struct MouseSample: Sendable {
        let isMouseUp: Bool
        let modifierFlagsRaw: UInt
        let eventNumber: Int
        let screenX: Double
        let screenY: Double
    }

    private var exitTriggered = false
    private var dropInjectedForCurrentDrag = false
    private var macSessionActive = false
    private var cursorExitedAt: CFAbsoluteTime = 0
    private var latestMouseSample: MouseSample?

    private var activeMimeTypes: [String] = []
    private var activeEstimatedCount: Int = 1
    private var dragPayloadReceivedForCurrentDrag = false
    private var placeholderTimer: Timer?
    private var captureFallbackTimer: Timer?
    private var adbReleaseFallbackTimer: Timer?
    private var pendingSafetyCleanupTimer: Timer?
    private var activePendingDelegate: PendingDragPromiseDelegate?

    private let preStagedStore = PreStageStore()
    private let latencyTracker = DragLatencyTracker()
    private var didPromptAccessibilityThisLaunch = false
    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private let tapState = DragEventTapState()

    /// Legacy Mirror/DeX edge-drag-out interception is disabled in favor of instant
    /// Pick & Share -> DragReadyChip (right-click context menu & control bar button).
    var isEnabled: Bool = false {
        didSet {
            if !isEnabled {
                cancelActiveDrag()
            }
        }
    }

    private var suspendedForDexCast: Bool = false

    /// Suspends the CGEventTap and cancels any in-flight drag while Samsung DeX is active
    /// so scrcpy gets native right-click and zero input-tap interference.
    func setDexCastActive(_ active: Bool) {
        suspendedForDexCast = active
        if active {
            cancelActiveDrag()
            setEventTapEnabled(false)
        } else if isEnabled && isActiveCast {
            ensureEventTap()
            setEventTapEnabled(true)
        }
    }

    var deadZonePx: Double {
        get {
            let v = UserDefaults.standard.double(forKey: "drag_dead_zone_px")
            return v > 0 ? v : 12.0
        }
        set {
            let clamped = min(max(newValue, 6.0), 24.0)
            UserDefaults.standard.set(clamped, forKey: "drag_dead_zone_px")
            tapState.updateGeometry(
                cgVideoRect: currentCGVideoRect,
                scrcpyPID: scrcpyPID,
                isDexMode: isDexMode,
                deadZonePx: clamped
            )
        }
    }

    var isDragInFlight: Bool {
        phoneDragActive || exitTriggered || macSessionActive
    }

    private override init() {
        super.init()
    }

    func activate() {
        // Silent startup check: never pop macOS "Device Control and Data Access" dialog on launch!
        // Users can trigger the system prompt explicitly from Settings -> System & Permissions.
        if !AXIsProcessTrusted() {
            NSLog("AndroidBridge/DragBridge: Accessibility not yet granted — silent startup check")
        }
        TransferEngine.shared.onDragStarted = { dragId, mimeTypes, count, normX, normY, dispId, dispW, dispH in
            Task { @MainActor in
                DragBridgeController.shared.handleDragStarted(
                    dragId: dragId,
                    mimeTypes: mimeTypes,
                    estimatedCount: count,
                    dropNormX: normX,
                    dropNormY: normY,
                    displayId: dispId,
                    displayWidth: dispW,
                    displayHeight: dispH
                )
            }
        }
        TransferEngine.shared.onCaptureArmed = { dragId, armed in
            Task { @MainActor in
                DragBridgeController.shared.handleCaptureArmed(dragId: dragId, armed: armed)
            }
        }
        TransferEngine.shared.onAgentStatus = { canDraw in
            Task { @MainActor in
                DragBridgeController.shared.phoneCanDrawOverlays = canDraw
                if !canDraw {
                    ConnectionManager.shared.recordActivity("Enable 'Appear on top' for AndroidBridge on phone for Mirror/DeX drag")
                }
            }
        }
        TransferEngine.shared.onDragPayload = { dragId, items, countSource, found, reason, reportedCount, resolvedCount, folderCount in
            Task { @MainActor in
                DragBridgeController.shared.handleDragPayload(
                    dragId: dragId,
                    items: items,
                    countSource: countSource,
                    found: found,
                    reason: reason,
                    reportedCount: reportedCount,
                    resolvedCount: resolvedCount,
                    folderCount: folderCount
                )
            }
        }
        TransferEngine.shared.onDragEnded = { dragId, success in
            Task { @MainActor in
                DragBridgeController.shared.handleDragEnded(dragId: dragId, success: success)
            }
        }
    }

    func update(
        cocoaVideoRect: NSRect,
        cgVideoRect: CGRect,
        serial: String,
        dexMode: Bool,
        scrcpyPID: pid_t,
        active: Bool
    ) {
        let serialChanged = (self.serial != serial) && !serial.isEmpty
        self.serial = serial
        self.isDexMode = dexMode
        self.scrcpyPID = scrcpyPID
        self.isActiveCast = active
        self.currentVideoRect = cocoaVideoRect
        self.currentCGVideoRect = cgVideoRect

        tapState.updateGeometry(cgVideoRect: cgVideoRect, scrcpyPID: scrcpyPID, isDexMode: dexMode, deadZonePx: deadZonePx)

        if !active && !macSessionActive {
            phoneDragActive = false
            exitTriggered = false
            dropInjectedForCurrentDrag = false
            tapState.setPhoneDragActive(false)
            tapState.setSuppressScrcpy(false)
            setEventTapEnabled(false)
            placeholderTimer?.invalidate()
            placeholderTimer = nil
            captureFallbackTimer?.invalidate()
            captureFallbackTimer = nil
            hostWindow?.orderOut(nil)
            return
        }

        if serialChanged {
            TransferEngine.shared.updatePreferredSerial(serial)
        }
        ensureMonitors()
        if isEnabled {
            ensureEventTap()
            setEventTapEnabled(active)
        } else {
            setEventTapEnabled(false)
        }
        if hostWindow == nil {
            buildHostWindow()
        }
    }

    func ensurePhoneAgentReady(serial: String) {
        guard !serial.isEmpty else { return }
        TransferEngine.shared.updatePreferredSerial(serial)
    }

    func hide() {
        isActiveCast = false
        phoneDragActive = false
        exitTriggered = false
        dropInjectedForCurrentDrag = false
        dragPayloadReceivedForCurrentDrag = false
        macSessionActive = false
        tapState.setPhoneDragActive(false)
        tapState.setSuppressScrcpy(false)
        setEventTapEnabled(false)
        placeholderTimer?.invalidate()
        placeholderTimer = nil
        captureFallbackTimer?.invalidate()
        captureFallbackTimer = nil
        adbReleaseFallbackTimer?.invalidate()
        adbReleaseFallbackTimer = nil
        pendingSafetyCleanupTimer?.invalidate()
        pendingSafetyCleanupTimer = nil
        hostWindow?.orderOut(nil)
        DragReadyChip.shared.hide()
    }

    // ------------------------------------------------------------- Phone Drag Events

    private func handleDragStarted(
        dragId: String,
        mimeTypes: [String],
        estimatedCount: Int,
        dropNormX: Double,
        dropNormY: Double,
        displayId: Int,
        displayWidth: Int,
        displayHeight: Int
    ) {
        guard isEnabled else { return }
        guard !suspendedForDexCast else { return }
        if !isActiveCast || currentVideoRect.width <= 1 {
            ScreenMirrorWindow.shared.adoptExistingScrcpyIfNeeded()
        }
        phoneDragActive = true
        activeDragId = dragId
        activeDisplayId = displayId
        activeMimeTypes = mimeTypes
        activeEstimatedCount = max(1, estimatedCount)
        dragPayloadReceivedForCurrentDrag = false
        self.dropNormX = dropNormX
        self.dropNormY = dropNormY
        self.phoneDisplayWidth = CGFloat(displayWidth)
        self.phoneDisplayHeight = CGFloat(displayHeight)
        exitTriggered = false
        dropInjectedForCurrentDrag = false
        macSessionActive = false
        activePendingDelegate?.cancel()
        activePendingDelegate = nil
        tapState.setPhoneDragActive(true)
        placeholderTimer?.invalidate()
        placeholderTimer = nil
        captureFallbackTimer?.invalidate()
        captureFallbackTimer = nil
        adbReleaseFallbackTimer?.invalidate()
        adbReleaseFallbackTimer = nil
        pendingSafetyCleanupTimer?.invalidate()
        pendingSafetyCleanupTimer = nil
        preStagedStore.clear()
        NSLog("[DragBridge] 3_drag_started_received dragId=\(dragId) display=\(displayId) (\(displayWidth)x\(displayHeight)) est=\(estimatedCount)")
        latencyTracker.begin(dragId: dragId, note: "est=\(estimatedCount) disp=\(displayWidth)x\(displayHeight) norm=(\(String(format: "%.2f", dropNormX)),\(String(format: "%.2f", dropNormY)))")
    }

    private func handleCaptureArmed(dragId: String, armed: Bool) {
        guard exitTriggered, !dropInjectedForCurrentDrag, activeDragId == dragId else { return }
        captureFallbackTimer?.invalidate()
        captureFallbackTimer = nil
        guard armed else {
            NSLog("[DragBridge] capture_armed=false dragId=\(dragId) — skipping synthetic drop")
            cancelActiveDrag()
            return
        }
        performSyntheticScrcpyMouseUp()
    }

    private static func humanRefusalMessage(reason: String) -> String {
        switch reason {
        case "multi_folder":
            return "Selection spans multiple folders — use Share → AndroidBridge on your phone"
        case "folder_mismatch":
            return "Partial folder selection cannot be dragged — use Share → AndroidBridge on your phone"
        case "count_unknown":
            return "Selection count unreadable — use Share → AndroidBridge on your phone"
        case "too_many":
            return "Selection exceeds 100,000 item cap — use Share → AndroidBridge on your phone"
        default:
            return "Drag selection unavailable — use Share → AndroidBridge on your phone"
        }
    }

    private func handleDragPayload(
        dragId: String,
        items: [AgentDragItem],
        countSource: String,
        found: Bool,
        reason: String,
        reportedCount: Int,
        resolvedCount: Int,
        folderCount: Int
    ) {
        placeholderTimer?.invalidate()
        placeholderTimer = nil
        adbReleaseFallbackTimer?.invalidate()
        adbReleaseFallbackTimer = nil
        pendingSafetyCleanupTimer?.invalidate()
        pendingSafetyCleanupTimer = nil

        guard found, !items.isEmpty else {
            let effectiveReason = reason.isEmpty ? "no_items" : reason
            NSLog(
                "[DragBridge] drag_settled dragId=%@ ok=0 fail=0 refused=%@ reported=%d resolved=%d folder=%d",
                dragId,
                effectiveReason,
                reportedCount,
                resolvedCount,
                folderCount
            )
            ConnectionManager.shared.recordActivity(Self.humanRefusalMessage(reason: effectiveReason))
            DragReadyChip.shared.hide()
            activePendingDelegate?.cancel()
            activePendingDelegate = nil
            phoneDragActive = false
            exitTriggered = false
            cleanupDrag(dragId: dragId)
            return
        }

        dragPayloadReceivedForCurrentDrag = true
        NSLog("[DragBridge] 6_drag_payload dragId=\(dragId) items=\(items.count) countSource=\(countSource)")
        latencyTracker.mark("drag_payload_received", detail: "items=\(items.count)")
        placeholderTimer?.invalidate()
        placeholderTimer = nil
        adbReleaseFallbackTimer?.invalidate()
        adbReleaseFallbackTimer = nil
        pendingSafetyCleanupTimer?.invalidate()
        pendingSafetyCleanupTimer = nil

        // Resolve deferred promise session FIRST so PendingDragPromiseDelegate.writePromiseTo
        // streams directly to the drop destination without competing against duplicate pre-staging.
        if let pending = activePendingDelegate {
            pending.resolve(dragId: dragId, items: items)
            activePendingDelegate = nil
            return
        }

        let isWireless = ScreenMirrorWindow.shared.isWirelessCastActive
        let batchItems = items.map { DragTargetPolicy.BatchItem(index: $0.index, sizeBytes: $0.size, isDir: $0.isDir) }
        let plan = DragTargetPolicy.planBatch(items: batchItems, isWireless: isWireless)
        let preStageSet = Set(plan.preStageIndices)
        NSLog(
            "[DragBridge] batch_plan dragId=%@ wireless=%@ total=%d preStage=%d lazy=%d metaOnly=%d preStageBytes=%lld",
            dragId,
            isWireless ? "true" : "false",
            items.count,
            plan.preStageIndices.count,
            plan.lazyIndices.count,
            plan.metadataOnlyIndices.count,
            plan.preStageTotalBytes
        )

        let store = self.preStagedStore
        let stageGroup = DispatchGroup()
        var stagingCount = 0
        if !preStageSet.isEmpty {
            let stageRoot = Self.dragStagingDir(for: dragId)
            try? FileManager.default.createDirectory(at: stageRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: 0o700)])
            for item in items where preStageSet.contains(item.index) {
                let key = DragTargetPolicy.promiseKey(dragId: dragId, index: item.index)
                let itemDir = stageRoot.appendingPathComponent("\(item.index)", isDirectory: true)
                try? FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: 0o700)])
                let safeName = Self.sanitizedLeafName(item.name)
                let dest = itemDir.appendingPathComponent(safeName)
                stagingCount += 1
                stageGroup.enter()
                TransferEngine.shared.fetch(
                    source: .dragItem(dragId: dragId, index: item.index),
                    isDir: false,
                    expectedSize: item.size,
                    to: dest
                ) { err in
                    if err == nil {
                        store.set(key, dest)
                    }
                    stageGroup.leave()
                }
            }
        }

        let launchNow: @MainActor () -> Void = { [weak self] in
            guard let self, !self.macSessionActive, self.activeDragId == dragId else { return }
            let mouseStillDown = (NSEvent.pressedMouseButtons & 1) != 0
            let allowSeamless = DragTargetPolicy.shouldUseSeamlessDrag(
                isWireless: isWireless,
                itemCount: items.count,
                phoneDragActive: self.phoneDragActive
            )
            if mouseStillDown && allowSeamless {
                self.startSeamlessMacDrag(dragId: dragId, items: items)
            } else {
                DragReadyChip.shared.showDragItems(dragId: dragId, items: items, near: NSEvent.mouseLocation) { key in
                    store.get(key)
                }
                self.phoneDragActive = false
                self.exitTriggered = false
            }
        }

        if stagingCount > 0 {
            let waitMs = min(220, 40 + 6 * stagingCount)
            DispatchQueue.global(qos: .userInitiated).async {
                _ = stageGroup.wait(timeout: .now() + .milliseconds(waitMs))
                Task { @MainActor in launchNow() }
            }
        } else {
            launchNow()
        }
    }

    private func handleDragEnded(dragId: String, success: Bool) {
        if activeDragId == dragId && !macSessionActive {
            phoneDragActive = false
            exitTriggered = false
        }
        if !success && !macSessionActive {
            cleanupDrag(dragId: dragId)
        }
    }

    // ------------------------------------------------------------- Global Mouse & Cursor Exit

    private nonisolated static func installGlobalMouseMonitor() -> Any? {
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { event in
            let loc = NSEvent.mouseLocation
            let sample = MouseSample(
                isMouseUp: event.type == .leftMouseUp,
                modifierFlagsRaw: event.modifierFlags.rawValue,
                eventNumber: event.eventNumber,
                screenX: Double(loc.x),
                screenY: Double(loc.y)
            )
            Task { @MainActor in
                DragBridgeController.shared.handleGlobalMouseSample(sample)
            }
        }
    }

    private nonisolated static func installLocalEscapeMonitor() -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            if code == 53 { // Escape
                Task { @MainActor in
                    DragBridgeController.shared.cancelActiveDrag()
                }
            }
            return event
        }
    }

    private nonisolated static func installGlobalRightClickMonitor() -> Any? {
        NSEvent.addGlobalMonitorForEvents(matching: .rightMouseDown) { event in
            if event.modifierFlags.contains(.option) { return }
            let loc = NSEvent.mouseLocation
            Task { @MainActor in
                let ctrl = DragBridgeController.shared
                guard ctrl.isActiveCast, ctrl.currentVideoRect.contains(loc) else { return }
                ctrl.showScrcpyContextMenu(at: loc)
            }
        }
    }

    private func ensureMonitors() {
        // Only install high-frequency leftMouseDragged monitor when legacy edge-drag is enabled;
        // avoids spawning 60-120 MainActor Tasks/sec during normal Mirror/DeX scrolling and UI use.
        if isEnabled, dragMonitor == nil {
            dragMonitor = Self.installGlobalMouseMonitor()
        }
        if rightClickMonitor == nil {
            rightClickMonitor = Self.installGlobalRightClickMonitor()
        }
        if keyMonitor == nil {
            keyMonitor = Self.installLocalEscapeMonitor()
        }
    }

    private func handleGlobalMouseSample(_ sample: MouseSample) {
        guard isActiveCast else { return }

        if sample.isMouseUp {
            placeholderTimer?.invalidate()
            placeholderTimer = nil
            if phoneDragActive && !exitTriggered {
                // Released inside Mirror window without leaving -> normal phone drop / cancel.
                phoneDragActive = false
            }
            return
        }

        latestMouseSample = sample
        guard phoneDragActive, !exitTriggered, !macSessionActive else { return }
        guard sample.screenX.isFinite, sample.screenY.isFinite else { return }

        let loc = NSPoint(x: sample.screenX, y: sample.screenY)
        // Trigger the exact instant the cursor leaves the Mirror/DeX video bounds.
        if !currentVideoRect.contains(loc) {
            exitTriggered = true
            dropInjectedForCurrentDrag = false
            cursorExitedAt = CFAbsoluteTimeGetCurrent()
            tapState.setSuppressScrcpy(true)
            NSLog("[DragBridge] 4_cursor_exit dragId=\(activeDragId) pt=(\(Int(loc.x)),\(Int(loc.y)))")
            latencyTracker.mark("cursor_exit", detail: "pt=(\(Int(loc.x)),\(Int(loc.y)))")
            requestFullScreenCaptureAndDrop()
            schedulePlaceholderFallback()
        }
    }

    // ------------------------------------------------------------- STAGE 2: Targeted CGEvent Dead-Zone Tap (0% Idle CPU)

    func showScrcpyContextMenu(at screenPoint: NSPoint) {
        guard isActiveCast else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastContextMenuAt > 0.25 else { return }
        lastContextMenuAt = now
        lastContextScreenPoint = screenPoint
        if currentVideoRect.width > 1, currentVideoRect.height > 1 {
            let nx = min(max(Double((screenPoint.x - currentVideoRect.minX) / currentVideoRect.width), 0.0), 1.0)
            let ny = min(max(1.0 - Double((screenPoint.y - currentVideoRect.minY) / currentVideoRect.height), 0.0), 1.0)
            lastContextNormPoint = (nx, ny)
        } else {
            lastContextNormPoint = (0.5, 0.5)
        }

        if hostWindow == nil { buildHostWindow() }
        let menu = NSMenu(title: "AndroidBridge")
        menu.autoenablesItems = false

        let sendDirectItem = NSMenuItem(title: "Send File Under Cursor to Mac", action: #selector(menuSendFileUnderCursor), keyEquivalent: "")
        sendDirectItem.target = self
        sendDirectItem.image = NSImage(systemSymbolName: "paperplane.fill", accessibilityDescription: "Send File Under Cursor to Mac")
        menu.addItem(sendDirectItem)

        let locateItem = NSMenuItem(title: "Locate in Phone Files", action: #selector(menuLocateFileInPhoneFiles), keyEquivalent: "")
        locateItem.target = self
        locateItem.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Locate in Phone Files")
        menu.addItem(locateItem)

        menu.addItem(.separator())

        let pickItem = NSMenuItem(title: "Pick & Send File from Phone…", action: #selector(menuPickFileFromPhone), keyEquivalent: "")
        pickItem.target = self
        pickItem.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Pick & Send File from Phone")
        menu.addItem(pickItem)

        let backItem = NSMenuItem(title: "Back", action: #selector(menuSendBack), keyEquivalent: "")
        backItem.target = self
        backItem.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
        menu.addItem(backItem)

        if let win = hostWindow, let view = hostView {
            win.setFrame(NSRect(x: screenPoint.x, y: screenPoint.y, width: 2, height: 2), display: false)
            win.level = .popUpMenu
            win.ignoresMouseEvents = false
            win.orderFrontRegardless()
            menu.popUp(positioning: nil, at: NSPoint(x: 2, y: 0), in: view)
            win.ignoresMouseEvents = true
            win.orderOut(nil)
            win.level = .screenSaver
        } else {
            menu.popUp(positioning: nil, at: screenPoint, in: nil)
        }
    }

    @objc private func menuSendFileUnderCursor() {
        TransferEngine.shared.resolveFileAtPoint(
            normX: lastContextNormPoint.x,
            normY: lastContextNormPoint.y,
            dexMode: isDexMode,
            action: "send"
        )
    }

    @objc private func menuLocateFileInPhoneFiles() {
        TransferEngine.shared.resolveFileAtPoint(
            normX: lastContextNormPoint.x,
            normY: lastContextNormPoint.y,
            dexMode: isDexMode,
            action: "locate"
        )
    }

    @objc private func menuPickFileFromPhone() {
        ScreenMirrorWindow.shared.triggerSendFromPhone()
    }

    @objc private func menuSendBack() {
        ScreenMirrorWindow.shared.sendAndroidKeyEvent(4)
    }

    /// Instant zero-download handoff: pops DragReadyChip immediately with lazy NSFilePromiseProvider
    /// items so bytes only stream over Wi-Fi/USB in the background when the user actually drops them.
    func handleResolvedFilesSend(found: Bool, items: [AgentFileItem], reason: String) {
        guard found, !items.isEmpty else {
            ConnectionManager.shared.recordActivity(reason.isEmpty ? "No file detected under cursor" : reason)
            return
        }
        let popPoint = lastContextScreenPoint == .zero ? NSEvent.mouseLocation : lastContextScreenPoint
        let msg = items.count == 1
            ? "Ready to drag: \(items[0].name)"
            : "Ready to drag: \(items.count) items"
        ConnectionManager.shared.recordActivity(msg)
        DragReadyChip.shared.showFileItems(items, near: popPoint)
    }

    func handleLocateFileResult(found: Bool, path: String, parentDir: String, reason: String) {
        guard found, !path.isEmpty, !parentDir.isEmpty else {
            ConnectionManager.shared.recordActivity(reason.isEmpty ? "No file detected under cursor" : reason)
            PhoneFilesWindow.shared.show()
            return
        }
        PhoneFilesWindow.shared.reveal(filePath: path, inDirectory: parentDir)
    }

    private func ensureEventTap() {
        guard eventTap == nil, AXIsProcessTrusted() else { return }
        let mask: CGEventMask = (1 << CGEventType.rightMouseDown.rawValue)
        let refcon = Unmanaged.passUnretained(tapState).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: dragBridgeEventTapCallback,
            userInfo: refcon
        ) else {
            NSLog("[DragBridge] CGEvent.tapCreate unavailable for right-click context menu")
            return
        }
        tapState.setTap(tap)
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: false)
        eventTap = tap
        eventTapSource = source
    }

    private func setEventTapEnabled(_ enabled: Bool) {
        guard let tap = eventTap else { return }
        CGEvent.tapEnable(tap: tap, enable: enabled)
    }

    private func activeContentRect() -> CGRect {
        let outer = currentCGVideoRect
        guard phoneDisplayWidth > 0, phoneDisplayHeight > 0, outer.width > 0, outer.height > 0 else {
            return outer
        }
        let phoneAspect = phoneDisplayWidth / phoneDisplayHeight
        let winAspect = outer.width / outer.height
        if abs(phoneAspect - winAspect) < 0.01 {
            return outer
        }
        if winAspect > phoneAspect {
            let contentW = outer.height * phoneAspect
            let dx = (outer.width - contentW) / 2.0
            return CGRect(x: outer.minX + dx, y: outer.minY, width: contentW, height: outer.height)
        } else {
            let contentH = outer.width / phoneAspect
            let dy = (outer.height - contentH) / 2.0
            return CGRect(x: outer.minX, y: outer.minY + dy, width: outer.width, height: contentH)
        }
    }

    /// STAGE 2: Arm MATCH_PARENT alpha=0.85 overlay over persistent Unix socket (<2ms), then post synthetic leftMouseUp to scrcpy.
    private func requestFullScreenCaptureAndDrop() {
        guard scrcpyPID > 0, !activeDragId.isEmpty else {
            NSLog("[MirrorClickGuard] Cannot arm capture_drag_drop (scrcpyPID=\(scrcpyPID))")
            return
        }
        let dragId = activeDragId
        TransferEngine.shared.captureDragDrop(dragId: dragId, displayId: activeDisplayId)
        captureFallbackTimer?.invalidate()
        captureFallbackTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.exitTriggered, !self.dropInjectedForCurrentDrag, self.activeDragId == dragId else { return }
                self.performSyntheticScrcpyMouseUp()
            }
        }
    }

    private func performSyntheticScrcpyMouseUp() {
        guard !dropInjectedForCurrentDrag else { return }
        dropInjectedForCurrentDrag = true

        let dispW = phoneDisplayWidth > 0 ? phoneDisplayWidth : (isDexMode ? 1920 : 1080)
        let dispH = phoneDisplayHeight > 0 ? phoneDisplayHeight : (isDexMode ? 1080 : 2340)
        let dropPxX = max(64, Int(dispW * 0.5))
        let dropPxY = max(140, Int(dispH * 0.22))
        let targetDisplayId = activeDisplayId
        let targetSerial = serial
        let dragIdSnap = activeDragId
        let axTrusted = AXIsProcessTrusted()

        if axTrusted, scrcpyPID > 0 {
            let contentRect = activeContentRect()
            let targetX = contentRect.midX.isFinite ? contentRect.midX : currentCGVideoRect.midX
            let targetY = (contentRect.minY + contentRect.height * 0.22).isFinite
                ? (contentRect.minY + contentRect.height * 0.22)
                : currentCGVideoRect.midY
            let targetPt = CGPoint(x: targetX, y: targetY)
            let nudgePt = CGPoint(x: targetX + 3, y: targetY + 3)
            let pid = scrcpyPID
            if targetPt.x.isFinite, targetPt.y.isFinite {
                // Move pointer inside the committed MATCH_PARENT DragOverlayHost (upper-center,
                // away from Samsung One UI's center Pop-up View trigger zone) before releasing.
                if let dragEvt1 = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: targetPt, mouseButton: .left) {
                    dragEvt1.postToPid(pid)
                }
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.020) {
                    if let dragEvt2 = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: nudgePt, mouseButton: .left) {
                        dragEvt2.postToPid(pid)
                    }
                }
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.045) {
                    if let upEvt = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: nudgePt, mouseButton: .left) {
                        upEvt.postToPid(pid)
                    }
                }
            }
            NSLog("[DragBridge] 5_injected_drop_ax dragId=\(dragIdSnap) cgPt=(\(Int(targetPt.x)),\(Int(targetPt.y))) pid=\(pid) display=\(targetDisplayId)")
            latencyTracker.mark("injected_drop", detail: "mode=ax pid=\(pid) display=\(targetDisplayId)")
            adbReleaseFallbackTimer?.invalidate()
            adbReleaseFallbackTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.activeDragId == dragIdSnap, !self.dragPayloadReceivedForCurrentDrag else { return }
                    TransferEngine.shared.injectAndroidDragRelease(
                        serial: targetSerial,
                        displayId: targetDisplayId,
                        x: dropPxX,
                        y: dropPxY
                    )
                }
            }
        } else {
            TransferEngine.shared.injectAndroidDragRelease(
                serial: targetSerial,
                displayId: targetDisplayId,
                x: dropPxX,
                y: dropPxY
            )
            NSLog("[DragBridge] 5_injected_drop_adb dragId=\(dragIdSnap) display=\(targetDisplayId) px=(\(dropPxX),\(dropPxY))")
            latencyTracker.mark("injected_drop", detail: "mode=adb display=\(targetDisplayId) px=(\(dropPxX),\(dropPxY))")
        }
    }

    /// Starts the native macOS NSDraggingSession immediately (<80ms) while the physical mouse button is held down:
    /// - 50 ms in Zero-AX mode so CoreDrag captures fast flick-drops while ADB swipe completes.
    /// - 80 ms when AXIsProcessTrusted() is enabled so NSFilePromiseProvider begins without blocking 300-400ms.
    private func schedulePlaceholderFallback() {
        placeholderTimer?.invalidate()
        let delay: TimeInterval = AXIsProcessTrusted() ? 0.08 : 0.05
        placeholderTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.exitTriggered, !self.macSessionActive else { return }
                guard (NSEvent.pressedMouseButtons & 1) != 0 else { return }
                self.startPlaceholderMacDrag()
            }
        }
    }

    // ------------------------------------------------------------- Native macOS Drag Session

    private func startSeamlessMacDrag(dragId: String, items: [AgentDragItem]) {
        guard let win = hostWindow, let view = hostView else { return }
        let store = self.preStagedStore
        var promiseCount = 0
        var usedFileURLWriter = false

        if DragTargetPolicy.transferShape(itemCount: items.count) == .singleDirectory {
            let folderName = "AndroidBridge-\(items.count)-files"
            let dirDelegate = DirectoryBatchPromiseDelegate(
                dragId: dragId,
                folderName: folderName,
                dragItems: items,
                preStagedLookup: { key in store.get(key) },
                onFinished: { finishedDragId in
                    Task { @MainActor in
                        DragBridgeController.shared.cleanupDrag(dragId: finishedDragId)
                    }
                }
            )
            let provider = NSFilePromiseProvider(fileType: UTType.folder.identifier, delegate: dirDelegate)
            let dItem = NSDraggingItem(pasteboardWriter: provider)
            let img = Self.renderDragImage(name: folderName, uti: .folder, isDir: true, badgeCount: items.count)
            dItem.setDraggingFrame(NSRect(origin: .zero, size: img.size), contents: img)
            launchDraggingSession(
                win: win,
                view: view,
                draggingItems: [dItem],
                retainedDelegate: dirDelegate,
                dragId: dragId,
                usedFileURLWriter: false,
                hasPromises: true
            )
            return
        }

        var writers: [(item: AgentDragItem, uti: String, stagedURL: URL?)] = []
        for item in items {
            let uti: String = item.isDir
                ? UTType.folder.identifier
                : (UTType(mimeType: item.mime)?.identifier
                    ?? UTType(filenameExtension: (item.name as NSString).pathExtension)?.identifier
                    ?? UTType.data.identifier)
            if let stagedURL = store.get(DragTargetPolicy.promiseKey(dragId: dragId, index: item.index)),
               FileManager.default.fileExists(atPath: stagedURL.path) {
                usedFileURLWriter = true
                writers.append((item, uti, stagedURL))
            } else {
                promiseCount += 1
                writers.append((item, uti, nil))
            }
        }

        let delegate = AgentPromiseDelegate(
            dragId: dragId,
            expectedPromiseCount: promiseCount,
            preStagedLookup: { key in store.get(key) },
            onAllPromisesFinished: { finishedDragId in
                Task { @MainActor in
                    DragBridgeController.shared.cleanupDrag(dragId: finishedDragId)
                }
            }
        )

        var draggingItems: [NSDraggingItem] = []
        for (idx, entry) in writers.enumerated() {
            let dItem: NSDraggingItem
            if let stagedURL = entry.stagedURL {
                dItem = NSDraggingItem(pasteboardWriter: stagedURL as NSURL)
            } else {
                let provider = NSFilePromiseProvider(fileType: entry.uti, delegate: delegate)
                provider.userInfo = entry.item
                dItem = NSDraggingItem(pasteboardWriter: provider)
            }
            let img = Self.renderDragImage(
                name: entry.item.name,
                uti: UTType(entry.uti) ?? .data,
                isDir: entry.item.isDir,
                badgeCount: idx == 0 && items.count > 1 ? items.count : 0
            )
            dItem.setDraggingFrame(NSRect(origin: .zero, size: img.size), contents: img)
            draggingItems.append(dItem)
        }

        launchDraggingSession(
            win: win,
            view: view,
            draggingItems: draggingItems,
            retainedDelegate: delegate,
            dragId: dragId,
            usedFileURLWriter: usedFileURLWriter,
            hasPromises: promiseCount > 0
        )
    }

    private func startPlaceholderMacDrag() {
        guard let win = hostWindow, let view = hostView else { return }
        let store = self.preStagedStore
        let primaryMime = activeMimeTypes.first
        let resolvedUTType: UTType = {
            if let mime = primaryMime, mime != "*/*", let t = UTType(mimeType: mime) {
                return t
            }
            if let mime = primaryMime {
                if mime.hasPrefix("image/") { return .image }
                if mime.hasPrefix("video/") { return .movie }
                if mime.hasPrefix("audio/") { return .audio }
            }
            return .data
        }()
        let previewLabel: String = {
            if let mime = primaryMime {
                if mime.hasPrefix("image/") { return "Photo…" }
                if mime.hasPrefix("video/") { return "Video…" }
                if mime.hasPrefix("audio/") { return "Audio…" }
            }
            return "Android File…"
        }()

        let pending = PendingDragPromiseDelegate(
            primaryMime: primaryMime,
            preStagedLookup: { key in store.get(key) }
        )
        self.activePendingDelegate = pending

        let provider = NSFilePromiseProvider(fileType: resolvedUTType.identifier, delegate: pending)
        let dItem = NSDraggingItem(pasteboardWriter: provider)
        let badge = activeEstimatedCount > 1 ? activeEstimatedCount : 0
        let img = Self.renderDragImage(name: previewLabel, uti: resolvedUTType, isDir: false, badgeCount: badge)
        dItem.setDraggingFrame(NSRect(origin: .zero, size: img.size), contents: img)

        latencyTracker.mark("placeholder_deferred_session", detail: "type=\(resolvedUTType.identifier)")
        launchDraggingSession(
            win: win,
            view: view,
            draggingItems: [dItem],
            retainedDelegate: pending,
            dragId: activeDragId,
            usedFileURLWriter: false,
            hasPromises: true
        )
    }

    private func launchDraggingSession(
        win: NSWindow,
        view: DragBridgeSurfaceView,
        draggingItems: [NSDraggingItem],
        retainedDelegate: AnyObject,
        dragId: String,
        usedFileURLWriter: Bool,
        hasPromises: Bool
    ) {
        guard !draggingItems.isEmpty else { return }
        let mouseScreen = NSEvent.mouseLocation
        let hostSize: CGFloat = 80
        let hostFrame = NSRect(
            x: mouseScreen.x - hostSize / 2,
            y: mouseScreen.y - hostSize / 2,
            width: hostSize,
            height: hostSize
        )
        win.setFrame(hostFrame, display: false)
        win.ignoresMouseEvents = false
        win.orderFrontRegardless()

        let localPt = NSPoint(x: hostSize / 2, y: hostSize / 2)
        let mods = latestMouseSample.map { NSEvent.ModifierFlags(rawValue: $0.modifierFlagsRaw) } ?? []
        guard let synthEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: localPt,
            modifierFlags: mods,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: latestMouseSample?.eventNumber ?? 0,
            clickCount: 1,
            pressure: 1.0
        ) else {
            win.ignoresMouseEvents = true
            win.orderOut(nil)
            return
        }

        macSessionActive = true

        view.beginSession(
            draggingItems: draggingItems,
            event: synthEvent,
            retainedDelegate: retainedDelegate,
            onMoved: { _ in },
            onEnded: { [weak self] screenPt, operation in
                guard let self else { return }
                self.hostWindow?.ignoresMouseEvents = true
                self.hostWindow?.orderOut(nil)
                self.macSessionActive = false
                self.phoneDragActive = false
                self.exitTriggered = false
                self.dropInjectedForCurrentDrag = false
                self.tapState.setPhoneDragActive(false)
                self.tapState.setSuppressScrcpy(false)
                if operation == [] || self.currentVideoRect.contains(screenPt) {
                    self.activePendingDelegate?.cancel()
                    self.activePendingDelegate = nil
                    self.cleanupDrag(dragId: dragId)
                } else {
                    if self.activePendingDelegate != nil {
                        self.pendingSafetyCleanupTimer?.invalidate()
                        self.pendingSafetyCleanupTimer = Timer.scheduledTimer(withTimeInterval: 12.0, repeats: false) { [weak self] _ in
                            Task { @MainActor in
                                guard let self else { return }
                                self.activePendingDelegate?.cancel()
                                self.activePendingDelegate = nil
                                self.cleanupDrag(dragId: dragId)
                            }
                        }
                    } else if usedFileURLWriter && !hasPromises {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { [weak self] in
                            self?.cleanupDrag(dragId: dragId)
                        }
                    }
                }
            }
        )
        NSLog("[DragBridge] 7_begin_dragging_session dragId=\(dragId) items=\(draggingItems.count) fileURL=\(usedFileURLWriter)")
        latencyTracker.mark("begin_dragging_session", detail: "items=\(draggingItems.count) fileURL=\(usedFileURLWriter)")
    }

    private func cancelActiveDrag() {
        placeholderTimer?.invalidate()
        placeholderTimer = nil
        let id = activeDragId
        phoneDragActive = false
        exitTriggered = false
        macSessionActive = false
        activeDragId = ""
        activePendingDelegate?.cancel()
        activePendingDelegate = nil
        hostWindow?.ignoresMouseEvents = true
        hostWindow?.orderOut(nil)
        DragReadyChip.shared.hide()
        if !id.isEmpty {
            cleanupDrag(dragId: id)
        }
    }

    private static func sanitizedLeafName(_ raw: String) -> String {
        let leaf = URL(fileURLWithPath: raw).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        if leaf.isEmpty || leaf == "." || leaf == ".." { return "AndroidFile" }
        return leaf
    }

    private static func dragStagingDir(for dragId: String) -> URL {
        let safeId = dragId.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.androidbridge.mac/DragStaging", isDirectory: true)
            .appendingPathComponent(safeId, isDirectory: true)
    }

    fileprivate func cleanupDrag(dragId: String) {
        guard !dragId.isEmpty else { return }
        TransferEngine.shared.releaseDrag(dragId: dragId)
        preStagedStore.removeAll(forDragId: dragId)
        let stageDir = Self.dragStagingDir(for: dragId)
        try? FileManager.default.removeItem(at: stageDir)
    }

    // ------------------------------------------------------------- Custom Drag Image (Icon + Name + Badge)

    private static func renderDragImage(name: String, uti: UTType, isDir: Bool, badgeCount: Int) -> NSImage {
        let width: CGFloat = 160
        let height: CGFloat = 76
        let img = NSImage(size: NSSize(width: width, height: height))
        img.lockFocus()

        let icon = isDir ? NSWorkspace.shared.icon(for: .folder) : NSWorkspace.shared.icon(for: uti)
        icon.draw(in: NSRect(x: (width - 44) / 2, y: 26, width: 44, height: 44))

        // Filename pill
        let displayName = name.count > 22 ? String(name.prefix(19)) + "…" : name
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: displayName, attributes: attrs)
        let textSize = str.size()
        let pillW = min(width - 8, textSize.width + 14)
        let pillRect = NSRect(x: (width - pillW) / 2, y: 4, width: pillW, height: 18)
        NSColor(white: 0.1, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 9, yRadius: 9).fill()
        str.draw(at: NSPoint(x: pillRect.midX - textSize.width / 2, y: pillRect.midY - textSize.height / 2))

        // Multi-select count badge
        if badgeCount > 1 {
            let badgeText = "\(badgeCount)"
            let bAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let bStr = NSAttributedString(string: badgeText, attributes: bAttrs)
            let bSize = bStr.size()
            let diam = max(20, bSize.width + 10)
            let badgeRect = NSRect(x: (width / 2) + 12, y: 52, width: diam, height: 20)
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: badgeRect, xRadius: 10, yRadius: 10).fill()
            bStr.draw(at: NSPoint(x: badgeRect.midX - bSize.width / 2, y: badgeRect.midY - bSize.height / 2))
        }

        img.unlockFocus()
        return img
    }

    // ------------------------------------------------------------- Window Setup

    private func buildHostWindow() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let view = DragBridgeSurfaceView(frame: NSRect(x: 0, y: 0, width: 80, height: 80))
        view.autoresizingMask = [.width, .height]
        win.contentView = view
        hostView = view
        hostWindow = win
    }
}

// MARK: - STAGE 2: Lock-Guarded CGEvent Tap State (Touch-Slop Dead Zone & Samsung 2-Step Lift)

private final class DragEventTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var cgVideoRect: CGRect = .zero
    private var scrcpyPID: pid_t = 0
    private var isDexMode: Bool = false
    private var deadZonePx: Double = 12.0
    private var phoneDragActive: Bool = false
    private var suppressScrcpy: Bool = false
    private var isMouseDownInside: Bool = false
    private var downPoint: CGPoint = .zero
    private var downTime: CFAbsoluteTime = 0
    private var longPressLogged: Bool = false
    private var repressScheduled: Bool = false

    func setTap(_ t: CFMachPort?) {
        lock.lock(); tap = t; lock.unlock()
    }

    func updateGeometry(cgVideoRect: CGRect, scrcpyPID: pid_t, isDexMode: Bool, deadZonePx: Double) {
        lock.lock()
        self.cgVideoRect = cgVideoRect
        self.scrcpyPID = scrcpyPID
        self.isDexMode = isDexMode
        self.deadZonePx = deadZonePx
        lock.unlock()
    }

    func setPhoneDragActive(_ active: Bool) {
        lock.lock(); phoneDragActive = active; lock.unlock()
    }

    func setSuppressScrcpy(_ suppress: Bool) {
        lock.lock(); suppressScrcpy = suppress; lock.unlock()
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let t = tap
            lock.unlock()
            if let t { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        let loc = event.location
        let now = CFAbsoluteTimeGetCurrent()

        lock.lock()
        let rect = cgVideoRect
        let pid = scrcpyPID
        let dex = isDexMode
        let dz = deadZonePx
        let dragActive = phoneDragActive
        let suppress = suppressScrcpy

        if suppress {
            if type == .leftMouseUp {
                isMouseDownInside = false
                suppressScrcpy = false
                lock.unlock()
                // NEVER swallow leftMouseUp system-wide: Finder/Desktop MUST receive the drop!
                return Unmanaged.passUnretained(event)
            }
            // Once cursor exits scrcpy, pass all macOS drag events through immediately so
            // NSDraggingSession tracks smoothly with zero lag across Finder and Desktop.
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .rightMouseDown:
            if pid > 0 && rect.width > 10 && rect.contains(loc) && !event.flags.contains(.maskAlternate) {
                lock.unlock()
                Task { @MainActor in
                    let mousePt = NSEvent.mouseLocation
                    DragBridgeController.shared.showScrcpyContextMenu(at: mousePt)
                }
                return nil
            }
            lock.unlock()
            return Unmanaged.passUnretained(event)

        case .leftMouseDown:
            if pid > 0 && rect.width > 10 && rect.contains(loc) {
                isMouseDownInside = true
                downPoint = loc
                downTime = now
                longPressLogged = false
                repressScheduled = false
                lock.unlock()
                NSLog("[DragBridge] 1_mouse_down pt=(\(Int(loc.x)),\(Int(loc.y))) mode=\(dex ? "DeX" : "Mirror")")
                return Unmanaged.passUnretained(event)
            } else {
                isMouseDownInside = false
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }

        case .leftMouseDragged:
            guard isMouseDownInside else {
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            if dragActive && rect.width > 80 && rect.height > 80 {
                // Keep pointer out of Samsung One UI's ~58px screen-edge Multi-Window trigger zone
                // (ShellDragAndDrop flips visibility=0 at x >= 1022/1080 and steals ACTION_DROP above
                // TYPE_APPLICATION_OVERLAY). Only suppress leftMouseDragged inside scrcpy's 28pt
                // outer border; NEVER suppress events outside scrcpy or leftMouseUp.
                let safeRect = rect.insetBy(dx: 28, dy: 28)
                if rect.contains(loc) && !safeRect.contains(loc) {
                    lock.unlock()
                    return nil
                }
            }
            let holdSec = now - downTime
            let dist = hypot(Double(loc.x - downPoint.x), Double(loc.y - downPoint.y))
            if holdSec >= 0.50 && !longPressLogged {
                longPressLogged = true
                let holdMs = Int(holdSec * 1000)
                NSLog("[DragBridge] 2_long_press_detected holdMs=\(holdMs) dist=\(String(format: "%.1f", dist))px")
            }
            if !dragActive && holdSec < 0.70 && dist <= dz {
                // Clamp micro-jitter inside 12px dead zone for 700ms so Android touchSlop never cancels long-press.
                lock.unlock()
                return nil
            }
            // Samsung One UI 2-step lift automation: if user held >= 520ms and moved > 14px inside Mirror/DeX,
            // and drag_started has not fired within 120ms, perform one quick lift re-press at downPoint.
            if !dragActive && holdSec >= 0.52 && dist > 14.0 && rect.contains(loc) && !repressScheduled {
                repressScheduled = true
                let anchor = downPoint
                let targetPid = pid
                lock.unlock()
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let stillWaiting = self.isMouseDownInside && !self.phoneDragActive && !self.suppressScrcpy
                    self.lock.unlock()
                    guard stillWaiting, targetPid > 0 else { return }
                    NSLog("[DragBridge] Samsung 2-step lift: drag_started absent 120ms after move; issuing re-press at (\(Int(anchor.x)),\(Int(anchor.y)))")
                    if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: anchor, mouseButton: .left) {
                        up.postToPid(targetPid)
                    }
                    usleep(35_000)
                    if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: anchor, mouseButton: .left) {
                        down.postToPid(targetPid)
                    }
                }
                return Unmanaged.passUnretained(event)
            }
            lock.unlock()
            return Unmanaged.passUnretained(event)

        case .leftMouseUp:
            isMouseDownInside = false
            repressScheduled = false
            lock.unlock()
            return Unmanaged.passUnretained(event)

        default:
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }
    }
}

private func dragBridgeEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let state = Unmanaged<DragEventTapState>.fromOpaque(refcon).takeUnretainedValue()
    return state.handle(type: type, event: event)
}

// MARK: - Latency Logger

private final class DragLatencyTracker {
    private var dragId: String = ""
    private var t0: CFAbsoluteTime = 0
    private static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.androidbridge.mac/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        return dir.appendingPathComponent("drag-latency.log")
    }()

    func begin(dragId: String, note: String) {
        self.dragId = dragId
        self.t0 = CFAbsoluteTimeGetCurrent()
        writeLine(stage: "drag_started", deltaMs: 0, detail: note)
    }

    func mark(_ stage: String, detail: String = "") {
        let delta = t0 > 0 ? Int((CFAbsoluteTimeGetCurrent() - t0) * 1000.0) : 0
        writeLine(stage: stage, deltaMs: delta, detail: detail)
    }

    private func writeLine(stage: String, deltaMs: Int, detail: String) {
        let epochMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let line = "[DragLatency] tsMs=\(epochMs) +\(deltaMs)ms dragId=\(dragId) stage=\(stage) \(detail)"
        NSLog("%@", line)
        let data = (line + "\n").data(using: .utf8) ?? Data()
        let path = Self.logURL.path
        if FileManager.default.fileExists(atPath: path) {
            if let fh = FileHandle(forWritingAtPath: path) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            }
        } else {
            FileManager.default.createFile(
                atPath: path,
                contents: data,
                attributes: [.posixPermissions: NSNumber(value: 0o600)]
            )
        }
    }
}

// MARK: - Thread-Safe Pre-Stage Cache

private final class PreStageStore: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: URL] = [:]

    func clear() {
        lock.lock()
        items.removeAll()
        lock.unlock()
    }

    func removeAll(forDragId dragId: String) {
        let prefix = "\(dragId)#"
        lock.lock()
        items = items.filter { !$0.key.hasPrefix(prefix) }
        lock.unlock()
    }

    func set(_ key: String, _ url: URL) {
        lock.lock()
        items[key] = url
        lock.unlock()
    }

    func get(_ key: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return items[key]
    }
}

// MARK: - Native Drag Surface View

private final class DragBridgeSurfaceView: NSView, NSDraggingSource {
    private var retainedDelegate: AnyObject?
    private var onMoved: ((NSPoint) -> Void)?
    private var onEnded: ((NSPoint, NSDragOperation) -> Void)?

    func beginSession(
        draggingItems: [NSDraggingItem],
        event: NSEvent,
        retainedDelegate: AnyObject,
        onMoved: @escaping (NSPoint) -> Void,
        onEnded: @escaping (NSPoint, NSDragOperation) -> Void
    ) {
        self.retainedDelegate = retainedDelegate
        self.onMoved = onMoved
        self.onEnded = onEnded
        let session = beginDraggingSession(with: draggingItems, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        onMoved?(screenPoint)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onEnded?(screenPoint, operation)
        retainedDelegate = nil
    }
}

// MARK: - Deferred Promise Delegate (400 ms Timeout Fallback)

private final class PendingDragPromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var didSignal = false
    private var resolvedDragId: String?
    private var resolvedItems: [AgentDragItem] = []
    private var isCancelled = false
    private let primaryMime: String?
    private let preStagedLookup: @Sendable (String) -> URL?

    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 3
        return q
    }()

    init(primaryMime: String?, preStagedLookup: @escaping @Sendable (String) -> URL?) {
        self.primaryMime = primaryMime
        self.preStagedLookup = preStagedLookup
    }

    private static func sanitizedLeafName(_ raw: String) -> String {
        let leaf = URL(fileURLWithPath: raw).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        if leaf.isEmpty || leaf == "." || leaf == ".." { return "AndroidFile" }
        return leaf
    }

    private static func uniqueDestinationURL(dir: URL, fileName: String) -> URL {
        let safe = sanitizedLeafName(fileName)
        let candidate = dir.appendingPathComponent(safe)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let ns = safe as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        for n in 2...999 {
            let numbered = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            let alt = dir.appendingPathComponent(numbered)
            if !FileManager.default.fileExists(atPath: alt.path) {
                return alt
            }
        }
        return dir.appendingPathComponent("\(UUID().uuidString)_\(safe)")
    }

    func resolve(dragId: String, items: [AgentDragItem]) {
        lock.lock()
        resolvedDragId = dragId
        resolvedItems = items
        let shouldSignal = !didSignal
        didSignal = true
        lock.unlock()
        if shouldSignal {
            sem.signal()
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let shouldSignal = !didSignal
        didSignal = true
        lock.unlock()
        if shouldSignal {
            sem.signal()
        }
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        lock.lock()
        let first = resolvedItems.first?.name
        lock.unlock()
        if let first, !first.isEmpty {
            return Self.sanitizedLeafName(first)
        }
        let ext = UTType(fileType)?.preferredFilenameExtension
            ?? primaryMime.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }
            ?? ""
        let stamp = Int(Date().timeIntervalSince1970)
        return ext.isEmpty ? "AndroidBridge_\(stamp)" : "AndroidBridge_\(stamp).\(ext)"
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        nonisolated(unsafe) let done = completionHandler
        _ = sem.wait(timeout: .now() + 10)
        lock.lock()
        let cancelled = isCancelled
        let dragId = resolvedDragId
        let items = resolvedItems
        lock.unlock()

        guard !cancelled, let dragId, let first = items.first else {
            done(NSError(domain: "AndroidBridge.Agent", code: -999, userInfo: [NSLocalizedDescriptionKey: "Drag cancelled or timed out"]))
            return
        }

        let destDir = url.deletingLastPathComponent()
        let group = DispatchGroup()
        final class ErrBox: @unchecked Sendable {
            private let l = NSLock()
            private var e: Error?
            func set(_ err: Error) { l.lock(); e = err; l.unlock() }
            func get() -> Error? { l.lock(); defer { l.unlock() }; return e }
        }
        let errBox = ErrBox()

        for (idx, item) in items.enumerated() {
            // Item 0 MUST be written directly to AppKit's promised `url` so NSFilePromiseReceiver
            // in Finder and third-party apps validates the fulfilled file before completionHandler(nil).
            let target = (idx == 0) ? url : Self.uniqueDestinationURL(dir: destDir, fileName: item.name)
            group.enter()
            if let cached = preStagedLookup("\(dragId)#\(item.index)"),
               FileManager.default.fileExists(atPath: cached.path) {
                do {
                    if FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.removeItem(at: target)
                    }
                    try FileManager.default.moveItem(at: cached, to: target)
                    group.leave()
                    continue
                } catch {
                    // Fall through to live fetch
                }
            }
            TransferEngine.shared.fetch(
                source: .dragItem(dragId: dragId, index: item.index),
                isDir: item.isDir,
                expectedSize: item.size,
                to: target
            ) { err in
                if let err { errBox.set(err) }
                group.leave()
            }
        }
        group.wait()

        let finalError = errBox.get()
        done(finalError)

        // If dropped onto a real user folder (Finder/Desktop) under a temporary AndroidBridge_<ts> name,
        // rename to the original Android filename shortly after NSFilePromiseReceiver finishes its check.
        let safeFirstName = Self.sanitizedLeafName(first.name)
        let pathStr = url.path
        let isTempReceiver = pathStr.contains("/TemporaryItems/")
            || pathStr.contains("/NSIRD_")
            || pathStr.hasPrefix(NSTemporaryDirectory())
        if finalError == nil, !isTempReceiver, url.lastPathComponent != safeFirstName {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                let desiredURL = Self.uniqueDestinationURL(dir: destDir, fileName: safeFirstName)
                try? FileManager.default.moveItem(at: url, to: desiredURL)
            }
        }

        Task { @MainActor in
            DragBridgeController.shared.cleanupDrag(dragId: dragId)
        }
    }
}

// MARK: - Shared Promise Delegate (Part 1 & Part 2)

final class AgentPromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    let dragId: String?
    private let preStagedLookup: (@Sendable (String) -> URL?)?
    private let onAllPromisesFinished: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var remainingPromises: Int
    private var okCount: Int = 0
    private var failCount: Int = 0
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 3
        return q
    }()

    init(
        dragId: String? = nil,
        expectedPromiseCount: Int = 0,
        preStagedLookup: (@Sendable (String) -> URL?)? = nil,
        onAllPromisesFinished: (@Sendable (String) -> Void)? = nil
    ) {
        self.dragId = dragId
        self.remainingPromises = expectedPromiseCount
        self.preStagedLookup = preStagedLookup
        self.onAllPromisesFinished = onAllPromisesFinished
    }

    private func markPromiseFinished(succeeded: Bool) {
        lock.lock()
        if succeeded {
            okCount += 1
        } else {
            failCount += 1
        }
        remainingPromises -= 1
        let doneAll = remainingPromises <= 0
        let ok = okCount
        let fail = failCount
        lock.unlock()
        if doneAll {
            NSLog("[DragBridge] drag_settled dragId=%@ ok=%d fail=%d", dragId ?? "none", ok, fail)
            if fail > 0 {
                Task { @MainActor in
                    ConnectionManager.shared.recordActivity("Drag settled with \(fail) failed (\(ok) succeeded)")
                }
            }
            if let dragId, let callback = onAllPromisesFinished {
                callback(dragId)
            }
        }
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        if let item = filePromiseProvider.userInfo as? AgentDragItem {
            return item.name
        }
        if let item = filePromiseProvider.userInfo as? AgentFileItem {
            return item.name
        }
        return "AndroidFile"
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        nonisolated(unsafe) let done = completionHandler
        if let dragItem = filePromiseProvider.userInfo as? AgentDragItem, let dragId {
            let key = DragTargetPolicy.promiseKey(dragId: dragId, index: dragItem.index)
            if let cached = preStagedLookup?(key),
               FileManager.default.fileExists(atPath: cached.path) {
                do {
                    if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                    }
                    try FileManager.default.moveItem(at: cached, to: url)
                    done(nil)
                    markPromiseFinished(succeeded: true)
                    return
                } catch {
                    // Fall through to live fetch.
                }
            }
            TransferEngine.shared.fetch(
                source: .dragItem(dragId: dragId, index: dragItem.index),
                isDir: dragItem.isDir,
                expectedSize: dragItem.size,
                to: url
            ) { [weak self] err in
                done(err)
                self?.markPromiseFinished(succeeded: err == nil)
            }
            return
        }

        if let fileItem = filePromiseProvider.userInfo as? AgentFileItem {
            TransferEngine.shared.fetch(
                source: .path(fileItem.path),
                isDir: fileItem.isDir,
                expectedSize: fileItem.size,
                to: url
            ) { [weak self] err in
                done(err)
                self?.markPromiseFinished(succeeded: err == nil)
            }
            return
        }

        done(NSError(domain: "AndroidBridge.Agent", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing promise metadata"]))
        markPromiseFinished(succeeded: false)
    }
}

/// R6: Single directory promise for >500 items so Finder receives one folder with progress
/// instead of choking on thousands of individual pasteboard promises.
final class DirectoryBatchPromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private let dragId: String
    private let folderName: String
    private let dragItems: [AgentDragItem]
    private let fileItems: [AgentFileItem]
    private let preStagedLookup: (@Sendable (String) -> URL?)?
    private let onFinished: (@Sendable (String) -> Void)?
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 1
        return q
    }()

    init(
        dragId: String,
        folderName: String,
        dragItems: [AgentDragItem] = [],
        fileItems: [AgentFileItem] = [],
        preStagedLookup: (@Sendable (String) -> URL?)? = nil,
        onFinished: (@Sendable (String) -> Void)? = nil
    ) {
        self.dragId = dragId
        self.folderName = folderName
        self.dragItems = dragItems
        self.fileItems = fileItems
        self.preStagedLookup = preStagedLookup
        self.onFinished = onFinished
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        folderName
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }

    private static func uniqueURL(in dir: URL, leafName: String) -> URL {
        let clean = URL(fileURLWithPath: leafName).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        let baseName = (clean.isEmpty || clean == "." || clean == "..") ? "AndroidFile" : clean
        let direct = dir.appendingPathComponent(baseName)
        if !FileManager.default.fileExists(atPath: direct.path) { return direct }
        let ns = baseName as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        for n in 2...99999 {
            let candidate = dir.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return dir.appendingPathComponent("\(UUID().uuidString)_\(baseName)")
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        nonisolated(unsafe) let done = completionHandler
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            done(error)
            onFinished?(dragId)
            return
        }

        let totalCount = dragItems.isEmpty ? fileItems.count : dragItems.count
        let progress = Progress(totalUnitCount: Int64(max(1, totalCount)))
        progress.kind = .file
        progress.fileOperationKind = .copying
        progress.fileURL = url
        progress.publish()

        final class BatchCounter: @unchecked Sendable {
            private let l = NSLock()
            var ok = 0
            var fail = 0
            var firstError: Error?
            func record(_ err: Error?) {
                l.lock()
                if let err {
                    fail += 1
                    if firstError == nil { firstError = err }
                } else {
                    ok += 1
                }
                l.unlock()
            }
        }
        let counter = BatchCounter()
        let group = DispatchGroup()

        if !dragItems.isEmpty {
            for item in dragItems {
                let dest = Self.uniqueURL(in: url, leafName: item.name)
                let key = DragTargetPolicy.promiseKey(dragId: dragId, index: item.index)
                if let cached = preStagedLookup?(key), FileManager.default.fileExists(atPath: cached.path) {
                    do {
                        try FileManager.default.moveItem(at: cached, to: dest)
                        counter.record(nil)
                        progress.completedUnitCount += 1
                        continue
                    } catch {
                        // Fall through to live fetch.
                    }
                }
                group.enter()
                TransferEngine.shared.fetch(
                    source: .dragItem(dragId: dragId, index: item.index),
                    isDir: item.isDir,
                    expectedSize: item.size,
                    to: dest
                ) { err in
                    counter.record(err)
                    progress.completedUnitCount += 1
                    group.leave()
                }
            }
        } else {
            for item in fileItems {
                let dest = Self.uniqueURL(in: url, leafName: item.name)
                group.enter()
                TransferEngine.shared.fetch(
                    source: .path(item.path),
                    isDir: item.isDir,
                    expectedSize: item.size,
                    to: dest
                ) { err in
                    counter.record(err)
                    progress.completedUnitCount += 1
                    group.leave()
                }
            }
        }

        group.wait()
        progress.unpublish()
        NSLog("[DragBridge] drag_settled dragId=%@ ok=%d fail=%d shape=single_directory", dragId, counter.ok, counter.fail)
        if counter.fail > 0 {
            let ok = counter.ok
            let fail = counter.fail
            Task { @MainActor in
                ConnectionManager.shared.recordActivity("Folder transfer settled: \(ok) succeeded, \(fail) failed")
            }
        }
        done(counter.firstError)
        onFinished?(dragId)
    }
}

// MARK: - Fallback Chip (Share -> AndroidBridge or Missed Seamless Window Only)

@MainActor
final class DragReadyChip: NSObject {

    static let shared = DragReadyChip()

    private var panel: NSPanel?
    private var chipView: ShareDragChipView?
    private var autoDismissTimer: Timer?

    private override init() { super.init() }

    func showLocalFiles(_ urls: [URL], near point: NSPoint) {
        guard !urls.isEmpty else { return }
        ensurePanel(near: point)
        chipView?.configureLocalFiles(urls)
        scheduleDismiss(seconds: 30.0)
    }

    func showFileItems(_ items: [AgentFileItem], near point: NSPoint) {
        guard !items.isEmpty else { return }
        ensurePanel(near: point)
        chipView?.configureFileItems(items)
        scheduleDismiss(seconds: 45.0)
    }

    func showDragItems(
        dragId: String,
        items: [AgentDragItem],
        near point: NSPoint,
        preStagedLookup: @escaping @Sendable (String) -> URL?
    ) {
        guard !items.isEmpty else { return }
        ensurePanel(near: point)
        chipView?.configureDragItems(dragId: dragId, items: items, preStagedLookup: preStagedLookup)
        scheduleDismiss(seconds: 30.0)
    }

    func hide() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        panel?.orderOut(nil)
    }

    private func ensurePanel(near point: NSPoint) {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 290, height: 46),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]

            let v = ShareDragChipView(frame: NSRect(x: 0, y: 0, width: 290, height: 46))
            v.onDismiss = { [weak self] in self?.hide() }
            p.contentView = v
            chipView = v
            panel = p
        }
        guard let panel else { return }
        let screenRect = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = max(screenRect.minX + 10, min(point.x - panel.frame.width / 2, screenRect.maxX - panel.frame.width - 10))
        let y = max(screenRect.minY + 10, min(point.y + 12, screenRect.maxY - panel.frame.height - 10))
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.orderFrontRegardless()
    }

    private func scheduleDismiss(seconds: TimeInterval) {
        autoDismissTimer?.invalidate()
        autoDismissTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.hide() }
        }
    }
}

private final class ShareDragChipView: NSView, NSDraggingSource {
    var onDismiss: (() -> Void)?

    private var localURLs: [URL] = []
    private var fileItems: [AgentFileItem] = []
    private var dragId: String?
    private var dragItems: [AgentDragItem] = []
    private var preStagedLookup: (@Sendable (String) -> URL?)?
    private var inFlightDelegates: [String: any NSFilePromiseProviderDelegate & Sendable] = [:]

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let copyBtn = NSButton(title: "⌘C", target: nil, action: nil)
    private let closeBtn = NSButton(title: "✕", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let glassBg = LiquidGlassAppKit.makeGlassContainer(frame: bounds, cornerRadius: 10, contentView: nil)
        glassBg.autoresizingMask = [.width, .height]
        addSubview(glassBg, positioned: .below, relativeTo: nil)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.systemTeal.withAlphaComponent(0.55).cgColor

        iconView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .systemFont(ofSize: 10)
        subtitleLabel.textColor = NSColor(white: 0.72, alpha: 1.0)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        copyBtn.bezelStyle = .rounded
        copyBtn.controlSize = .mini
        copyBtn.target = self
        copyBtn.action = #selector(copyTapped)
        copyBtn.translatesAutoresizingMaskIntoConstraints = false

        closeBtn.isBordered = false
        closeBtn.font = .systemFont(ofSize: 11, weight: .bold)
        closeBtn.contentTintColor = .secondaryLabelColor
        closeBtn.target = self
        closeBtn.action = #selector(closeTapped)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(subtitleLabel)
        addSubview(copyBtn)
        addSubview(closeBtn)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyBtn.leadingAnchor, constant: -6),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyBtn.leadingAnchor, constant: -6),

            closeBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            closeBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 18),

            copyBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -4),
            copyBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configureLocalFiles(_ urls: [URL]) {
        localURLs = urls
        fileItems = []
        dragId = nil
        dragItems = []
        titleLabel.stringValue = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files ready"
        subtitleLabel.stringValue = "Drag anywhere on Mac or ⌘C"
        copyBtn.isHidden = false
        if let first = urls.first {
            iconView.image = NSWorkspace.shared.icon(forFile: first.path)
        }
    }

    func configureFileItems(_ items: [AgentFileItem]) {
        localURLs = []
        fileItems = items
        dragId = nil
        dragItems = []
        titleLabel.stringValue = items.count == 1 ? items[0].name : "\(items.count) items ready"
        subtitleLabel.stringValue = DragTargetPolicy.transferShape(itemCount: items.count) == .singleDirectory
            ? "Drag folder anywhere on Mac (\(items.count) files)"
            : "Drag anywhere on Mac (streams on drop)"
        copyBtn.isHidden = true
        if DragTargetPolicy.transferShape(itemCount: items.count) == .singleDirectory {
            iconView.image = NSWorkspace.shared.icon(for: .folder)
        } else if let first = items.first {
            let uti = first.isDir ? UTType.folder : (UTType(mimeType: first.mime) ?? UTType(filenameExtension: (first.name as NSString).pathExtension) ?? .data)
            iconView.image = NSWorkspace.shared.icon(for: uti)
        }
    }

    func configureDragItems(dragId: String, items: [AgentDragItem], preStagedLookup: @escaping @Sendable (String) -> URL?) {
        self.localURLs = []
        self.fileItems = []
        self.dragId = dragId
        self.dragItems = items
        self.preStagedLookup = preStagedLookup
        titleLabel.stringValue = items.count == 1 ? items[0].name : "\(items.count) items ready"
        subtitleLabel.stringValue = DragTargetPolicy.transferShape(itemCount: items.count) == .singleDirectory
            ? "Drag folder anywhere on Mac (\(items.count) files)"
            : "Drag anywhere on Mac (background transfer)"
        copyBtn.isHidden = true
        if DragTargetPolicy.transferShape(itemCount: items.count) == .singleDirectory {
            iconView.image = NSWorkspace.shared.icon(for: .folder)
        } else if let first = items.first {
            let uti = first.isDir ? UTType.folder : (UTType(mimeType: first.mime) ?? .data)
            iconView.image = NSWorkspace.shared.icon(for: uti)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        var out: [NSDraggingItem] = []
        if !localURLs.isEmpty {
            for url in localURLs {
                let d = NSDraggingItem(pasteboardWriter: url as NSURL)
                let icon = NSWorkspace.shared.icon(forFile: url.path)
                icon.size = NSSize(width: 40, height: 40)
                d.setDraggingFrame(NSRect(x: 0, y: 0, width: 40, height: 40), contents: icon)
                out.append(d)
            }
        } else if !fileItems.isEmpty {
            let batchKey = "file_items_\(UUID().uuidString)"
            if DragTargetPolicy.transferShape(itemCount: fileItems.count) == .singleDirectory {
                let folderName = "AndroidBridge-\(fileItems.count)-files"
                let del = DirectoryBatchPromiseDelegate(
                    dragId: batchKey,
                    folderName: folderName,
                    fileItems: fileItems,
                    onFinished: { [weak self] finishedKey in
                        Task { @MainActor in
                            self?.inFlightDelegates.removeValue(forKey: finishedKey)
                        }
                    }
                )
                inFlightDelegates[batchKey] = del
                let prov = NSFilePromiseProvider(fileType: UTType.folder.identifier, delegate: del)
                let d = NSDraggingItem(pasteboardWriter: prov)
                let icon = NSWorkspace.shared.icon(for: .folder)
                icon.size = NSSize(width: 40, height: 40)
                d.setDraggingFrame(NSRect(x: 0, y: 0, width: 40, height: 40), contents: icon)
                out.append(d)
            } else {
                let del = AgentPromiseDelegate(
                    dragId: batchKey,
                    expectedPromiseCount: fileItems.count,
                    onAllPromisesFinished: { [weak self] finishedKey in
                        Task { @MainActor in
                            self?.inFlightDelegates.removeValue(forKey: finishedKey)
                        }
                    }
                )
                inFlightDelegates[batchKey] = del
                for item in fileItems {
                    let uti: String = item.isDir
                        ? UTType.folder.identifier
                        : (UTType(mimeType: item.mime)?.identifier
                            ?? UTType(filenameExtension: (item.name as NSString).pathExtension)?.identifier
                            ?? UTType.data.identifier)
                    let prov = NSFilePromiseProvider(fileType: uti, delegate: del)
                    prov.userInfo = item
                    let d = NSDraggingItem(pasteboardWriter: prov)
                    let icon = NSWorkspace.shared.icon(for: UTType(uti) ?? .data)
                    icon.size = NSSize(width: 40, height: 40)
                    d.setDraggingFrame(NSRect(x: 0, y: 0, width: 40, height: 40), contents: icon)
                    out.append(d)
                }
            }
        } else if let dragId, !dragItems.isEmpty {
            if DragTargetPolicy.transferShape(itemCount: dragItems.count) == .singleDirectory {
                let folderName = "AndroidBridge-\(dragItems.count)-files"
                let del = DirectoryBatchPromiseDelegate(
                    dragId: dragId,
                    folderName: folderName,
                    dragItems: dragItems,
                    preStagedLookup: preStagedLookup,
                    onFinished: { [weak self] finishedKey in
                        Task { @MainActor in
                            self?.inFlightDelegates.removeValue(forKey: finishedKey)
                        }
                    }
                )
                inFlightDelegates[dragId] = del
                let prov = NSFilePromiseProvider(fileType: UTType.folder.identifier, delegate: del)
                let d = NSDraggingItem(pasteboardWriter: prov)
                let icon = NSWorkspace.shared.icon(for: .folder)
                icon.size = NSSize(width: 40, height: 40)
                d.setDraggingFrame(NSRect(x: 0, y: 0, width: 40, height: 40), contents: icon)
                out.append(d)
            } else {
                let del = AgentPromiseDelegate(
                    dragId: dragId,
                    expectedPromiseCount: dragItems.count,
                    preStagedLookup: preStagedLookup,
                    onAllPromisesFinished: { [weak self] finishedKey in
                        Task { @MainActor in
                            self?.inFlightDelegates.removeValue(forKey: finishedKey)
                        }
                    }
                )
                inFlightDelegates[dragId] = del
                for item in dragItems {
                    let uti: String = item.isDir
                        ? UTType.folder.identifier
                        : (UTType(mimeType: item.mime)?.identifier ?? UTType.data.identifier)
                    let prov = NSFilePromiseProvider(fileType: uti, delegate: del)
                    prov.userInfo = item
                    let d = NSDraggingItem(pasteboardWriter: prov)
                    let icon = NSWorkspace.shared.icon(for: UTType(uti) ?? .data)
                    icon.size = NSSize(width: 40, height: 40)
                    d.setDraggingFrame(NSRect(x: 0, y: 0, width: 40, height: 40), contents: icon)
                    out.append(d)
                }
            }
        }
        guard !out.isEmpty else { return }
        beginDraggingSession(with: out, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if operation != [] { onDismiss?() }
    }

    @objc private func copyTapped() {
        guard !localURLs.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(localURLs as [NSURL])
        subtitleLabel.stringValue = "✓ Copied — paste anywhere (⌘V)"
    }

    @objc private func closeTapped() {
        onDismiss?()
    }
}

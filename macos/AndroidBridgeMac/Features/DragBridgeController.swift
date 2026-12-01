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
    private var keyMonitor: Any?

    private var serial: String = ""
    private var isDexMode: Bool = false
    private var isActiveCast: Bool = false
    private var scrcpyPID: pid_t = 0
    private var currentVideoRect: NSRect = .zero
    private var currentCGVideoRect: CGRect = .zero

    private var phoneDragActive = false
    private var activeDragId: String = ""
    private var dropNormX: Double = 0.5
    private var dropNormY: Double = 0.08
    private var phoneDisplayWidth: CGFloat = 0
    private var phoneDisplayHeight: CGFloat = 0
    private struct MouseSample: Sendable {
        let isMouseUp: Bool
        let modifierFlagsRaw: UInt
        let eventNumber: Int
        let screenX: Double
        let screenY: Double
    }

    private var exitTriggered = false
    private var macSessionActive = false
    private var cursorExitedAt: CFAbsoluteTime = 0
    private var latestMouseSample: MouseSample?

    private var placeholderTimer: Timer?
    private var activePendingDelegate: PendingDragPromiseDelegate?

    private let preStagedStore = PreStageStore()
    private let latencyTracker = DragLatencyTracker()
    private var didPromptAccessibilityThisLaunch = false

    var isDragInFlight: Bool {
        phoneDragActive || exitTriggered || macSessionActive
    }

    private override init() {
        super.init()
    }

    func activate() {
        if !AXIsProcessTrusted() && !didPromptAccessibilityThisLaunch {
            didPromptAccessibilityThisLaunch = true
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            ConnectionManager.shared.recordActivity("Grant Accessibility permission to AndroidBridge in System Settings for Mirror/DeX drag")
        }
        TransferEngine.shared.onDragStarted = { dragId, mimeTypes, count, normX, normY, dispW, dispH in
            Task { @MainActor in
                DragBridgeController.shared.handleDragStarted(
                    dragId: dragId,
                    mimeTypes: mimeTypes,
                    estimatedCount: count,
                    dropNormX: normX,
                    dropNormY: normY,
                    displayWidth: dispW,
                    displayHeight: dispH
                )
            }
        }
        TransferEngine.shared.onDragPayload = { dragId, items in
            Task { @MainActor in
                DragBridgeController.shared.handleDragPayload(dragId: dragId, items: items)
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
        self.serial = serial
        self.isDexMode = dexMode
        self.scrcpyPID = scrcpyPID
        self.isActiveCast = active
        self.currentVideoRect = cocoaVideoRect
        self.currentCGVideoRect = cgVideoRect

        if !active && !macSessionActive {
            phoneDragActive = false
            exitTriggered = false
            placeholderTimer?.invalidate()
            placeholderTimer = nil
            hostWindow?.orderOut(nil)
            return
        }

        TransferEngine.shared.updatePreferredSerial(serial)
        ensureMonitors()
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
        macSessionActive = false
        placeholderTimer?.invalidate()
        placeholderTimer = nil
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
        displayWidth: Int,
        displayHeight: Int
    ) {
        phoneDragActive = true
        activeDragId = dragId
        self.dropNormX = dropNormX
        self.dropNormY = dropNormY
        self.phoneDisplayWidth = CGFloat(displayWidth)
        self.phoneDisplayHeight = CGFloat(displayHeight)
        exitTriggered = false
        macSessionActive = false
        activePendingDelegate = nil
        placeholderTimer?.invalidate()
        placeholderTimer = nil
        preStagedStore.clear()
        latencyTracker.begin(dragId: dragId, note: "est=\(estimatedCount) disp=\(displayWidth)x\(displayHeight) norm=(\(String(format: "%.2f", dropNormX)),\(String(format: "%.2f", dropNormY)))")
    }

    private func handleDragPayload(dragId: String, items: [AgentDragItem]) {
        guard !items.isEmpty else { return }
        latencyTracker.mark("drag_payload_received", detail: "items=\(items.count)")
        placeholderTimer?.invalidate()
        placeholderTimer = nil

        let preStageMaxBytes: Int64 = 25 * 1024 * 1024
        let stageRoot = Self.dragStagingDir(for: dragId)
        try? FileManager.default.createDirectory(at: stageRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: 0o700)])
        let store = self.preStagedStore
        let stageGroup = DispatchGroup()
        var stagingCount = 0
        for item in items where !item.isDir && item.size > 0 && item.size <= preStageMaxBytes {
            let key = "\(dragId)#\(item.index)"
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

        if let pending = activePendingDelegate {
            pending.resolve(dragId: dragId, items: items)
            activePendingDelegate = nil
            return
        }

        let launchNow: @MainActor () -> Void = { [weak self] in
            guard let self, !self.macSessionActive, self.activeDragId == dragId else { return }
            let mouseStillDown = (NSEvent.pressedMouseButtons & 1) != 0
            if mouseStillDown {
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
            DispatchQueue.global(qos: .userInitiated).async {
                _ = stageGroup.wait(timeout: .now() + .milliseconds(220))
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

    private func ensureMonitors() {
        if dragMonitor == nil {
            dragMonitor = Self.installGlobalMouseMonitor()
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
            cursorExitedAt = CFAbsoluteTimeGetCurrent()
            latencyTracker.mark("cursor_exit", detail: "pt=(\(Int(loc.x)),\(Int(loc.y)))")
            injectDropIntoScrcpy()
            schedulePlaceholderFallback()
        }
    }

    /// Injects `leftMouseDragged` + `leftMouseUp` exclusively into `scrcpyPID` via `CGEvent.postToPid`
    /// at the invisible top-center phone overlay's exact screen coordinates.
    /// Does NOT move the user's real cursor, does NOT release the physical mouse button, and does NOT use `adb input swipe`.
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

    private func injectDropIntoScrcpy() {
        guard scrcpyPID > 0, currentCGVideoRect.width > 10, currentCGVideoRect.height > 10 else {
            NSLog("AndroidBridge/DragBridge: cannot inject drop (scrcpyPID=\(scrcpyPID))")
            return
        }
        let contentRect = activeContentRect()
        guard contentRect.width > 10, contentRect.height > 10,
              dropNormX.isFinite, dropNormY.isFinite else {
            NSLog("[MirrorClickGuard] Skipping injectDropIntoScrcpy: invalid contentRect or dropNorm")
            return
        }
        let pillX = contentRect.minX + contentRect.width * dropNormX
        let pillY = contentRect.minY + contentRect.height * dropNormY
        guard pillX.isFinite, pillY.isFinite else {
            NSLog("[MirrorClickGuard] Skipping injectDropIntoScrcpy: non-finite pill coordinates")
            return
        }
        let step1 = CGPoint(x: pillX + 3, y: pillY)
        let step2 = CGPoint(x: pillX + 6, y: pillY)
        let targetPt = CGPoint(x: pillX, y: pillY)
        let pid = scrcpyPID

        if let move1 = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: step1, mouseButton: .left) {
            move1.postToPid(pid)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in
            if let move2 = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: step2, mouseButton: .left) {
                move2.postToPid(pid)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in
                if let upEvt = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: targetPt, mouseButton: .left) {
                    upEvt.postToPid(pid)
                }
                self?.latencyTracker.mark("injected_drop", detail: "cgPt=(\(Int(pillX)),\(Int(pillY))) pid=\(pid)")
            }
        }
    }

    /// Edge case (Req 6): if `drag_payload` takes longer than 400 ms, start the Mac dragging session
    /// with a generic placeholder promise and fulfill it as soon as `drag_payload` arrives.
    private func schedulePlaceholderFallback() {
        placeholderTimer?.invalidate()
        placeholderTimer = Timer.scheduledTimer(withTimeInterval: 0.40, repeats: false) { [weak self] _ in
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

        var writers: [(item: AgentDragItem, uti: String, stagedURL: URL?)] = []
        for item in items {
            let uti: String = item.isDir
                ? UTType.folder.identifier
                : (UTType(mimeType: item.mime)?.identifier
                    ?? UTType(filenameExtension: (item.name as NSString).pathExtension)?.identifier
                    ?? UTType.data.identifier)
            if let stagedURL = store.get("\(dragId)#\(item.index)"),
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
        let pending = PendingDragPromiseDelegate(preStagedLookup: { key in store.get(key) })
        self.activePendingDelegate = pending

        let provider = NSFilePromiseProvider(fileType: UTType.data.identifier, delegate: pending)
        let dItem = NSDraggingItem(pasteboardWriter: provider)
        let img = Self.renderDragImage(name: "Android File…", uti: .data, isDir: false, badgeCount: 0)
        dItem.setDraggingFrame(NSRect(origin: .zero, size: img.size), contents: img)

        latencyTracker.mark("placeholder_400ms_fallback", detail: "starting deferred session")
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
                self.activePendingDelegate = nil
                if operation == [] || self.currentVideoRect.contains(screenPt) {
                    self.cleanupDrag(dragId: dragId)
                } else if usedFileURLWriter && !hasPromises {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { [weak self] in
                        self?.cleanupDrag(dragId: dragId)
                    }
                }
            }
        )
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

    private func cleanupDrag(dragId: String) {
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
        win.collectionBehavior = [.moveToActiveSpace, .canJoinAllSpaces]

        let view = DragBridgeSurfaceView(frame: NSRect(x: 0, y: 0, width: 80, height: 80))
        view.autoresizingMask = [.width, .height]
        win.contentView = view
        hostView = view
        hostWindow = win
    }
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
    private var resolvedDragId: String?
    private var resolvedItems: [AgentDragItem] = []
    private var isCancelled = false
    private let preStagedLookup: @Sendable (String) -> URL?

    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 3
        return q
    }()

    init(preStagedLookup: @escaping @Sendable (String) -> URL?) {
        self.preStagedLookup = preStagedLookup
    }

    func resolve(dragId: String, items: [AgentDragItem]) {
        lock.lock()
        resolvedDragId = dragId
        resolvedItems = items
        lock.unlock()
        sem.signal()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        lock.unlock()
        sem.signal()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        lock.lock()
        let first = resolvedItems.first?.name
        lock.unlock()
        return first ?? "AndroidFile"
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

        // Write primary item to `url`, and any additional multi-selected items beside it in the same destination directory.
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
            let target = idx == 0 ? destDir.appendingPathComponent(item.name) : destDir.appendingPathComponent(item.name)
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
        // If Finder asked for a placeholder filename `url` different from `first.name`, remove any empty placeholder.
        if url.lastPathComponent != first.name, FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
        done(errBox.get())
    }
}

// MARK: - Shared Promise Delegate (Part 1 & Part 2)

final class AgentPromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    let dragId: String?
    private let preStagedLookup: (@Sendable (String) -> URL?)?
    private let onAllPromisesFinished: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var remainingPromises: Int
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

    private func markPromiseFinished() {
        guard let dragId, let callback = onAllPromisesFinished else { return }
        lock.lock()
        remainingPromises -= 1
        let doneAll = remainingPromises <= 0
        lock.unlock()
        if doneAll {
            callback(dragId)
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
            if let cached = preStagedLookup?("\(dragId)#\(dragItem.index)"),
               FileManager.default.fileExists(atPath: cached.path) {
                do {
                    if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                    }
                    try FileManager.default.moveItem(at: cached, to: url)
                    done(nil)
                    markPromiseFinished()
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
                self?.markPromiseFinished()
            }
            return
        }

        if let fileItem = filePromiseProvider.userInfo as? AgentFileItem {
            TransferEngine.shared.fetch(
                source: .path(fileItem.path),
                isDir: fileItem.isDir,
                expectedSize: fileItem.size,
                to: url
            ) { err in
                done(err)
            }
            return
        }

        done(NSError(domain: "AndroidBridge.Agent", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing promise metadata"]))
        markPromiseFinished()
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
            p.collectionBehavior = [.moveToActiveSpace]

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
    private var dragId: String?
    private var dragItems: [AgentDragItem] = []
    private var preStagedLookup: (@Sendable (String) -> URL?)?
    private var activeDelegate: AgentPromiseDelegate?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let copyBtn = NSButton(title: "⌘C", target: nil, action: nil)
    private let closeBtn = NSButton(title: "✕", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.11, alpha: 0.94).cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.systemTeal.withAlphaComponent(0.75).cgColor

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
        dragId = nil
        dragItems = []
        titleLabel.stringValue = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files ready"
        subtitleLabel.stringValue = "Drag anywhere on Mac or ⌘C"
        copyBtn.isHidden = false
        if let first = urls.first {
            iconView.image = NSWorkspace.shared.icon(forFile: first.path)
        }
    }

    func configureDragItems(dragId: String, items: [AgentDragItem], preStagedLookup: @escaping @Sendable (String) -> URL?) {
        self.localURLs = []
        self.dragId = dragId
        self.dragItems = items
        self.preStagedLookup = preStagedLookup
        titleLabel.stringValue = items.count == 1 ? items[0].name : "\(items.count) items ready"
        subtitleLabel.stringValue = "Drag anywhere on Mac (background transfer)"
        copyBtn.isHidden = true
        if let first = items.first {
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
        } else if let dragId, !dragItems.isEmpty {
            let del = AgentPromiseDelegate(dragId: dragId, preStagedLookup: preStagedLookup)
            activeDelegate = del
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

import AppKit
import Carbon.HIToolbox
import ServiceManagement

/// Application lifecycle.
///
/// Two jobs, both one-shot:
///  1. Register this app as a Login Item so it starts at login — never asking the
///     user to do it by hand, and never repeating the call once it succeeded.
///  2. Bring up the status item and start both discovery lanes.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var menuBar: MenuBarManager?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Must be called first so UNUserNotificationCenter.delegate is set before any notification arrives.
        NotificationRouter.activate()

        // SEC-04: Sweep any stale drag/QuickLook cache files from prior runs.
        Self.cleanupPrivateCaches()

        registerLoginItem()

        // Feature handlers come up before the socket, so no frame can arrive
        // before somebody is listening for it.
        CallHandler.activate()
        NotificationHandler.shared.activate()
        FeatureRouter.activate()
        ClipboardSync.shared.start()
        HandoffHandler.shared.startPolling()

        let bar = MenuBarManager()
        bar.start()
        menuBar = bar
        ConnectionManager.shared.start()
        TransferEngine.shared.start()
        DragBridgeController.shared.activate()
        WebcamReceiver.shared.installPluginIfNeeded(force: false)

        // SEC-04: Register Cmd+Shift+P via Carbon RegisterEventHotKey (no global keyDown logger).
        registerGlobalHotKey()
    }

    private func registerGlobalHotKey() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let callback: EventHandlerUPP = { _, event, _ in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            if status == noErr, hotKeyID.id == 1 {
                Task { @MainActor in
                    PhoneFilesWindow.shared.toggle()
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            nil,
            &hotKeyHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x4142_5046), id: 1) // 'ABPF'
        RegisterEventHotKey(
            UInt32(kVK_ANSI_P),
            UInt32(cmdKey | shiftKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private func unregisterGlobalHotKey() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = hotKeyHandlerRef {
            RemoveEventHandler(handler)
            hotKeyHandlerRef = nil
        }
    }

    /// Cleans private cache subdirectories (`DragStaging` and `QuickLook`) under
    /// `~/Library/Caches/com.androidbridge.mac/` and recreates them with `0700` permissions.
    static func cleanupPrivateCaches() {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.androidbridge.mac", isDirectory: true)
        for sub in ["DragStaging", "QuickLook"] {
            let dir = base.appendingPathComponent(sub, isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
    }

    /// Adds the app to Login Items via SMAppService (macOS 13+).
    /// The deprecated LaunchAgents plist approach is intentionally not used.
    private func registerLoginItem() {
        let service = SMAppService.mainApp

        // Run once: if it is already enabled there is nothing to do, and calling
        // register() again would only produce an error to log.
        guard service.status != .enabled else { return }

        do {
            try service.register()
        } catch {
            // Never surfaced to the user — a missing login item degrades to
            // "the app is not running after a reboot", which the next manual
            // launch fixes. Rule 1 applies to this too.
            NSLog("AndroidBridge: login item registration failed: \(error.localizedDescription)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        unregisterGlobalHotKey()
        Self.cleanupPrivateCaches()
        ClipboardSync.shared.stop()
        TransferEngine.shared.stop()
        ConnectionManager.shared.stop()
        menuBar?.stop()
    }
}

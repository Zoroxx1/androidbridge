import AppKit
import Carbon.HIToolbox
import ServiceManagement

/// Application lifecycle.
///
/// Registers Login Item, wires all feature handlers, installs a native main menu
/// for `⌘,` Settings & `⌘Q` Quit, and manages the Carbon `⌘⇧P` global hotkey.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    static weak var shared: AppDelegate?

    private var menuBar: MenuBarManager?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self

        // Must be called first so UNUserNotificationCenter.delegate is set before any notification arrives.
        NotificationRouter.activate()

        // SEC-04: Sweep any stale drag/QuickLook cache files from prior runs.
        Self.cleanupPrivateCaches()

        installMainMenu()
        registerLoginItem()

        // Initialize settings store so initial drag & hotkey preferences are applied immediately.
        let settings = BridgeSettingsStore.shared

        // Feature handlers come up before the socket, so no frame can arrive
        // before somebody is listening for it.
        CallHandler.activate()
        NotificationHandler.shared.activate()
        FeatureRouter.activate()
        if settings.clipboardEnabled {
            ClipboardSync.shared.start()
        }
        HandoffHandler.shared.startPolling()

        let bar = MenuBarManager()
        bar.start()
        menuBar = bar
        ConnectionManager.shared.start()
        TransferEngine.shared.start()
        DragBridgeController.shared.activate()
        ScreenMirrorWindow.shared.adoptExistingScrcpyIfNeeded()
        WebcamReceiver.shared.installPluginIfNeeded(force: false)

        // SEC-04: Register Cmd+Shift+P via Carbon RegisterEventHotKey (no global keyDown logger).
        setGlobalHotKeyEnabled(settings.phoneFilesHotKeyEnabled)
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: "AndroidBridge")
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit AndroidBridge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    @objc nonisolated func openSettingsWindow() {
        MainActor.assumeIsolated {
            SettingsWindowController.shared.show()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if AppVisibilityCoordinator.shared.restoreMinimizedWindowsIfNeeded() {
            return false
        }
        return true
    }

    func setGlobalHotKeyEnabled(_ enabled: Bool) {
        if enabled {
            if hotKeyRef == nil {
                registerGlobalHotKey()
            }
        } else {
            unregisterGlobalHotKey()
        }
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

    private func registerLoginItem() {
        let service = SMAppService.mainApp
        guard service.status != .enabled else { return }
        do {
            try service.register()
        } catch {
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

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
        AudioHandoffCoordinator.shared.activate()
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
        WirelessAdbAutoConnector.shared.start()
        DragBridgeController.shared.activate()
        ScreenMirrorWindow.shared.adoptExistingScrcpyIfNeeded()
        WebcamReceiver.shared.installPluginIfNeeded(force: false)

        // SEC-04: Register Cmd+Shift+P via Carbon RegisterEventHotKey (no global keyDown logger).
        setGlobalHotKeyEnabled(settings.phoneFilesHotKeyEnabled)
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "AndroidBridge")
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let hideItem = NSMenuItem(title: "Hide AndroidBridge", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(hideItem)
        let hideOthersItem = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit AndroidBridge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        // File menu (⌘W Close Window)
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        fileMenuItem.submenu = fileMenu

        // Edit menu (⌘Z / ⌘X / ⌘C / ⌘V / ⌘A for Messages, Notifications, Search, Settings)
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu

        // Window menu (⌘M Minimize, Zoom, ⌃⌘F Full Screen)
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        let fsItem = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fsItem.keyEquivalentModifierMask = [.command, .control]
        windowMenu.addItem(fsItem)
        windowMenu.addItem(.separator())
        windowMenu.addItem(NSMenuItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""))
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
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
        if !flag {
            MenuBarManager.shared?.openPopover()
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
        AudioHandoffCoordinator.shared.restoreImmediately()
        ScreenMirrorWindow.shared.stopCast(synchronousTeardown: true)
        unregisterGlobalHotKey()
        Self.cleanupPrivateCaches()
        ClipboardSync.shared.stop()
        TransferEngine.shared.stop()
        ConnectionManager.shared.stop()
        menuBar?.stop()
    }
}

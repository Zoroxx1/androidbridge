import AppKit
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Must be called first so UNUserNotificationCenter.delegate is set before any notification arrives.
        NotificationRouter.activate()

        registerLoginItem()

        // Feature handlers come up before the socket, so no frame can arrive
        // before somebody is listening for it.
        CallHandler.activate()
        NotificationHandler.shared.activate()
        FeatureRouter.activate()
        ClipboardSync.shared.start()

        let bar = MenuBarManager()
        bar.start()
        menuBar = bar
        ConnectionManager.shared.start()
        TransferEngine.shared.start()
        DragBridgeController.shared.activate()
        WebcamReceiver.shared.installPluginIfNeeded(force: false)

        // Cmd+Shift+P opens the Phone Files panel from anywhere.
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains([.command, .shift]), event.charactersIgnoringModifiers?.lowercased() == "p" {
                Task { @MainActor in PhoneFilesWindow.shared.toggle() }
            }
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains([.command, .shift]), event.charactersIgnoringModifiers?.lowercased() == "p" {
                Task { @MainActor in PhoneFilesWindow.shared.toggle() }
                return nil
            }
            return event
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
        TransferEngine.shared.stop()
        ConnectionManager.shared.stop()
        menuBar?.stop()
    }
}

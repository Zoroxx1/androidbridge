import AppKit
import Foundation

/// Stubbed while Screen Mirror & Samsung DeX (scrcpy) are cleared for a ground-up rebuild.
final class AwdlGuard: @unchecked Sendable {
    static let shared = AwdlGuard()
    static var isConfigured: Bool { false }
    private init() {}
    func start() {}
    func stop() {}
}

/// Stubbed while Screen Mirror & Samsung DeX (scrcpy) are cleared for a ground-up rebuild.
@MainActor
final class ScreenMirrorWindow: NSWindowController {
    static let shared = ScreenMirrorWindow()

    private(set) var isStreaming = false
    var isCastActive: Bool { false }

    private init() {
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func adoptExistingScrcpyIfNeeded() {}
    func clearAdoptedScrcpyIfMatches(pid: pid_t) {}
    func restartActiveCastWithCurrentSettings() {}

    func requestStartAndShow(dexMode: Bool = false, hidInputMode: Bool? = nil) {
        let alert = NSAlert()
        alert.messageText = dexMode ? "Samsung DeX Cleared for Rebuild" : "Screen Mirror Cleared for Rebuild"
        alert.informativeText = "Mirror & DeX (scrcpy) have been removed so they can be rebuilt from scratch with Guide AI."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func show() {}
    func handlePermissionNeeded() {}
    func handleDexUnavailable() {}
    func applyRotation(_ json: [String: Any]) {}
    func configureAudio(_ json: [String: Any]) {}
    func receiveAudio(_ data: Data) {}
    func applyFormat(_ json: [String: Any]) {}
    func display(frame data: Data) {}
}

/// Stubbed while Screen Mirror & Samsung DeX (scrcpy) are cleared for a ground-up rebuild.
@MainActor
final class CastControlsHUD: NSObject {
    static let shared = CastControlsHUD()
    var currentScrcpyPID: pid_t { 0 }
    var currentSerial: String { "" }
    private override init() { super.init() }
    func updateSerialIfEmpty(_ newSerial: String) {}
    func forceSyncNow() {}
    func show(serial: String, dexMode: Bool, hidInputMode: Bool, scrcpyPID: pid_t) {}
    func hide() {}
    func triggerPickFileFromPhone() {}
    func triggerBackKey() {}
}

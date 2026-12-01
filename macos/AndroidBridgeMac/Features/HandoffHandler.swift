import AppKit
import Foundation
import UserNotifications

/// Bidirectional Handoff manager — Mac side (Prompt 9).
///
/// - Handles `handoff_from_android` (and `handoff`) packets: posts a "Continue on Mac"
///   notification with an "Open" action and updates `HandoffState` for the Menu Bar popover.
/// - Polls Safari & Chrome every 2 seconds and sends `handoff_to_android` when the active URL changes.
@MainActor
final class HandoffHandler {
    static let shared = HandoffHandler()

    private var timer: Timer?
    private var lastSentURL: String = ""

    private init() {}

    func startPolling() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollFrontmostBrowser()
            }
        }
    }

    func handleFromAndroid(_ json: [String: Any]) {
        let url = Packet.string(json, "url").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = Packet.string(json, "title")
        guard let target = URL(string: url),
              target.scheme?.hasPrefix("http") == true else { return }

        let domain = target.host ?? url
        HandoffState.shared.lastURL = url
        HandoffState.shared.lastTitle = title.isEmpty ? domain : title
        ConnectionManager.shared.recordActivity("Handoff · \(domain)")

        let truncated = url.count > 60 ? String(url.prefix(57)) + "..." : url
        let content = UNMutableNotificationContent()
        content.title = "Continue on Mac"
        content.body = truncated
        content.sound = .default
        content.categoryIdentifier = NotificationRouter.handoffCategoryID
        content.userInfo = ["bridge_handoff_url": url]

        let request = UNNotificationRequest(
            identifier: "handoff-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    private func pollFrontmostBrowser() {
        guard case .connected = ConnectionManager.shared.state else { return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier else { return }

        let scriptSource: String?
        if bundleID == "com.apple.Safari" {
            scriptSource = "tell application \"Safari\" to get URL of front document"
        } else if bundleID == "com.google.Chrome" {
            scriptSource = "tell application \"Google Chrome\" to get URL of active tab of front window"
        } else {
            scriptSource = nil
        }

        guard let source = scriptSource, let script = NSAppleScript(source: source) else { return }
        var errorDict: NSDictionary?
        let result = script.executeAndReturnError(&errorDict)
        guard errorDict == nil, let url = result.stringValue,
              url.hasPrefix("http://") || url.hasPrefix("https://"),
              url != lastSentURL else {
            return
        }
        lastSentURL = url
        ConnectionManager.shared.send(
            type: .handoffToAndroid,
            fields: ["url": url, "source": "mac"]
        )
    }
}

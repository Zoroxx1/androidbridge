import AppKit
import Foundation
import UserNotifications

/// Bidirectional Handoff manager — Mac side.
///
/// - Handles `handoff_from_android` (and `handoff`) packets: posts a "Continue on Mac"
///   notification with an "Open" action and updates `HandoffState` for the Menu Bar popover.
/// - Explicit one-shot `sendActiveBrowserURLNow()` replaces continuous 2s AppleScript polling (SEC-03).
@MainActor
final class HandoffHandler {
    static let shared = HandoffHandler()

    private init() {}

    /// No-op retained for call-site compatibility; continuous browser polling was removed in SEC-03.
    func startPolling() {}

    func handleFromAndroid(_ json: [String: Any]) {
        let url = Packet.string(json, "url").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = Packet.string(json, "title")
        guard let target = URL(string: url),
              let scheme = target.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }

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

    /// Explicitly queries the active browser tab (Safari, Chrome, Arc, Brave, Edge) once
    /// and sends the URL to Android if it uses http/https.
    func sendActiveBrowserURLNow() {
        guard case .connected = ConnectionManager.shared.state else { return }

        let browserScripts: [(bundleID: String, script: String)] = [
            ("com.apple.Safari", "tell application \"Safari\" to get URL of front document"),
            ("com.google.Chrome", "tell application \"Google Chrome\" to get URL of active tab of front window"),
            ("company.thebrowser.Browser", "tell application \"Arc\" to get URL of active tab of front window"),
            ("com.brave.Browser", "tell application \"Brave Browser\" to get URL of active tab of front window"),
            ("com.microsoft.edgemac", "tell application \"Microsoft Edge\" to get URL of active tab of front window"),
        ]

        // Prefer the frontmost app if it is a supported browser; otherwise check running browsers in order.
        let runningIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var candidates: [(bundleID: String, script: String)] = []
        if let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           let match = browserScripts.first(where: { $0.bundleID == frontID }) {
            candidates.append(match)
        }
        for entry in browserScripts where runningIDs.contains(entry.bundleID) && !candidates.contains(where: { $0.bundleID == entry.bundleID }) {
            candidates.append(entry)
        }

        for candidate in candidates {
            guard let script = NSAppleScript(source: candidate.script) else { continue }
            var errorDict: NSDictionary?
            let result = script.executeAndReturnError(&errorDict)
            guard errorDict == nil,
                  let raw = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let parsed = URL(string: raw),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                continue
            }

            ConnectionManager.shared.send(
                type: .handoffToAndroid,
                fields: ["url": raw, "source": "mac"]
            )
            let domain = parsed.host ?? raw
            ConnectionManager.shared.recordActivity("Sent Tab · \(domain)")
            return
        }
    }
}

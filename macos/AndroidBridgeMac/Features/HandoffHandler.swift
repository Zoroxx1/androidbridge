import AppKit
import Foundation
import UserNotifications

/// Bidirectional Handoff manager — Mac side.
///
/// - Handles `handoff_from_android` (and `handoff`) packets: posts a "Continue on Mac"
///   notification with an "Open" action and updates `HandoffState` for the Menu Bar popover.
/// - Explicit one-shot `sendActiveBrowserURLNow()` replaces continuous 2s AppleScript polling (SEC-03).
/// - FIX-RC2-8: Tracks last active browser across MenuBar focus shifts, surfaces AppleScript -1743
///   Automation permission errors clearly, and delivers via ADB `am start` (BAL-exempt on Android 17)
///   or Wi-Fi TLS when ADB is unavailable.
@MainActor
final class HandoffHandler {
    static let shared = HandoffHandler()

    private nonisolated static let supportedBrowsers: [(bundleID: String, script: String)] = [
        ("com.apple.Safari", "tell application \"Safari\" to get URL of front document"),
        ("com.google.Chrome", "tell application \"Google Chrome\" to get URL of active tab of front window"),
        ("company.thebrowser.Browser", "tell application \"Arc\" to get URL of active tab of front window"),
        ("com.brave.Browser", "tell application \"Brave Browser\" to get URL of active tab of front window"),
        ("com.microsoft.edgemac", "tell application \"Microsoft Edge\" to get URL of active tab of front window"),
        ("com.vivaldi.Vivaldi", "tell application \"Vivaldi\" to get URL of active tab of front window"),
        ("com.operasoftware.Opera", "tell application \"Opera\" to get URL of active tab of front window"),
        ("com.kagi.kagimacOS", "tell application \"Orion\" to get URL of current tab of front window"),
    ]

    private nonisolated static let supportedBundleIDs: Set<String> = Set(supportedBrowsers.map(\.bundleID))

    private var lastActiveBrowserBundleID: String?
    private var activateObserver: NSObjectProtocol?

    private nonisolated static func installBrowserActivateObserver() -> NSObjectProtocol {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let bundleID = app?.bundleIdentifier,
                  Self.supportedBundleIDs.contains(bundleID) else { return }
            Task { @MainActor in
                HandoffHandler.shared.lastActiveBrowserBundleID = bundleID
            }
        }
    }

    private init() {
        activateObserver = Self.installBrowserActivateObserver()
    }

    /// Instantiates `HandoffHandler.shared` so browser activation tracking is active from launch (0% idle CPU).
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

    /// Explicitly queries the last active / running browser tab once and opens it on Android.
    func sendActiveBrowserURLNow() {
        let wifiConnected: Bool
        if case .connected = ConnectionManager.shared.state {
            wifiConnected = true
        } else {
            wifiConnected = false
        }
        let adbOnline = TransferEngine.shared.hasActiveDevice

        guard wifiConnected || adbOnline else {
            ConnectionManager.shared.recordActivity("Send Tab: Phone is offline")
            return
        }

        let runningIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var candidates: [(bundleID: String, script: String)] = []

        if let lastID = lastActiveBrowserBundleID,
           runningIDs.contains(lastID),
           let match = Self.supportedBrowsers.first(where: { $0.bundleID == lastID }) {
            candidates.append(match)
        }
        if let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           let match = Self.supportedBrowsers.first(where: { $0.bundleID == frontID }),
           !candidates.contains(where: { $0.bundleID == match.bundleID }) {
            candidates.append(match)
        }
        for entry in Self.supportedBrowsers where runningIDs.contains(entry.bundleID) && !candidates.contains(where: { $0.bundleID == entry.bundleID }) {
            candidates.append(entry)
        }

        var sawAutomationDenied = false

        for candidate in candidates {
            guard let script = NSAppleScript(source: candidate.script) else { continue }
            var errorDict: NSDictionary?
            let result = script.executeAndReturnError(&errorDict)
            if let errorDict {
                NSLog("AndroidBridge/Handoff: AppleScript error for \(candidate.bundleID): \(errorDict)")
                if (errorDict[NSAppleScript.errorNumber] as? Int) == -1743 {
                    sawAutomationDenied = true
                }
                continue
            }
            guard let raw = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let parsed = URL(string: raw),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parsed.host,
                  !host.isEmpty else {
                continue
            }

            deliverURLToPhone(parsed, host: host, adbOnline: adbOnline)
            return
        }

        if sawAutomationDenied {
            ConnectionManager.shared.recordActivity("Allow Browser Automation in System Settings › Privacy & Security › Automation")
            if let prefURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(prefURL)
            }
        } else {
            ConnectionManager.shared.recordActivity("Send Tab: Open an http/https webpage in Safari, Chrome, Arc, Brave, or Edge first")
        }
    }

    private func deliverURLToPhone(_ parsed: URL, host: String, adbOnline: Bool) {
        let serial = TransferEngine.shared.currentActiveSerial
        if adbOnline, !serial.isEmpty {
            let urlString = parsed.absoluteString
            let adbPath = TransferEngine.resolveAdbPath()
            // Single-quote escape for Android /system/bin/sh so '&', '?', ';' are never interpreted by sh (SEC-02).
            let safeSingleQuotedURL = "'" + urlString.replacingOccurrences(of: "'", with: "'\\''") + "'"
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: adbPath)
                p.arguments = ["-s", serial, "shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", safeSingleQuotedURL]
                p.standardOutput = Pipe()
                p.standardError = Pipe()
                do {
                    try p.run()
                    p.waitUntilExit()
                    NSLog("AndroidBridge/Handoff: ADB am start exit=\(p.terminationStatus) for \(host)")
                } catch {
                    NSLog("AndroidBridge/Handoff: ADB am start failed: \(error.localizedDescription)")
                }
            }
            ConnectionManager.shared.recordActivity("Sent tab to phone: \(host)")
            return
        }

        ConnectionManager.shared.send(
            type: .handoffToAndroid,
            fields: ["url": parsed.absoluteString, "source": "mac"]
        )
        ConnectionManager.shared.recordActivity("Sent tab to phone: \(host)")
    }
}

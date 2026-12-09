import AppKit
import Foundation
import UserNotifications

/// Bidirectional Handoff manager — Mac side.
///
/// - Handles `handoff_from_android` (and `handoff`) packets: posts a "Continue on Mac"
///   notification with an "Open" action and updates `HandoffState` for the Menu Bar popover.
/// - `sendActiveBrowserURLNow()` queries Accessibility first (`BrowserURLCapture`), then
///   background-thread `NSAppleScript`, then window title parsing; prefers `:8765` WS
///   `handoff_to_android` delivery first and falls back to ADB `am start --user 0`.
@MainActor
final class HandoffHandler {
    static let shared = HandoffHandler()

    private nonisolated static let browserEntries: [(bundleID: String, script: String?)] = [
        ("com.apple.Safari", "tell application \"Safari\" to get URL of front document"),
        ("com.google.Chrome", "tell application \"Google Chrome\" to get URL of active tab of front window"),
        ("com.google.Chrome.beta", "tell application \"Google Chrome Beta\" to get URL of active tab of front window"),
        ("com.google.Chrome.canary", "tell application \"Google Chrome Canary\" to get URL of active tab of front window"),
        ("company.thebrowser.Browser", "tell application \"Arc\" to get URL of active tab of front window"),
        ("com.brave.Browser", "tell application \"Brave Browser\" to get URL of active tab of front window"),
        ("com.brave.Browser.beta", "tell application \"Brave Browser Beta\" to get URL of active tab of front window"),
        ("com.brave.Browser.nightly", "tell application \"Brave Browser Nightly\" to get URL of active tab of front window"),
        ("com.microsoft.edgemac", "tell application \"Microsoft Edge\" to get URL of active tab of front window"),
        ("com.vivaldi.Vivaldi", "tell application \"Vivaldi\" to get URL of active tab of front window"),
        ("com.operasoftware.Opera", "tell application \"Opera\" to get URL of active tab of front window"),
        ("com.kagi.kagimacOS", "tell application \"Orion\" to get URL of current tab of front window"),
        ("org.mozilla.firefox", nil),
        ("org.mozilla.firefoxdevelopernightly", nil),
        ("app.zen-browser.zen", nil),
    ]

    private nonisolated static let supportedBundleIDs: Set<String> = Set(browserEntries.map(\.bundleID))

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

    private struct BrowserCandidate: Sendable {
        let bundleID: String
        let pid: pid_t
        let script: String?
    }

    /// Explicitly captures the active browser tab (AX first, AppleScript off-main fallback, then title)
    /// and sends it over `:8765` WS first, falling back to ADB `am start`.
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

        let runningApps = NSWorkspace.shared.runningApplications
        var runningByBundle: [String: pid_t] = [:]
        for app in runningApps {
            if let bid = app.bundleIdentifier, Self.supportedBundleIDs.contains(bid), runningByBundle[bid] == nil {
                runningByBundle[bid] = app.processIdentifier
            }
        }

        var ordered: [BrowserCandidate] = []
        func appendCandidate(bundleID: String?, pidOverride: pid_t? = nil) {
            guard let bundleID,
                  let entry = Self.browserEntries.first(where: { $0.bundleID == bundleID }),
                  let pid = pidOverride ?? runningByBundle[bundleID],
                  pid > 0,
                  !ordered.contains(where: { $0.bundleID == bundleID }) else { return }
            ordered.append(BrowserCandidate(bundleID: bundleID, pid: pid, script: entry.script))
        }

        // Order: 1. frontmost browser -> 2. last active browser -> 3. any running browser
        let frontApp = NSWorkspace.shared.frontmostApplication
        appendCandidate(bundleID: frontApp?.bundleIdentifier, pidOverride: frontApp?.processIdentifier)
        appendCandidate(bundleID: lastActiveBrowserBundleID)
        for entry in Self.browserEntries {
            appendCandidate(bundleID: entry.bundleID)
        }

        let frontBundle = frontApp?.bundleIdentifier
        let frontPID = frontApp?.processIdentifier ?? 0
        let orderedSnap = ordered

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Self.resolveActiveTabInBackground(
                candidates: orderedSnap,
                frontBundleID: frontBundle,
                frontPID: frontPID
            )
            Task { @MainActor in
                switch outcome {
                case .found(let tab):
                    let host = tab.url.host ?? tab.url.absoluteString
                    NSLog("AndroidBridge/Handoff: captured \(tab.method.rawValue) url from \(tab.bundleID)")
                    HandoffHandler.shared.deliverURLToPhone(tab.url, host: host)
                case .needsAccessibility:
                    ConnectionManager.shared.recordActivity("Allow Accessibility for Send Tab in System Settings › Privacy & Security › Accessibility")
                    if let prefURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(prefURL)
                    }
                case .needsAutomation:
                    ConnectionManager.shared.recordActivity("Allow Browser Automation in System Settings › Privacy & Security › Automation")
                    if let prefURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                        NSWorkspace.shared.open(prefURL)
                    }
                case .noPageFound:
                    ConnectionManager.shared.recordActivity("Send Tab: Open an http/https webpage in Safari, Chrome, Firefox, Arc, Brave, or Edge first")
                }
            }
        }
    }

    private enum CaptureOutcome: Sendable {
        case found(BrowserURLCapture.CapturedTab)
        case needsAccessibility
        case needsAutomation
        case noPageFound
    }

    nonisolated private static func resolveActiveTabInBackground(
        candidates: [BrowserCandidate],
        frontBundleID: String?,
        frontPID: pid_t
    ) -> CaptureOutcome {
        let axTrusted = BrowserURLCapture.isAccessibilityTrusted()

        // 1-3: Accessibility path (frontmost -> last active -> running)
        if axTrusted {
            for candidate in candidates {
                if let tab = BrowserURLCapture.capture(bundleID: candidate.bundleID, pid: candidate.pid) {
                    return .found(tab)
                }
            }
        }

        // 4: AppleScript fallback on background queue
        var sawAutomationDenied = false
        for candidate in candidates {
            guard let source = candidate.script,
                  let script = NSAppleScript(source: source) else { continue }
            var errorDict: NSDictionary?
            let result = script.executeAndReturnError(&errorDict)
            if let errorDict {
                NSLog("AndroidBridge/Handoff: AppleScript error for \(candidate.bundleID): \(errorDict)")
                if (errorDict[NSAppleScript.errorNumber] as? Int) == -1743 {
                    sawAutomationDenied = true
                }
                continue
            }
            if let url = BrowserURLCapture.validWebURL(from: result.stringValue as CFTypeRef?) {
                return .found(BrowserURLCapture.CapturedTab(url: url, bundleID: candidate.bundleID, method: .script))
            }
        }

        // 5: Frontmost browser window title fallback
        if let frontBundleID, frontPID > 0,
           let tab = BrowserURLCapture.captureFromWindowTitle(bundleID: frontBundleID, pid: frontPID) {
            return .found(tab)
        }
        if let first = candidates.first,
           let tab = BrowserURLCapture.captureFromWindowTitle(bundleID: first.bundleID, pid: first.pid) {
            return .found(tab)
        }

        if !axTrusted && !candidates.isEmpty {
            return .needsAccessibility
        }
        if sawAutomationDenied {
            return .needsAutomation
        }
        return .noPageFound
    }

    private func deliverURLToPhone(_ parsed: URL, host: String) {
        // 1. Prefer existing :8765 TLS WebSocket (instant, zero ADB contention during wireless cast)
        if ConnectionManager.shared.send(
            type: .handoffToAndroid,
            fields: ["url": parsed.absoluteString, "source": "mac"]
        ) {
            ConnectionManager.shared.recordActivity("Sent tab to phone: \(host)")
            return
        }

        // 2. Fallback: ADB am start --user 0 (with --display in DeX) when connected over USB/ADB
        let serial = TransferEngine.shared.currentActiveSerial
        if TransferEngine.shared.hasActiveDevice, !serial.isEmpty {
            let urlString = parsed.absoluteString
            let adbPath = TransferEngine.resolveAdbPath()
            let isDexActive = ScreenMirrorWindow.shared.isCasting && ScreenMirrorWindow.shared.activeDexMode
            let cachedDid = CastControlBar.shared.cachedDexDisplayId
            // Single-quote escape for Android /system/bin/sh so '&', '?', ';' are never interpreted by sh (SEC-02).
            let safeSingleQuotedURL = "'" + urlString.replacingOccurrences(of: "'", with: "'\\''") + "'"
            DispatchQueue.global(qos: .userInitiated).async {
                var args = ["-s", serial, "shell", "am", "start", "--user", "0"]
                if isDexActive {
                    let did = cachedDid ?? ScrcpyEnvironment.resolveDeXDisplayId(adbPath: adbPath, serial: serial)
                    if let did, !did.isEmpty {
                        args.append(contentsOf: ["--display", did])
                    }
                }
                args.append(contentsOf: ["-a", "android.intent.action.VIEW", "-d", safeSingleQuotedURL])
                let p = Process()
                p.executableURL = URL(fileURLWithPath: adbPath)
                p.arguments = args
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

        ConnectionManager.shared.recordActivity("Send Tab: Phone is offline")
    }
}

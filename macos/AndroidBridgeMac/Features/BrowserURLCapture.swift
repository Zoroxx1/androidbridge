import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Captures the active webpage URL from running browsers via macOS Accessibility APIs
/// (fast, Firefox/Zen-compatible, zero AppleScript prompts) with window-title parsing fallback.
enum BrowserURLCapture {

    struct CapturedTab: Sendable {
        let url: URL
        let bundleID: String
        let method: Method

        enum Method: String, Sendable {
            case ax
            case script
            case title
        }
    }

    static let axSupportedBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.canary",
        "company.thebrowser.Browser",
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "com.brave.Browser.nightly",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "com.kagi.kagimacOS",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdevelopernightly",
        "app.zen-browser.zen",
    ]

    nonisolated static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Walks the browser's focused window for `kAXDocumentAttribute` or an `AXWebArea`'s
    /// `kAXURLAttribute`. Synchronous IPC — invoke from a background queue only.
    nonisolated static func capture(bundleID: String, pid: pid_t) -> CapturedTab? {
        guard axSupportedBundleIDs.contains(bundleID), pid > 0 else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 2.0)

        guard let windowEl = focusedOrFirstWindow(appEl) else { return nil }

        // Fast path: Safari & Chrome often expose the document URL directly on the window element.
        var docRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(windowEl, kAXDocumentAttribute as CFString, &docRef) == .success,
           let url = validWebURL(from: docRef) {
            return CapturedTab(url: url, bundleID: bundleID, method: .ax)
        }

        // Bounded BFS for `AXWebArea` -> `kAXURLAttribute` (depth <= 40, visited <= 4000, <= 2.0s).
        let deadline = CFAbsoluteTimeGetCurrent() + 2.0
        var queue: [(element: AXUIElement, depth: Int)] = [(windowEl, 0)]
        var head = 0
        var visited = 0

        while head < queue.count, visited < 4000, CFAbsoluteTimeGetCurrent() < deadline {
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
               let role = roleRef as? String,
               role == "AXWebArea" {
                var urlRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXURLAttribute as CFString, &urlRef) == .success,
                   let url = validWebURL(from: urlRef) {
                    return CapturedTab(url: url, bundleID: bundleID, method: .ax)
                }
            }

            guard depth < 40 else { continue }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }

        return nil
    }

    /// Parses a literal `http(s)` URL if the browser's frontmost window title contains one.
    /// Never synthesizes a search query.
    nonisolated static func captureFromWindowTitle(bundleID: String, pid: pid_t) -> CapturedTab? {
        guard axSupportedBundleIDs.contains(bundleID), pid > 0 else { return nil }

        var rawTitle: String?
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 2.0)
        if let windowEl = focusedOrFirstWindow(appEl) {
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(windowEl, kAXTitleAttribute as CFString, &titleRef) == .success,
               let s = titleRef as? String, !s.isEmpty {
                rawTitle = s
            }
        }

        if rawTitle == nil,
           let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in list {
                guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      ownerPID == pid,
                      ((info[kCGWindowLayer as String] as? Int) ?? 0) == 0,
                      let title = info[kCGWindowName as String] as? String,
                      !title.isEmpty else {
                    continue
                }
                rawTitle = title
                break
            }
        }

        guard let raw = rawTitle, let url = parseURLFromTitle(raw) else { return nil }
        return CapturedTab(url: url, bundleID: bundleID, method: .title)
    }

    // MARK: - Helpers

    nonisolated private static func focusedOrFirstWindow(_ appEl: AXUIElement) -> AXUIElement? {
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            return (winRef as! AXUIElement)
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement],
           let first = windows.first {
            return first
        }
        return nil
    }

    nonisolated static func validWebURL(from rawValue: CFTypeRef?) -> URL? {
        guard let rawValue else { return nil }
        var rawString: String?
        if let asURL = rawValue as? URL {
            rawString = asURL.absoluteString
        } else if CFGetTypeID(rawValue) == CFURLGetTypeID() {
            let cfURL = (rawValue as! CFURL)
            rawString = (cfURL as URL).absoluteString
        } else if let asStr = rawValue as? String {
            rawString = asStr
        }
        guard var trimmed = rawString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        // Strip a trailing bare `#` fragment when no fragment text exists.
        if trimmed.hasSuffix("#") {
            let withoutHash = String(trimmed.dropLast())
            if URL(string: withoutHash) != nil {
                trimmed = withoutHash
            }
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    nonisolated private static func parseURLFromTitle(_ rawTitle: String) -> URL? {
        var title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [
            " - Mozilla Firefox Developer Edition",
            " — Mozilla Firefox Developer Edition",
            " - Mozilla Firefox",
            " — Mozilla Firefox",
            " - Zen Browser",
            " — Zen Browser",
            " - Google Chrome Beta",
            " - Google Chrome Canary",
            " - Google Chrome",
            " - Brave Beta",
            " - Brave Nightly",
            " - Brave",
            " - Microsoft Edge",
            " - Vivaldi",
            " - Opera",
            " - Arc",
        ]
        for suffix in suffixes where title.hasSuffix(suffix) {
            title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let multiTabRegex = try? NSRegularExpression(pattern: #"\s+and\s+\d+\s+other\s+tabs?$"#, options: .caseInsensitive) {
            let range = NSRange(title.startIndex..<title.endIndex, in: title)
            title = multiTabRegex.stringByReplacingMatches(in: title, range: range, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let pipeRange = title.range(of: " | ", options: .backwards) {
            let prefix = String(title[..<pipeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                title = prefix
            }
        }
        guard let url = URL(string: title),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              host.contains(".") else {
            return nil
        }
        return url
    }
}

import Foundation

/// Headless feature-flag registry (Gate G1).
///
/// All Phase 2–6 features default to `false` until individually verified on real hardware.
/// Intentionally has no Developer Panel UI; toggle via `defaults write com.androidbridge.mac <key> -bool true`
/// during gate testing.
enum FeatureFlags {
    static let multipathWifiResume = "flag_multipath_wifi_resume"     // 2.1
    static let universalOtpPill = "flag_universal_otp_pill"           // 2.2
    static let screenshotTeleport = "flag_screenshot_teleport"        // 2.3
    static let lazyClipboard2 = "flag_lazy_clipboard_2"               // 2.4
    static let richNotifications = "flag_rich_notifications"          // 2.5
    static let macToAppDrop = "flag_mac_to_app_drop"                  // 3.1
    static let callMediaAutoPause = "flag_call_media_auto_pause"      // 3.2
    static let continuityDocScanner = "flag_continuity_doc_scanner"   // 3.3
    static let linkKeepAlive = "flag_link_keepalive"                  // 1.0
    static let castPacer = "flag_cast_pacer"                          // 2.0 (30 Hz KPA0)

    static func isEnabled(_ key: String) -> Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    static func setEnabled(_ key: String, _ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key)
    }
}

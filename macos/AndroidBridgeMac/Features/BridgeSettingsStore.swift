import AppKit
import ApplicationServices
import Combine
import Foundation
import ServiceManagement

/// Central reactive store for the 10-tab macOS Settings window (Stage 4).
/// Toggling any feature immediately starts/stops the Mac handler AND sends a live
/// `set_feature` control packet to Android so no restart is required.
@MainActor
final class BridgeSettingsStore: ObservableObject {
    static let shared = BridgeSettingsStore()

    // General
    @Published var launchAtLogin: Bool = false
    @Published var autoConnectAdb: Bool {
        didSet { UserDefaults.standard.set(autoConnectAdb, forKey: "settings_auto_connect_adb") }
    }

    // Features (live Mac + Android sync)
    @Published var smsEnabled: Bool {
        didSet { applyFeature(key: FeatureToggle.smsKey, androidName: "sms", enabled: smsEnabled) }
    }
    @Published var callsEnabled: Bool {
        didSet { applyFeature(key: FeatureToggle.callsKey, androidName: "calls", enabled: callsEnabled) }
    }
    @Published var notificationsEnabled: Bool {
        didSet { applyFeature(key: FeatureToggle.notificationsKey, androidName: "notifications", enabled: notificationsEnabled) }
    }
    @Published var clipboardEnabled: Bool {
        didSet {
            applyFeature(key: FeatureToggle.clipboardKey, androidName: "clipboard", enabled: clipboardEnabled)
            if clipboardEnabled {
                ClipboardSync.shared.start()
            } else {
                ClipboardSync.shared.stop()
            }
        }
    }
    @Published var filesEnabled: Bool {
        didSet { applyFeature(key: FeatureToggle.filesKey, androidName: "files", enabled: filesEnabled) }
    }
    @Published var screenMirrorEnabled: Bool {
        didSet { applyFeature(key: FeatureToggle.screenMirrorKey, androidName: "screen_mirror", enabled: screenMirrorEnabled) }
    }
    @Published var webcamEnabled: Bool {
        didSet { applyFeature(key: "webcam", androidName: "webcam", enabled: webcamEnabled) }
    }

    // Mirror & DeX
    @Published var defaultCastMode: String {
        didSet {
            UserDefaults.standard.set(defaultCastMode, forKey: "settings_default_cast_mode")
        }
    }
    @Published var castBitrateMbps: Int {
        didSet {
            UserDefaults.standard.set(castBitrateMbps, forKey: "settings_cast_bitrate_mbps")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var castMaxFps: Int {
        didSet {
            UserDefaults.standard.set(castMaxFps, forKey: "settings_cast_max_fps")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var mirrorMaxDimension: Int {
        didSet {
            UserDefaults.standard.set(mirrorMaxDimension, forKey: "settings_mirror_max_dimension")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var mirrorAudioForwarding: Bool {
        didSet {
            UserDefaults.standard.set(mirrorAudioForwarding, forKey: "settings_mirror_audio_forwarding")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var castStayAwake: Bool {
        didSet {
            UserDefaults.standard.set(castStayAwake, forKey: "settings_cast_stay_awake")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var mirrorTurnScreenOff: Bool {
        didSet {
            UserDefaults.standard.set(mirrorTurnScreenOff, forKey: "settings_mirror_turn_screen_off")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var dexResolution: String {
        didSet {
            UserDefaults.standard.set(dexResolution, forKey: "settings_dex_resolution")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var dexDpi: Int {
        didSet {
            UserDefaults.standard.set(dexDpi, forKey: "settings_dex_dpi")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var dexTurnScreenOff: Bool {
        didSet {
            UserDefaults.standard.set(dexTurnScreenOff, forKey: "settings_dex_turn_screen_off")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var castDefaultHidInput: Bool {
        didSet {
            UserDefaults.standard.set(castDefaultHidInput, forKey: "settings_cast_hid_default")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var wirelessStreamProfile: String {
        didSet {
            UserDefaults.standard.set(wirelessStreamProfile, forKey: "settings_wireless_stream_profile")
            markCastSettingsDirtyIfActive()
        }
    }
    @Published var suppressAwdlDuringWirelessCast: Bool {
        didSet {
            UserDefaults.standard.set(suppressAwdlDuringWirelessCast, forKey: "settings_suppress_awdl_wireless")
            guard !isBootstrapping else { return }
            // Enabling or disabling mid-cast must take effect immediately, and disabling must
            // restore awdl0 rather than merely stopping the watchdog.
            ScreenMirrorWindow.shared.syncAwdlSuppressionForCurrentSession()
        }
    }
    /// Non-persisted indicator set when Mirror/DeX settings change while a cast session is running.
    @Published var castSettingsDirty: Bool = false

    // Drag & Drop
    @Published var dragOutEnabled: Bool {
        didSet {
            UserDefaults.standard.set(dragOutEnabled, forKey: "settings_drag_out_enabled")
            DragBridgeController.shared.isEnabled = dragOutEnabled
            sendFeatureToAndroid(name: "drag_out", enabled: dragOutEnabled)
            // Arm/disarm the phone-side drag overlay host for the active cast display immediately.
            DragBridgeController.shared.syncPhoneDragTarget()
        }
    }
    @Published var dragDeadZonePx: Double {
        didSet {
            let clamped = min(max(dragDeadZonePx, 6), 24)
            UserDefaults.standard.set(clamped, forKey: "settings_drag_dead_zone_px")
            DragBridgeController.shared.deadZonePx = clamped
        }
    }
    @Published var phoneDropFolder: String {
        didSet {
            UserDefaults.standard.set(phoneDropFolder, forKey: "settings_phone_drop_folder")
            markCastSettingsDirtyIfActive()
        }
    }

    // Clipboard
    @Published var clipboardPrivacyShield: Bool {
        didSet { UserDefaults.standard.set(clipboardPrivacyShield, forKey: "settings_clipboard_privacy_shield") }
    }
    @Published var clipboardSyncImages: Bool {
        didSet { UserDefaults.standard.set(clipboardSyncImages, forKey: "settings_clipboard_sync_images") }
    }
    @Published var clipboardAutoClearSeconds: Int {
        didSet { UserDefaults.standard.set(clipboardAutoClearSeconds, forKey: "settings_clipboard_auto_clear_seconds") }
    }

    // Notifications
    @Published var notifShowPreview: Bool {
        didSet { UserDefaults.standard.set(notifShowPreview, forKey: "settings_notif_show_preview") }
    }
    @Published var notifShowQuickActions: Bool {
        didSet { UserDefaults.standard.set(notifShowQuickActions, forKey: "settings_notif_quick_actions") }
    }
    @Published var notifBannerSound: Bool {
        didSet { UserDefaults.standard.set(notifBannerSound, forKey: "settings_notif_banner_sound") }
    }
    @Published private(set) var mutedNotificationApps: Set<String> = []
    @Published private(set) var mutedAppDisplayNames: [String: String] = [:]

    // Shortcuts
    @Published var phoneFilesHotKeyEnabled: Bool {
        didSet {
            UserDefaults.standard.set(phoneFilesHotKeyEnabled, forKey: "settings_hotkey_phone_files")
            AppDelegate.shared?.setGlobalHotKeyEnabled(phoneFilesHotKeyEnabled)
        }
    }

    // Live permission status (refreshed when Settings opens, app activates, or user clicks Refresh)
    @Published private(set) var accessibilityGranted: Bool = false
    @Published private(set) var screenCaptureGranted: Bool = false
    @Published private(set) var phoneOverlayGranted: Bool = true
    /// Displays that currently have a live `DragOverlayHost` attached (0 = phone screen).
    @Published private(set) var phoneOverlayDisplayIds: [Int] = []
    @Published private(set) var awdlGuardConfigured: Bool = false
    @Published private(set) var statusBanner: String = ""

    private var isBootstrapping = true
    private var appActiveObserver: NSObjectProtocol?

    private init() {
        let d = UserDefaults.standard
        func bool(_ key: String, default def: Bool) -> Bool {
            d.object(forKey: key) as? Bool ?? def
        }
        self.autoConnectAdb = bool("settings_auto_connect_adb", default: true)
        self.smsEnabled = bool(FeatureToggle.smsKey, default: true)
        self.callsEnabled = bool(FeatureToggle.callsKey, default: true)
        self.notificationsEnabled = bool(FeatureToggle.notificationsKey, default: true)
        self.clipboardEnabled = bool(FeatureToggle.clipboardKey, default: true)
        self.filesEnabled = bool(FeatureToggle.filesKey, default: true)
        self.screenMirrorEnabled = bool(FeatureToggle.screenMirrorKey, default: false)
        self.webcamEnabled = bool("webcam", default: true)

        // RC-POSTSET-2: One-time migration clearing stale Round 5/6 wireless throttles & buffer profiles
        // back to exact Round 3 (e0eaa9c) 8M/60fps defaults.
        if !d.bool(forKey: "settings_round3_cast_restored_v1") {
            d.set(8, forKey: "settings_cast_bitrate_mbps")
            d.set(60, forKey: "settings_cast_max_fps")
            d.set(0, forKey: "settings_mirror_max_dimension")
            d.set("low", forKey: "settings_wireless_stream_profile")
            d.set(true, forKey: "settings_mirror_audio_forwarding")
            d.set(true, forKey: "settings_cast_stay_awake")
            d.set(false, forKey: "settings_mirror_turn_screen_off")
            d.set(true, forKey: "settings_round3_cast_restored_v1")
        }
        // Ground-up rebuild (Turn #42): Default to transport-adaptive "auto" profile + 160 dpi DeX;
        // migrate legacy "smooth" -> "hotspot".
        if !d.bool(forKey: "settings_ground_up_auto_v1") {
            d.set("auto", forKey: "settings_wireless_stream_profile")
            d.set(160, forKey: "settings_dex_dpi")
            d.set(true, forKey: "settings_ground_up_auto_v1")
        }

        self.defaultCastMode = d.string(forKey: "settings_default_cast_mode") ?? "mirror"
        let br = d.integer(forKey: "settings_cast_bitrate_mbps")
        self.castBitrateMbps = br > 0 ? br : 8
        let fps = d.integer(forKey: "settings_cast_max_fps")
        self.castMaxFps = fps > 0 ? fps : 60
        self.mirrorMaxDimension = d.integer(forKey: "settings_mirror_max_dimension")
        self.mirrorAudioForwarding = bool("settings_mirror_audio_forwarding", default: true)
        self.castStayAwake = bool("settings_cast_stay_awake", default: true)
        self.mirrorTurnScreenOff = bool("settings_mirror_turn_screen_off", default: false)
        let savedDexRes = d.string(forKey: "settings_dex_resolution") ?? "1920x1080"
        self.dexResolution = ["1920x1080", "2560x1440", "2560x1600"].contains(savedDexRes) ? savedDexRes : "1920x1080"
        let savedDexDpi = d.integer(forKey: "settings_dex_dpi")
        self.dexDpi = [160, 200, 240].contains(savedDexDpi) ? savedDexDpi : 160
        self.dexTurnScreenOff = bool("settings_dex_turn_screen_off", default: true)
        self.castDefaultHidInput = bool("settings_cast_hid_default", default: false)
        let rawProfile = d.string(forKey: "settings_wireless_stream_profile") ?? "auto"
        let normalizedProfile = (rawProfile == "smooth") ? "hotspot" : rawProfile
        self.wirelessStreamProfile = ["auto", "low", "balanced", "hotspot"].contains(normalizedProfile) ? normalizedProfile : "auto"
        self.suppressAwdlDuringWirelessCast = bool("settings_suppress_awdl_wireless", default: true)

        self.dragOutEnabled = bool("settings_drag_out_enabled", default: false)
        let dz = d.double(forKey: "settings_drag_dead_zone_px")
        self.dragDeadZonePx = dz >= 6 ? dz : 12.0
        self.phoneDropFolder = d.string(forKey: "settings_phone_drop_folder") ?? "/sdcard/Download/AndroidBridge"

        self.clipboardPrivacyShield = bool("settings_clipboard_privacy_shield", default: true)
        self.clipboardSyncImages = bool("settings_clipboard_sync_images", default: true)
        self.clipboardAutoClearSeconds = d.integer(forKey: "settings_clipboard_auto_clear_seconds")

        self.notifShowPreview = bool("settings_notif_show_preview", default: true)
        self.notifShowQuickActions = bool("settings_notif_quick_actions", default: true)
        self.notifBannerSound = bool("settings_notif_banner_sound", default: true)
        let savedMuted = d.stringArray(forKey: "settings_notif_muted_apps") ?? []
        self.mutedNotificationApps = Set(savedMuted)
        self.mutedAppDisplayNames = (d.dictionary(forKey: "settings_notif_muted_app_names") as? [String: String]) ?? [:]
        self.phoneFilesHotKeyEnabled = bool("settings_hotkey_phone_files", default: true)

        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        self.isBootstrapping = false

        // Sync initial drag settings to controller
        DragBridgeController.shared.isEnabled = self.dragOutEnabled
        DragBridgeController.shared.deadZonePx = self.dragDeadZonePx
        refreshPermissions()

        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
            }
        }
    }

    static func notificationAppKey(packageName: String, appName: String) -> String {
        let pkg = packageName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !pkg.isEmpty { return pkg }
        return appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func isAppMuted(packageName: String, appName: String) -> Bool {
        let pkgKey = packageName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !pkgKey.isEmpty, mutedNotificationApps.contains(pkgKey) { return true }
        let appKey = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !appKey.isEmpty, mutedNotificationApps.contains(appKey) { return true }
        return false
    }

    func muteNotificationApp(packageName: String, appName: String) {
        let key = Self.notificationAppKey(packageName: packageName, appName: appName)
        guard !key.isEmpty else { return }
        let display = appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? key : appName.trimmingCharacters(in: .whitespacesAndNewlines)
        mutedNotificationApps.insert(key)
        mutedAppDisplayNames[key] = display
        persistMutedApps()
        statusBanner = "Silenced notifications from \(display)"
    }

    func unmuteNotificationApp(key: String) {
        let display = mutedAppDisplayNames[key] ?? key
        mutedNotificationApps.remove(key)
        mutedAppDisplayNames.removeValue(forKey: key)
        persistMutedApps()
        statusBanner = "Unmuted notifications from \(display)"
    }

    func unmuteAllNotificationApps() {
        mutedNotificationApps.removeAll()
        mutedAppDisplayNames.removeAll()
        persistMutedApps()
        statusBanner = "Unmuted all apps"
    }

    var sortedMutedNotificationApps: [(key: String, name: String)] {
        mutedNotificationApps
            .map { key in (key: key, name: mutedAppDisplayNames[key] ?? key) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func persistMutedApps() {
        UserDefaults.standard.set(Array(mutedNotificationApps).sorted(), forKey: "settings_notif_muted_apps")
        UserDefaults.standard.set(mutedAppDisplayNames, forKey: "settings_notif_muted_app_names")
    }

    func resetCastDefaults() {
        castBitrateMbps = 8
        castMaxFps = 60
        mirrorMaxDimension = 0
        mirrorAudioForwarding = true
        castStayAwake = true
        mirrorTurnScreenOff = false
        dexResolution = "1920x1080"
        dexDpi = 160
        dexTurnScreenOff = true
        castDefaultHidInput = false
        wirelessStreamProfile = "auto"
        statusBanner = "Reset Mirror & DeX settings to Auto defaults"
    }

    private func markCastSettingsDirtyIfActive() {
        guard !isBootstrapping else { return }
        if ScreenMirrorWindow.shared.isCastActive {
            castSettingsDirty = true
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            launchAtLogin = (service.status == .enabled)
            statusBanner = launchAtLogin ? "Launch at login enabled" : "Launch at login disabled"
        } catch {
            launchAtLogin = (service.status == .enabled)
            statusBanner = "Login Item update requires approval in System Settings"
        }
    }

    func updatePhoneOverlayStatus(_ granted: Bool, armedDisplays: [Int] = []) {
        phoneOverlayGranted = granted
        phoneOverlayDisplayIds = armedDisplays
    }

    /// Strictly non-prompting permission preflights (zero macOS TCC dialogs).
    func refreshPermissions() {
        accessibilityGranted = AXIsProcessTrusted()
        screenCaptureGranted = CGPreflightScreenCaptureAccess()
        awdlGuardConfigured = AwdlGuard.isConfigured
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    /// Explicit user-triggered Accessibility grant button action.
    func openAccessibilitySettings() {
        let promptOpts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(promptOpts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Explicit user-triggered Screen Recording grant button action.
    func openScreenCaptureSettings() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openNotificationsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
            NSWorkspace.shared.open(url)
        }
    }

    func openLoginItemsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func clearCaches() {
        AppDelegate.cleanupPrivateCaches()
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        if let thumbs = caches?.appendingPathComponent("AndroidBridgeThumbs", isDirectory: true) {
            try? FileManager.default.removeItem(at: thumbs)
        }
        statusBanner = "Cleared drag staging, Quick Look, and thumbnail caches"
    }

    private func applyFeature(key: String, androidName: String, enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key)
        guard !isBootstrapping else { return }
        sendFeatureToAndroid(name: androidName, enabled: enabled)
    }

    private func sendFeatureToAndroid(name: String, enabled: Bool) {
        ConnectionManager.shared.send(
            type: .setFeature,
            fields: ["feature": name, "enabled": enabled]
        )
        TransferEngine.shared.setFeature(name: name, enabled: enabled)
    }
}

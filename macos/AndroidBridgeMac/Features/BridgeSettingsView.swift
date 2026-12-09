import AppKit
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case features = "Features"
    case mirrorDex = "Mirror & DeX"
    case dragDrop = "Drag & Drop"
    case clipboard = "Clipboard"
    case notifications = "Notifications"
    case security = "Security & Pairing"
    case shortcuts = "Shortcuts"
    case advanced = "Advanced"
    case about = "About"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .features: return "switch.2"
        case .mirrorDex: return "iphone.and.arrow.forward"
        case .dragDrop: return "hand.draw"
        case .clipboard: return "doc.on.clipboard"
        case .notifications: return "bell.badge"
        case .security: return "lock.shield"
        case .shortcuts: return "command"
        case .advanced: return "wrench.and.screwdriver"
        case .about: return "info.circle"
        }
    }

    var badgeColor: Color {
        switch self {
        case .general: return .gray
        case .features: return ABDesignTokens.Colors.brandTeal
        case .mirrorDex: return ABDesignTokens.Colors.indigo
        case .dragDrop: return ABDesignTokens.Colors.cobalt
        case .clipboard: return ABDesignTokens.Colors.cyanTeal
        case .notifications: return ABDesignTokens.Colors.plum
        case .security: return ABDesignTokens.Colors.emerald
        case .shortcuts: return Color(red: 0.35, green: 0.35, blue: 0.40)
        case .advanced: return ABDesignTokens.Colors.amber
        case .about: return ABDesignTokens.Colors.brandTeal
        }
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private let navState = SettingsNavigationState()

    private override init() { super.init() }

    func show(tab: SettingsTab? = nil) {
        if let tab {
            navState.selectedTab = tab
        }
        BridgeSettingsStore.shared.refreshPermissions()

        if let existing = window {
            AppVisibilityCoordinator.shared.presentWindow(existing)
            return
        }

        let rootView = BridgeSettingsView(nav: navState)
        let controller = LiquidGlassAppKit.makeGlassWindowController(rootView: rootView)
        let win = NSWindow(contentViewController: controller)
        win.title = "AndroidBridge Settings"
        win.titlebarAppearsTransparent = true
        win.delegate = self
        LiquidGlassAppKit.configureGlassWindowAppearance(win)
        AppVisibilityCoordinator.shared.configureStandardWindow(
            win,
            autosaveName: "ABSettingsWindow",
            minSize: NSSize(width: 680, height: 500),
            initialSize: NSSize(width: 760, height: 580)
        )

        self.window = win
        AppVisibilityCoordinator.shared.presentWindow(win)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        BridgeSettingsStore.shared.refreshPermissions()
    }
}

@MainActor
final class SettingsNavigationState: ObservableObject {
    @Published var selectedTab: SettingsTab = .general
    @Published var pairingCode: String = ""
}

@MainActor
struct BridgeSettingsView: View {
    @ObservedObject var nav: SettingsNavigationState
    @ObservedObject private var settings = BridgeSettingsStore.shared
    @ObservedObject private var battery = BatteryStore.shared
    @ObservedObject private var connection = ConnectionManager.shared

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $nav.selectedTab) { tab in
                HStack(spacing: 9) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(tab.badgeColor)
                            .frame(width: 22, height: 22)
                        Image(systemName: tab.symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Text(tab.rawValue)
                        .font(.system(size: 13, weight: .medium))
                }
                .padding(.vertical, 2)
                .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 185, ideal: 200, max: 230)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(nav.selectedTab.rawValue)
                            .font(.title2.weight(.semibold))

                        tabContent(nav.selectedTab)
                    }
                    .padding(22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .abLiquidGlassWindow()

                if !settings.statusBanner.isEmpty {
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(settings.statusBanner)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(minWidth: 680, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
    }

    @ViewBuilder
    private func tabContent(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general: generalTab
        case .features: featuresTab
        case .mirrorDex: mirrorDexTab
        case .dragDrop: dragDropTab
        case .clipboard: clipboardTab
        case .notifications: notificationsTab
        case .security: securityTab
        case .shortcuts: shortcutsTab
        case .advanced: advancedTab
        case .about: aboutTab
        }
    }

    // MARK: 1. General
    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Startup & Menu Bar") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Launch AndroidBridge at login", isOn: Binding(
                        get: { settings.launchAtLogin },
                        set: { settings.setLaunchAtLogin($0) }
                    ))
                    Toggle("Show phone battery in menu bar", isOn: $battery.showInMenuBar)
                    Text("Displays live phone battery percentage (and charging bolt) beside the menu bar dot whenever your phone is connected. Automatically hides when disconnected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Connection") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Auto-connect over USB / Wireless ADB", isOn: $settings.autoConnectAdb)
                    HStack {
                        Text("Phone Battery:")
                            .foregroundStyle(.secondary)
                        Text(battery.statusDescription)
                            .fontWeight(.medium)
                        Spacer()
                        Button("Reconnect Now") {
                            connection.reconnect()
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 2. Features
    private var featuresTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Changes take effect immediately on both your Mac and Android phone without restarting.")
                .font(.caption)
                .foregroundStyle(.secondary)

            GroupBox("Active Bridge Services") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("SMS & Messaging", isOn: $settings.smsEnabled)
                    Toggle("Calls & Dialer", isOn: $settings.callsEnabled)
                    Toggle("Phone Notifications", isOn: $settings.notificationsEnabled)
                    Toggle("Universal Clipboard", isOn: $settings.clipboardEnabled)
                    Toggle("Phone Files & Transfers", isOn: $settings.filesEnabled)
                    Toggle("Screen Mirror & DeX", isOn: $settings.screenMirrorEnabled)
                    Toggle("Phone as Webcam", isOn: $settings.webcamEnabled)
                    Toggle("Drag & Drop out of Mirror / DeX", isOn: $settings.dragOutEnabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Call Audio Handoff") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("During calls, send Mac audio to:", selection: $settings.callAudioFallback) {
                        Text("Built-in Speakers (Auto duck earbuds)").tag("builtin")
                        Text("Keep Current Output").tag("keep")
                    }
                    Text("When your phone takes an active SIM call, Mac audio ducks out cleanly so multipoint earbuds don't strand Mac playback, then restores when the call ends.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 3. Mirror & DeX
    private var mirrorDexTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            if ScreenMirrorWindow.shared.isCastActive && settings.castSettingsDirty {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cast settings updated")
                            .font(.callout.weight(.semibold))
                        Text("Restart the active Mirror / DeX stream to apply the new flags.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Apply & Restart Active Stream") {
                        ScreenMirrorWindow.shared.restartActiveCastWithCurrentSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
                )
            }

            GroupBox("Stream Quality & Input") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Default mode", selection: $settings.defaultCastMode) {
                        Text("Mirror Cast").tag("mirror")
                        Text("Samsung DeX Desktop").tag("dex")
                    }
                    .pickerStyle(.segmented)

                    Picker("Video bit rate", selection: $settings.castBitrateMbps) {
                        Text("2 Mbps (Busy hotspot)").tag(2)
                        Text("4 Mbps (Hotspot smooth)").tag(4)
                        Text("6 Mbps (5 GHz balanced)").tag(6)
                        Text("8 Mbps (Default)").tag(8)
                        Text("12 Mbps (High)").tag(12)
                        Text("16 Mbps (Sharpest)").tag(16)
                    }
                    Text("Higher bit rates look sharper over USB or 5 GHz Wi-Fi; lower values reduce thermal load and TCP queue buildup on mobile hotspots.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("Max frame rate", selection: $settings.castMaxFps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }

                    Picker("Mirror max resolution", selection: $settings.mirrorMaxDimension) {
                        Text("Native (Full)").tag(0)
                        Text("1920 px").tag(1920)
                        Text("1600 px").tag(1600)
                        Text("1280 px").tag(1280)
                        Text("960 px (Low bandwidth)").tag(960)
                    }

                    Picker("Wireless stream profile", selection: $settings.wirelessStreamProfile) {
                        Text("Auto (Recommended — Adapts to USB / 5 GHz / Hotspot)").tag("auto")
                        Text("Hotspot / 2.4 GHz Resilient (≤4 Mbps, ≤1600 px, 0 ms video / 50 ms audio)").tag("hotspot")
                        Text("5 GHz Wi-Fi Balanced (≤6 Mbps, ≤1920 px, 0 ms video / 35 ms audio)").tag("balanced")
                        Text("Zero-Buffer Native (0 ms — Full user settings)").tag("low")
                    }
                    Text("Auto picks USB (0 ms) on cable, Zero-Buffer Native on clean 5 GHz LAN, ≤4 Mbps + ≤1600 px (0/35/15 ms) on 5 GHz Hotspot, and ≤4 Mbps + ≤1280 px (0/50/15 ms) on 2.4 GHz / Dual-Radio. Your chosen FPS and DeX resolution/DPI are always preserved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Auto-suppress macOS awdl0 during wireless cast", isOn: $settings.suppressAwdlDuringWirelessCast)
                    HStack(spacing: 6) {
                        Image(systemName: settings.awdlGuardConfigured ? "checkmark.circle.fill" : "info.circle")
                            .foregroundStyle(settings.awdlGuardConfigured ? .green : .secondary)
                        Text(settings.awdlGuardConfigured
                             ? "AWDL anti-stall guard installed — pauses AirDrop/Handoff radio hops only while casting."
                             : "One-time setup: run ./tools/setup_awdl_guard.sh in Terminal to enable passwordless awdl0 suppression.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle("Forward phone audio to Mac", isOn: $settings.mirrorAudioForwarding)
                    Toggle("Keep phone awake while casting", isOn: $settings.castStayAwake)
                    Toggle("Turn phone screen off during Mirror Cast (Experimental on Android 17)", isOn: $settings.mirrorTurnScreenOff)
                    Toggle("Use hardware UHID mouse & keyboard by default", isOn: $settings.castDefaultHidInput)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Samsung DeX Display") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("DeX resolution", selection: $settings.dexResolution) {
                        Text("1920×1080 (Full HD)").tag("1920x1080")
                        Text("2560×1440 (QHD)").tag("2560x1440")
                        Text("2560×1600 (MacBook 16:10)").tag("2560x1600")
                    }

                    Picker("DeX display density (DPI)", selection: $settings.dexDpi) {
                        Text("160 dpi (More space)").tag(160)
                        Text("200 dpi (Balanced)").tag(200)
                        Text("240 dpi (Larger UI)").tag(240)
                    }

                    Toggle("Turn phone screen off in DeX mode", isOn: $settings.dexTurnScreenOff)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Keyboard & Mouse Shortcuts (scrcpy)") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack { Text("Toggle Fullscreen"); Spacer(); Text("⌥ F").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary) }
                    HStack { Text("Android Home / Back / Recents"); Spacer(); Text("⌥ H  ·  ⌥ B  ·  ⌥ S").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary) }
                    HStack { Text("Turn Phone Screen Off / On"); Spacer(); Text("⌥ O  ·  ⌥ ⇧ O").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary) }
                    HStack { Text("DeX Right-Click"); Spacer(); Text("Native context menu (0 ms local cursor)").font(.caption).foregroundStyle(.secondary) }
                }
                .font(.caption)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Text(ScreenMirrorWindow.shared.lastDiagnosticsSummary.isEmpty ? "Single-daemon ADB · VideoToolbox HW decode · Auto transport selection" : ScreenMirrorWindow.shared.lastDiagnosticsSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset to Auto Defaults") {
                    settings.resetCastDefaults()
                    if ScreenMirrorWindow.shared.isCastActive {
                        ScreenMirrorWindow.shared.restartActiveCastWithCurrentSettings()
                    }
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: 4. Drag & Drop
    private var dragDropTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Phone → Mac Drag-Out") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Enable drag-out from Mirror & DeX", isOn: $settings.dragOutEnabled)

                    HStack {
                        Text("Long-press touch-slop dead zone:")
                        Slider(value: $settings.dragDeadZonePx, in: 6...24, step: 1)
                        Text("\(Int(settings.dragDeadZonePx)) px")
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 48, alignment: .trailing)
                    }
                    Text("Prevents tiny mouse jitter during a long-press from cancelling Samsung My Files / Gallery drag lift.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Permissions & Destination") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: settings.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(settings.accessibilityGranted ? .green : .orange)
                        Text(settings.accessibilityGranted ? "macOS Accessibility granted (required for drag dead-zone tap)" : "macOS Accessibility not granted — drag-out dead-zone tap is limited")
                            .font(.callout)
                        Spacer()
                        if !settings.accessibilityGranted {
                            Button("Open Accessibility Settings") {
                                settings.openAccessibilitySettings()
                            }
                        }
                    }

                    HStack {
                        Image(systemName: settings.phoneOverlayGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(settings.phoneOverlayGranted ? .green : .orange)
                        Text(settings.phoneOverlayGranted ? "Phone 'Display over other apps' granted" : "Phone 'Display over other apps' permission is OFF — grant it on your phone for drag-out")
                            .font(.callout)
                        Spacer()
                    }

                    HStack {
                        Text("Mac → Phone drop folder:")
                        TextField("/sdcard/Download/AndroidBridge", text: $settings.phoneDropFolder)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 5. Clipboard
    private var clipboardTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Clipboard Sync") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Enable two-way clipboard sync", isOn: $settings.clipboardEnabled)
                    Toggle("Sync copied images", isOn: $settings.clipboardSyncImages)
                    Toggle("Password-manager privacy shield", isOn: $settings.clipboardPrivacyShield)
                    Text("Skips concealed and transient pasteboard items from 1Password, Bitwarden, Keychain, and other password managers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("Auto-clear synced phone clipboard", selection: $settings.clipboardAutoClearSeconds) {
                        Text("Off").tag(0)
                        Text("After 30 seconds").tag(30)
                        Text("After 60 seconds").tag(60)
                        Text("After 2 minutes").tag(120)
                    }
                    Text("Clears items received from your phone automatically if nothing newer has been copied on your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 6. Notifications
    private var notificationsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Notification Mirroring") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Mirror Android notifications on Mac", isOn: $settings.notificationsEnabled)
                    Toggle("Show message preview in macOS banners", isOn: $settings.notifShowPreview)
                    Toggle("Show quick reply & action buttons", isOn: $settings.notifShowQuickActions)
                    Toggle("Play sound for mirrored banners", isOn: $settings.notifBannerSound)
                    HStack {
                        Spacer()
                        Button("Open macOS Notification Settings") {
                            settings.openNotificationsSettings()
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Silenced Apps") {
                VStack(alignment: .leading, spacing: 8) {
                    let muted = settings.sortedMutedNotificationApps
                    if muted.isEmpty {
                        Text("No silenced apps. Click the bell-slash button on any card in the Notifications window to stop that app from pushing notifications to your Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(muted, id: \.key) { item in
                            HStack {
                                Image(systemName: "bell.slash.fill")
                                    .foregroundStyle(.secondary)
                                Text(item.name)
                                    .font(.callout)
                                Spacer()
                                Button("Unmute") {
                                    settings.unmuteNotificationApp(key: item.key)
                                    NotificationHandler.shared.requestSyncNow()
                                }
                                .controlSize(.small)
                            }
                        }
                        if muted.count > 1 {
                            Divider()
                            HStack {
                                Spacer()
                                Button("Unmute All") {
                                    settings.unmuteAllNotificationApps()
                                    NotificationHandler.shared.requestSyncNow()
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 7. Security & Pairing
    private var securityTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Paired Device") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Device:")
                            .foregroundStyle(.secondary)
                        Text(connection.isPaired ? connection.phoneName : "Not paired")
                            .fontWeight(.semibold)
                        Spacer()
                        if connection.isPaired {
                            Button("Unpair Device", role: .destructive) {
                                connection.unpair()
                            }
                        }
                    }

                    if !connection.isPaired {
                        HStack {
                            TextField("6-digit pairing code", text: $nav.pairingCode)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                            Button("Pair") {
                                let code = nav.pairingCode.filter(\.isNumber)
                                if code.count == 6 {
                                    connection.pair(code: code)
                                    nav.pairingCode = ""
                                }
                            }
                            .disabled(nav.pairingCode.filter(\.isNumber).count != 6)
                        }
                    }

                    HStack {
                        Button {
                            QRPairingWindowController.shared.show()
                        } label: {
                            Label("Pair via QR Code…", systemImage: "qrcode")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Spacer()
                    }

                    Text("Transport: TLS 1.3 pinned certificate over local Wi-Fi (:8765 & :7789) + HMAC-SHA256 authenticated Protocol v2 over localabstract ADB socket. Zero cloud servers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 8. Shortcuts
    private var shortcutsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Keyboard Shortcuts") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Global Phone Files shortcut (⌘⇧P)", isOn: $settings.phoneFilesHotKeyEnabled)
                    Text("Uses Carbon RegisterEventHotKey (zero global keyDown logging).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Divider()
                    HStack {
                        Text("Open Settings")
                        Spacer()
                        Text("⌘ ,")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Cancel active drag-out")
                        Spacer()
                        Text("Esc")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 9. Advanced
    private var advancedTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("System Permissions") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Accessibility (Drag dead-zone & window tracking)")
                        Spacer()
                        Text(settings.accessibilityGranted ? "Granted" : "Not Granted")
                            .foregroundStyle(settings.accessibilityGranted ? .green : .orange)
                        Button(settings.accessibilityGranted ? "Open" : "Grant…") { settings.openAccessibilitySettings() }
                    }
                    HStack {
                        Text("Screen Recording (Window title & capture)")
                        Spacer()
                        Text(settings.screenCaptureGranted ? "Granted" : "Not Granted")
                            .foregroundStyle(settings.screenCaptureGranted ? .green : .orange)
                        Button(settings.screenCaptureGranted ? "Open" : "Grant…") { settings.openScreenCaptureSettings() }
                    }
                    HStack {
                        Text("Phone Notification Listener Access")
                        Spacer()
                        Text(NotificationHandler.shared.phoneAccessGranted ? "Granted" : "Missing on Phone")
                            .foregroundStyle(NotificationHandler.shared.phoneAccessGranted ? .green : .orange)
                        Button("Sync Now") { NotificationHandler.shared.requestSyncNow() }
                        if !NotificationHandler.shared.phoneAccessGranted {
                            Button("Open Phone Settings") { NotificationHandler.shared.openPhoneNotificationSettings() }
                        }
                    }
                    HStack {
                        Text("Login Item (Start at login)")
                        Spacer()
                        Text(settings.launchAtLogin ? "Enabled" : "Disabled")
                            .foregroundStyle(.secondary)
                        Button("Open") { settings.openLoginItemsSettings() }
                    }
                    HStack {
                        Spacer()
                        Button("Refresh Status") { settings.refreshPermissions() }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Storage & Maintenance") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Temporary drag staging, Quick Look previews, and thumbnail cache")
                            .font(.callout)
                        Spacer()
                        Button("Clear Caches") {
                            settings.clearCaches()
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 10. About
    private var aboutTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [ABDesignTokens.Colors.brandTeal, ABDesignTokens.Colors.brandTealDeep],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 48, height: 48)
                        Image(systemName: "iphone.and.arrow.forward")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AndroidBridge for macOS")
                            .font(.headline)
                        Text("Local-first companion suite for Galaxy & Android devices")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Encrypted peer-to-peer bridge for Screen Mirror & DeX, Phone Files, drag-and-drop, universal clipboard, calls, SMS threads, notifications, and live battery telemetry.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Divider()
                HStack {
                    Text("Protocol")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("v2 (TLS 1.3 + HMAC-SHA256 localabstract)")
                        .font(.system(.caption, design: .monospaced))
                }
                .font(.caption)
                HStack {
                    Text("Architecture")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Swift 6 Strict Concurrency · Zero Cloud")
                        .font(.system(.caption, design: .monospaced))
                }
                .font(.caption)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .abSurfaceCard(cornerRadius: 14)
        }
    }
}

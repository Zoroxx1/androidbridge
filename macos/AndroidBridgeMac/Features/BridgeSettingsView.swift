import AppKit
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case appearance = "Appearance & Layout"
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
        case .appearance: return "paintbrush.fill"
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
        case .appearance: return ABDesignTokens.Colors.plum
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
            ABWindowRegistry.shared.add(existing)
            ABAppearance.shared.apply(to: existing)
            AppVisibilityCoordinator.shared.presentWindow(existing)
            return
        }

        let rootView = BridgeSettingsView(nav: navState)
        let controller = LiquidGlassAppKit.makeGlassWindowController(rootView: rootView)
        let win = NSWindow(contentViewController: controller)
        win.title = "AndroidBridge Settings"
        win.titlebarAppearsTransparent = true
        win.delegate = self
        AppVisibilityCoordinator.shared.configureStandardWindow(
            win,
            autosaveName: "ABSettingsWindow",
            minSize: NSSize(width: 680, height: 500),
            initialSize: NSSize(width: 760, height: 580)
        )
        ABWindowRegistry.shared.add(win)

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
    @ObservedObject private var appearance = ABAppearance.shared

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $nav.selectedTab) { tab in
                HStack(spacing: 9) {
                    Image(systemName: tab.symbol)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(nav.selectedTab == tab ? appearance.effectiveAccentColor : .secondary)
                        .frame(width: 18, alignment: .center)
                    Text(tab.rawValue)
                        .font(.system(size: 13, weight: nav.selectedTab == tab ? .semibold : .medium))
                }
                .padding(.vertical, 3)
                .tag(tab)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(Color.clear)
            .navigationSplitViewColumnWidth(min: 185, ideal: 205, max: 235)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(nav.selectedTab.rawValue)
                            .font(.title2.weight(.semibold))

                        tabContent(nav.selectedTab)
                    }
                    .padding(.top, 22)
                    .padding(.bottom, 24)
                    .padding(.leading, 22)
                    .padding(.trailing, 26)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollContentBackground(.hidden)
                .background(Color.clear)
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
                    .abSurfaceCard(cornerRadius: 10)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                }
            }
        }
        .tint(appearance.effectiveAccentColor)
        .frame(minWidth: 680, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
    }

    @ViewBuilder
    private func tabContent(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general: generalTab
        case .appearance: appearanceTab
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

    // MARK: 1b. Appearance & Layout
    private var appearanceTab: some View {
        AppearanceAndLayoutTabView(appearance: appearance)
    }
}

private enum BentoPreviewSection: String {
    case primary
    case quad
    case dock
}

@MainActor
private final class AppearancePreviewDragState: ObservableObject {
    @Published var targetedSection: BentoPreviewSection?
    @Published var targetedTile: BentoTile?
    @Published var targetedHiddenTray = false
    @Published var editingTile: BentoTile?
}

@MainActor
private struct AppearanceAndLayoutTabView: View {
    @ObservedObject var appearance: ABAppearance
    @StateObject private var dragState = AppearancePreviewDragState()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            appearanceSection
            layoutSection
            footerSection
        }
    }

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Appearance")
                .font(.headline)

            HStack(spacing: 10) {
                Text("Mode")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .leading)
                ABPillSegmentControl(
                    options: AppearanceMode.allCases,
                    selection: $appearance.mode,
                    accent: appearance.effectiveAccentColor,
                    transparency: appearance.effectiveTransparency
                ) { $0.rawValue }
                Spacer(minLength: 16)
            }

            HStack(spacing: 10) {
                Text("Accent")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .leading)
                ColorPicker(
                    "Accent colour",
                    selection: Binding(
                        get: { appearance.effectiveAccentColor },
                        set: { newColor in
                            appearance.customAccent = CodableColor(newColor)
                        }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
                Text(appearance.customAccent != nil ? "Custom colour" : "System accent")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if appearance.customAccent != nil {
                    Button("Use System") {
                        appearance.customAccent = nil
                        appearance.accentPreset = .system
                    }
                    .controlSize(.small)
                }
                Spacer(minLength: 16)
            }

            HStack(spacing: 10) {
                Text("Glass style")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .leading)
                ABPillSegmentControl(
                    options: GlassIntensity.allCases,
                    selection: $appearance.glassIntensity,
                    accent: appearance.effectiveAccentColor,
                    transparency: appearance.effectiveTransparency
                ) { $0.rawValue }
                Spacer(minLength: 16)
            }

            Text(glassStyleCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 16)

            Divider()
                .opacity(0.35)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text("Transparency")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 90, alignment: .leading)
                    Slider(value: $appearance.transparency, in: 0.20...0.95, step: 0.01)
                        .disabled(appearance.effectiveGlassIntensity == .solid)
                    Text("\(Int((appearance.transparency * 100).rounded()))%")
                        .font(.system(.callout, design: .monospaced).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                    if abs(appearance.transparency - 0.60) > 0.01 {
                        Button("Default") {
                            appearance.transparency = 0.60
                        }
                        .controlSize(.small)
                    }
                }
                Text("Controls wallpaper see-through (20–95%). Message text and file grids keep a 16% minimum fill for legibility.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
                .opacity(0.35)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("Blur")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 90, alignment: .leading)
                    Slider(
                        value: $appearance.blur,
                        in: 0.0...1.0,
                        step: appearance.blurMode == .system ? 0.01 : 0.01
                    )
                    .disabled(
                        appearance.effectiveGlassIntensity == .solid
                            || (appearance.blurMode == .continuous && !appearance.hasScreenRecordingPermission)
                    )
                    Text("\(Int((appearance.blur * 100).rounded()))%")
                        .font(.system(.callout, design: .monospaced).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }

                HStack(spacing: 12) {
                    Spacer().frame(width: 90)
                    ForEach(BlurMode.allCases) { modeOption in
                        let selected = appearance.blurMode == modeOption
                        Button {
                            appearance.blurMode = modeOption
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(selected ? appearance.effectiveAccentColor : .secondary)
                                Text(modeOption.shortLabel)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }

                if appearance.blurMode == .continuous && !appearance.hasScreenRecordingPermission {
                    HStack(spacing: 8) {
                        Spacer().frame(width: 90)
                        Image(systemName: "lock.shield")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("Screen Recording permission required for continuous blur — using 4-step System blur.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Grant Screen Recording") {
                            appearance.requestScreenRecordingAccess()
                        }
                        .controlSize(.small)
                    }
                } else {
                    HStack(spacing: 6) {
                        Spacer().frame(width: 90)
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(
                            appearance.blurMode == .system
                                ? "System blur maps across 4 discrete OS steps with zero extra permission."
                                : "Approximate backdrop blur (Screen Recording · refreshes on move, resize, Space switch & 1 Hz while key)."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .abSurfaceCard(cornerRadius: ABRadius.card)
    }

    private var glassStyleCaption: String {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            return "macOS Reduce Transparency or Increase Contrast is enabled, so windows automatically use Solid mode."
        }
        switch appearance.glassIntensity {
        case .solid:
            return "Solid uses a higher-contrast backing for maximum legibility over busy wallpapers."
        case .liquid:
            return "Liquid matches macOS Control Center clarity with balanced luminous surfaces (recommended)."
        case .water:
            return "Water lowers surface fills for an ultra-transparent floating glass pane."
        }
    }

    private var layoutSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Menu Bar Popover Layout")
                    .font(.headline)
                Spacer()
                if appearance.layout.hasCustomColors {
                    Button("Reset all colours") {
                        appearance.resetAllTileColors()
                    }
                    .controlSize(.small)
                }
                Button("Reset to Default") {
                    dragState.editingTile = nil
                    appearance.resetLayout()
                }
                .controlSize(.small)
                .disabled(appearance.layout == .default)
            }

            Toggle("Show device & battery hero card", isOn: $appearance.layout.hero)
            Toggle("Show wireless ADB quick row", isOn: $appearance.layout.adbRow)

            Text("Drag tiles inside the live 372 pt preview to reorder slots, or right-click any tile for Colour & Opacity.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                livePopoverPreview
                Spacer()
            }
            .padding(.vertical, 4)

            if let tile = dragState.editingTile {
                tileStyleEditor(for: tile)
            }

            hiddenTilesTray
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .abSurfaceCard(cornerRadius: ABRadius.card)
    }

    private var livePopoverPreview: some View {
        let utilityActions = appearance.layout.footer.filter { $0 == .settings || $0 == .pairQR || $0 == .reconnect }
        let destructiveActions = appearance.layout.footer.filter { $0 == .unpair || $0 == .quit }

        return VStack(spacing: ABSpace.s) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: ABSpace.s) {
                    if appearance.layout.hero {
                        HStack(spacing: ABSpace.xs) {
                            Circle()
                                .fill(ABDesignTokens.Colors.emerald)
                                .frame(width: 8, height: 8)
                            Text("Galaxy S24 · Connected")
                                .font(.system(size: 11, weight: .semibold))
                            Spacer()
                            Text("85%")
                                .font(.system(size: 11, weight: .bold).monospacedDigit())
                                .foregroundStyle(ABDesignTokens.Colors.emerald)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .abSurfaceCard(cornerRadius: ABRadius.card)
                    }

                    previewDropGroup(
                        title: "Featured Row (up to 2)",
                        section: .primary,
                        tiles: appearance.layout.primary,
                        columns: 2,
                        tileHeight: 50
                    )

                    previewDropGroup(
                        title: "Main Grid (up to 4)",
                        section: .quad,
                        tiles: appearance.layout.quad,
                        columns: 2,
                        tileHeight: 46
                    )

                    previewDropGroup(
                        title: "Utility Dock (up to 3)",
                        section: .dock,
                        tiles: appearance.layout.dock,
                        columns: 3,
                        tileHeight: 34
                    )

                    if appearance.layout.adbRow {
                        HStack(spacing: 6) {
                            Image(systemName: "wifi")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(ABDesignTokens.Colors.cyanTeal)
                            Text("Wireless ADB Row")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .abSurfaceCard(cornerRadius: ABRadius.control)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .frame(maxHeight: .infinity)

            if !appearance.layout.footer.isEmpty {
                HStack(spacing: 6) {
                    ForEach(utilityActions) { action in
                        Image(systemName: action.symbol)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .abSurfaceCard(cornerRadius: 6)
                    }
                    Spacer()
                    ForEach(destructiveActions) { action in
                        Group {
                            if appearance.layout.footerIconsOnly {
                                Image(systemName: action.symbol)
                                    .font(.system(size: 10.5, weight: .semibold))
                            } else {
                                Text(action.title)
                                    .font(.system(size: 10, weight: .semibold))
                                    .lineLimit(1)
                            }
                        }
                        .foregroundStyle(action == .quit ? .red : .orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .abSurfaceCard(cornerRadius: 6)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(ABSpace.s)
        .frame(width: 372, height: 430)
        .background(
            RoundedRectangle(cornerRadius: ABRadius.window, style: .continuous)
                .fill(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier))
        )
        .clipShape(RoundedRectangle(cornerRadius: ABRadius.window, style: .continuous))
        .rimHighlight(ABRadius.window, topOpacity: 0.24)
    }

    private func previewDropGroup(
        title: String,
        section: BentoPreviewSection,
        tiles: [BentoTile],
        columns: Int,
        tileHeight: CGFloat
    ) -> some View {
        let gridColumns = Array(repeating: GridItem(.flexible(), spacing: ABSpace.xs), count: columns)
        let isTargeted = dragState.targetedSection == section

        return VStack(alignment: .leading, spacing: 5) {
            if tiles.isEmpty {
                Text("Drop a tile here (\(title))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .abSurfaceCard(cornerRadius: ABRadius.control)
            } else {
                LazyVGrid(columns: gridColumns, spacing: ABSpace.xs) {
                    ForEach(tiles) { tile in
                        previewTileCard(tile: tile, section: section, height: tileHeight)
                    }
                }
            }
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: ABRadius.card, style: .continuous)
                .strokeBorder(
                    isTargeted ? appearance.effectiveAccentColor : Color.clear,
                    style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                )
        )
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let source = BentoTile(rawValue: raw) else { return false }
            return moveTile(source, toSection: section, targetTile: nil)
        } isTargeted: { targeted in
            dragState.targetedSection = targeted ? section : (dragState.targetedSection == section ? nil : dragState.targetedSection)
        }
    }

    private func previewTileCard(tile: BentoTile, section: BentoPreviewSection, height: CGFloat) -> some View {
        let radius = section == .dock ? ABRadius.control : ABRadius.card
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let customStyle = appearance.layout.style(for: tile)
        let customColor = customStyle.color?.swiftUIColor
        let contrast = customStyle.resolvedContrast(colorScheme: colorScheme)
        let hue = customColor ?? tile.accent
        let mult = appearance.surfaceOpacityMultiplier
        let isHovered = dragState.targetedTile == tile
        let isEditing = dragState.editingTile == tile

        return HStack(spacing: 5) {
            Image(systemName: tile.symbol)
                .font(.system(size: section == .dock ? 11 : 13, weight: .semibold))
                .foregroundStyle(contrast?.foreground ?? hue)
            Text(tile.title)
                .font(.system(size: section == .dock ? 10.5 : 11.5, weight: .semibold))
                .foregroundStyle(contrast?.foreground ?? .primary)
                .lineLimit(1)
            Spacer(minLength: 2)
            Button {
                dragState.editingTile = (dragState.editingTile == tile) ? nil : tile
            } label: {
                Image(systemName: customColor != nil ? "paintpalette.fill" : "paintpalette")
                    .font(.system(size: 10))
                    .foregroundStyle(contrast?.secondaryForeground ?? .secondary)
            }
            .buttonStyle(.plain)
            .help("Colour & opacity for \(tile.title)")
            Button {
                hideTile(tile)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(contrast?.secondaryForeground ?? .secondary)
            }
            .buttonStyle(.plain)
            .help("Hide \(tile.title)")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            Group {
                if contrast?.needsScrim == true {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.black.opacity(0.25))
                }
            }
        )
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(
            ZStack {
                if let customColor {
                    shape.fill(customColor.opacity(customStyle.clampedOpacity))
                } else {
                    shape.fill(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * mult))
                    shape.fill(
                        LinearGradient(
                            colors: [hue.opacity(0.28 * mult), hue.opacity(0.14 * mult)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
                if isHovered || isEditing {
                    shape.strokeBorder(appearance.effectiveAccentColor, lineWidth: 1.5)
                }
            }
        )
        .rimHighlight(radius)
        .contextMenu {
            Button("Colour…") {
                dragState.editingTile = tile
            }
            Button("Opacity") {
                dragState.editingTile = tile
            }
            Divider()
            Button("Reset to Auto") {
                appearance.layout.setStyle(nil, for: tile)
            }
            .disabled(customStyle.color == nil)
        }
        .draggable(tile.rawValue)
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let source = BentoTile(rawValue: raw) else { return false }
            return moveTile(source, toSection: section, targetTile: tile)
        } isTargeted: { targeted in
            dragState.targetedTile = targeted ? tile : (dragState.targetedTile == tile ? nil : dragState.targetedTile)
        }
    }

    private func tileStyleEditor(for tile: BentoTile) -> some View {
        let current = appearance.layout.style(for: tile)
        let activeColor = current.color?.swiftUIColor ?? tile.accent

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: tile.symbol)
                    .foregroundStyle(tile.accent)
                Text("\(tile.title) Style")
                    .font(.callout.weight(.semibold))
                Spacer()
                if current.color != nil {
                    Button("Reset to Auto") {
                        appearance.layout.setStyle(nil, for: tile)
                    }
                    .controlSize(.small)
                }
                Button("Done") {
                    dragState.editingTile = nil
                }
                .controlSize(.small)
            }

            HStack(spacing: 12) {
                ColorPicker(
                    "Tile colour",
                    selection: Binding(
                        get: { activeColor },
                        set: { newColor in
                            var updated = appearance.layout.style(for: tile)
                            updated.color = CodableColor(newColor)
                            appearance.layout.setStyle(updated, for: tile)
                        }
                    ),
                    supportsOpacity: false
                )

                Divider()
                    .frame(height: 18)

                Text("Opacity")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { current.clampedOpacity },
                        set: { newOpacity in
                            var updated = appearance.layout.style(for: tile)
                            if updated.color == nil {
                                updated.color = CodableColor(tile.accent)
                            }
                            updated.opacity = min(max(newOpacity, 0.10), 0.85)
                            appearance.layout.setStyle(updated, for: tile)
                        }
                    ),
                    in: 0.10...0.85,
                    step: 0.01
                )
                Text("\(Int((current.clampedOpacity * 100).rounded()))%")
                    .font(.system(.caption, design: .monospaced).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .padding(12)
        .abSurfaceCard(cornerRadius: ABRadius.control)
    }

    private var hiddenTilesTray: some View {
        let hidden = appearance.layout.hiddenTiles
        return VStack(alignment: .leading, spacing: 6) {
            Text("Hidden Tiles (drag into preview or click + to restore)")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            if hidden.isEmpty {
                Text("Drop a tile here to hide it from the popover.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], spacing: 6) {
                    ForEach(hidden) { tile in
                        HStack(spacing: 5) {
                            Image(systemName: tile.symbol)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(tile.accent)
                            Text(tile.title)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Button {
                                restoreTile(tile)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Show \(tile.title)")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .abSurfaceCard(cornerRadius: 8)
                        .draggable(tile.rawValue)
                    }
                }
                .padding(6)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
                .fill(Color.white.opacity(ABSurface.base(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier))
                .overlay(
                    RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
                        .strokeBorder(
                            dragState.targetedHiddenTray ? appearance.effectiveAccentColor : Color.white.opacity(ABSurface.separator),
                            style: dragState.targetedHiddenTray ? StrokeStyle(lineWidth: 1.5, dash: [4, 3]) : StrokeStyle(lineWidth: 0.75)
                        )
                )
        )
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let source = BentoTile(rawValue: raw) else { return false }
            hideTile(source)
            return true
        } isTargeted: { targeted in
            dragState.targetedHiddenTray = targeted
        }
    }

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Footer Actions")
                .font(.headline)

            Toggle("Icons only for Unpair & Quit", isOn: $appearance.layout.footerIconsOnly)

            let ordered = orderedFooterActions()
            VStack(spacing: 6) {
                ForEach(ordered) { action in
                    let isVisible = appearance.layout.footer.contains(action)
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(
                            get: { isVisible },
                            set: { toggleFooterAction(action, enabled: $0) }
                        )) {
                            HStack(spacing: 7) {
                                Image(systemName: action.symbol)
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(width: 16)
                                    .foregroundStyle(action == .quit ? .red : (action == .unpair ? .orange : .secondary))
                                Text(action.title)
                                    .font(.callout)
                            }
                        }
                        Spacer()
                        if isVisible, let idx = appearance.layout.footer.firstIndex(of: action) {
                            HStack(spacing: 4) {
                                Button {
                                    moveFooterAction(at: idx, delta: -1)
                                } label: {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .buttonStyle(.borderless)
                                .disabled(idx == 0)

                                Button {
                                    moveFooterAction(at: idx, delta: 1)
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .buttonStyle(.borderless)
                                .disabled(idx == appearance.layout.footer.count - 1)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .abSurfaceCard(cornerRadius: 8)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .abSurfaceCard(cornerRadius: ABRadius.card)
    }

    // MARK: Layout Mutation Helpers
    private func capacity(for section: BentoPreviewSection) -> Int {
        switch section {
        case .primary: return 2
        case .quad: return 4
        case .dock: return 3
        }
    }

    private func tiles(in section: BentoPreviewSection, layout: BentoLayout) -> [BentoTile] {
        switch section {
        case .primary: return layout.primary
        case .quad: return layout.quad
        case .dock: return layout.dock
        }
    }

    private func setTiles(_ tiles: [BentoTile], in section: BentoPreviewSection, layout: inout BentoLayout) {
        switch section {
        case .primary: layout.primary = tiles
        case .quad: layout.quad = tiles
        case .dock: layout.dock = tiles
        }
    }

    private func section(containing tile: BentoTile, layout: BentoLayout) -> (BentoPreviewSection, Int)? {
        if let idx = layout.primary.firstIndex(of: tile) { return (.primary, idx) }
        if let idx = layout.quad.firstIndex(of: tile) { return (.quad, idx) }
        if let idx = layout.dock.firstIndex(of: tile) { return (.dock, idx) }
        return nil
    }

    @discardableResult
    private func moveTile(_ source: BentoTile, toSection targetSection: BentoPreviewSection, targetTile: BentoTile?) -> Bool {
        if source == targetTile { return false }
        var next = appearance.layout
        let origin = section(containing: source, layout: next)
        let originalTargetIdx = targetTile.flatMap { tiles(in: targetSection, layout: next).firstIndex(of: $0) }

        if let origin {
            var originList = tiles(in: origin.0, layout: next)
            originList.remove(at: origin.1)
            setTiles(originList, in: origin.0, layout: &next)
        }

        var destList = tiles(in: targetSection, layout: next)
        let cap = capacity(for: targetSection)

        if let originalTargetIdx {
            if origin?.0 == targetSection {
                let insertIdx = min(originalTargetIdx, destList.count)
                destList.insert(source, at: insertIdx)
                setTiles(destList, in: targetSection, layout: &next)
            } else if destList.count >= cap {
                let replaceIdx = min(originalTargetIdx, destList.count - 1)
                let displaced = destList[replaceIdx]
                destList[replaceIdx] = source
                setTiles(destList, in: targetSection, layout: &next)
                if let origin {
                    var originList = tiles(in: origin.0, layout: next)
                    originList.insert(displaced, at: min(origin.1, originList.count))
                    setTiles(originList, in: origin.0, layout: &next)
                }
            } else {
                destList.insert(source, at: min(originalTargetIdx, destList.count))
                setTiles(destList, in: targetSection, layout: &next)
            }
        } else {
            if destList.count < cap {
                destList.append(source)
                setTiles(destList, in: targetSection, layout: &next)
            } else if let displaced = destList.last {
                destList[destList.count - 1] = source
                setTiles(destList, in: targetSection, layout: &next)
                if let origin {
                    var originList = tiles(in: origin.0, layout: next)
                    originList.insert(displaced, at: min(origin.1, originList.count))
                    setTiles(originList, in: origin.0, layout: &next)
                }
            }
        }

        if source == .wirelessAdb && next.adbRow {
            next.adbRow = false
        }
        appearance.layout = next
        return true
    }

    private func hideTile(_ tile: BentoTile) {
        var next = appearance.layout
        next.primary.removeAll { $0 == tile }
        next.quad.removeAll { $0 == tile }
        next.dock.removeAll { $0 == tile }
        if tile == .wirelessAdb {
            next.adbRow = false
        }
        appearance.layout = next
    }

    private func restoreTile(_ tile: BentoTile) {
        if tile == .wirelessAdb {
            appearance.layout.adbRow = true
            return
        }
        var next = appearance.layout
        if next.dock.count < 3 {
            next.dock.append(tile)
        } else if next.quad.count < 4 {
            next.quad.append(tile)
        } else if next.primary.count < 2 {
            next.primary.append(tile)
        } else {
            next.dock[next.dock.count - 1] = tile
        }
        appearance.layout = next
    }

    private func orderedFooterActions() -> [FooterAction] {
        let visible = appearance.layout.footer
        let hidden = FooterAction.allCases.filter { !visible.contains($0) }
        return visible + hidden
    }

    private func toggleFooterAction(_ action: FooterAction, enabled: Bool) {
        var next = appearance.layout.footer
        if enabled {
            if !next.contains(action) { next.append(action) }
        } else {
            next.removeAll { $0 == action }
        }
        appearance.layout.footer = next
    }

    private func moveFooterAction(at index: Int, delta: Int) {
        var next = appearance.layout.footer
        let target = index + delta
        guard next.indices.contains(index), next.indices.contains(target) else { return }
        next.swapAt(index, target)
        appearance.layout.footer = next
    }
}

private struct ABPillSegmentControl<Option: Identifiable & Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let accent: Color
    let transparency: Double
    let title: (Option) -> String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options) { option in
                let isSelected = selection == option
                Button {
                    selection = option
                } label: {
                    Text(title(option))
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(
                            Group {
                                if isSelected {
                                    Capsule()
                                        .fill(accent.opacity(0.24))
                                        .overlay(
                                            Capsule()
                                                .strokeBorder(accent.opacity(0.55), lineWidth: 0.75)
                                        )
                                }
                            }
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .fixedSize()
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(Color.white.opacity(ABSurface.base(transparency)))
        )
        .rimHighlight(ABRadius.pill)
    }
}

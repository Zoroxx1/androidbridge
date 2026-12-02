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
            AppVisibilityCoordinator.shared.present(
                existing,
                autosaveName: "AndroidBridgeSettingsWindow",
                minSize: NSSize(width: 680, height: 460)
            )
            return
        }

        let rootView = BridgeSettingsView(nav: navState)
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "AndroidBridge Settings"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.collectionBehavior = [.fullScreenPrimary]
        win.titlebarAppearsTransparent = true
        win.setContentSize(NSSize(width: 780, height: 540))
        win.minSize = NSSize(width: 680, height: 460)
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self

        self.window = win
        AppVisibilityCoordinator.shared.present(
            win,
            autosaveName: "AndroidBridgeSettingsWindow",
            minSize: NSSize(width: 680, height: 460)
        )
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
                Label(tab.rawValue, systemImage: tab.symbol)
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
                    .abLiquidGlass(cornerRadius: 10)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(minWidth: 680, minHeight: 460)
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
        }
    }

    // MARK: 3. Mirror & DeX
    private var mirrorDexTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Cast Defaults") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Default mode", selection: $settings.defaultCastMode) {
                        Text("Mirror Cast").tag("mirror")
                        Text("Samsung DeX Desktop").tag("dex")
                    }
                    .pickerStyle(.segmented)

                    Picker("Video bit rate", selection: $settings.castBitrateMbps) {
                        Text("4 Mbps (Low bandwidth)").tag(4)
                        Text("8 Mbps (Balanced)").tag(8)
                        Text("12 Mbps (High)").tag(12)
                        Text("16 Mbps (Sharpest)").tag(16)
                    }

                    Picker("Max frame rate", selection: $settings.castMaxFps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }

                    Toggle("Keep phone awake while casting", isOn: $settings.castStayAwake)
                    Toggle("Turn phone screen off in DeX mode", isOn: $settings.dexTurnScreenOff)
                    Toggle("Use hardware UHID mouse & keyboard by default", isOn: $settings.castDefaultHidInput)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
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
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.green)
                        Text("Password-manager privacy shield is always active (ConcealedType on macOS, EXTRA_IS_SENSITIVE on Android).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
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
                    Toggle("Show quick reply & action buttons", isOn: $settings.notifShowQuickActions)
                    Toggle("Mute mirrored alerts during macOS Focus", isOn: $settings.notifMuteDuringFocus)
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

                    Text("Transport: TLS 1.3 pinned certificate over local Wi-Fi + HMAC-SHA256 authenticated Protocol v2 over localabstract ADB socket. Zero cloud servers.")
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
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Text("AndroidBridge for macOS")
                        .font(.headline)
                    Text("Local-first encrypted Android ↔ Mac bridge for Mirror/DeX, Phone Files, drag-and-drop, clipboard, calls, SMS, notifications, and live battery telemetry.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Divider()
                    HStack {
                        Text("Protocol:")
                            .foregroundStyle(.secondary)
                        Text("v2 (TLS 1.3 + HMAC-SHA256 localabstract)")
                    }
                    .font(.caption)
                    HStack {
                        Text("Architecture:")
                            .foregroundStyle(.secondary)
                        Text("Swift 6 Strict Concurrency · Zero Cloud")
                    }
                    .font(.caption)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

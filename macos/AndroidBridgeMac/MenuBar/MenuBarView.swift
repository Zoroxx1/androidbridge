import AppKit
import SwiftUI



@MainActor
private final class MenuBarUIState: ObservableObject {
    @Published var pairingCode = ""
    @Published var borderOpacity: Double = 1.0
}

@MainActor
struct MenuBarView: View {
    @EnvironmentObject private var menuBar: MenuBarManager
    @ObservedObject private var connection = ConnectionManager.shared
    @ObservedObject private var callState = CallState.shared
    @ObservedObject private var handoff = HandoffState.shared
    @ObservedObject private var battery = BatteryStore.shared
    @ObservedObject private var notifStore = NotificationHandler.shared
    @ObservedObject private var mirror = ScreenMirrorWindow.shared

    @StateObject private var ui = MenuBarUIState()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if callState.isCallVisible {
                callBar
            }

            headerSection

            if mirror.isCasting {
                activeCastBanner
            }

            if !connection.isPaired {
                pairingField
            }

            quickActionsGrid

            wirelessAdbBar

            if !handoff.lastURL.isEmpty {
                handoffBar
            }

            Divider()

            bottomRow

            liveStatsLine
        }
        .padding(14)
        .frame(width: 332)
        .abLiquidGlassWindow()
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    callState.isRinging ? Color.green.opacity(ui.borderOpacity) : Color.clear,
                    lineWidth: callState.isRinging ? 3 : 0
                )
        )
        .onAppear {
            ui.pairingCode = ""
            if callState.isRinging {
                startPulse()
            }
        }
        .onChange(of: callState.isRinging) { _, ringing in
            if ringing {
                startPulse()
            } else {
                ui.borderOpacity = 1.0
            }
        }
    }

    private func startPulse() {
        ui.borderOpacity = 1.0
        withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
            ui.borderOpacity = 0.3
        }
    }

    // ------------------------------------------------------------ INCOMING CALL BAR

    private var callBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let photo = callState.callerPhoto {
                    Image(nsImage: photo)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 48)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.green)
                        .frame(width: 48, height: 48)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(callState.callerName.isEmpty ? "Call" : callState.callerName)
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                    Text(callStatusSubtitle)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(callState.phase == .dialing ? Color.secondary.opacity(0.75) : .secondary)
                    if callState.isMicUnavailableForSim {
                        Text("Mic unavailable during SIM call")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            HStack(spacing: 8) {
                if callState.phase == .ringing {
                    Button {
                        CallHandler.perform(action: "accept")
                    } label: {
                        Text("✆ Answer")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(red: 0.18, green: 0.49, blue: 0.20))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        CallHandler.perform(action: "decline")
                    } label: {
                        Text("✕ Decline")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(red: 0.78, green: 0.16, blue: 0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        CallHandler.toggleMute()
                    } label: {
                        Text(callState.isMuted ? "Unmute" : "Mute")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(callState.isMuted ? Color.orange : Color.gray.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        CallHandler.hangUp()
                    } label: {
                        Text("✕ End Call")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(red: 0.78, green: 0.16, blue: 0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.green.opacity(0.28), lineWidth: 0.75)
        )
    }

    private var callStatusSubtitle: String {
        switch callState.phase {
        case .ringing: return callState.callerNumber.isEmpty ? "Incoming call…" : "Incoming · \(callState.callerNumber)"
        case .dialing: return callState.callerNumber.isEmpty ? "Calling… 00:00" : "Calling… 00:00 · \(callState.callerNumber)"
        case .active: return "On Call · \(callState.formattedDuration)"
        case .held: return "On Hold · \(callState.formattedDuration)"
        case .idle: return ""
        }
    }

    // ------------------------------------------------------------ TOP SECTION

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 7) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(ABDesignTokens.Colors.brandTeal.opacity(0.16))
                            .frame(width: 28, height: 28)
                        Image(systemName: connection.isPaired ? "smartphone" : "link.badge.plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ABDesignTokens.Colors.brandTeal)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(connection.isPaired ? connection.phoneName : "AndroidBridge")
                            .font(.system(size: 15.5, weight: .semibold))
                            .lineLimit(1)
                        Text(connectionDetailLine)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if let pctText = battery.compactText {
                    HStack(spacing: 3) {
                        Image(systemName: battery.sfSymbolName)
                            .font(.system(size: 10, weight: .semibold))
                        Text(pctText)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(battery.isLow ? .red : (battery.isCharging ? .green : .secondary))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .abLiquidGlass(cornerRadius: 10, isCapsule: true)
                }

                ABStatusPill(
                    label: isConnected ? "Connected" : "Searching",
                    isActive: isConnected,
                    activeColor: ABDesignTokens.Colors.brandTeal
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .abSurfaceCard(cornerRadius: 12)
    }

    private var connectionDetailLine: String {
        if !connection.lastActivityText.isEmpty, let date = connection.lastActivityDate {
            let mins = Int(Date().timeIntervalSince(date) / 60)
            let timeStr = mins < 1 ? "just now" : "\(mins)m ago"
            return "\(connection.lastActivityText) · \(timeStr)"
        }
        return isConnected ? "Connected on local network" : "Looking for paired device..."
    }

    // ------------------------------------------------------------ ACTIVE CAST BANNER

    private var activeCastBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: mirror.activeDexMode ? "desktopcomputer" : "iphone")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.0, green: 0.537, blue: 0.482))
                VStack(alignment: .leading, spacing: 2) {
                    Text(mirror.activeDexMode ? "Samsung DeX Active" : "Screen Mirror Active")
                        .font(.system(size: 12, weight: .semibold))
                    if !mirror.activeTransportLabel.isEmpty {
                        CastTierChipView(rawLabel: mirror.activeTransportLabel)
                            .fixedSize()
                    }
                }
                Spacer()
                Button(mirror.activeDexMode ? "Stop DeX" : "Stop Mirror") {
                    mirror.stopCast()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            if mirror.dualRadioWarning {
                Label("Phone Wi-Fi + Hotspot both on — resilient 150 ms buffer active", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 6) {
                Button {
                    menuBar.closePopover()
                    mirror.triggerSendFromPhone()
                } label: {
                    Label("Send from Phone", systemImage: "square.and.arrow.up")
                        .font(.system(size: 10, weight: .semibold))
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    mirror.toggleControlBar()
                } label: {
                    Label(mirror.isControlBarVisible ? "Hide Bar" : "Show Bar", systemImage: "menubar.dock.rectangle")
                        .font(.system(size: 10, weight: .medium))
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        )
    }

    // ------------------------------------------------------------ PAIRING

    private var pairingField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Enter the 6-digit code from your phone")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack {
                TextField("000000", text: $ui.pairingCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .onSubmit(pair)

                Button("Pair", action: pair)
                    .controlSize(.small)
                    .disabled(ui.pairingCode.filter(\.isNumber).count != 6)
            }

            Button {
                menuBar.closePopover()
                QRPairingWindowController.shared.show()
            } label: {
                Label("Pair via QR Code…", systemImage: "qrcode")
                    .font(.system(size: 11, weight: .semibold))
            }
            .controlSize(.small)

            if let err = connection.lastError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.red)
            }
        }
    }

    // ------------------------------------------------------------ ACTION BUTTONS (80x44)

    private var quickActionsGrid: some View {
        LiquidGlassContainer(spacing: 8) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    actionButton(
                        title: "Mirror",
                        symbol: "iphone",
                        color: Color(red: 0.0, green: 0.537, blue: 0.482) // #00897B
                    ) {
                        menuBar.closePopover()
                        ScreenMirrorWindow.shared.requestStartAndShow()
                    }

                    actionButton(
                        title: "Messages",
                        symbol: "message.fill",
                        color: Color(red: 0.082, green: 0.396, blue: 0.753) // #1565C0
                    ) {
                        menuBar.openMessages()
                    }

                    actionButton(
                        title: "Send File",
                        symbol: "folder.fill",
                        color: Color(red: 0.902, green: 0.318, blue: 0.0) // #E65100
                    ) {
                        menuBar.closePopover()
                        FileTransfer.shared.pickAndSend()
                    }
                }

                HStack(spacing: 8) {
                    actionButton(
                        title: notifStore.entries.isEmpty ? "Notifications" : "Alerts (\(notifStore.entries.count))",
                        symbol: notifStore.entries.isEmpty ? "bell.fill" : "bell.badge.fill",
                        color: Color(red: 0.416, green: 0.106, blue: 0.604) // #6A1B9A
                    ) {
                        menuBar.closePopover()
                        NotificationsPanel.shared.show()
                    }

                    actionButton(
                        title: "Calls",
                        symbol: "phone.fill",
                        color: Color(red: 0.180, green: 0.490, blue: 0.196) // #2E7D32
                    ) {
                        menuBar.closePopover()
                        DialerPanel.shared.show()
                    }

                    actionButton(
                        title: "Webcam",
                        symbol: "camera.fill",
                        color: Color(red: 0.157, green: 0.208, blue: 0.576) // #283593
                    ) {
                        menuBar.closePopover()
                        WebcamControlPanel.shared.show()
                    }
                }

                HStack(spacing: 8) {
                    actionButton(
                        title: "DeX Cast",
                        symbol: "desktopcomputer",
                        color: Color(red: 0.16, green: 0.28, blue: 0.44)
                    ) {
                        menuBar.closePopover()
                        ScreenMirrorWindow.shared.requestStartAndShow(dexMode: true)
                    }

                    actionButton(
                        title: "Phone Files",
                        symbol: "folder.badge.person.crop",
                        color: Color(red: 0.0, green: 0.44, blue: 0.54)
                    ) {
                        menuBar.closePopover()
                        PhoneFilesWindow.shared.show()
                    }

                    actionButton(
                        title: "Send Tab",
                        symbol: "safari.fill",
                        color: Color(red: 0.09, green: 0.46, blue: 0.42)
                    ) {
                        menuBar.closePopover()
                        HandoffHandler.shared.sendActiveBrowserURLNow()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func actionButton(
        title: String,
        symbol: String,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            } icon: {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
            }
            .labelStyle(VerticalIconLabelStyle())
            .foregroundStyle(.white)
            .frame(minWidth: 90, maxWidth: .infinity)
            .frame(height: 50)
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .abLiquidGlass(cornerRadius: 11, tint: color.opacity(0.78), interactive: true)
            .abHoverLift(scale: 1.02)
        }
        .buttonStyle(.plain)
    }

    // ------------------------------------------------------------ WIRELESS ADB (1-CLICK)

    private var wirelessAdbBar: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                mirror.enableWirelessAdb()
            } label: {
                HStack(spacing: 8) {
                    if mirror.isEnablingWirelessAdb {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.85)
                    } else {
                        Image(systemName: "wifi")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Text(mirror.isEnablingWirelessAdb ? "Connecting Wireless ADB…" : "Connect Wireless ADB")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    Text("USB → Wi-Fi")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.white.opacity(0.16)))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .abLiquidGlass(cornerRadius: 8, tint: Color(red: 0.0, green: 0.48, blue: 0.52).opacity(0.78), interactive: true)
            }
            .buttonStyle(.plain)
            .disabled(mirror.isEnablingWirelessAdb)
            .help("Plug phone in via USB and click to enable wireless ADB (tcpip 5555) and auto-connect")

            if !mirror.wirelessAdbStatus.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: mirror.isEnablingWirelessAdb
                          ? "antenna.radiowaves.left.and.right"
                          : (mirror.wirelessAdbStatusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                        .font(.system(size: 10, weight: .semibold))
                    Text(mirror.wirelessAdbStatus)
                        .font(.system(size: 10, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(
                    mirror.isEnablingWirelessAdb
                        ? Color.secondary
                        : (mirror.wirelessAdbStatusIsError ? Color.orange : Color.green)
                )
                .padding(.horizontal, 4)
            }
        }
    }

    // ------------------------------------------------------------ HANDOFF BAR

    private var handoffBar: some View {
        let domain = URL(string: handoff.lastURL)?.host ?? handoff.lastTitle
        return HStack(spacing: 8) {
            Image(systemName: "iphone.and.arrow.forward")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ABDesignTokens.Colors.brandTeal)
            VStack(alignment: .leading, spacing: 1) {
                Text("From Phone")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(domain.isEmpty ? handoff.lastURL : domain)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            Button("Open") {
                if let url = URL(string: handoff.lastURL) {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .abSurfaceCard(cornerRadius: 10)
    }

    // ------------------------------------------------------------ BOTTOM ROW & LIVE STATS

    private var bottomRow: some View {
        LiquidGlassContainer(spacing: 6) {
            HStack(spacing: 6) {
                footerPillButton("Settings", symbol: "gearshape", tint: nil) {
                    menuBar.closePopover()
                    SettingsWindowController.shared.show()
                }

                footerPillButton("Pair QR", symbol: "qrcode", tint: nil) {
                    menuBar.closePopover()
                    QRPairingWindowController.shared.show()
                }

                footerPillButton("Reconnect", symbol: "arrow.clockwise", tint: ABDesignTokens.Colors.brandTeal) {
                    connection.reconnect()
                }

                footerPillButton("Unpair", symbol: nil, tint: .orange, textColor: .orange) {
                    connection.unpair()
                    ui.pairingCode = ""
                }

                footerPillButton("Quit", symbol: nil, tint: .red, textColor: .red) {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func footerPillButton(
        _ title: String,
        symbol: String?,
        tint: Color?,
        textColor: Color = .primary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 9.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(textColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .abLiquidGlass(cornerRadius: 8, tint: tint?.opacity(0.22), interactive: true)
            .abHoverLift(scale: 1.02)
        }
        .buttonStyle(.plain)
    }

    private var liveStatsLine: some View {
        let upKB = String(format: "%.1f", Double(connection.uploadBytesPerSec) / 1024.0)
        let downKB = String(format: "%.1f", Double(connection.downloadBytesPerSec) / 1024.0)
        return Text("↑ \(upKB) KB/s  ·  ↓ \(downKB) KB/s")
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    // ------------------------------------------------------------- helpers

    private var isConnected: Bool {
        if case .connected = connection.state { return true }
        return false
    }

    private func pair() {
        let code = ui.pairingCode.filter(\.isNumber)
        guard code.count == 6 else { return }
        connection.pair(code: code)
        ui.pairingCode = ""
    }
}

/// Stacks the SF Symbol icon above the label text (titleAndIcon vertical layout).
private struct VerticalIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}

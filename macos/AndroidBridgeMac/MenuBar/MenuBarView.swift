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

            heroDeviceCard

            if mirror.isCasting {
                activeCastBanner
            }

            if !connection.isPaired {
                pairingField
            }

            primaryDisplayHeroRow

            continuityModulesRow

            workspaceDockRow

            wirelessAdbBar

            if !handoff.lastURL.isEmpty {
                handoffBar
            }

            Divider()
                .opacity(0.45)

            bottomRow

            liveStatsLine
        }
        .padding(16)
        .frame(width: 372)
        .abLiquidGlassWindow()
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                ABAvatarView(
                    name: callState.callerName.isEmpty ? callState.callerNumber : callState.callerName,
                    photo: callState.callerPhoto,
                    size: 42
                )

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
                        Label("Answer", systemImage: "phone.fill")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(ABDesignTokens.Colors.emerald)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        CallHandler.perform(action: "decline")
                    } label: {
                        Label("Decline", systemImage: "phone.down.fill")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(ABDesignTokens.Colors.coral)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        CallHandler.toggleMute()
                    } label: {
                        Label(callState.isMuted ? "Unmute" : "Mute", systemImage: callState.isMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(callState.isMuted ? Color.orange : Color.gray.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        CallHandler.hangUp()
                    } label: {
                        Label("End Call", systemImage: "phone.down.fill")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(ABDesignTokens.Colors.coral)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(11)
        .abSurfaceCard(cornerRadius: 14, tint: .green, borderTint: Color.green.opacity(0.35))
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

    // ------------------------------------------------------------ HERO DEVICE CARD

    private var heroDeviceCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                (isConnected ? ABDesignTokens.Colors.brandTeal : Color.gray).opacity(0.35),
                                (isConnected ? ABDesignTokens.Colors.brandTeal : Color.gray).opacity(0.08),
                            ],
                            center: .center,
                            startRadius: 2,
                            endRadius: 24
                        )
                    )
                    .frame(width: 42, height: 42)
                Image(systemName: connection.isPaired ? "iphone.gen3" : "link.badge.plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(isConnected ? ABDesignTokens.Colors.brandTeal : .secondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(connection.isPaired ? connection.phoneName : "AndroidBridge")
                        .font(.system(size: 15.5, weight: .bold))
                        .lineLimit(1)

                    ABStatusPill(
                        label: isConnected ? "Connected" : "Searching",
                        isActive: isConnected,
                        activeColor: ABDesignTokens.Colors.brandTeal
                    )
                }

                Text(connectionDetailLine)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let level = battery.level {
                batteryRingGauge(level: level, isCharging: battery.isCharging, isLow: battery.isLow)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .abSurfaceCard(
            cornerRadius: 16,
            tint: isConnected ? ABDesignTokens.Colors.brandTeal.opacity(0.45) : nil
        )
    }

    private func batteryRingGauge(level: Int, isCharging: Bool, isLow: Bool) -> some View {
        let fraction = max(0.0, min(1.0, Double(level) / 100.0))
        let ringColor: Color = isLow ? .red : (isCharging ? ABDesignTokens.Colors.emerald : ABDesignTokens.Colors.brandTeal)

        return ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.10), lineWidth: 3)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(ringColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                if isCharging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(ringColor)
                }
                Text("\(level)%")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .monospacedDigit()
            }
        }
        .frame(width: 36, height: 36)
        .help("Phone Battery: \(battery.statusDescription)")
    }

    private var connectionDetailLine: String {
        if !connection.lastActivityText.isEmpty, let date = connection.lastActivityDate {
            let mins = Int(Date().timeIntervalSince(date) / 60)
            let timeStr = mins < 1 ? "just now" : "\(mins)m ago"
            return "\(connection.lastActivityText) · \(timeStr)"
        }
        return isConnected ? "Encrypted Wi-Fi bridge ready" : "Looking for paired device on Wi-Fi…"
    }

    // ------------------------------------------------------------ ACTIVE CAST BANNER

    private var activeCastBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(ABDesignTokens.Colors.brandTeal.opacity(0.22))
                        .frame(width: 28, height: 28)
                    Image(systemName: mirror.activeDexMode ? "desktopcomputer" : "iphone.gen3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ABDesignTokens.Colors.brandTeal)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(mirror.activeDexMode ? "Samsung DeX Streaming" : "Screen Mirror Streaming")
                        .font(.system(size: 12.5, weight: .semibold))
                    if !mirror.activeTransportLabel.isEmpty {
                        CastTierChipView(rawLabel: mirror.activeTransportLabel)
                            .fixedSize()
                    }
                }
                Spacer()
                Button(mirror.activeDexMode ? "Stop DeX" : "Stop") {
                    mirror.stopCast()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            if mirror.dualRadioWarning {
                Label("Phone Wi-Fi + Hotspot both on — resilient buffer active", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 6) {
                Button {
                    menuBar.closePopover()
                    mirror.triggerSendFromPhone()
                } label: {
                    Label("Send from Phone", systemImage: "square.and.arrow.up")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    mirror.toggleControlBar()
                } label: {
                    Label(mirror.isControlBarVisible ? "Hide Bar" : "Show Bar", systemImage: "menubar.dock.rectangle")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
            }
        }
        .padding(11)
        .abSurfaceCard(cornerRadius: 14, tint: ABDesignTokens.Colors.brandTeal)
    }

    // ------------------------------------------------------------ PAIRING

    private var pairingField: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Pair Phone (6-digit code)")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)

            HStack {
                TextField("000000", text: $ui.pairingCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .onSubmit(pair)

                Button("Pair", action: pair)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(ABDesignTokens.Colors.brandTeal)
                    .disabled(ui.pairingCode.filter(\.isNumber).count != 6)
            }

            HStack {
                Button {
                    menuBar.closePopover()
                    QRPairingWindowController.shared.show()
                } label: {
                    Label("Pair via QR Code…", systemImage: "qrcode")
                        .font(.system(size: 11, weight: .semibold))
                }
                .controlSize(.small)
                Spacer()
            }

            if let err = connection.lastError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.red)
            }
        }
        .padding(11)
        .abSurfaceCard(cornerRadius: 14, tint: ABDesignTokens.Colors.cobalt)
    }

    // ------------------------------------------------------------ 2-UP FEATURED DISPLAY HERO CARDS

    private var primaryDisplayHeroRow: some View {
        LiquidGlassContainer(spacing: 10) {
            HStack(spacing: 10) {
                featuredDisplayTile(
                    title: "Screen Mirror",
                    subtitle: "Live Display",
                    symbol: "iphone.gen3",
                    accent: ABDesignTokens.Colors.brandTeal
                ) {
                    menuBar.closePopover()
                    ScreenMirrorWindow.shared.requestStartAndShow()
                }

                featuredDisplayTile(
                    title: "Samsung DeX",
                    subtitle: "Desktop Mode",
                    symbol: "desktopcomputer",
                    accent: ABDesignTokens.Colors.indigo
                ) {
                    menuBar.closePopover()
                    ScreenMirrorWindow.shared.requestStartAndShow(dexMode: true)
                }
            }
        }
    }

    private func featuredDisplayTile(
        title: String,
        subtitle: String,
        symbol: String,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.18))
                        .frame(width: 34, height: 34)
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .abLiquidGlass(cornerRadius: 14, tint: accent.opacity(0.76), interactive: true)
            .abHoverLift(scale: 1.02)
        }
        .buttonStyle(.plain)
    }

    // ------------------------------------------------------------ 4-UP CONTINUITY MODULES (Apple Control Center Style)

    private var continuityModulesRow: some View {
        LiquidGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                continuityTile(
                    title: "Messages",
                    symbol: "message.fill",
                    badgeColor: ABDesignTokens.Colors.cobalt,
                    badgeCount: nil
                ) {
                    menuBar.openMessages()
                }

                continuityTile(
                    title: "Alerts",
                    symbol: notifStore.entries.isEmpty ? "bell.fill" : "bell.badge.fill",
                    badgeColor: ABDesignTokens.Colors.plum,
                    badgeCount: notifStore.entries.isEmpty ? nil : notifStore.entries.count
                ) {
                    menuBar.closePopover()
                    NotificationsPanel.shared.show()
                }

                continuityTile(
                    title: "Calls",
                    symbol: "phone.fill",
                    badgeColor: ABDesignTokens.Colors.emerald,
                    badgeCount: nil
                ) {
                    menuBar.closePopover()
                    DialerPanel.shared.show()
                }

                continuityTile(
                    title: "Webcam",
                    symbol: "video.fill",
                    badgeColor: ABDesignTokens.Colors.amber,
                    isLiveDot: WebcamReceiver.shared.isStreaming
                ) {
                    menuBar.closePopover()
                    WebcamControlPanel.shared.show()
                }
            }
        }
    }

    private func continuityTile(
        title: String,
        symbol: String,
        badgeColor: Color,
        badgeCount: Int? = nil,
        isLiveDot: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(badgeColor.opacity(0.92))
                            .frame(width: 28, height: 28)
                        Image(systemName: symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Text(title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 62)

                if let badgeCount, badgeCount > 0 {
                    Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(ABDesignTokens.Colors.coral))
                        .padding(5)
                } else if isLiveDot {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .padding(7)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .abLiquidGlass(cornerRadius: 13, tint: badgeColor.opacity(0.14), interactive: true)
            .abHoverLift(scale: 1.03)
        }
        .buttonStyle(.plain)
    }

    // ------------------------------------------------------------ 3-UP WORKSPACE & TRANSFER DOCK

    private var workspaceDockRow: some View {
        LiquidGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                dockToolTile(title: "Phone Files", symbol: "folder.fill", accent: ABDesignTokens.Colors.cyanTeal) {
                    menuBar.closePopover()
                    PhoneFilesWindow.shared.show()
                }

                dockToolTile(title: "Send File", symbol: "arrow.up.doc.fill", accent: ABDesignTokens.Colors.amber) {
                    menuBar.closePopover()
                    FileTransfer.shared.pickAndSend()
                }

                dockToolTile(title: "Send Tab", symbol: "safari.fill", accent: ABDesignTokens.Colors.brandTeal) {
                    menuBar.closePopover()
                    HandoffHandler.shared.sendActiveBrowserURLNow()
                }
            }
        }
    }

    private func dockToolTile(
        title: String,
        symbol: String,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .abLiquidGlass(cornerRadius: 10, tint: accent.opacity(0.10), interactive: true)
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
                            .foregroundStyle(ABDesignTokens.Colors.cyanTeal)
                    }
                    Text(mirror.isEnablingWirelessAdb ? "Connecting Wireless ADB…" : "Connect Wireless ADB")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    Text("USB → Wi-Fi")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ABDesignTokens.Colors.cyanTeal)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(ABDesignTokens.Colors.cyanTeal.opacity(0.16)))
                }
                .padding(.horizontal, 11)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .abLiquidGlass(cornerRadius: 10, tint: ABDesignTokens.Colors.cyanTeal.opacity(0.16), interactive: true)
                .abHoverLift(scale: 1.01)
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
            HStack(spacing: 4) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 9.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(textColor)
            .padding(.horizontal, 7)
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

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
    @ObservedObject private var appearance = ABAppearance.shared
    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var ui = MenuBarUIState()
    @State private var pulseWorkItem: DispatchWorkItem?

    var body: some View {
        LiquidGlassContainer(spacing: ABSpace.s) {
            VStack(alignment: .leading, spacing: ABSpace.s) {
                if callState.isCallVisible {
                    callBar
                }

                if appearance.layout.hero {
                    heroDeviceCard
                }

                if mirror.isCasting {
                    activeCastBanner
                }

                if !connection.isPaired {
                    pairingField
                }

                if !appearance.layout.primary.isEmpty {
                    primaryDisplayHeroRow
                }

                if !appearance.layout.quad.isEmpty {
                    continuityModulesRow
                }

                if !appearance.layout.dock.isEmpty {
                    workspaceDockRow
                }

                if appearance.layout.adbRow {
                    wirelessAdbBar
                }

                if !handoff.lastURL.isEmpty {
                    handoffBar
                }

                Rectangle()
                    .fill(Color.white.opacity(ABSurface.separator))
                    .frame(height: 1)

                bottomRow

                liveStatsLine
            }
        }
        .padding(ABSpace.m)
        .frame(width: 372)
        .abLiquidGlassWindow()
        .focusEffectDisabled()
        .overlay(
            RoundedRectangle(cornerRadius: ABRadius.card, style: .continuous)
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
                stopPulse()
            }
        }
        .onDisappear {
            stopPulse()
        }
    }

    private func startPulse() {
        stopPulse()
        ui.borderOpacity = 1.0
        var goingDown = true
        let work = DispatchWorkItem { [weak self] in
            while !work.isCancelled {
                Thread.sleep(forTimeInterval: 0.8)
                guard !work.isCancelled else { return }
                DispatchQueue.main.async {
                    withAnimation(.easeInOut(duration: 0.8)) {
                        self?.ui.borderOpacity = goingDown ? 0.3 : 1.0
                    }
                    goingDown.toggle()
                }
            }
        }
        pulseWorkItem = work
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }

    private func stopPulse() {
        pulseWorkItem?.cancel()
        pulseWorkItem = nil
        ui.borderOpacity = 1.0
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

            HStack(spacing: ABSpace.xs) {
                if callState.phase == .ringing {
                    callActionButton("Answer", symbol: "phone.fill", tint: ABDesignTokens.Colors.emerald) {
                        CallHandler.perform(action: "accept")
                    }
                    callActionButton("Decline", symbol: "phone.down.fill", tint: ABDesignTokens.Colors.coral) {
                        CallHandler.perform(action: "decline")
                    }
                } else {
                    callActionButton(
                        callState.isMuted ? "Unmute" : "Mute",
                        symbol: callState.isMuted ? "mic.slash.fill" : "mic.fill",
                        tint: callState.isMuted ? .orange : Color.gray.opacity(0.55)
                    ) {
                        CallHandler.toggleMute()
                    }
                    callActionButton("End Call", symbol: "phone.down.fill", tint: ABDesignTokens.Colors.coral) {
                        CallHandler.hangUp()
                    }
                }
            }
        }
        .padding(ABSpace.s)
        .abSurfaceCard(cornerRadius: ABRadius.card, tint: .green, borderTint: Color.green.opacity(0.35))
    }

    private func callActionButton(_ title: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(tint, in: RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous))
                .rimHighlight(ABRadius.control, topOpacity: 0.28)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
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
        HStack(spacing: ABSpace.s) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                (isConnected ? ABDesignTokens.Colors.brandTeal : Color.gray).opacity(0.32),
                                (isConnected ? ABDesignTokens.Colors.brandTeal : Color.gray).opacity(0.06),
                            ],
                            center: .center,
                            startRadius: 2,
                            endRadius: 22
                        )
                    )
                    .frame(width: 40, height: 40)
                Image(systemName: connection.isPaired ? "iphone.gen3" : "link.badge.plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isConnected ? ABDesignTokens.Colors.brandTeal : .secondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(connection.isPaired ? connection.phoneName : "AndroidBridge")
                        .font(.system(size: 15, weight: .bold))
                        .lineLimit(1)

                    ABStatusPill(
                        label: isConnected ? "Connected" : "Searching",
                        isActive: isConnected,
                        activeColor: ABDesignTokens.Colors.brandTeal
                    )
                    .fixedSize()
                }

                HStack(spacing: 5) {
                    Text(connectionDetailLine)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let age = connectionRelativeAge {
                        Text("· \(age)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                }
            }

            Spacer(minLength: 4)

            if let level = battery.level {
                batteryRingGauge(level: level, isCharging: battery.isCharging, isLow: battery.isLow)
            }
        }
        .padding(.horizontal, ABSpace.s)
        .padding(.vertical, 10)
        .abSurfaceCard(
            cornerRadius: ABRadius.card,
            tint: isConnected ? ABDesignTokens.Colors.brandTeal : nil
        )
    }

    private func batteryRingGauge(level: Int, isCharging: Bool, isLow: Bool) -> some View {
        let fraction = max(0.0, min(1.0, Double(level) / 100.0))
        let ringColor: Color = isLow ? .red : ABDesignTokens.Colors.brandTeal

        return ZStack {
            Circle()
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 2.5)
            Circle()
                .inset(by: 2)
                .trim(from: 0, to: fraction)
                .stroke(ringColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                if isCharging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(ringColor)
                }
                Text("\(level)%")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
        }
        .frame(width: 48, height: 48)
        .help("Phone Battery: \(battery.statusDescription)")
    }

    private var connectionDetailLine: String {
        if !connection.lastActivityText.isEmpty {
            return connection.lastActivityText
        }
        return isConnected ? "Encrypted Wi-Fi bridge" : "Looking on local Wi-Fi"
    }

    private var connectionRelativeAge: String? {
        guard !connection.lastActivityText.isEmpty, let date = connection.lastActivityDate else { return nil }
        let mins = Int(Date().timeIntervalSince(date) / 60)
        return mins < 1 ? "now" : "\(mins)m"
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
                .focusEffectDisabled()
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
                .focusEffectDisabled()

                Spacer()

                Button {
                    mirror.toggleControlBar()
                } label: {
                    Label(mirror.isControlBarVisible ? "Hide Bar" : "Show Bar", systemImage: "menubar.dock.rectangle")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                .focusEffectDisabled()
            }
        }
        .padding(ABSpace.s)
        .abSurfaceCard(cornerRadius: ABRadius.card, tint: ABDesignTokens.Colors.brandTeal)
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
        .padding(ABSpace.s)
        .abSurfaceCard(cornerRadius: ABRadius.card, tint: ABDesignTokens.Colors.cobalt)
    }

    // ------------------------------------------------------------ BENTO SLOTS (PRIMARY / QUAD / DOCK)

    private var primaryDisplayHeroRow: some View {
        HStack(spacing: ABSpace.xs) {
            ForEach(appearance.layout.primary) { tile in
                featuredDisplayTile(tile: tile)
            }
        }
    }

    private func tileSubtitle(_ tile: BentoTile) -> String {
        switch tile {
        case .mirror: return "Live Display"
        case .dex: return "Desktop Mode"
        case .messages: return "SMS & Chats"
        case .alerts:
            return notifStore.entries.isEmpty ? "Caught up" : "\(notifStore.entries.count) active"
        case .calls:
            return callState.isCallVisible ? "Live Call" : "Dialer"
        case .webcam:
            return WebcamReceiver.shared.isStreaming ? "Streaming" : "Camera"
        case .files: return "Browse"
        case .sendFile: return "Upload"
        case .sendTab: return "Browser URL"
        case .wirelessAdb: return "ADB Wi-Fi"
        }
    }

    private func performTileAction(_ tile: BentoTile) {
        switch tile {
        case .mirror:
            menuBar.closePopover()
            ScreenMirrorWindow.shared.requestStartAndShow()
        case .dex:
            menuBar.closePopover()
            ScreenMirrorWindow.shared.requestStartAndShow(dexMode: true)
        case .messages:
            menuBar.openMessages()
        case .alerts:
            menuBar.closePopover()
            NotificationsPanel.shared.show()
        case .calls:
            menuBar.closePopover()
            DialerPanel.shared.show()
        case .webcam:
            menuBar.closePopover()
            WebcamControlPanel.shared.show()
        case .files:
            menuBar.closePopover()
            PhoneFilesWindow.shared.show()
        case .sendFile:
            menuBar.closePopover()
            FileTransfer.shared.pickAndSend()
        case .sendTab:
            menuBar.closePopover()
            HandoffHandler.shared.sendActiveBrowserURLNow()
        case .wirelessAdb:
            mirror.enableWirelessAdb()
        }
    }

    private func featuredDisplayTile(tile: BentoTile) -> some View {
        let shape = RoundedRectangle(cornerRadius: ABRadius.card, style: .continuous)
        let customStyle = appearance.layout.style(for: tile)
        let customColor = customStyle.color?.swiftUIColor
        let contrast = customStyle.resolvedContrast(colorScheme: colorScheme)
        let hue = customColor ?? tile.accent
        let mult = appearance.surfaceOpacityMultiplier

        return Button {
            performTileAction(tile)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
                        .fill(customColor != nil ? hue.opacity(0.28) : hue.opacity(0.28 * mult))
                        .frame(width: 34, height: 34)
                    Image(systemName: tile.symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(contrast?.foreground ?? .white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(tile.title)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(contrast?.foreground ?? .primary)
                        .lineLimit(1)
                    Text(tileSubtitle(tile))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(contrast?.secondaryForeground ?? .secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                Group {
                    if contrast?.needsScrim == true {
                        RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
                            .fill(Color.black.opacity(0.25))
                    }
                }
            )
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(
                ZStack {
                    if let customColor {
                        shape.fill(customColor.opacity(customStyle.clampedOpacity))
                    } else {
                        shape.fill(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * mult))
                        shape.fill(
                            LinearGradient(
                                colors: [hue.opacity(0.30 * mult), hue.opacity(0.16 * mult)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
            )
            .clipShape(shape)
            .rimHighlight(ABRadius.card)
            .contentShape(shape)
            .abLiquidGlass(cornerRadius: ABRadius.card, tint: hue.opacity(customColor != nil ? customStyle.clampedOpacity * 0.45 : 0.20), interactive: true)
            .abHoverLift(scale: 1.02)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    // ------------------------------------------------------------ 4-UP CONTINUITY MODULES

    private var continuityModulesRow: some View {
        HStack(spacing: ABSpace.xs) {
            ForEach(appearance.layout.quad) { tile in
                continuityTile(tile: tile)
            }
        }
    }

    private func continuityTile(tile: BentoTile) -> some View {
        let shape = RoundedRectangle(cornerRadius: ABRadius.card, style: .continuous)
        let customStyle = appearance.layout.style(for: tile)
        let customColor = customStyle.color?.swiftUIColor
        let contrast = customStyle.resolvedContrast(colorScheme: colorScheme)
        let hue = customColor ?? tile.accent
        let mult = appearance.surfaceOpacityMultiplier
        let badgeCount = (tile == .alerts && !notifStore.entries.isEmpty) ? notifStore.entries.count : nil
        let isLiveDot = (tile == .webcam && WebcamReceiver.shared.isStreaming)
        let symbol: String = (tile == .alerts && !notifStore.entries.isEmpty) ? "bell.badge.fill" : tile.symbol

        return Button {
            performTileAction(tile)
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    Circle()
                        .fill(customColor != nil ? Color.black.opacity(contrast?.needsScrim == true ? 0.25 : 0.14) : hue.opacity(0.88))
                        .frame(width: 26, height: 26)
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(contrast?.foreground ?? .white)
                }
                Text(tile.title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(contrast?.foreground ?? .primary)
                    .lineLimit(1)
                Text(tileSubtitle(tile))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(contrast?.secondaryForeground ?? .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .background(
                Group {
                    if contrast?.needsScrim == true {
                        RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
                            .fill(Color.black.opacity(0.25))
                    }
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 70)
            .background(
                ZStack {
                    if let customColor {
                        shape.fill(customColor.opacity(customStyle.clampedOpacity))
                    } else {
                        shape.fill(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * mult))
                        shape.fill(
                            LinearGradient(
                                colors: [hue.opacity(0.24 * mult), hue.opacity(0.12 * mult)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
            )
            .overlay(alignment: .topTrailing) {
                if let badgeCount, badgeCount > 0 {
                    Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(minWidth: 16)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(ABDesignTokens.Colors.coral))
                        .padding(6)
                        .zIndex(1)
                } else if isLiveDot {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .padding(7)
                        .zIndex(1)
                }
            }
            .clipShape(shape)
            .rimHighlight(ABRadius.card)
            .contentShape(shape)
            .abLiquidGlass(cornerRadius: ABRadius.card, tint: hue.opacity(customColor != nil ? customStyle.clampedOpacity * 0.40 : 0.12), interactive: true)
            .abHoverLift(scale: 1.02)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    // ------------------------------------------------------------ 3-UP WORKSPACE & TRANSFER DOCK

    private var workspaceDockRow: some View {
        HStack(spacing: ABSpace.xs) {
            ForEach(appearance.layout.dock) { tile in
                dockToolTile(tile: tile)
            }
        }
    }

    private func dockToolTile(tile: BentoTile) -> some View {
        let shape = RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
        let customStyle = appearance.layout.style(for: tile)
        let customColor = customStyle.color?.swiftUIColor
        let contrast = customStyle.resolvedContrast(colorScheme: colorScheme)
        let hue = customColor ?? tile.accent
        let mult = appearance.surfaceOpacityMultiplier

        return Button {
            performTileAction(tile)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: tile.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(contrast?.foreground ?? hue)
                Text(tile.title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(contrast?.foreground ?? .primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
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
            .frame(height: 36)
            .background(
                ZStack {
                    if let customColor {
                        shape.fill(customColor.opacity(customStyle.clampedOpacity))
                    } else {
                        shape.fill(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * mult))
                        shape.fill(
                            LinearGradient(
                                colors: [hue.opacity(0.18 * mult), hue.opacity(0.08 * mult)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
            )
            .clipShape(shape)
            .rimHighlight(ABRadius.control)
            .contentShape(shape)
            .abLiquidGlass(cornerRadius: ABRadius.control, tint: hue.opacity(customColor != nil ? customStyle.clampedOpacity * 0.35 : 0.10), interactive: true)
            .abHoverLift(scale: 1.02)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    // ------------------------------------------------------------ WIRELESS ADB (1-CLICK, clean row)

    private var wirelessAdbBar: some View {
        let shape = RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
        return VStack(alignment: .leading, spacing: 5) {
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
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, ABSpace.s)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(shape.fill(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier)))
                .clipShape(shape)
                .rimHighlight(ABRadius.control)
                .contentShape(shape)
                .abLiquidGlass(cornerRadius: ABRadius.control, tint: ABDesignTokens.Colors.cyanTeal.opacity(0.14), interactive: true)
                .abHoverLift(scale: 1.01)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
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
            .focusEffectDisabled()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .abSurfaceCard(cornerRadius: ABRadius.control)
    }

    // ------------------------------------------------------------ BOTTOM ROW & LIVE STATS (Zero Truncation Icon+Action Split)

    private var bottomRow: some View {
        let utilityActions = appearance.layout.footer.filter { $0 == .settings || $0 == .pairQR || $0 == .reconnect }
        let destructiveActions = appearance.layout.footer.filter { $0 == .unpair || $0 == .quit }

        return HStack(spacing: ABSpace.xs) {
            ForEach(utilityActions) { action in
                footerUtilityIconButton(action)
            }

            if !utilityActions.isEmpty && !destructiveActions.isEmpty {
                Rectangle()
                    .fill(Color.white.opacity(ABSurface.separator))
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 2)
            }

            Spacer(minLength: 4)

            ForEach(destructiveActions) { action in
                footerActionButton(action)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func triggerFooterAction(_ action: FooterAction) {
        switch action {
        case .settings:
            menuBar.closePopover()
            SettingsWindowController.shared.show()
        case .pairQR:
            menuBar.closePopover()
            QRPairingWindowController.shared.show()
        case .reconnect:
            connection.reconnect()
        case .unpair:
            connection.unpair()
            ui.pairingCode = ""
        case .quit:
            NSApplication.shared.terminate(nil)
        }
    }

    private func footerUtilityIconButton(_ item: FooterAction) -> some View {
        let tint: Color? = item == .reconnect ? ABDesignTokens.Colors.brandTeal : nil
        return Button {
            triggerFooterAction(item)
        } label: {
            Image(systemName: item.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(item == .reconnect ? ABDesignTokens.Colors.brandTeal : .primary)
                .frame(width: 28, height: 28)
                .contentShape(RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous))
                .abLiquidGlass(cornerRadius: ABRadius.control, tint: tint?.opacity(0.20), interactive: true)
                .abHoverLift(scale: 1.04)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(item.title)
    }

    private func footerActionButton(_ item: FooterAction) -> some View {
        let fg: Color = item == .quit ? Color(nsColor: .systemRed).opacity(0.92) : Color(nsColor: .systemOrange).opacity(0.92)
        return Button {
            triggerFooterAction(item)
        } label: {
            Group {
                if appearance.layout.footerIconsOnly {
                    Image(systemName: item.symbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 28, height: 28)
                } else {
                    Text(item.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                }
            }
            .foregroundStyle(fg)
            .contentShape(RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous))
            .abLiquidGlass(cornerRadius: ABRadius.control, tint: fg.opacity(0.18), interactive: true)
            .abHoverLift(scale: 1.03)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .focusEffectDisabled()
        .help(item.title)
    }

    private var liveStatsLine: some View {
        let upKB = String(format: "%.1f", Double(connection.uploadBytesPerSec) / 1024.0)
        let downKB = String(format: "%.1f", Double(connection.downloadBytesPerSec) / 1024.0)
        return HStack(spacing: 8) {
            Text("↑ \(upKB) KB/s  ·  ↓ \(downKB) KB/s")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if !appearance.layout.hero, let compact = battery.compactText {
                Text("· \(compact)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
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

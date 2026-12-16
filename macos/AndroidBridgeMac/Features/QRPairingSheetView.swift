import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation
import Network
import SwiftUI

// MARK: - Native CoreImage QR Generator (Zero Dependencies)

enum QRCodeGenerator {
    static func makeImage(from text: String, scale: CGFloat = 10) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

// MARK: - Local Mac LAN IPv4 Enumeration

enum MacNetworkHelper {
    /// Returns private RFC-1918 IPv4 addresses for active Wi-Fi/Ethernet interfaces on this Mac.
    static func localLanIPv4Addresses() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var preferred: [String] = []
        var secondary: [String] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let ifName = String(cString: current.pointee.ifa_name)
                if !ifName.hasPrefix("utun") && !ifName.hasPrefix("awdl") && !ifName.hasPrefix("llw") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = hostname.withUnsafeBufferPointer { buf -> String in
                            guard let base = buf.baseAddress else { return "" }
                            return String(cString: base)
                        }
                        if isRFC1918(ip) {
                            if ifName == "en0" || ifName == "en1" {
                                if !preferred.contains(ip) { preferred.append(ip) }
                            } else if !secondary.contains(ip) && !preferred.contains(ip) {
                                secondary.append(ip)
                            }
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return preferred + secondary
    }

    private static func isRFC1918(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        return false
    }
}

// MARK: - Background Wireless ADB Auto-Reconnect (_adb-tls-connect._tcp)

/// Part 5B: Watches `_adb-tls-connect._tcp` via NWBrowser on app launch and Mac wake so a
/// previously paired phone's Wireless Debugging endpoint reconnects automatically without cables.
@MainActor
final class WirelessAdbAutoConnector {
    static let shared = WirelessAdbAutoConnector()

    private let queue = DispatchQueue(label: "com.androidbridge.adb.autoconnect", qos: .utility)
    private var browser: NWBrowser?
    private var wakeObserver: NSObjectProtocol?
    private var connObserver: NSObjectProtocol?
    private var adbObserver: NSObjectProtocol?
    private var lastConnectAttempt: [String: Date] = [:]

    private init() {}

    func start() {
        if connObserver == nil {
            connObserver = NotificationCenter.default.addObserver(
                forName: TransferEngine.connectionStateDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.reconcileBrowserState()
                }
            }
        }
        if adbObserver == nil {
            adbObserver = NotificationCenter.default.addObserver(
                forName: TransferEngine.adbDeviceDetectedNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.reconcileBrowserState()
                }
            }
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.reconcileBrowserState(forceRestart: true)
                }
            }
        }
        reconcileBrowserState()
    }

    func stop() {
        browser?.cancel()
        browser = nil
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        if let obs = connObserver {
            NotificationCenter.default.removeObserver(obs)
            connObserver = nil
        }
        if let obs = adbObserver {
            NotificationCenter.default.removeObserver(obs)
            adbObserver = nil
        }
    }

    private var isCastActive = false

    func setCastActive(_ active: Bool) {
        isCastActive = active
        if active {
            browser?.cancel()
            browser = nil
        } else {
            reconcileBrowserState()
        }
    }

    /// Pause mDNS browsing while a device is already connected or a cast is active
    /// so zero background discovery traffic runs during Mirror/DeX streaming.
    private func reconcileBrowserState(forceRestart: Bool = false) {
        if isCastActive || TransferEngine.shared.hasActiveDevice {
            browser?.cancel()
            browser = nil
            return
        }
        if forceRestart {
            browser?.cancel()
            browser = nil
        }
        if browser == nil {
            startBrowser()
        }
    }

    private func startBrowser() {
        // Never enable AWDL peer-to-peer on macOS: Android does not use Apple AWDL,
        // and enabling AWDL forces periodic 100-250 ms Wi-Fi channel-hop stalls.
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard !results.isEmpty else { return }
            Task { @MainActor in
                self?.attemptAutoConnectFromMdns()
            }
        }
        b.start(queue: queue)
        browser = b
    }

    func attemptAutoConnectFromMdns() {
        guard !isCastActive else { return }
        guard BridgeSettingsStore.shared.autoConnectAdb else { return }
        if TransferEngine.shared.hasActiveDevice {
            reconcileBrowserState()
            return
        }

        Task { @MainActor [weak self] in
            guard let self, !self.isCastActive else { return }
            let result: (alreadyOnline: Bool, endpoints: [String]) = await Task.detached(priority: .utility) {
                // RC-CRASH-2: Skip adb connect whenever ANY transport is already online as 'device'
                // to prevent duplicate entries in `adb devices`.
                let devOut = Self.runAdb(["devices"])
                let hasOnline = devOut.split(separator: "\n").dropFirst().contains { line in
                    let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                    return parts.count >= 2 && parts[1] == "device"
                }
                if hasOnline { return (true, []) }
                return (false, Self.queryAdbMdnsEndpoints(serviceType: "_adb-tls-connect._tcp"))
            }.value
            guard !self.isCastActive else { return }
            if result.alreadyOnline {
                self.reconcileBrowserState()
                return
            }
            guard let firstEp = result.endpoints.first else { return }
            let now = Date()
            if let prev = self.lastConnectAttempt[firstEp], now.timeIntervalSince(prev) < 15 {
                return
            }
            self.lastConnectAttempt[firstEp] = now
            Task.detached(priority: .utility) {
                let castActive = await MainActor.run { WirelessAdbAutoConnector.shared.isCastActive }
                guard !castActive else { return }
                let out = Self.runAdb(["connect", firstEp])
                NSLog("AndroidBridge/WirelessAdbAutoConnector: adb connect \(firstEp) -> \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
    }

    nonisolated static func queryAdbMdnsEndpoints(serviceType: String) -> [String] {
        let out = runAdb(["mdns", "services"])
        var results: [String] = []
        for rawLine in out.split(separator: "\n") {
            let line = String(rawLine)
            guard line.contains(serviceType) else { continue }
            let tokens = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            if let endpoint = tokens.last, endpoint.contains(":"), !results.contains(endpoint) {
                results.append(endpoint)
            }
        }
        return results
    }

    nonisolated static func runAdb(_ args: [String]) -> String {
        let adbPath = TransferEngine.resolveAdbPath()
        return AdbTransportCoordinator.shared.run(args, owner: .pairing, timeout: 6.0, adbPath: adbPath)
    }
}

// MARK: - Wireless Debugging QR Pairing Controller

@MainActor
final class WirelessAdbPairingController: ObservableObject {
    enum Phase: Equatable {
        case waitingForScan
        case pairing(String)
        case connecting(String)
        case connected(String)
        case failed(String)
    }

    @Published private(set) var serviceName: String = ""
    @Published private(set) var password: String = ""
    @Published private(set) var qrPayload: String = ""
    @Published private(set) var qrImage: NSImage?
    @Published private(set) var phase: Phase = .waitingForScan

    private let browseQueue = DispatchQueue(label: "com.androidbridge.adb.qrpair", qos: .userInitiated)
    private var pairingBrowser: NWBrowser?
    private var connectBrowser: NWBrowser?
    private var didAttemptPairForCurrentSession = false

    init() {
        regenerateSession()
    }

    func regenerateSession() {
        stopBrowsers()
        didAttemptPairForCurrentSession = false
        serviceName = "AB-\(Self.randomHex(byteCount: 4))"
        password = Self.randomAlnum(length: 12)
        qrPayload = "WIFI:T:ADB;S:\(serviceName);P:\(password);;"
        qrImage = QRCodeGenerator.makeImage(from: qrPayload, scale: 9)
        phase = .waitingForScan
        startPairingBrowser()
    }

    func stopBrowsers() {
        pairingBrowser?.cancel()
        pairingBrowser = nil
        connectBrowser?.cancel()
        connectBrowser = nil
    }

    private func startPairingBrowser() {
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_adb-tls-pairing._tcp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard !results.isEmpty else { return }
            Task { @MainActor in
                self?.handlePairingServiceDiscovered()
            }
        }
        b.start(queue: browseQueue)
        pairingBrowser = b
    }

    private func handlePairingServiceDiscovered() {
        guard !didAttemptPairForCurrentSession else { return }
        let targetService = serviceName
        let pass = password

        Task { @MainActor [weak self] in
            let endpoint: String? = await Task.detached(priority: .userInitiated) {
                let out = WirelessAdbAutoConnector.runAdb(["mdns", "services"])
                var matchedEndpoint: String?
                var fallbackEndpoint: String?
                for rawLine in out.split(separator: "\n") {
                    let line = String(rawLine)
                    guard line.contains("_adb-tls-pairing._tcp") else { continue }
                    let tokens = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
                    guard let ep = tokens.last, ep.contains(":") else { continue }
                    if line.contains(targetService) {
                        matchedEndpoint = ep
                        break
                    }
                    fallbackEndpoint = ep
                }
                return matchedEndpoint ?? fallbackEndpoint
            }.value
            guard let self, let endpoint, !self.didAttemptPairForCurrentSession else { return }
            self.didAttemptPairForCurrentSession = true
            self.pairAndConnect(endpoint: endpoint, code: pass)
        }
    }

    /// Manual fallback (Safeguard 5.2) + QR auto-pair execution.
    func pairAndConnect(endpoint: String, code: String) {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEndpoint.isEmpty, !cleanCode.isEmpty else {
            phase = .failed("Enter both IP:Port and pairing code.")
            return
        }
        phase = .pairing(cleanEndpoint)
        Task { @MainActor [weak self] in
            let pairOut = await Task.detached(priority: .userInitiated) {
                WirelessAdbAutoConnector.runAdb(["pair", cleanEndpoint, cleanCode])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
            guard let self else { return }
            let ok = pairOut.localizedCaseInsensitiveContains("Successfully paired")
            if ok {
                self.phase = .connecting("Looking for Wireless Debugging port…")
                self.startConnectBrowserAndConnect(preferredHost: cleanEndpoint.split(separator: ":").first.map(String.init))
            } else {
                self.didAttemptPairForCurrentSession = false
                self.phase = .failed(pairOut.isEmpty ? "Pairing failed — check IP:Port and code." : pairOut)
            }
        }
    }

    private func startConnectBrowserAndConnect(preferredHost: String?) {
        connectBrowser?.cancel()
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard !results.isEmpty else { return }
            Task { @MainActor in
                self?.resolveAndConnect(preferredHost: preferredHost)
            }
        }
        b.start(queue: browseQueue)
        connectBrowser = b
        resolveAndConnect(preferredHost: preferredHost)
    }

    private func resolveAndConnect(preferredHost: String?) {
        Task { @MainActor [weak self] in
            let result: (String, Bool)? = await Task.detached(priority: .userInitiated) {
                let endpoints = WirelessAdbAutoConnector.queryAdbMdnsEndpoints(serviceType: "_adb-tls-connect._tcp")
                let chosen = endpoints.first(where: { ep in
                    if let host = preferredHost { return ep.hasPrefix(host + ":") }
                    return true
                }) ?? endpoints.first
                guard let target = chosen else { return nil }
                let out = WirelessAdbAutoConnector.runAdb(["connect", target])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (target, out.localizedCaseInsensitiveContains("connected to"))
            }.value
            guard let self, let (target, ok) = result, ok else { return }
            self.stopBrowsers()
            self.phase = .connected(target)
        }
    }

    private static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func randomAlnum(length: Int) -> String {
        let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789")
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return String(bytes.map { chars[Int($0) % chars.count] })
    }
}

// MARK: - QR Pairing Window Controller & 2-Tab Sheet View

@MainActor
final class QRPairingWindowController: NSObject, NSWindowDelegate {
    static let shared = QRPairingWindowController()

    private var window: NSWindow?

    private override init() { super.init() }

    func show() {
        if let existing = window {
            ABWindowRegistry.shared.add(existing)
            ABAppearance.shared.apply(to: existing)
            AppVisibilityCoordinator.shared.presentWindow(existing)
            return
        }
        let controller = LiquidGlassAppKit.makeGlassWindowController(rootView: QRPairingSheetView { [weak self] in
            self?.window?.close()
        })
        let win = NSWindow(contentViewController: controller)
        win.title = "Pair via QR Code"
        win.titlebarAppearsTransparent = true
        win.delegate = self
        AppVisibilityCoordinator.shared.configureStandardWindow(
            win,
            autosaveName: "ABQRPairingWindow",
            minSize: NSSize(width: 440, height: 520),
            initialSize: NSSize(width: 460, height: 560)
        )
        ABWindowRegistry.shared.add(win)
        self.window = win
        AppVisibilityCoordinator.shared.presentWindow(win)
    }
}

@MainActor
private final class QRPairingUIState: ObservableObject {
    @Published var selectedTab: QRPairingSheetView.Tab = .appPair
    @Published var manualPairingCode: String = ""
    @Published var showManualAdbFallback: Bool = false
    @Published var manualAdbEndpoint: String = ""
    @Published var manualAdbCode: String = ""
    @Published var macHosts: [String] = MacNetworkHelper.localLanIPv4Addresses()
}

@MainActor
struct QRPairingSheetView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case appPair = "Pair AndroidBridge App"
        case wirelessAdb = "Wireless Mirror & DeX"
        var id: String { rawValue }
    }

    let onClose: () -> Void

    @ObservedObject private var connection = ConnectionManager.shared
    @ObservedObject private var appearance = ABAppearance.shared
    @StateObject private var adbPair = WirelessAdbPairingController()
    @StateObject private var ui = QRPairingUIState()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair via QR Code")
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 2)

            Picker("Pairing Mode", selection: $ui.selectedTab) {
                ForEach(Tab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if ui.selectedTab == .appPair {
                appPairingTab
            } else {
                wirelessAdbTab
            }

            Spacer(minLength: 4)

            HStack {
                Spacer()
                Button("Done", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 440, minHeight: 500)
        .abLiquidGlassWindow()
        .onDisappear {
            adbPair.stopBrowsers()
        }
    }

    // MARK: Tab 1 — Pair AndroidBridge App

    private var appPairingTab: some View {
        let primaryHost = ui.macHosts.first ?? "localhost"
        let hostsCsv = ui.macHosts.joined(separator: ",")
        let macNameEncoded = ConnectionManager.localizedName
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Mac"
        let uri = "androidbridge://pair?mac=\(primaryHost)&hosts=\(hostsCsv)&port=8765&name=\(macNameEncoded)"
        let qrImg = QRCodeGenerator.makeImage(from: uri, scale: 9)

        return VStack(alignment: .center, spacing: 12) {
            if connection.isPaired {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Paired with \(connection.phoneName)")
                        .font(.callout.weight(.semibold))
                    Spacer()
                }
                .padding(10)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            Text("Scan with AndroidBridge on your phone, or enter the 6-digit code shown on your phone below.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let qrImg {
                VStack(spacing: 8) {
                    Image(nsImage: qrImg)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 192, height: 192)
                        .padding(12)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(ABDesignTokens.Colors.brandTeal.opacity(0.35), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
                }
                .padding(8)
                .abSurfaceCard(cornerRadius: 18, tint: ABDesignTokens.Colors.brandTeal)
            }

            GroupBox("Mac Network Addresses") {
                HStack {
                    Text(ui.macHosts.isEmpty ? "No active Wi-Fi / Hotspot IPv4 detected" : ui.macHosts.joined(separator: "  ·  "))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button("Refresh") {
                        ui.macHosts = MacNetworkHelper.localLanIPv4Addresses()
                    }
                    .controlSize(.mini)
                }
                .padding(4)
            }

            GroupBox("6-Digit Code Fallback") {
                HStack {
                    TextField("Enter 6-digit code from phone", text: $ui.manualPairingCode)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                    Button("Pair") {
                        let digits = ui.manualPairingCode.filter(\.isNumber)
                        guard digits.count == 6 else { return }
                        connection.pair(code: digits)
                        ui.manualPairingCode = ""
                    }
                    .disabled(ui.manualPairingCode.filter(\.isNumber).count != 6)
                }
                .padding(4)
            }
        }
    }

    // MARK: Tab 2 — Wireless Mirror & DeX (Android 11+ Wireless Debugging QR)

    private var wirelessAdbTab: some View {
        VStack(alignment: .center, spacing: 12) {
            Text("On your phone, open Settings → Developer options → Wireless debugging → Pair device with QR code.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let qrImg = adbPair.qrImage {
                VStack(spacing: 8) {
                    Image(nsImage: qrImg)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 192, height: 192)
                        .padding(12)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(ABDesignTokens.Colors.cobalt.opacity(0.35), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
                }
                .padding(8)
                .abSurfaceCard(cornerRadius: 18, tint: ABDesignTokens.Colors.cobalt)
            }

            HStack(spacing: 8) {
                adbPhaseBadge
                Spacer()
                Button("New QR") {
                    adbPair.regenerateSession()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 4)

            DisclosureGroup("Manual Pairing (Mobile Hotspot Fallback)", isExpanded: $ui.showManualAdbFallback) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("If Android Mobile Hotspot blocks mDNS QR discovery, tap \"Pair device with pairing code\" on your phone and enter it here:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField("IP:Port (e.g. 192.168.43.1:37123)", text: $ui.manualAdbEndpoint)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                        TextField("6-digit code", text: $ui.manualAdbCode)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 110)
                    }
                    HStack {
                        Spacer()
                        Button("Pair & Connect") {
                            adbPair.pairAndConnect(endpoint: ui.manualAdbEndpoint, code: ui.manualAdbCode)
                        }
                        .controlSize(.small)
                        .disabled(ui.manualAdbEndpoint.trimmingCharacters(in: .whitespaces).isEmpty || ui.manualAdbCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption.weight(.medium))
        }
    }

    @ViewBuilder
    private var adbPhaseBadge: some View {
        switch adbPair.phase {
        case .waitingForScan:
            Label("Waiting for phone to scan…", systemImage: "qrcode.viewfinder")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .pairing(let ep):
            Label("Pairing with \(ep)…", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(.blue)
        case .connecting(let msg):
            Label(msg, systemImage: "wifi")
                .font(.caption)
                .foregroundStyle(.blue)
        case .connected(let ep):
            Label("Wireless ADB connected (\(ep))", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }
}

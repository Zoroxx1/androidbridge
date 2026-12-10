import Combine
import Foundation
import Starscream
import SystemConfiguration

/// Owns both discovery lanes and the single TLS socket they race to establish.
@MainActor
final class ConnectionManager: ObservableObject {

    enum State: Equatable {
        case idle
        case searching
        case connected(description: String)
    }

    static let shared = ConnectionManager()

    @Published private(set) var state: State = .idle
    @Published private(set) var isPaired: Bool = false
    @Published private(set) var phoneName: String = "Android phone"
    @Published private(set) var lastError: String?
    @Published private(set) var bytesPerSecond: Double = 0
    @Published private(set) var uploadBytesPerSec: Int = 0
    @Published private(set) var downloadBytesPerSec: Int = 0
    @Published private(set) var lastActivityText: String = ""
    @Published private(set) var lastActivityDate: Date?
    @Published private(set) var phoneLanHosts: [String] = []
    @Published private(set) var phoneAgentPort: Int = 7789

    var onPacket: (@MainActor ([String: Any]) -> Void)?
    var onBinary: (@MainActor (Data) -> Void)?
    var onPaired: (@MainActor () -> Void)?

    private let mdns = MdnsDiscovery()
    private let webRtc = WebRtcManager()

    private var socket: WebSocket?
    private var endpoint: (host: String, port: Int)?
    var connectedHost: String? { endpoint?.host }
    private var retryTimer: Timer?
    private var pairingTimeoutTimer: Timer?
    private var handshakeTimeoutTimer: Timer?
    private var speedTimer: Timer?
    private var retries = 0
    private var pendingPairingCode: String?
    private var handshaking = false
    private var networkMonitor: SCNetworkReachability?
    private var wakeObserver: NSObjectProtocol?

    // Persisted last-known connection info (spec §2.2: zero-config reconnect)
    private static let endpointHostKey = "last_endpoint_host"
    private static let endpointPortKey = "last_endpoint_port"
    private static let endpointLanHostsKey = "last_endpoint_lan_hosts"
    private static let endpointPhoneNameKey = "last_endpoint_phone_name"

    private var uploadBytesWindow: Int = 0
    private var downloadBytesWindow: Int = 0
    private var adbObservers: [NSObjectProtocol] = []
    private var tryingAdbControlForward = false

    private init() {
        isPaired = KeychainManager.isPaired
        phoneName = UserDefaults.standard.string(forKey: Self.phoneNameKey)
            ?? "Android phone"

        // Load persisted endpoint for zero-config reconnect (spec §2.2)
        let persistedPort = UserDefaults.standard.integer(forKey: Self.endpointPortKey)
        if let host = UserDefaults.standard.string(forKey: Self.endpointHostKey),
           persistedPort > 0 {
            endpoint = (host, persistedPort)
        }
        phoneLanHosts = UserDefaults.standard.stringArray(forKey: Self.endpointLanHostsKey) ?? []

        setupNetworkMonitoring()

        let nc = NotificationCenter.default
        let onAdbReady: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if case .connected = self.state { return }
                if ScreenMirrorWindow.shared.isCastActive { return }
                if self.state != .idle && self.socket == nil {
                    self.tryNextFallbackEndpoint()
                }
            }
        }
        adbObservers = [
            nc.addObserver(forName: TransferEngine.connectionStateDidChangeNotification, object: nil, queue: .main, using: onAdbReady),
            nc.addObserver(forName: TransferEngine.adbDeviceDetectedNotification, object: nil, queue: .main, using: onAdbReady),
        ]
        LinkKeepAlive.shared.registerHarnessObserverIfNeeded()

        mdns.onResolved = { [weak self] host, port in
            Task { @MainActor in
                guard let self else { return }
                let sameEndpoint = self.endpoint?.host == host && self.endpoint?.port == port
                self.endpoint = (host, port)
                TransferEngine.shared.updateWirelessAgentHint(
                    primaryHost: host,
                    lanHosts: self.phoneLanHosts,
                    port: self.phoneAgentPort
                )
                if self.socket != nil && sameEndpoint {
                    return
                }
                self.connectSocket(host: host, port: port)
            }
        }
        mdns.onFailed = { [weak self] in
            Task { @MainActor in self?.scheduleRetry() }
        }

        webRtc.onStateChange = { [weak self] open in
            Task { @MainActor in
                guard open else { return }
                self?.promote(description: "P2P · STUN")
            }
        }
        webRtc.onPacket = { [weak self] json in
            Task { @MainActor in self?.route(json) }
        }
        webRtc.onSendSignaling = { [weak self] json in
            Task { @MainActor in self?.sendHandshakeOr(json) }
        }

        setupNetworkMonitoring()
    }

    /// Monitors network interface changes (Wi-Fi/Hotspot connect/disconnect) and Mac wake
    /// to trigger immediate reconnection attempts using the persisted endpoint (spec §2.2).
    private func setupNetworkMonitoring() {
        // Reachability flag changes on Wi-Fi / Hotspot / LAN transitions.
        var context = SCNetworkReachabilityContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        if let reachability = SCNetworkReachabilityCreateWithName(nil, "captive.apple.com") {
            networkMonitor = reachability
            SCNetworkReachabilitySetCallback(reachability, { _, flags, info in
                guard let info else { return }
                let selfRef = Unmanaged<ConnectionManager>.fromOpaque(info).takeUnretainedValue()
                Task { @MainActor in
                    selfRef.handleNetworkChange(flags: flags)
                }
            }, &context)
            SCNetworkReachabilitySetDispatchQueue(reachability, DispatchQueue.main)
            SCNetworkReachabilitySetDispatchQueue(reachability, DispatchQueue.main)
            _ = SCNetworkReachabilityScheduleWithRunLoop(reachability, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }

        // Mac wake from sleep: re-probe cached endpoint immediately.
        wakeObserver = NotificationCenter.default.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if case .connected = self.state { return }
                if self.retries > 0 { self.retries = 0 }
                if let endpoint = self.endpoint {
                    self.connectSocket(host: endpoint.host, port: endpoint.port)
                } else {
                    self.start()
                }
            }
        }
    }

    private func handleNetworkChange(flags: SCNetworkReachabilityFlags) {
        guard flags.contains(.reachable) else { return }
        // Only act when we're not already connected or searching.
        guard case .idle = state || (case .searching = state, socket == nil) else { return }
        // Reset backoff on any network change — try cached endpoint immediately.
        retries = 0
        if let endpoint = endpoint {
            connectSocket(host: endpoint.host, port: endpoint.port)
        } else {
            start()
        }
    }

    /// Persists the last-known endpoint so reconnect can skip discovery (spec §2.2).
    private func saveEndpoint() {
        guard let endpoint else { return }
        UserDefaults.standard.set(endpoint.host, forKey: Self.endpointHostKey)
        UserDefaults.standard.set(endpoint.port, forKey: Self.endpointPortKey)
        UserDefaults.standard.set(phoneLanHosts, forKey: Self.endpointLanHostsKey)
        UserDefaults.standard.set(phoneName, forKey: Self.endpointPhoneNameKey)
    }

    // ------------------------------------------------------------- activity & throughput

    func recordActivity(_ text: String) {
        lastActivityText = text
        lastActivityDate = Date()
    }

    private func startSpeedTimerIfNeeded() {
        guard speedTimer == nil else { return }
        speedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let up = self.uploadBytesWindow
                let down = self.downloadBytesWindow
                self.uploadBytesWindow = 0
                self.downloadBytesWindow = 0
                if up == 0 && down == 0 && self.uploadBytesPerSec == 0 && self.downloadBytesPerSec == 0 && self.bytesPerSecond == 0 {
                    return
                }
                self.uploadBytesPerSec = up
                self.downloadBytesPerSec = down
                self.bytesPerSecond = Double(up + down)
            }
        }
    }

    private func recordUploadBytes(_ count: Int) {
        startSpeedTimerIfNeeded()
        uploadBytesWindow += count
    }

    private func recordDownloadBytes(_ count: Int) {
        startSpeedTimerIfNeeded()
        downloadBytesWindow += count
    }

    // ------------------------------------------------------------- lifecycle

    func start() {
        guard state == .idle || state == .searching else { return }
        state = .searching
        retries = 0
        startSpeedTimerIfNeeded()

        if !ScreenMirrorWindow.shared.isCastActive {
            mdns.start()
            webRtc.start()
        }

        if let endpoint {
            connectSocket(host: endpoint.host, port: endpoint.port)
        } else {
            scheduleDiscoveryFallback()
        }
    }

    private func scheduleDiscoveryFallback() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .searching, self.socket == nil else { return }
                self.tryNextFallbackEndpoint()
            }
        }
    }

    /// FIX-RC2-6: Unicast wireless ADB host -> ADB loopback TLS forward (:8765) -> default gateway fallback.
    private func tryNextFallbackEndpoint() {
        guard state == .searching, socket == nil else { return }
        if let wirelessIP = TransferEngine.shared.activeWirelessHostIPv4(), !tryingAdbControlForward {
            endpoint = (wirelessIP, 8765)
            tryingAdbControlForward = true
            connectSocket(host: wirelessIP, port: 8765)
            return
        }
        // RC-LAG30-1: Do not spawn adb forward + 5s TLS handshake over shared wireless ADB
        // when unpaired (no pairing token and no manual pairing code in flight).
        let hasCredentials = (KeychainManager.load() != nil) || (pendingPairingCode != nil)
        if !ScreenMirrorWindow.shared.isCastActive && TransferEngine.shared.hasActiveDevice && hasCredentials {
            tryingAdbControlForward = false
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let fwdPort = TransferEngine.shared.establishControlTlsForward()
                Task { @MainActor in
                    guard let self, self.state == .searching, self.socket == nil else { return }
                    guard !ScreenMirrorWindow.shared.isCastActive else { return }
                    if let port = fwdPort {
                        self.endpoint = ("127.0.0.1", port)
                        self.connectSocket(host: "127.0.0.1", port: port)
                    } else if let gateway = Self.defaultIPv4Gateway() {
                        self.endpoint = (gateway, 8765)
                        self.connectSocket(host: gateway, port: 8765)
                    } else {
                        self.scheduleRetry()
                    }
                }
            }
            return
        }
        if let gateway = Self.defaultIPv4Gateway() {
            endpoint = (gateway, 8765)
            connectSocket(host: gateway, port: 8765)
        } else {
            scheduleRetry()
        }
    }

    func reconnect() {
        retryTimer?.invalidate()
        retryTimer = nil
        closeSocket()
        retries = 0
        state = .searching
        if !ScreenMirrorWindow.shared.isCastActive {
            mdns.start()
            webRtc.start()
        }
        if let endpoint {
            connectSocket(host: endpoint.host, port: endpoint.port)
        } else {
            scheduleDiscoveryFallback()
        }
    }

    func stop() {
        retryTimer?.invalidate()
        retryTimer = nil
        pairingTimeoutTimer?.invalidate()
        pairingTimeoutTimer = nil
        speedTimer?.invalidate()
        speedTimer = nil
        closeSocket()
        mdns.stop()
        webRtc.stop()
        if let monitor = networkMonitor {
            SCNetworkReachabilityUnscheduleFromRunLoop(monitor, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }
        networkMonitor = nil
        if let observer = wakeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        wakeObserver = nil
        state = .idle
    }

    func unpair() {
        pairingTimeoutTimer?.invalidate()
        pairingTimeoutTimer = nil
        pendingPairingCode = nil
        KeychainManager.delete()
        isPaired = false
        UserDefaults.standard.removeObject(forKey: Self.phoneNameKey)
        phoneName = "Android phone"
        reconnect()
    }

    // ---------------------------------------------------------------- socket

    private func connectSocket(host: String, port: Int) {
        if case .connected = state { return }
        closeSocket()

        guard let url = URL(string: "wss://\(host):\(port)/") else {
            scheduleRetry()
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5

        let newSocket = WebSocket(request: request, certPinner: AndroidBridgePinner())
        newSocket.delegate = self
        socket = newSocket
        newSocket.connect()
    }

    private func closeSocket() {
        handshakeTimeoutTimer?.invalidate()
        handshakeTimeoutTimer = nil
        handshaking = false
        guard let current = socket else { return }
        socket = nil
        current.delegate = nil
        current.disconnect()
    }

    /// Sends `cast_state` to Android over the existing `:8765` WS (keeping SMS/Calls/Notifications
    /// strictly passive & alive) and pauses Bonjour mDNS browsing, WebRTC STUN/ICE probes, and
    /// aggressive reconnect loops while scrcpy is actively streaming.
    func notifyAndSetCastActive(_ active: Bool, dexMode: Bool, isWireless: Bool) {
        if case .connected = state {
            _ = send(type: .castState, fields: [
                "active": active,
                "dex": dexMode,
                "isWireless": isWireless,
                "pacerEnabled": FeatureFlags.isEnabled(FeatureFlags.castPacer),
            ])
        }
        setCastActive(active, isWireless: isWireless)
        LinkKeepAlive.shared.setCastActive(active, isWireless: isWireless)
    }

    func setCastActive(_ active: Bool, isWireless: Bool = true) {
        if active {
            retryTimer?.invalidate()
            retryTimer = nil
            mdns.stop()
            webRtc.stop()
        } else {
            if case .connected = state {
                webRtc.restartIfIdle()
            } else if case .searching = state, socket == nil {
                scheduleRetry()
            }
        }
    }

    private func scheduleRetry() {
        guard state != .idle else { return }
        state = .searching
        retryTimer?.invalidate()
        retryTimer = nil

        // During active Mirror/DeX cast: never run mDNS browse or 3s reconnect loops.
        // If we have a cached direct IP endpoint, throttle passive WS reconnect to 60s.
        if ScreenMirrorWindow.shared.isCastActive {
            guard let cached = endpoint else { return }
            retryTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.state == .searching, self.socket == nil else { return }
                    self.connectSocket(host: cached.host, port: cached.port)
                }
            }
            return
        }

        // Cap backoff at 10 s with jitter (spec §2.2). First retry is immediate-ish (1s),
        // then exponential backoff with jitter, never exceeding 10 s.
        retries += 1
        let baseDelay = min(pow(2.0, Double(retries - 1)), 10.0)
        let jitter = Double.random(in: 0.0...1.0)
        let delay = min(baseDelay + jitter, 10.0)
        retryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .searching, self.socket == nil else { return }
                guard !ScreenMirrorWindow.shared.isCastActive else { return }
                if TransferEngine.shared.hasActiveDevice {
                    self.tryNextFallbackEndpoint()
                    return
                }
                let currentGateway = Self.defaultIPv4Gateway()
                if self.retries % 2 == 1, let gateway = currentGateway {
                    self.endpoint = (gateway, 8765)
                    self.connectSocket(host: gateway, port: 8765)
                } else if let endpoint = self.endpoint, self.retries % 3 != 0 {
                    self.connectSocket(host: endpoint.host, port: endpoint.port)
                } else {
                    self.mdns.stop()
                    self.mdns.start()
                    if let target = currentGateway ?? self.endpoint?.host {
                        self.endpoint = (target, 8765)
                        self.connectSocket(host: target, port: 8765)
                    } else {
                        self.scheduleRetry()
                    }
                }
            }
        }
    }

    private func syncCastStateOrRestartWebRtc() {
        let active = ScreenMirrorWindow.shared.isCastActive
        _ = send(type: .castState, fields: ["active": active, "dex": active ? ScreenMirrorWindow.shared.activeDexMode : false])
        if !active {
            webRtc.restartIfIdle()
        }
    }

    private func promote(description: String) {
        handshakeTimeoutTimer?.invalidate()
        handshakeTimeoutTimer = nil
        handshaking = false
        state = .connected(description: description)
        saveEndpoint()
        retries = 0
    }

    // ------------------------------------------------------------- outbound

    @discardableResult
    func send(type: PacketType, fields: [String: Any] = [:]) -> Bool {
        guard let data = Packet.encode(type: type, fields: fields),
              let json = String(data: data, encoding: .utf8) else { return false }
        return send(text: json)
    }

    @discardableResult
    func send(text: String) -> Bool {
        guard let socket, canTransmit else { return false }
        socket.write(string: text)
        recordUploadBytes(text.utf8.count)
        return true
    }

    @discardableResult
    func send(data: Data) -> Bool {
        guard let socket, canTransmit else { return false }
        socket.write(data: data)
        recordUploadBytes(data.count)
        return true
    }

    @discardableResult
    func sendBinary(_ data: Data) -> Bool {
        send(data: data)
    }

    private var canTransmit: Bool {
        if case .connected = state { return true }
        return handshaking
    }

    private func sendHandshakeOr(_ json: String) {
        if case .connected = state {
            socket?.write(string: json)
        }
    }

    func pair(code: String) {
        lastError = nil
        pendingPairingCode = code
        startPairingTimeout()

        let sent = send(
            type: .pair,
            fields: ["code": code, "mac_name": Self.localizedName]
        )
        if !sent {
            reconnect()
        }
    }

    private func startPairingTimeout() {
        pairingTimeoutTimer?.invalidate()
        pairingTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isPaired else { return }
                NSLog("AndroidBridge: pairing timed out waiting for pair_confirmed")
                self.pendingPairingCode = nil
                KeychainManager.delete()
                self.isPaired = false
                self.lastError = "Pairing failed — try again"
                self.closeSocket()
                self.scheduleRetry()
            }
        }
    }

    // ------------------------------------------------------------ inbound

    private func beginHandshake() {
        handshaking = true
        handshakeTimeoutTimer?.invalidate()
        handshakeTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.handshaking else { return }
                NSLog("AndroidBridge: handshake timed out; resetting socket")
                self.closeSocket()
                self.scheduleRetry()
            }
        }

        if let token = KeychainManager.load() {
            NSLog("AndroidBridge: sending auth token")
            send(
                type: .auth,
                fields: ["token": token, "mac_name": Self.localizedName]
            )
        } else if let code = pendingPairingCode {
            NSLog("AndroidBridge: sending pairing code")
            send(type: .pair, fields: ["code": code, "mac_name": Self.localizedName])
        }
    }

    private func route(_ json: [String: Any]) {
        // Reset reconnect backoff on any inbound packet (spec §2.2).
        retries = 0
        switch Packet.type(json) {

        case PacketType.pairOk.rawValue:
            let reported = Packet.string(json, "cert_sha256")
            let observed = ConnectionTrust.shared.lastSeenFingerprint()
            if !reported.isEmpty, let observed, reported != observed {
                NSLog("AndroidBridge: pair_ok fingerprint mismatch reported=\(reported) observed=\(observed)")
                pairingTimeoutTimer?.invalidate()
                pairingTimeoutTimer = nil
                lastError = "Pairing failed — try again"
                KeychainManager.delete()
                isPaired = false
                closeSocket()
                scheduleRetry()
                return
            }

            let token = Packet.string(json, "token")
            if !token.isEmpty {
                let savedToken = KeychainManager.save(token: token)
                var savedFp = true
                if let observed {
                    savedFp = KeychainManager.save(fingerprint: observed)
                }
                NSLog("AndroidBridge: pair_ok savedToken=\(savedToken) savedFp=\(savedFp)")
                pendingPairingCode = nil
            }

            let name = Packet.string(json, "phone_name")
            if !name.isEmpty {
                phoneName = name
                UserDefaults.standard.set(name, forKey: Self.phoneNameKey)
            }
            ingestAgentHints(from: json)
            return

        case PacketType.pairConfirmed.rawValue:
            pairingTimeoutTimer?.invalidate()
            pairingTimeoutTimer = nil
            pendingPairingCode = nil
            lastError = nil

            let name = Packet.string(json, "phone_name")
            if !name.isEmpty {
                phoneName = name
                UserDefaults.standard.set(name, forKey: Self.phoneNameKey)
            }

            isPaired = true
            onPaired?()
            promote(description: "LAN · paired")
            ingestAgentHints(from: json)
            syncCastStateOrRestartWebRtc()
            NSLog("AndroidBridge: pair_confirmed received for \(phoneName)")
            return

        case PacketType.rtcOffer.rawValue,
             PacketType.rtcAnswer.rawValue,
             PacketType.rtcCandidate.rawValue:
            webRtc.handle(json)
            return

        case PacketType.linkPong.rawValue:
            LinkKeepAlive.shared.notePong(json)
            return

        default:
            break
        }

        if Packet.type(json) == PacketType.status.rawValue {
            promote(description: Packet.string(json, "detail"))
            ingestAgentHints(from: json)
            syncCastStateOrRestartWebRtc()
            return
        }

        onPacket?(json)
    }

    func handle(_ json: [String: Any]) {
        webRtc.handle(json)
    }

    private func ingestAgentHints(from json: [String: Any]) {
        if let port = (json["agentPort"] as? NSNumber)?.intValue, port > 0 {
            phoneAgentPort = port
        }
        if let hosts = json["lanHosts"] as? [String], !hosts.isEmpty {
            phoneLanHosts = hosts
        }
        TransferEngine.shared.updateWirelessAgentHint(
            primaryHost: endpoint?.host,
            lanHosts: phoneLanHosts,
            port: phoneAgentPort
        )
    }

    private static let phoneNameKey = "phone_name"

    static var localizedName: String {
        Host.current().localizedName ?? "Mac"
    }

    private static func defaultIPv4Gateway() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "com.androidbridge.mac" as CFString, nil, nil),
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString)
                as? [String: Any],
              let router = dict["Router"] as? String,
              !router.isEmpty else {
            return nil
        }
        return router
    }
}

// MARK: - Starscream delegate

extension ConnectionManager: WebSocketDelegate {

    private enum SafeSocketEvent: Sendable {
        case connected
        case text(String)
        case binary(Data)
        case closed
    }

    nonisolated func didReceive(event: WebSocketEvent, client: any WebSocketClient) {
        let clientID = ObjectIdentifier(client as AnyObject)
        let mapped: SafeSocketEvent?
        switch event {
        case .connected:
            mapped = .connected
        case .text(let string):
            mapped = .text(string)
        case .binary(let data):
            mapped = .binary(data)
        case .disconnected, .error, .cancelled, .peerClosed:
            mapped = .closed
        default:
            mapped = nil
        }
        guard let mapped else { return }
        Task { @MainActor in
            self.apply(mapped, from: clientID)
        }
    }

    @MainActor
    private func apply(_ event: SafeSocketEvent, from clientID: ObjectIdentifier) {
        guard let activeSocket = socket, ObjectIdentifier(activeSocket as AnyObject) == clientID else {
            return
        }
        switch event {
        case .connected:
            beginHandshake()
            retries = 0

        case .text(let string):
            recordDownloadBytes(string.utf8.count)
            guard let data = string.data(using: .utf8),
                  let json = PacketRouter.parse(data) else { return }
            route(json)

        case .binary(let data):
            recordDownloadBytes(data.count)
            onBinary?(data)

        case .closed:
            let wasConnected: Bool
            if case .connected = state { wasConnected = true } else { wasConnected = false }
            closeSocket()
            if wasConnected {
                state = .searching
            }
            scheduleRetry()
        }
    }
}

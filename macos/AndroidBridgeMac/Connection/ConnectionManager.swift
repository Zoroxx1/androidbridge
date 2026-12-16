import AppKit
import Combine
import Foundation
import Network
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

    private var socket: Starscream.WebSocket?
    private var endpoint: (host: String, port: Int)?
    var connectedHost: String? { endpoint?.host }
    private var retryTimer: Timer?
    private var reconnectDebounceTimer: Timer?
    private var statusPollTimer: Timer?
    private var pollPongTimeoutTimer: Timer?
    private var lastStatusPingSeq: Int = 0
    private var lastInboundPacketAt: Date?
    private var pairingTimeoutTimer: Timer?
    private var handshakeTimeoutTimer: Timer?
    private var speedTimer: Timer?
    private var retries = 0
    private var pendingPairingCode: String?
    private var handshaking = false

    private var uploadBytesWindow: Int = 0
    private var downloadBytesWindow: Int = 0
    private var adbObservers: [NSObjectProtocol] = []
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var lastPathSatisfied: Bool?
    private var tryingAdbControlForward = false

    private init() {
        isPaired = KeychainManager.isPaired
        let cached = Self.loadCachedEndpoint()
        if let cached {
            endpoint = (cached.host, cached.port)
        }
        let storedPhoneName = UserDefaults.standard.string(forKey: Self.phoneNameKey)
        if let storedPhoneName, !storedPhoneName.isEmpty {
            phoneName = storedPhoneName
        } else if let cached, !cached.name.isEmpty {
            phoneName = cached.name
        } else {
            phoneName = "Android phone"
        }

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

        let onTrigger: @Sendable (Notification) -> Void = { note in
            let name = note.name.rawValue
            Task { @MainActor in
                ConnectionManager.shared.attemptReconnect(reason: name)
            }
        }
        let wsNC = NSWorkspace.shared.notificationCenter
        lifecycleObservers = [
            wsNC.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: onTrigger),
            wsNC.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main, using: onTrigger),
            nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: onTrigger),
        ]

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let satisfied = (path.status == .satisfied)
            Task { @MainActor in
                ConnectionManager.shared.handlePathTransition(satisfied: satisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.androidbridge.pathmonitor", qos: .utility))
        pathMonitor = monitor

        LinkKeepAlive.shared.registerHarnessObserverIfNeeded()

        mdns.onResolved = { [weak self] host, port in
            Task { @MainActor in
                guard let self else { return }
                let sameEndpoint = self.endpoint?.host == host && self.endpoint?.port == port
                self.endpoint = (host, port)
                self.persistEndpointIfPaired(host: host, port: port)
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
        startStatusPollTimerIfNeeded()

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

    private func handlePathTransition(satisfied: Bool) {
        let prev = lastPathSatisfied
        lastPathSatisfied = satisfied
        if satisfied && prev != true {
            // Network interface changed (e.g. Wi-Fi → Hotspot): tear down WebRTC
            // so stale ICE candidates don't leak sockets on the old interface.
            webRtc.stop()
            attemptReconnect(reason: "nwpath-satisfied")
        } else if !satisfied && prev == true {
            // Lost connectivity: stop WebRTC to release its UDP/TCP sockets.
            webRtc.stop()
        }
    }

    /// Debounced 2s reconnect entry point shared across wake, foreground, and path change triggers.
    func attemptReconnect(reason: String) {
        guard state != .idle else { return }
        if case .connected = state { return }
        if ScreenMirrorWindow.shared.isCastActive { return }

        reconnectDebounceTimer?.invalidate()
        reconnectDebounceTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .searching, self.socket == nil else { return }
                guard !ScreenMirrorWindow.shared.isCastActive else { return }
                NSLog("AndroidBridge: attemptReconnect(\(reason))")
                self.mdns.stop()
                self.mdns.start()
                if let cached = self.endpoint {
                    self.connectSocket(host: cached.host, port: cached.port)
                } else {
                    self.tryNextFallbackEndpoint()
                }
            }
        }
    }

    private func startStatusPollTimerIfNeeded() {
        guard statusPollTimer == nil else { return }
        statusPollTimer = Timer.scheduledTimer(withTimeInterval: 20.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollStatus()
            }
        }
    }

    /// Verifies liveness with a `link_ping` (5s timeout) so the menu bar does not report a stale
    /// connection after a silent Wi-Fi drop, and kicks discovery if searching with a cached host.
    func pollStatus() {
        guard state != .idle, !ScreenMirrorWindow.shared.isCastActive else { return }
        if case .connected = state {
            guard endpoint != nil else { return }
            lastStatusPingSeq &+= 1
            let seq = lastStatusPingSeq
            let pingSentAt = Date()
            if send(type: .linkPing, fields: ["seq": seq, "t": Int(pingSentAt.timeIntervalSince1970 * 1000)]) {
                pollPongTimeoutTimer?.invalidate()
                pollPongTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, case .connected = self.state else { return }
                        if let lastRx = self.lastInboundPacketAt, lastRx >= pingSentAt {
                            return
                        }
                        NSLog("AndroidBridge: pollStatus 5s link_pong timeout; marking disconnected")
                        self.closeSocket()
                        self.state = .searching
                        self.scheduleRetry()
                    }
                }
            }
        } else if case .searching = state, socket == nil, retryTimer == nil {
            scheduleRetry()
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
        reconnectDebounceTimer?.invalidate()
        reconnectDebounceTimer = nil
        tryingAdbControlForward = false
        closeSocket()
        retries = 0
        state = .searching
        startStatusPollTimerIfNeeded()
        if !ScreenMirrorWindow.shared.isCastActive {
            mdns.stop()
            mdns.start()
            webRtc.start()
        }
        if let endpoint {
            connectSocket(host: endpoint.host, port: endpoint.port)
        } else {
            tryNextFallbackEndpoint()
        }
    }

    func stop() {
        retryTimer?.invalidate()
        retryTimer = nil
        reconnectDebounceTimer?.invalidate()
        reconnectDebounceTimer = nil
        statusPollTimer?.invalidate()
        statusPollTimer = nil
        pollPongTimeoutTimer?.invalidate()
        pollPongTimeoutTimer = nil
        pairingTimeoutTimer?.invalidate()
        pairingTimeoutTimer = nil
        speedTimer?.invalidate()
        speedTimer = nil
        closeSocket()
        mdns.stop()
        webRtc.stop()
        state = .idle
    }

    func unpair() {
        let sentUnpair = send(type: .unpair)
        pairingTimeoutTimer?.invalidate()
        pairingTimeoutTimer = nil
        pendingPairingCode = nil
        KeychainManager.delete()
        isPaired = false
        Self.clearCachedEndpoint()
        endpoint = nil
        UserDefaults.standard.removeObject(forKey: Self.phoneNameKey)
        phoneName = "Android phone"
        if sentUnpair {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                self?.reconnect()
            }
        } else {
            reconnect()
        }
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

        let newSocket = Starscream.WebSocket(request: request, certPinner: AndroidBridgePinner())
        newSocket.delegate = self
        socket = newSocket
        persistEndpointIfPaired(host: host, port: port)
        newSocket.connect()
    }

    private func closeSocket() {
        handshakeTimeoutTimer?.invalidate()
        handshakeTimeoutTimer = nil
        pollPongTimeoutTimer?.invalidate()
        pollPongTimeoutTimer = nil
        handshaking = false
        guard let current = socket else { return }
        socket = nil
        current.delegate = nil
        current.disconnect()
    }

    /// Sends `cast_state` to Android over the existing `:8765` WS (keeping SMS/Calls/Notifications
    /// strictly passive & alive) and pauses Bonjour mDNS browsing, WebRTC STUN/ICE probes, and
    /// aggressive reconnect loops while scrcpy is actively streaming.
    func notifyAndSetCastActive(_ active: Bool, dexMode: Bool, isWireless: Bool, displayId: Int = -1) {
        if case .connected = state {
            _ = send(type: .castState, fields: [
                "active": active,
                "dex": dexMode,
                "isWireless": isWireless,
                "pacerEnabled": FeatureFlags.isEnabled(FeatureFlags.castPacer),
                "display_id": displayId,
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

        let baseDelay: TimeInterval = retries < 12 ? 1.5 : 10.0
        let delay = baseDelay * Double.random(in: 0.8...1.2)
        retries += 1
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
        if KeychainManager.load() != nil {
            KeychainManager.delete()
            isPaired = false
        }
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
            if let current = endpoint {
                persistEndpointIfPaired(host: current.host, port: current.port)
            }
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
            pollPongTimeoutTimer?.invalidate()
            pollPongTimeoutTimer = nil
            LinkKeepAlive.shared.notePong(json)
            return

        default:
            break
        }

        if Packet.type(json) == PacketType.status.rawValue {
            promote(description: Packet.string(json, "detail"))
            ingestAgentHints(from: json)
            if let current = endpoint {
                persistEndpointIfPaired(host: current.host, port: current.port)
            }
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
    private static let cachedEndpointKey = "ab.lastEndpoint.v1"

    private struct CachedEndpoint: Codable, Sendable {
        let host: String
        let port: Int
        let name: String
        let lastSeen: Date
        let pairedAt: Date
    }

    private static func loadCachedEndpoint() -> CachedEndpoint? {
        guard let data = UserDefaults.standard.data(forKey: cachedEndpointKey) else { return nil }
        return try? JSONDecoder().decode(CachedEndpoint.self, from: data)
    }

    private static func clearCachedEndpoint() {
        UserDefaults.standard.removeObject(forKey: cachedEndpointKey)
    }

    private func persistEndpointIfPaired(host: String, port: Int) {
        guard isPaired || KeychainManager.isPaired else { return }
        guard !host.isEmpty, port > 0, host != "127.0.0.1" else { return }
        let now = Date()
        let priorPairedAt = Self.loadCachedEndpoint()?.pairedAt ?? now
        let record = CachedEndpoint(
            host: host,
            port: port,
            name: phoneName,
            lastSeen: now,
            pairedAt: priorPairedAt
        )
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: Self.cachedEndpointKey)
        }
    }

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
        case closed(code: UInt16?)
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
        case .disconnected(_, let code):
            mapped = .closed(code: code)
        case .error, .cancelled, .peerClosed:
            mapped = .closed(code: nil)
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
            retries = 0
            lastInboundPacketAt = Date()
            pollPongTimeoutTimer?.invalidate()
            pollPongTimeoutTimer = nil
            recordDownloadBytes(string.utf8.count)
            guard let data = string.data(using: .utf8),
                  let json = PacketRouter.parse(data) else { return }
            route(json)

        case .binary(let data):
            retries = 0
            lastInboundPacketAt = Date()
            recordDownloadBytes(data.count)
            onBinary?(data)

        case .closed(let code):
            let wasConnected: Bool
            if case .connected = state { wasConnected = true } else { wasConnected = false }
            closeSocket()
            if code == 4002 && pendingPairingCode == nil {
                NSLog("AndroidBridge: phone rejected auth token (4002); clearing stale Mac pairing")
                KeychainManager.delete()
                isPaired = false
                Self.clearCachedEndpoint()
                endpoint = nil
            }
            if wasConnected {
                state = .searching
            }
            scheduleRetry()
        }
    }
}

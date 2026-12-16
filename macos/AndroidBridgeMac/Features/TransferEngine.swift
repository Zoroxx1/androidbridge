import AppKit
import CryptoKit
import Darwin
import Foundation
import Network

struct AgentFileItem: Identifiable, Sendable, Equatable {
    var id: String { path }
    let name: String
    let path: String
    let isDir: Bool
    let size: Int64
    let mtime: Int64
    let mime: String
}

struct AgentStorageRoot: Sendable, Equatable {
    let label: String
    let path: String
}

struct AgentDragItem: Sendable, Equatable {
    let index: Int
    let name: String
    let mime: String
    let size: Int64
    let isDir: Bool
}

enum AgentFetchSource: Sendable {
    case path(String)
    case dragItem(dragId: String, index: Int)
}

/// Section 0 — Shared Mac transfer engine & framed TCP client (`127.0.0.1:7788` over `adb forward`).
///
/// - Re-establishes `adb forward tcp:7788 tcp:7788` automatically whenever the device reconnects.
/// - Binary framing: `[1 byte type][4 bytes BE len][payload]` (`0x01` JSON, `0x02` `[4 bytes BE id][chunk]`).
/// - One transfer queue with up to 3 concurrent transfers, resumable by `offset`, with `NSProgress`.
/// - Atomic temp-file write + rename on drop destination; folder tree recreation via `fetch_dir`.
/// - Disk-cached thumbnails in `~/Library/Caches/AndroidBridgeThumbs` keyed by `path + mtime`.
final class TransferEngine: @unchecked Sendable {

    enum ActiveTransportLane: String, Sendable {
        case disconnected = "Disconnected"
        case usbAdb = "USB / ADB"
        case wifiTls = "Wi-Fi TLS"
    }

    static let shared = TransferEngine()

    static let connectionStateDidChangeNotification = Notification.Name("AndroidBridgeTransferEngineConnectionChanged")
    static let adbDeviceDetectedNotification = Notification.Name("AndroidBridgeTransferEngineAdbDeviceDetected")

    private static let abstractSocketName = "com.androidbridge.agent.v2"
    private static let defaultWifiTlsPort: UInt16 = 7789
    private static let protocolVersion = 2
    private static let chunkSize = 256 * 1024
    private static let frameJSON: UInt8 = 0x01
    private static let frameBinary: UInt8 = 0x02

    private let ioQueue = DispatchQueue(label: "com.androidbridge.agent.io", qos: .userInitiated)
    private let transferSemaphore = DispatchSemaphore(value: 3)
    private let transferWorkQueue = DispatchQueue(label: "com.androidbridge.agent.transfers", qos: .userInitiated, attributes: .concurrent)

    private var connection: NWConnection?
    private var readBuffer = Data()
    private var readBufferConsumed: Int = 0
    private var isConnected = false
    private var isConnecting = false
    private var isAuthenticated = false
    private var pendingJSONFrames: [Data] = []
    private var pendingNotificationSyncAfterCast = false
    private var activeSerial: String = ""
    private var activeForwardPort: UInt16 = 0
    private var activeForwardSerial: String = ""
    private var pendingBootstrapToken: String = ""
    private var lastAttemptedAuthMode: String = ""
    private var forceBootstrapNextAttempt = false
    private var reconnectAttempt = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var agentReconnectWork: DispatchWorkItem?
    private var agentBackoffIndex = 0
    private var wifiAgentHosts: [String] = []
    private var wifiAgentPort: UInt16 = defaultWifiTlsPort
    private var wifiHostTryIndex = 0
    private var activeLaneCandidate: ActiveTransportLane = .disconnected
    private var activeWifiHost: String = ""

    var hasActiveDevice: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _hasActiveDevice
    }
    var currentActiveSerial: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentSerial
    }
    var activeTransportLane: ActiveTransportLane {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activeTransportLane
    }
    var isScrcpyActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isScrcpyActive
    }
    func setCastStreamActive(_ active: Bool) {
        setScrcpyActive(active)
    }

    private static func isWirelessSerial(_ serial: String) -> Bool {
        serial.contains(":") || serial.contains("_adb-tls")
    }

    func setScrcpyActive(_ active: Bool) {
        stateLock.lock()
        _isScrcpyActive = active
        stateLock.unlock()
        ioQueue.async {
            if active {
                self.trackerRetryWork?.cancel()
                self.trackerRetryWork = nil
                let oldTracker = self.trackerConnection
                self.trackerConnection = nil
                oldTracker?.cancel()
                self.agentReconnectWork?.cancel()
                self.agentReconnectWork = nil
                self.reconnectWorkItem?.cancel()
                self.reconnectWorkItem = nil
                self.wifiHostTryIndex = 0
                self.reconnectAttempt = 0
                // If TransferEngine is multiplexed over a wireless ADB forward, release it during
                // scrcpy so video/audio get 100% exclusive use of the wireless adbd socket, and
                // immediately switch to direct :7789 Wi-Fi TLS so Send-File / DragChip stays instant.
                let effectiveSerial = self.activeSerial.isEmpty ? self.currentActiveSerial : self.activeSerial
                let isWireless = Self.isWirelessSerial(effectiveSerial) || Self.isWirelessSerial(self.currentActiveSerial)
                if isWireless && self.activeLaneCandidate == .usbAdb {
                    let wasConnected = self.isConnected
                    let old = self.connection
                    self.connection = nil
                    old?.cancel()
                    self.isConnected = false
                    self.isConnecting = false
                    self.isAuthenticated = false
                    self.activeLaneCandidate = .disconnected
                    self.activeWifiHost = ""
                    self.pendingJSONFrames.removeAll(keepingCapacity: false)
                    self.readBuffer = Data()
                    self.readBufferConsumed = 0
                    self.stateLock.lock()
                    self._activeTransportLane = .disconnected
                    self.stateLock.unlock()
                    self.cleanupActiveForward()
                    if wasConnected {
                        self.notifyAgentDisconnected()
                    }
                    self.failInFlightWaiters(with: NSError(
                        domain: "AndroidBridge.Agent",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "Switched to Wi-Fi TLS for active cast"]
                    ))
                    if !self.tryOpenWifiTlsLane() {
                        self.isConnecting = false
                        if self.canUseWifiTlsLane {
                            self.scheduleAgentReconnect()
                        }
                    }
                } else if (isWireless || (effectiveSerial.isEmpty && self.canUseWifiTlsLane)) && !self.isConnected && !self.isConnecting {
                    if !self.tryOpenWifiTlsLane() {
                        self.isConnecting = false
                        if self.canUseWifiTlsLane {
                            self.scheduleAgentReconnect()
                        }
                    }
                }
            } else {
                self.wifiHostTryIndex = 0
                if self.pendingNotificationSyncAfterCast && self.isConnected && self.isAuthenticated {
                    self.pendingNotificationSyncAfterCast = false
                    self.sendJSON(["type": "sync_notifications"])
                    self.sendJSON(["type": "ensure_overlays"])
                }
                if self.isStarted && !self.isAsleep && self.trackerConnection == nil {
                    self.trackerBackoffIndex = 0
                    self.startAdbDeviceTracker()
                }
                if self.isStarted && !self.isAsleep && !self.isConnected && !self.isConnecting && (self.hasActiveDevice || self.canUseWifiTlsLane) {
                    self.agentBackoffIndex = 0
                    self.scheduleAgentReconnect()
                }
            }
        }
    }
    private var _hasActiveDevice = false
    private var _currentSerial: String = ""
    private var _activeTransportLane: ActiveTransportLane = .disconnected
    private var _isScrcpyActive = false
    private var activeControlForwardPort: UInt16 = 0
    private var activeControlForwardSerial: String = ""
    private var trackerConnection: NWConnection?
    private var trackerBuffer = Data()
    private var trackerBufferConsumed: Int = 0
    private var trackerExpectingOKAY = true
    private var trackerRetryWork: DispatchWorkItem?
    private var trackerBackoffIndex = 0
    private var didKickAdbServer = false
    private var isStarted = false
    private var isAsleep = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var nextRequestId: Int32 = 100

    private let stateLock = NSLock()
    private var listWaiters: [Int32: (Result<([AgentFileItem], [AgentStorageRoot], Bool), Error>) -> Void] = [:]
    private var thumbWaiters: [Int32: ThumbRequestState] = [:]
    private var fetchWaiters: [Int32: FetchRequestState] = [:]
    private var pushWaiters: [Int32: (Result<String, Error>) -> Void] = [:]
    private var searchWaiters: [Int32: SearchRequestState] = [:]

    // Drag bridge callbacks (Part 1)
    var onDragStarted: (@Sendable (_ dragId: String, _ mimeTypes: [String], _ estimatedCount: Int, _ dropNormX: Double, _ dropNormY: Double, _ displayId: Int, _ displayWidth: Int, _ displayHeight: Int) -> Void)?
    var onDragPayload: (@Sendable (_ dragId: String, _ items: [AgentDragItem], _ countSource: String, _ found: Bool, _ reason: String, _ reportedCount: Int, _ resolvedCount: Int, _ folderCount: Int) -> Void)?
    var onDragEnded: (@Sendable (_ dragId: String, _ success: Bool) -> Void)?
    var onCaptureArmed: (@Sendable (_ dragId: String, _ armed: Bool) -> Void)?
    var onAgentStatus: (@Sendable (_ canDrawOverlays: Bool) -> Void)?
    var onConnectionChanged: (@Sendable (_ connected: Bool, _ deviceName: String) -> Void)?

    private final class ThumbRequestState {
        var buffer = Data()
        let completion: (Data?) -> Void
        init(completion: @escaping (Data?) -> Void) { self.completion = completion }
    }

    private final class FetchRequestState {
        let isDirRequest: Bool
        let destinationURL: URL
        let tempURL: URL?
        let progress: Progress
        var currentHandle: FileHandle?
        var currentFileURL: URL?
        var currentPartURL: URL?
        var bytesWritten: Int64 = 0
        var expectedSize: Int64 = 0
        var isCancelled = false
        let startedAt = Date()
        let completion: (Error?) -> Void

        init(isDirRequest: Bool, destinationURL: URL, tempURL: URL?, progress: Progress, completion: @escaping (Error?) -> Void) {
            self.isDirRequest = isDirRequest
            self.destinationURL = destinationURL
            self.tempURL = tempURL
            self.progress = progress
            self.completion = completion
        }
    }

    private final class SearchRequestState {
        let onBatch: ([AgentFileItem]) -> Void
        let onDone: () -> Void
        init(onBatch: @escaping ([AgentFileItem]) -> Void, onDone: @escaping () -> Void) {
            self.onBatch = onBatch
            self.onDone = onDone
        }
    }

    private init() {}

    // ------------------------------------------------------------- Lifecycle & Auto-Forward

    func start() {
        ioQueue.async {
            guard !self.isStarted else { return }
            self.isStarted = true
            self.installSleepWakeObservers()
            self.startAdbDeviceTracker()
        }
    }

    /// Part 5A + Hotspot Safeguard 5.1: Accepts the phone's active control host and full `lanHosts`
    /// list (`swlan0` hotspot + `wlan0`) so TransferEngine can connect over pin-verified Wi-Fi TLS :7789
    /// with zero USB cable or ADB forward required.
    func updateWirelessAgentHint(primaryHost: String?, lanHosts: [String], port: Int = 7789) {
        var ordered: [String] = []
        func appendIfValid(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
            guard trimmed != "127.0.0.1" else { return }
            var addr = in_addr()
            guard trimmed.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return }
            if !ordered.contains(trimmed) {
                ordered.append(trimmed)
            }
        }
        appendIfValid(primaryHost)
        for host in lanHosts {
            appendIfValid(host)
        }
        let resolvedHosts = ordered
        let resolvedPort = UInt16(clamping: port > 0 ? port : Int(Self.defaultWifiTlsPort))
        ioQueue.async {
            self.wifiAgentHosts = resolvedHosts
            self.wifiAgentPort = resolvedPort
            self.wifiHostTryIndex = 0
            if self.isStarted && !self.isAsleep && !self.isConnected && !self.isConnecting && !resolvedHosts.isEmpty {
                if self.isScrcpyActive {
                    if self.canUseWifiTlsLane {
                        _ = self.tryOpenWifiTlsLane()
                    }
                } else {
                    self.ensureConnected()
                }
            }
        }
    }

    func updatePreferredSerial(_ serial: String) {
        ioQueue.async {
            guard !serial.isEmpty else { return }
            let serialChanged = (self.activeSerial != serial)
            if serialChanged {
                self.activeSerial = serial
                self.stateLock.lock(); self._currentSerial = serial; self.stateLock.unlock()
            }
            // RC-POSTSET-5: Never tear down a working direct :7789 Wi-Fi TLS connection to replace it
            // with an adbd-multiplexed forward, and never spawn am start-foreground-service mid-cast.
            if self.isConnected && self.activeLaneCandidate == .wifiTls {
                return
            }
            if self.isScrcpyActive {
                if !self.isConnected && !self.isConnecting && !self.isAsleep && Self.isWirelessSerial(serial) {
                    _ = self.tryOpenWifiTlsLane()
                }
                return
            }
            if serialChanged && (self.isConnected || self.isConnecting) {
                let old = self.connection
                self.connection = nil
                old?.cancel()
                self.isConnected = false
                self.isConnecting = false
                self.isAuthenticated = false
                self.cleanupActiveForward()
            }
            if !self.isConnected && !self.isConnecting && !self.isAsleep {
                self.ensureConnected(explicitSerial: serial)
            }
        }
    }

    func stop() {
        ioQueue.async {
            self.isStarted = false
            self.removeSleepWakeObservers()
            self.trackerRetryWork?.cancel()
            self.trackerRetryWork = nil
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.agentReconnectWork?.cancel()
            self.agentReconnectWork = nil
            self.reconnectAttempt = 0
            self.agentBackoffIndex = 0
            self.trackerConnection?.cancel()
            self.trackerConnection = nil
            let old = self.connection
            self.connection = nil
            old?.cancel()
            self.isConnected = false
            self.isConnecting = false
            self.isAuthenticated = false
            self.cleanupActiveForward()
            self.cleanupControlForward()
        }
    }

    private func installSleepWakeObservers() {
        guard workspaceObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let sleepObs = ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            guard let engine = self else { return }
            engine.ioQueue.async {
                engine.isAsleep = true
                engine.trackerRetryWork?.cancel()
                engine.trackerRetryWork = nil
                engine.reconnectWorkItem?.cancel()
                engine.reconnectWorkItem = nil
                engine.agentReconnectWork?.cancel()
                engine.agentReconnectWork = nil
                engine.trackerConnection?.cancel()
                engine.trackerConnection = nil
            }
        }
        let wakeObs = ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let engine = self else { return }
            engine.ioQueue.async {
                engine.isAsleep = false
                engine.trackerBackoffIndex = 0
                if engine.isStarted {
                    engine.startAdbDeviceTracker()
                }
            }
        }
        workspaceObservers = [sleepObs, wakeObs]
    }

    private func removeSleepWakeObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { ws.removeObserver(obs) }
        workspaceObservers.removeAll()
    }

    /// BAT-03: Event-driven ADB device tracking over persistent TCP 127.0.0.1:5037 (`host:track-devices`),
    /// eliminating 4-second `adb devices` process spawning.
    private func startAdbDeviceTracker() {
        guard isStarted, !isAsleep else { return }
        trackerRetryWork?.cancel()
        trackerRetryWork = nil
        trackerConnection?.cancel()
        trackerBuffer = Data()
        trackerBufferConsumed = 0
        trackerExpectingOKAY = true

        guard let port = NWEndpoint.Port(rawValue: 5037) else { return }
        let conn = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        trackerConnection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.trackerBackoffIndex = 0
                self.didKickAdbServer = false
                let cmd = Data("0012host:track-devices".utf8)
                conn.send(content: cmd, completion: .contentProcessed { [weak self] err in
                    if err != nil {
                        self?.scheduleTrackerReconnect()
                    } else {
                        self?.receiveTrackerNext(conn)
                    }
                })
            case .failed, .cancelled:
                if self.trackerConnection === conn {
                    self.trackerConnection = nil
                    self.scheduleTrackerReconnect()
                }
            default:
                break
            }
        }
        conn.start(queue: ioQueue)
    }

    private func receiveTrackerNext(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, self.trackerConnection === conn else { return }
            if let data, !data.isEmpty {
                self.maybeCompactTrackerBuffer()
                self.trackerBuffer.append(data)
                self.drainTrackerBuffer()
            }
            if isComplete || error != nil {
                conn.cancel()
            } else {
                self.receiveTrackerNext(conn)
            }
        }
    }

    private func maybeCompactTrackerBuffer() {
        if trackerBufferConsumed >= 65_536 || trackerBufferConsumed > trackerBuffer.count / 2 {
            trackerBuffer = Data(trackerBuffer[trackerBufferConsumed...])
            trackerBufferConsumed = 0
        }
    }

    private func drainTrackerBuffer() {
        if trackerExpectingOKAY {
            guard trackerBuffer.count >= trackerBufferConsumed + 4 else { return }
            let status = String(data: trackerBuffer[trackerBufferConsumed..<trackerBufferConsumed + 4], encoding: .utf8) ?? ""
            trackerBufferConsumed += 4
            trackerExpectingOKAY = false
            guard status == "OKAY" else {
                trackerConnection?.cancel()
                return
            }
            maybeCompactTrackerBuffer()
        }
        while trackerBuffer.count >= trackerBufferConsumed + 4 {
            let lenHex = String(data: trackerBuffer[trackerBufferConsumed..<trackerBufferConsumed + 4], encoding: .utf8) ?? ""
            guard let payloadLen = Int(lenHex, radix: 16), payloadLen >= 0 else {
                trackerConnection?.cancel()
                return
            }
            guard trackerBuffer.count >= trackerBufferConsumed + 4 + payloadLen else { break }
            let payload = Data(trackerBuffer[trackerBufferConsumed + 4 ..< trackerBufferConsumed + 4 + payloadLen])
            trackerBufferConsumed += 4 + payloadLen
            let text = String(data: payload, encoding: .utf8) ?? ""
            handleTrackedDevicesPayload(text)
            maybeCompactTrackerBuffer()
        }
    }

    private func handleTrackedDevicesPayload(_ text: String) {
        let online = text.split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard parts.count >= 2, parts[1] == "device" else { return nil }
            return String(parts[0])
        }
        if online.isEmpty {
            stateLock.lock()
            _hasActiveDevice = false
            _currentSerial = ""
            let currentLane = _activeTransportLane
            stateLock.unlock()
            cleanupActiveForward()
            cleanupControlForward()
            if currentLane == .usbAdb || (isConnecting && activeLaneCandidate == .usbAdb) {
                reconnectWorkItem?.cancel()
                reconnectWorkItem = nil
                agentReconnectWork?.cancel()
                agentReconnectWork = nil
                connection?.cancel()
            } else if !isConnected && !isConnecting && !wifiAgentHosts.isEmpty {
                if isScrcpyActive {
                    if canUseWifiTlsLane {
                        _ = tryOpenWifiTlsLane()
                    }
                } else {
                    ensureConnected()
                }
            }
            return
        }
        let chosen = (!activeSerial.isEmpty && online.contains(activeSerial)) ? activeSerial : online[0]
        stateLock.lock()
        _hasActiveDevice = true
        _currentSerial = chosen
        stateLock.unlock()
        reconnectAttempt = 0
        agentBackoffIndex = 0
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.adbDeviceDetectedNotification, object: nil, userInfo: ["serial": chosen])
        }
        if !isConnected && !isConnecting {
            if isScrcpyActive {
                if canUseWifiTlsLane {
                    _ = tryOpenWifiTlsLane()
                }
            } else {
                ensureConnected(explicitSerial: chosen)
            }
        }
    }

    private func scheduleTrackerReconnect() {
        guard isStarted, !isAsleep, !isScrcpyActive else { return }
        if !didKickAdbServer {
            didKickAdbServer = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                _ = self?.runAdb(["start-server"])
            }
        }
        let delays: [TimeInterval] = [2, 5, 15, 60]
        let delay = delays[min(trackerBackoffIndex, delays.count - 1)]
        trackerBackoffIndex = min(trackerBackoffIndex + 1, delays.count - 1)
        trackerRetryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.startAdbDeviceTracker()
        }
        trackerRetryWork = work
        ioQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var canUseWifiTlsLane: Bool {
        !wifiAgentHosts.isEmpty && KeychainManager.load() != nil && KeychainManager.loadFingerprint() != nil
    }

    private func scheduleAgentReconnect() {
        // RC-LAG60: Pause background ADB reconnects while Mirror/DeX is streaming.
        // During wireless cast, cycle :7789 Wi-Fi TLS hosts with backoff (never ADB).
        guard isStarted, !isAsleep, (hasActiveDevice || canUseWifiTlsLane), !isConnected, !isConnecting else { return }
        if isScrcpyActive && !canUseWifiTlsLane { return }
        let delays: [TimeInterval] = [2.0, 5.0, 15.0, 60.0]
        let delay = delays[min(agentBackoffIndex, delays.count - 1)]
        agentBackoffIndex = min(agentBackoffIndex + 1, delays.count - 1)
        agentReconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isStarted, !self.isAsleep, !self.isConnected, !self.isConnecting else { return }
            if self.isScrcpyActive {
                guard self.canUseWifiTlsLane else { return }
                if self.wifiHostTryIndex >= self.wifiAgentHosts.count {
                    self.wifiHostTryIndex = 0
                }
                if !self.tryOpenWifiTlsLane() {
                    self.isConnecting = false
                    self.scheduleAgentReconnect()
                }
            } else {
                guard self.hasActiveDevice || self.canUseWifiTlsLane else { return }
                self.ensureConnected(explicitSerial: self.activeSerial.isEmpty ? nil : self.activeSerial)
            }
        }
        agentReconnectWork = work
        ioQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func ensureConnected(explicitSerial: String? = nil) {
        if isConnected || isConnecting { return }
        isConnecting = true
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        agentReconnectWork?.cancel()
        agentReconnectWork = nil
        if isScrcpyActive {
            let fallbackSerial = !activeSerial.isEmpty ? activeSerial : (!currentActiveSerial.isEmpty ? currentActiveSerial : nil)
            if let serial = explicitSerial ?? fallbackSerial {
                activeSerial = serial
                stateLock.lock()
                _hasActiveDevice = true
                _currentSerial = serial
                stateLock.unlock()
                if !Self.isWirelessSerial(serial), let port = establishAdbForward(serial: serial) {
                    activeLaneCandidate = .usbAdb
                    activeWifiHost = ""
                    openTCPConnection(port: port)
                    return
                }
            }
            if tryOpenWifiTlsLane() {
                return
            }
            isConnecting = false
            if canUseWifiTlsLane {
                scheduleAgentReconnect()
            }
            return
        }
        if let serial = explicitSerial ?? resolveOnlineSerial() {
            activeSerial = serial
            stateLock.lock()
            _hasActiveDevice = true
            _currentSerial = serial
            stateLock.unlock()
            seedWifiHostFromSerialIfNeeded()
            let isWirelessSerial = Self.isWirelessSerial(serial)
            // RC-POSTSET-5: On wireless ADB, prefer direct :7789 Wi-Fi TLS first so TransferEngine
            // traffic stays completely off scrcpy's shared wireless adbd socket.
            if isWirelessSerial && canUseWifiTlsLane && tryOpenWifiTlsLane() {
                return
            }
            if let port = establishAdbForward(serial: serial) {
                activeLaneCandidate = .usbAdb
                activeWifiHost = ""
                openTCPConnection(port: port)
                return
            }
        }
        if tryOpenWifiTlsLane() {
            return
        }
        isConnecting = false
        if hasActiveDevice || canUseWifiTlsLane {
            scheduleAgentReconnect()
        }
    }

    private func seedWifiHostFromSerialIfNeeded() {
        if wifiAgentHosts.isEmpty, let ip = activeWirelessHostIPv4() {
            wifiAgentHosts = [ip]
        }
    }

    private func tryOpenWifiTlsLane() -> Bool {
        seedWifiHostFromSerialIfNeeded()
        guard canUseWifiTlsLane,
              NWEndpoint.Port(rawValue: wifiAgentPort) != nil,
              let fp = KeychainManager.loadFingerprint(), !fp.isEmpty else {
            return false
        }
        let host = wifiAgentHosts[wifiHostTryIndex % wifiAgentHosts.count]
        wifiHostTryIndex += 1
        isConnecting = true
        activeLaneCandidate = .wifiTls
        activeWifiHost = host
        openWifiTLSConnection(host: host, port: wifiAgentPort)
        return true
    }

    private func resolveOnlineSerial() -> String? {
        let out = runAdb(["devices"])
        let online = out.split(separator: "\n").dropFirst().compactMap { line -> String? in
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard parts.count >= 2, parts[1] == "device" else { return nil }
            return String(parts[0])
        }
        if !activeSerial.isEmpty, online.contains(activeSerial) {
            return activeSerial
        }
        return online.first
    }

    /// FIX-RC2-6: If the active ADB serial is a wireless IPv4:port (e.g. `10.58.155.68:5555`), return the IPv4 host.
    func activeWirelessHostIPv4() -> String? {
        let serial = currentActiveSerial
        guard !serial.isEmpty else { return nil }
        let parts = serial.split(separator: ":")
        guard parts.count == 2 else { return nil }
        let host = String(parts[0])
        var addr = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
        return host
    }

    /// FIX-RC2-6 & RC-LAG30-1: Opens (or reuses) an ephemeral ADB loopback forward to :8765.
    /// Must be called off the main thread.
    func establishControlTlsForward() -> Int? {
        guard hasActiveDevice else { return nil }
        let serial = currentActiveSerial
        guard !serial.isEmpty else { return nil }
        stateLock.lock()
        let existingPort = activeControlForwardPort
        let existingSerial = activeControlForwardSerial
        stateLock.unlock()
        if existingPort > 0 && existingSerial == serial {
            return Int(existingPort)
        }
        cleanupControlForward()
        let res = runAdb(["-s", serial, "forward", "tcp:0", "tcp:8765"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(res.split(whereSeparator: { $0.isWhitespace }).first ?? ""), port > 0 else {
            NSLog("AndroidBridge/TransferEngine: control TLS forward failed: \(res)")
            return nil
        }
        stateLock.lock()
        activeControlForwardPort = port
        activeControlForwardSerial = serial
        stateLock.unlock()
        return Int(port)
    }

    func cleanupControlForward() {
        stateLock.lock()
        let port = activeControlForwardPort
        let serial = activeControlForwardSerial
        activeControlForwardPort = 0
        activeControlForwardSerial = ""
        stateLock.unlock()
        guard port > 0, !serial.isEmpty else { return }
        _ = runAdb(["-s", serial, "forward", "--remove", "tcp:\(port)"])
    }

    private static func randomHex32() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacSha256Hex(key: String, message: String) -> String {
        let sym = SymmetricKey(data: Data(key.utf8))
        let sig = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: sym)
        return sig.map { String(format: "%02x", $0) }.joined()
    }

    private func cleanupActiveForward() {
        guard activeForwardPort > 0, !activeForwardSerial.isEmpty else { return }
        let port = activeForwardPort
        let serial = activeForwardSerial
        activeForwardPort = 0
        activeForwardSerial = ""
        _ = runAdb(["-s", serial, "forward", "--remove", "tcp:\(port)"])
    }

    /// RC-LAG30-2: Reuses the cached forward port when the serial hasn't changed, eliminating
    /// periodic `adb forward --remove` + `adb forward` churn on the shared wireless adbd socket.
    private func establishAdbForward(serial: String) -> UInt16? {
        if activeForwardPort > 0 && activeForwardSerial == serial {
            return activeForwardPort
        }
        cleanupActiveForward()
        let token = Self.randomHex32()
        pendingBootstrapToken = token
        _ = runAdb([
            "-s", serial, "shell", "am", "start-foreground-service",
            "-n", "com.androidbridge/.service.BridgeAgentService",
            "--es", "usb_bootstrap_token", token,
        ])
        let res = runAdb(["-s", serial, "forward", "tcp:0", "localabstract:\(Self.abstractSocketName)"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(res.split(whereSeparator: { $0.isWhitespace }).first ?? ""), port > 0 else {
            NSLog("AndroidBridge/TransferEngine: ephemeral adb forward failed: \(res)")
            return nil
        }
        activeForwardPort = port
        activeForwardSerial = serial
        return port
    }

    /// Single-daemon binary resolution order matching ScrcpyEnvironment.
    nonisolated static func resolveAdbPath() -> String {
        ScrcpyEnvironment.resolveAdbPath() ?? "/opt/homebrew/bin/adb"
    }

    nonisolated static func resolveScrcpyPath() -> String {
        ScrcpyEnvironment.resolveScrcpyPath() ?? "/opt/homebrew/bin/scrcpy"
    }

    private func runAdb(_ args: [String]) -> String {
        let adbPath = Self.resolveAdbPath()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adbPath)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["ADB"] = adbPath
        env["ADB_BURST_MODE"] = "1"
        p.environment = env
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
            try p.run()
        } catch {
            return "error: \(error.localizedDescription)"
        }
        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ d: Data) { lock.lock(); value = d; lock.unlock() }
            func get() -> Data { lock.lock(); defer { lock.unlock() }; return value }
        }
        let group = DispatchGroup()
        let outData = DataBox()
        let errData = DataBox()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData.set(out.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData.set(err.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        p.waitUntilExit()
        group.wait()
        let s1 = String(data: outData.get(), encoding: .utf8) ?? ""
        let s2 = String(data: errData.get(), encoding: .utf8) ?? ""
        return s1 + s2
    }

    private func openTCPConnection(port: UInt16) {
        if let old = connection {
            connection = nil
            old.cancel()
        }
        readBuffer = Data()
        readBufferConsumed = 0
        isAuthenticated = false

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            isConnecting = false
            return
        }
        let conn = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        connection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.connection === conn else { return }
            switch state {
            case .ready:
                NSLog("AndroidBridge/TransferEngine: TCP connected on ephemeral 127.0.0.1:\(port), awaiting challenge")
                self.receiveNext(on: conn)
            case .failed(let err):
                NSLog("AndroidBridge/TransferEngine: TCP failed: \(err.localizedDescription)")
                self.handleDisconnect(for: conn)
            case .cancelled:
                self.handleDisconnect(for: conn)
            default:
                break
            }
        }
        conn.start(queue: ioQueue)
    }

    /// Part 5A: Pin-verified Wi-Fi TLS client to `BridgeAgentService` (:7789).
    private func openWifiTLSConnection(host: String, port: UInt16) {
        if let old = connection {
            connection = nil
            old.cancel()
        }
        readBuffer = Data()
        readBufferConsumed = 0
        isAuthenticated = false

        guard let nwPort = NWEndpoint.Port(rawValue: port), let pinnedFp = KeychainManager.loadFingerprint(), !pinnedFp.isEmpty else {
            isConnecting = false
            return
        }
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, secTrust, completion in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
                completion(false)
                return
            }
            let observed = ConnectionTrust.fingerprint(of: leaf)
            let ok = observed == pinnedFp
            if !ok {
                NSLog("AndroidBridge/TransferEngine: Wi-Fi TLS pin mismatch observed=\(observed)")
            }
            completion(ok)
        }, ioQueue)

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.connection === conn else { return }
            switch state {
            case .ready:
                NSLog("AndroidBridge/TransferEngine: Wi-Fi TLS connected to \(host):\(port), awaiting challenge")
                self.receiveNext(on: conn)
            case .failed(let err):
                NSLog("AndroidBridge/TransferEngine: Wi-Fi TLS failed (\(host):\(port)): \(err.localizedDescription)")
                self.handleDisconnect(for: conn)
            case .cancelled:
                self.handleDisconnect(for: conn)
            default:
                break
            }
        }
        conn.start(queue: ioQueue)
    }

    private func handleDisconnect(for conn: NWConnection? = nil) {
        if let conn, self.connection !== conn {
            conn.cancel()
            return
        }
        let closingConn = conn ?? self.connection
        self.connection = nil
        closingConn?.cancel()
        let wasAuthenticated = isAuthenticated
        let wasConnected = isConnected
        isConnected = false
        isConnecting = false
        isAuthenticated = false
        activeLaneCandidate = .disconnected
        activeWifiHost = ""
        stateLock.lock()
        _activeTransportLane = .disconnected
        stateLock.unlock()
        readBuffer = Data()
        readBufferConsumed = 0

        let canRetry = hasActiveDevice || canUseWifiTlsLane
        if isStarted && !isAsleep {
            if isScrcpyActive {
                if !wasAuthenticated && canUseWifiTlsLane && wifiHostTryIndex < wifiAgentHosts.count {
                    let graceDelays: [TimeInterval] = [0.25, 0.5, 1.0, 2.0]
                    let delay = graceDelays[min(reconnectAttempt, graceDelays.count - 1)]
                    reconnectAttempt += 1
                    reconnectWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.isStarted, !self.isAsleep, self.isScrcpyActive, !self.isConnected, !self.isConnecting else { return }
                        if !self.tryOpenWifiTlsLane() {
                            self.isConnecting = false
                            self.scheduleAgentReconnect()
                        }
                    }
                    reconnectWorkItem = work
                    ioQueue.asyncAfter(deadline: .now() + delay, execute: work)
                    return
                }
            } else if !wasAuthenticated && canRetry && reconnectAttempt < 4 {
                let graceDelays: [TimeInterval] = [0.25, 0.5, 1.0, 2.0]
                let delay = graceDelays[min(reconnectAttempt, graceDelays.count - 1)]
                reconnectAttempt += 1
                reconnectWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isStarted, !self.isAsleep, !self.isScrcpyActive, (self.hasActiveDevice || self.canUseWifiTlsLane) else { return }
                    self.ensureConnected(explicitSerial: self.activeSerial.isEmpty ? nil : self.activeSerial)
                }
                reconnectWorkItem = work
                ioQueue.asyncAfter(deadline: .now() + delay, execute: work)
                return
            }
        }

        pendingJSONFrames.removeAll(keepingCapacity: false)
        if wasConnected {
            notifyAgentDisconnected()
        }
        let err = NSError(domain: "AndroidBridge.Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Phone agent disconnected"])
        failInFlightWaiters(with: err)

        if isStarted && !isAsleep && canRetry {
            scheduleAgentReconnect()
        }
    }

    private func notifyAgentDisconnected() {
        onConnectionChanged?(false, "")
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.connectionStateDidChangeNotification, object: nil, userInfo: ["connected": false, "serial": "", "lane": ActiveTransportLane.disconnected.rawValue])
            Task { @MainActor in
                if case .connected = ConnectionManager.shared.state {
                    // Wi-Fi bridge still active
                } else {
                    BatteryStore.shared.clear()
                }
            }
        }
    }

    private func failInFlightWaiters(with err: Error) {
        stateLock.lock()
        let lw = listWaiters; listWaiters.removeAll()
        let tw = thumbWaiters; thumbWaiters.removeAll()
        let fw = fetchWaiters; fetchWaiters.removeAll()
        let pw = pushWaiters; pushWaiters.removeAll()
        let sw = searchWaiters; searchWaiters.removeAll()
        stateLock.unlock()

        for (_, cb) in lw { cb(.failure(err)) }
        for (_, st) in tw { st.completion(nil) }
        for (_, st) in fw {
            try? st.currentHandle?.close()
            if let tmp = st.tempURL { try? FileManager.default.removeItem(at: tmp) }
            st.completion(err)
        }
        for (_, cb) in pw { cb(.failure(err)) }
        for (_, st) in sw { st.onDone() }
    }

    // ------------------------------------------------------------- Frame Codec

    private func allocateId() -> Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        nextRequestId += 1
        return nextRequestId
    }

    private func sendJSON(_ dict: [String: Any], allowPreAuth: Bool = false) {
        guard let payload = try? JSONSerialization.data(withJSONObject: dict) else { return }
        var frame = Data(capacity: 5 + payload.count)
        frame.append(Self.frameJSON)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        frame.append(payload)
        let immutableFrame = frame
        ioQueue.async { [weak self] in
            guard let self else { return }
            if !allowPreAuth && !self.isAuthenticated {
                // Cap pending JSON frames to prevent unbounded memory growth
                if self.pendingJSONFrames.count >= 256 {
                    self.pendingJSONFrames.removeFirst()
                }
                self.pendingJSONFrames.append(immutableFrame)
                return
            }
            self.connection?.send(content: immutableFrame, completion: .idempotent)
        }
    }

    private func sendBinaryChunk(id: Int32, data: Data, completion: @escaping @Sendable () -> Void) {
        var frame = Data(capacity: 9 + data.count)
        frame.append(Self.frameBinary)
        var lenBE = UInt32(4 + data.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        var idBE = UInt32(bitPattern: id).bigEndian
        withUnsafeBytes(of: &idBE) { frame.append(contentsOf: $0) }
        frame.append(data)
        let immutableFrame = frame
        ioQueue.async { [weak self] in
            guard let conn = self?.connection else {
                completion()
                return
            }
            conn.send(content: immutableFrame, completion: .contentProcessed { _ in
                completion()
            })
        }
    }

    private func maybeCompactReadBuffer() {
        if readBufferConsumed >= 65_536 || readBufferConsumed > readBuffer.count / 2 {
            readBuffer = Data(readBuffer[readBufferConsumed...])
            readBufferConsumed = 0
        }
    }

    private func receiveNext(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn, self.connection === conn else { return }
            if let data, !data.isEmpty {
                self.maybeCompactReadBuffer()
                self.readBuffer.append(data)
                self.drainFrames()
            }
            if isComplete || error != nil {
                self.handleDisconnect(for: conn)
            } else {
                self.receiveNext(on: conn)
            }
        }
    }

    private func drainFrames() {
        while readBuffer.count >= readBufferConsumed + 5 {
            let type = readBuffer[readBufferConsumed]
            let b1 = UInt32(readBuffer[readBufferConsumed + 1])
            let b2 = UInt32(readBuffer[readBufferConsumed + 2])
            let b3 = UInt32(readBuffer[readBufferConsumed + 3])
            let b4 = UInt32(readBuffer[readBufferConsumed + 4])
            let len = Int((b1 << 24) | (b2 << 16) | (b3 << 8) | b4)
            // 16 MB max frame length guard — prevents unbounded memory growth from a rogue peer
            guard len <= 16 * 1024 * 1024 else {
                handleDisconnect(for: self.connection)
                return
            }
            guard readBuffer.count >= readBufferConsumed + 5 + len else { break }

            let payloadStart = readBufferConsumed + 5
            let payload = Data(readBuffer[payloadStart..<payloadStart + len])
            readBufferConsumed += 5 + len

            if type == Self.frameJSON {
                if let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                    dispatchControl(json)
                }
            } else if type == Self.frameBinary, payload.count >= 4 {
                let idVal = Int32(bitPattern:
                    (UInt32(payload[0]) << 24) |
                    (UInt32(payload[1]) << 16) |
                    (UInt32(payload[2]) << 8) |
                    UInt32(payload[3])
                )
                let chunk = Data(payload.dropFirst(4))
                dispatchBinary(id: idVal, data: chunk)
            }
        }
    }

    private func dispatchControl(_ json: [String: Any]) {
        guard let type = json["type"] as? String else { return }
        let id = Int32((json["id"] as? NSNumber)?.intValue ?? 0)

        switch type {
        case "hello":
            // FIX-P1-D & FIX-RC2-2 & Part 5A: Require non-empty challenge nonce; over Wi-Fi TLS only `paired` is allowed.
            let nonce = json["nonce"] as? String ?? ""
            guard !nonce.isEmpty else {
                connection?.cancel()
                return
            }
            let phoneHasPaired = (json["has_paired_token"] as? Bool) ?? false
            let isWifiLane = activeLaneCandidate == .wifiTls
            let mode: String
            let secret: String
            if !forceBootstrapNextAttempt, phoneHasPaired, let paired = KeychainManager.load(), !paired.isEmpty {
                mode = "paired"
                secret = paired
            } else if !isWifiLane, !pendingBootstrapToken.isEmpty {
                mode = "usb_bootstrap"
                secret = pendingBootstrapToken
                pendingBootstrapToken = ""
                forceBootstrapNextAttempt = false
            } else {
                NSLog("AndroidBridge/TransferEngine: no usable credentials (lane=\(activeLaneCandidate.rawValue), phoneHasPaired=\(phoneHasPaired)); cancelling")
                connection?.cancel()
                return
            }
            lastAttemptedAuthMode = mode
            let hmac = Self.hmacSha256Hex(key: secret, message: nonce)
            sendJSON(["type": "auth", "mode": mode, "hmac": hmac], allowPreAuth: true)

        case "auth_ok":
            let authedMode = lastAttemptedAuthMode.isEmpty ? "v2" : lastAttemptedAuthMode
            let establishedLane: ActiveTransportLane = activeLaneCandidate == .disconnected ? .usbAdb : activeLaneCandidate
            isConnecting = false
            isConnected = true
            isAuthenticated = true
            pendingBootstrapToken = ""
            forceBootstrapNextAttempt = false
            lastAttemptedAuthMode = ""
            reconnectAttempt = 0
            agentBackoffIndex = 0
            wifiHostTryIndex = 0
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            agentReconnectWork?.cancel()
            agentReconnectWork = nil
            stateLock.lock()
            _activeTransportLane = establishedLane
            if establishedLane == .usbAdb {
                _hasActiveDevice = true
            }
            stateLock.unlock()
            let endpointDesc = establishedLane == .wifiTls ? "\(activeWifiHost):\(wifiAgentPort)" : "ephemeral port \(activeForwardPort)"
            NSLog("AndroidBridge/TransferEngine: authenticated v2 session via \(authedMode) over \(establishedLane.rawValue) (\(endpointDesc))")
            let queued = pendingJSONFrames
            pendingJSONFrames.removeAll(keepingCapacity: false)
            for frame in queued {
                connection?.send(content: frame, completion: .idempotent)
            }
            if !isScrcpyActive {
                pendingNotificationSyncAfterCast = false
                sendJSON(["type": "sync_notifications"])
                sendJSON(["type": "ensure_overlays"])
            } else {
                pendingNotificationSyncAfterCast = true
            }
            let serialSnap = establishedLane == .usbAdb ? activeSerial : activeWifiHost
            onConnectionChanged?(true, serialSnap)
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: Self.connectionStateDidChangeNotification,
                    object: nil,
                    userInfo: ["connected": true, "serial": serialSnap, "lane": establishedLane.rawValue]
                )
                if establishedLane == .usbAdb {
                    Task { @MainActor in
                        ScreenMirrorWindow.shared.adoptExistingScrcpyIfNeeded()
                    }
                }
            }

        case "drag_started":
            let dragId = json["dragId"] as? String ?? ""
            let mimes = json["mimeTypes"] as? [String] ?? []
            let count = (json["estimatedCount"] as? NSNumber)?.intValue ?? 1
            let dropNormX = (json["dropNormX"] as? NSNumber)?.doubleValue ?? 0.5
            let dropNormY = (json["dropNormY"] as? NSNumber)?.doubleValue ?? 0.08
            let displayId = (json["displayId"] as? NSNumber)?.intValue ?? 0
            let displayWidth = (json["displayWidth"] as? NSNumber)?.intValue ?? 0
            let displayHeight = (json["displayHeight"] as? NSNumber)?.intValue ?? 0
            onDragStarted?(dragId, mimes, count, dropNormX, dropNormY, displayId, displayWidth, displayHeight)

        case "capture_armed":
            let dragId = json["dragId"] as? String ?? ""
            let armed = (json["armed"] as? Bool) ?? true
            onCaptureArmed?(dragId, armed)

        case "agent_status":
            let canDraw = (json["canDrawOverlays"] as? Bool) ?? true
            onAgentStatus?(canDraw)
            Task { @MainActor in
                BridgeSettingsStore.shared.updatePhoneOverlayStatus(canDraw)
            }

        case "battery":
            if let num = json["level"] as? NSNumber {
                let lvl = num.intValue
                let chg = (json["charging"] as? Bool) ?? ((json["charging"] as? NSNumber)?.boolValue ?? false)
                let plugged = (json["plugged"] as? String) ?? "none"
                Task { @MainActor in
                    BatteryStore.shared.update(level: lvl, charging: chg, plugged: plugged)
                }
            }

        case "notification":
            if let data = try? JSONSerialization.data(withJSONObject: json),
               let str = String(data: data, encoding: .utf8) {
                Task { @MainActor in
                    if let d = str.data(using: .utf8), let parsed = PacketRouter.parse(d) {
                        NotificationHandler.shared.handle(parsed)
                    }
                }
            }

        case "notif_removed":
            let removedId = json["id"] as? String ?? ""
            if !removedId.isEmpty {
                Task { @MainActor in
                    NotificationHandler.shared.remove(id: removedId)
                }
            }

        case "notif_status":
            let granted = (json["access_granted"] as? Bool) ?? true
            let enabled = (json["enabled"] as? Bool) ?? true
            Task { @MainActor in
                NotificationHandler.shared.handleStatus([
                    "access_granted": granted,
                    "enabled": enabled,
                ])
            }

        case "drag_payload":
            let dragId = json["dragId"] as? String ?? ""
            let found = (json["found"] as? Bool) ?? true
            let reason = json["reason"] as? String ?? ""
            let countSource = json["countSource"] as? String ?? "unknown"
            let reportedCount = (json["reportedCount"] as? NSNumber)?.intValue ?? -1
            let resolvedCount = (json["resolvedCount"] as? NSNumber)?.intValue ?? 0
            let folderCount = (json["folderCount"] as? NSNumber)?.intValue ?? 0
            let rawItems = json["items"] as? [[String: Any]] ?? []
            let parsed = rawItems.map { item in
                AgentDragItem(
                    index: (item["index"] as? NSNumber)?.intValue ?? 0,
                    name: item["name"] as? String ?? "file",
                    mime: item["mime"] as? String ?? "application/octet-stream",
                    size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                    isDir: (item["isDir"] as? Bool) ?? false
                )
            }
            onDragPayload?(dragId, parsed, countSource, found, reason, reportedCount, resolvedCount, folderCount)

        case "drag_ended":
            let dragId = json["dragId"] as? String ?? ""
            let success = (json["success"] as? Bool) ?? false
            onDragEnded?(dragId, success)

        case "resolved_file_send":
            let found = (json["found"] as? Bool) ?? false
            let reason = json["reason"] as? String ?? ""
            var resolvedItems: [AgentFileItem] = []
            if let rawItems = json["items"] as? [[String: Any]], !rawItems.isEmpty {
                resolvedItems = rawItems.compactMap { item in
                    guard let p = item["path"] as? String, !p.isEmpty else { return nil }
                    return AgentFileItem(
                        name: item["name"] as? String ?? URL(fileURLWithPath: p).lastPathComponent,
                        path: p,
                        isDir: (item["isDir"] as? Bool) ?? false,
                        size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                        mtime: 0,
                        mime: item["mime"] as? String ?? "application/octet-stream"
                    )
                }
            } else if let path = json["path"] as? String, !path.isEmpty {
                resolvedItems = [
                    AgentFileItem(
                        name: json["name"] as? String ?? "file",
                        path: path,
                        isDir: (json["isDir"] as? Bool) ?? false,
                        size: (json["size"] as? NSNumber)?.int64Value ?? 0,
                        mtime: 0,
                        mime: json["mime"] as? String ?? "application/octet-stream"
                    )
                ]
            }
            let itemsSnap = resolvedItems
            Task { @MainActor in
                DragBridgeController.shared.handleResolvedFilesSend(
                    found: found,
                    items: itemsSnap,
                    reason: reason
                )
            }

        case "locate_file_result":
            let found = (json["found"] as? Bool) ?? false
            let path = json["path"] as? String ?? ""
            let parentDir = json["parentDir"] as? String ?? ""
            let reason = json["reason"] as? String ?? ""
            Task { @MainActor in
                DragBridgeController.shared.handleLocateFileResult(
                    found: found,
                    path: path,
                    parentDir: parentDir,
                    reason: reason
                )
            }

        case "list_result":
            let rawItems = json["items"] as? [[String: Any]] ?? []
            let items = Self.parseFileItems(rawItems)
            let rawRoots = json["roots"] as? [[String: Any]] ?? []
            let roots = rawRoots.compactMap { r -> AgentStorageRoot? in
                guard let label = r["label"] as? String, let path = r["path"] as? String else { return nil }
                return AgentStorageRoot(label: label, path: path)
            }
            let hasMore = (json["hasMore"] as? Bool) ?? false
            stateLock.lock()
            let cb = listWaiters.removeValue(forKey: id)
            stateLock.unlock()
            cb?(.success((items, roots, hasMore)))

        case "thumb_done":
            stateLock.lock()
            let st = thumbWaiters.removeValue(forKey: id)
            stateLock.unlock()
            st?.completion(st?.buffer)

        case "fetch_meta":
            let size = (json["size"] as? NSNumber)?.int64Value ?? 0
            stateLock.lock()
            let st = fetchWaiters[id]
            stateLock.unlock()
            if let st {
                st.expectedSize = size
                if size > 0 {
                    st.progress.totalUnitCount = size
                }
            }

        case "dir_entry":
            let relPath = json["relPath"] as? String ?? ""
            let isDir = (json["isDir"] as? Bool) ?? false
            stateLock.lock()
            let st = fetchWaiters[id]
            stateLock.unlock()
            if let st, !relPath.isEmpty {
                Self.commitActiveDirEntry(st)
                guard let target = Self.safeSubpath(root: st.destinationURL, relPath: relPath) else {
                    NSLog("AndroidBridge/TransferEngine: SEC-02 rejected unsafe dir_entry relPath=\(relPath)")
                    return
                }
                if isDir {
                    try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                } else {
                    let parent = target.deletingLastPathComponent()
                    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                    let partURL = parent.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).part")
                    FileManager.default.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
                    st.currentFileURL = target
                    st.currentPartURL = partURL
                    st.currentHandle = try? FileHandle(forWritingTo: partURL)
                }
            }

        case "fetch_done":
            stateLock.lock()
            let st = fetchWaiters.removeValue(forKey: id)
            stateLock.unlock()
            if let st {
                Self.commitActiveDirEntry(st)
                do {
                    if !st.isDirRequest, let tmp = st.tempURL {
                        if FileManager.default.fileExists(atPath: st.destinationURL.path) {
                            try FileManager.default.removeItem(at: st.destinationURL)
                        }
                        try FileManager.default.moveItem(at: tmp, to: st.destinationURL)
                    }
                    let elapsed = Date().timeIntervalSince(st.startedAt)
                    NSLog("AndroidBridge/TransferEngine: fetch #\(id) complete (\(st.bytesWritten) bytes in \(String(format: "%.2f", elapsed))s -> \(st.destinationURL.lastPathComponent))")
                    st.progress.completedUnitCount = max(st.progress.totalUnitCount, st.bytesWritten)
                    st.progress.unpublish()
                    st.completion(nil)
                } catch {
                    st.progress.unpublish()
                    st.completion(error)
                }
            }

        case "push_done":
            let path = json["path"] as? String ?? ""
            stateLock.lock()
            let cb = pushWaiters.removeValue(forKey: id)
            stateLock.unlock()
            cb?(.success(path))

        case "search_result":
            let items = Self.parseFileItems(json["items"] as? [[String: Any]] ?? [])
            stateLock.lock()
            let st = searchWaiters[id]
            stateLock.unlock()
            st?.onBatch(items)

        case "search_done":
            stateLock.lock()
            let st = searchWaiters.removeValue(forKey: id)
            stateLock.unlock()
            st?.onDone()

        case "error":
            let code = json["code"] as? String ?? ""
            let msg = json["message"] as? String ?? "Agent error"
            if !isAuthenticated && code == "unauthorized" && lastAttemptedAuthMode == "paired" && !pendingBootstrapToken.isEmpty && activeForwardPort > 0 {
                NSLog("AndroidBridge/TransferEngine: paired token rejected by phone; retrying immediately with usb_bootstrap")
                forceBootstrapNextAttempt = true
                lastAttemptedAuthMode = ""
                let stale = connection
                connection = nil
                stale?.cancel()
                readBuffer.removeAll(keepingCapacity: true)
                isConnecting = true
                openTCPConnection(port: activeForwardPort)
                return
            }
            let err = NSError(domain: "AndroidBridge.Agent", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
            NSLog("AndroidBridge/TransferEngine: error #\(id): \(msg)")
            stateLock.lock()
            let lw = listWaiters.removeValue(forKey: id)
            let tw = thumbWaiters.removeValue(forKey: id)
            let fw = fetchWaiters.removeValue(forKey: id)
            let pw = pushWaiters.removeValue(forKey: id)
            let sw = searchWaiters.removeValue(forKey: id)
            stateLock.unlock()
            lw?(.failure(err))
            tw?.completion(nil)
            if let fw {
                try? fw.currentHandle?.close()
                if let tmp = fw.tempURL { try? FileManager.default.removeItem(at: tmp) }
                fw.progress.unpublish()
                fw.completion(err)
            }
            pw?(.failure(err))
            sw?.onDone()

        default:
            break
        }
    }

    private func dispatchBinary(id: Int32, data: Data) {
        stateLock.lock()
        let thumb = thumbWaiters[id]
        let fetch = fetchWaiters[id]
        stateLock.unlock()

        if let thumb {
            // Cap thumb buffer at 4 MB to prevent unbounded memory growth
            if thumb.buffer.count + data.count > 4 * 1024 * 1024 {
                thumb.buffer = Data()
                stateLock.lock()
                thumbWaiters.removeValue(forKey: id)
                stateLock.unlock()
                thumb.completion(nil)
                return
            }
            thumb.buffer.append(data)
            return
        }
        if let fetch, !fetch.isCancelled {
            if let fh = fetch.currentHandle {
                try? fh.write(contentsOf: data)
            }
            fetch.bytesWritten += Int64(data.count)
            if fetch.progress.totalUnitCount > 0 {
                fetch.progress.completedUnitCount = min(fetch.bytesWritten, fetch.progress.totalUnitCount)
            }
        }
    }

    private static func commitActiveDirEntry(_ st: FetchRequestState) {
        try? st.currentHandle?.close()
        st.currentHandle = nil
        if let part = st.currentPartURL, let final = st.currentFileURL {
            if FileManager.default.fileExists(atPath: final.path) {
                try? FileManager.default.removeItem(at: final)
            }
            try? FileManager.default.moveItem(at: part, to: final)
        }
        st.currentPartURL = nil
        st.currentFileURL = nil
    }

    private static func safeSubpath(root: URL, relPath: String) -> URL? {
        if relPath.contains("\0") || relPath.hasPrefix("/") || relPath.hasPrefix("\\") { return nil }
        let parts = relPath.split(separator: "/").map(String.init)
        if parts.isEmpty { return nil }
        for p in parts {
            if p.isEmpty || p == "." || p == ".." || p.contains("\\") { return nil }
        }
        let rootCanon = root.standardizedFileURL.resolvingSymlinksInPath().path
        var cur = root
        for p in parts.dropLast() {
            cur = cur.appendingPathComponent(p)
            if let vals = try? cur.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
                return nil
            }
        }
        let candidate = cur.appendingPathComponent(parts.last!)
        if let vals = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
            return nil
        }
        let candCanon = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        guard candCanon.hasPrefix(rootCanon + "/") else { return nil }
        return candidate
    }

    private static func parseFileItems(_ raw: [[String: Any]]) -> [AgentFileItem] {
        raw.compactMap { item in
            guard let name = item["name"] as? String, let path = item["path"] as? String else { return nil }
            return AgentFileItem(
                name: name,
                path: path,
                isDir: (item["isDir"] as? Bool) ?? false,
                size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                mtime: (item["mtime"] as? NSNumber)?.int64Value ?? 0,
                mime: item["mime"] as? String ?? "application/octet-stream"
            )
        }
    }

    // ------------------------------------------------------------- Public API

    func list(path: String, offset: Int = 0, limit: Int = 2000, completion: @escaping @Sendable (Result<([AgentFileItem], [AgentStorageRoot], Bool), Error>) -> Void) {
        ioQueue.async {
            if !self.isConnected {
                self.ensureConnected()
            }
            let id = self.allocateId()
            self.stateLock.lock()
            self.listWaiters[id] = completion
            self.stateLock.unlock()
            self.sendJSON(["type": "list", "id": id, "path": path, "offset": offset, "limit": limit])
        }
    }

    func fetchThumbnail(path: String, mtime: Int64, size: Int = 160, completion: @escaping @Sendable (NSImage?) -> Void) {
        let cacheURL = Self.thumbCacheURL(path: path, mtime: mtime, size: size)
        if let cached = try? Data(contentsOf: cacheURL), let img = NSImage(data: cached) {
            completion(img)
            return
        }
        ioQueue.async {
            guard self.isConnected else {
                completion(nil)
                return
            }
            let id = self.allocateId()
            self.stateLock.lock()
            self.thumbWaiters[id] = ThumbRequestState { data in
                if let data, let img = NSImage(data: data) {
                    try? data.write(to: cacheURL)
                    completion(img)
                } else {
                    completion(nil)
                }
            }
            self.stateLock.unlock()
            self.sendJSON(["type": "thumb", "id": id, "path": path, "size": size])
        }
    }

    private static func thumbCacheURL(path: String, mtime: Int64, size: Int) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: "/tmp")
        let dir = caches.appendingPathComponent("AndroidBridgeThumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = "\(path)#\(mtime)#\(size)"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hash).jpg")
    }

    @discardableResult
    func fetch(
        source: AgentFetchSource,
        isDir: Bool,
        expectedSize: Int64 = 0,
        to destinationURL: URL,
        offset: Int64 = 0,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: max(expectedSize, 1))
        progress.kind = .file
        progress.fileOperationKind = .copying
        progress.fileURL = destinationURL
        progress.publish()

        transferWorkQueue.async { [weak self] in
            guard let self else { return }
            self.transferSemaphore.wait()
            let id = self.allocateId()

            progress.cancellationHandler = { [weak self] in
                self?.cancel(requestId: id)
            }

            let tempURL: URL?
            var fileHandle: FileHandle?
            do {
                if isDir {
                    try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
                    tempURL = nil
                } else {
                    let parent = destinationURL.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                    let tmp = parent.appendingPathComponent(".androidbridge.\(UUID().uuidString).part")
                    FileManager.default.createFile(atPath: tmp.path, contents: nil)
                    fileHandle = try FileHandle(forWritingTo: tmp)
                    tempURL = tmp
                }
            } catch {
                self.transferSemaphore.signal()
                completion(error)
                return
            }

            let st = FetchRequestState(
                isDirRequest: isDir,
                destinationURL: destinationURL,
                tempURL: tempURL,
                progress: progress
            ) { [weak self] err in
                self?.transferSemaphore.signal()
                completion(err)
            }
            st.currentHandle = fileHandle
            st.expectedSize = expectedSize

            self.stateLock.lock()
            self.fetchWaiters[id] = st
            self.stateLock.unlock()

            let srcField: Any
            switch source {
            case .path(let p): srcField = p
            case .dragItem(let dragId, let index): srcField = ["dragId": dragId, "index": index]
            }
            let typeName = isDir ? "fetch_dir" : "fetch"
            NSLog("AndroidBridge/TransferEngine: starting \(typeName) #\(id) -> \(destinationURL.lastPathComponent)")
            self.ioQueue.async {
                if !self.isConnected && !self.isConnecting {
                    self.seedWifiHostFromSerialIfNeeded()
                    self.ensureConnected()
                }
            }
            self.sendJSON([
                "type": typeName,
                "id": id,
                "source": srcField,
                "offset": offset,
            ])
        }
        return progress
    }

    @discardableResult
    func push(
        localURL: URL,
        toRemoteDir remoteDir: String,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        transferWorkQueue.async {
            self.transferSemaphore.wait()
            defer { self.transferSemaphore.signal() }

            var isDirObj: ObjCBool = false
            guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDirObj) else {
                completion(NSError(domain: "AndroidBridge.Agent", code: 404, userInfo: [NSLocalizedDescriptionKey: "Local file missing"]))
                return
            }

            if isDirObj.boolValue {
                let err = self.pushDirectorySync(localDir: localURL, remoteBase: "\(remoteDir)/\(localURL.lastPathComponent)", progress: progress, onProgress: onProgress)
                completion(err)
            } else {
                let remotePath = "\(remoteDir)/\(localURL.lastPathComponent)"
                let err = self.pushSingleFileSync(localFile: localURL, remotePath: remotePath, progress: progress, onProgress: onProgress)
                completion(err)
            }
        }
        return progress
    }

    private func pushDirectorySync(localDir: URL, remoteBase: String, progress: Progress, onProgress: (@Sendable (Double) -> Void)?) -> Error? {
        guard let enumerator = FileManager.default.enumerator(at: localDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        var files: [(URL, String, Int64)] = []
        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if vals?.isRegularFile == true {
                let rel = fileURL.path.replacingOccurrences(of: localDir.path + "/", with: "")
                let sz = Int64(vals?.fileSize ?? 0)
                files.append((fileURL, "\(remoteBase)/\(rel)", sz))
                totalBytes += sz
            }
        }
        let safeTotal = max(totalBytes, 1)
        var completedBytes: Int64 = 0
        for pair in files {
            if progress.isCancelled {
                return NSError(domain: "AndroidBridge.Agent", code: -999, userInfo: [NSLocalizedDescriptionKey: "Cancelled"])
            }
            let baseCompleted = completedBytes
            let fileSize = pair.2
            if let err = pushSingleFileSync(localFile: pair.0, remotePath: pair.1, progress: progress, onProgress: { fileFrac in
                let cur = baseCompleted + Int64(Double(fileSize) * fileFrac)
                let agg = min(1.0, Double(cur) / Double(safeTotal))
                progress.completedUnitCount = Int64(agg * 100)
                onProgress?(agg)
            }) {
                return err
            }
            completedBytes += fileSize
            let frac = min(1.0, Double(completedBytes) / Double(safeTotal))
            progress.completedUnitCount = Int64(frac * 100)
            onProgress?(frac)
        }
        return nil
    }

    private func pushSingleFileSync(localFile: URL, remotePath: String, progress: Progress, onProgress: (@Sendable (Double) -> Void)?) -> Error? {
        let size = (try? localFile.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let id = allocateId()
        let doneSem = DispatchSemaphore(value: 0)
        final class ErrHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var err: Error?
            func set(_ e: Error) { lock.lock(); err = e; lock.unlock() }
            func get() -> Error? { lock.lock(); defer { lock.unlock() }; return err }
        }
        let errHolder = ErrHolder()

        stateLock.lock()
        pushWaiters[id] = { res in
            if case .failure(let e) = res { errHolder.set(e) }
            doneSem.signal()
        }
        stateLock.unlock()

        sendJSON(["type": "push", "id": id, "destPath": remotePath, "size": size])

        guard let fh = try? FileHandle(forReadingFrom: localFile) else {
            cancel(requestId: id)
            return NSError(domain: "AndroidBridge.Agent", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot read \(localFile.lastPathComponent)"])
        }
        defer { try? fh.close() }

        let windowSem = DispatchSemaphore(value: 4)
        let inFlightGroup = DispatchGroup()
        var sent: Int64 = 0
        while true {
            if progress.isCancelled {
                cancel(requestId: id)
                inFlightGroup.wait()
                return NSError(domain: "AndroidBridge.Agent", code: -999, userInfo: [NSLocalizedDescriptionKey: "Cancelled"])
            }
            let chunk: Data
            if #available(macOS 10.15.4, *) {
                guard let d = try? fh.read(upToCount: Self.chunkSize), !d.isEmpty else { break }
                chunk = d
            } else {
                chunk = fh.readData(ofLength: Self.chunkSize)
                if chunk.isEmpty { break }
            }
            windowSem.wait()
            inFlightGroup.enter()
            sendBinaryChunk(id: id, data: chunk) {
                windowSem.signal()
                inFlightGroup.leave()
            }
            sent += Int64(chunk.count)
            if size > 0 {
                let frac = min(1.0, Double(sent) / Double(size))
                progress.completedUnitCount = Int64(frac * 100)
                onProgress?(frac)
            }
        }

        inFlightGroup.wait()
        if progress.isCancelled {
            cancel(requestId: id)
            return NSError(domain: "AndroidBridge.Agent", code: -999, userInfo: [NSLocalizedDescriptionKey: "Cancelled"])
        }
        sendJSON(["type": "push_done", "id": id])
        _ = doneSem.wait(timeout: .now() + 60)
        NSLog("AndroidBridge/TransferEngine: push #\(id) \(localFile.lastPathComponent) -> \(remotePath) (\(sent) bytes)")
        return errHolder.get()
    }

    func search(query: String, root: String, onBatch: @escaping @Sendable ([AgentFileItem]) -> Void, onDone: @escaping @Sendable () -> Void) -> Int32 {
        let id = allocateId()
        stateLock.lock()
        searchWaiters[id] = SearchRequestState(onBatch: onBatch, onDone: onDone)
        stateLock.unlock()
        sendJSON(["type": "search", "id": id, "query": query, "root": root])
        return id
    }

    func cancel(requestId: Int32, dragId: String? = nil) {
        stateLock.lock()
        if let st = fetchWaiters[requestId] {
            st.isCancelled = true
        }
        searchWaiters.removeValue(forKey: requestId)
        stateLock.unlock()
        var payload: [String: Any] = ["type": "cancel", "id": requestId]
        if let dragId { payload["dragId"] = dragId }
        sendJSON(payload)
    }

    func requestEnsureOverlays() {
        sendJSON(["type": "ensure_overlays"])
    }

    func captureDragDrop(dragId: String, displayId: Int) {
        sendJSON(["type": "capture_drag_drop", "dragId": dragId, "displayId": displayId])
    }

    func releaseDrag(dragId: String) {
        sendJSON(["type": "release_drag", "dragId": dragId])
    }

    /// Injects a short stationary pointer release on the target Android display via ADB so
    /// DragOverlayHost receives DragEvent.ACTION_DROP even when macOS Accessibility is disabled.
    func injectAndroidDragRelease(serial: String, displayId: Int, x: Int, y: Int) {
        let fallbackSerial = currentActiveSerial
        let rawSerial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenSerial = rawSerial.isEmpty ? fallbackSerial : rawSerial
        let adbPath = Self.resolveAdbPath()
        guard FileManager.default.isExecutableFile(atPath: adbPath) else { return }

        let allowedSerialChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-")
        if !chosenSerial.isEmpty, chosenSerial.unicodeScalars.contains(where: { !allowedSerialChars.contains($0) }) {
            return
        }

        let clampedX = max(16, min(x, 8192))
        let clampedY = max(16, min(y, 8192))

        DispatchQueue.global(qos: .userInteractive).async {
            let adbDir = (adbPath as NSString).deletingLastPathComponent
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(adbDir):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

            var args: [String] = []
            if !chosenSerial.isEmpty {
                args.append(contentsOf: ["-s", chosenSerial])
            }
            args.append("shell")
            args.append("input")
            if displayId > 0 {
                args.append(contentsOf: ["-d", "\(displayId)"])
            }
            args.append(contentsOf: [
                "swipe",
                "\(clampedX)",
                "\(clampedY)",
                "\(clampedX)",
                "\(clampedY)",
                "35",
            ])

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: adbPath)
            proc.arguments = args
            proc.environment = env
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + 3.0) {
                    if proc.isRunning { proc.terminate() }
                }
                proc.waitUntilExit()
            } catch {
                NSLog("AndroidBridge/TransferEngine: injectAndroidDragRelease failed: \(error.localizedDescription)")
            }
        }
    }

    func setFeature(name: String, enabled: Bool) {
        sendJSON(["type": "set_feature", "feature": name, "enabled": enabled])
    }

    func requestNotificationSync() {
        sendJSON(["type": "sync_notifications"])
    }

    func sendNotificationAction(id: String, action: String, replyText: String = "") {
        var payload: [String: Any] = ["type": "notif_action", "id": id, "action": action]
        if !replyText.isEmpty {
            payload["reply_text"] = replyText
        }
        sendJSON(payload)
    }

    func openPhoneNotificationSettings() {
        sendJSON(["type": "open_notif_settings"])
    }

    func requestPickFileOnPhone(displayId: Int = 0) {
        sendJSON(["type": "pick_file_to_mac", "displayId": displayId])
    }

    func resolveFileAtPoint(normX: Double, normY: Double, dexMode: Bool, action: String) {
        ioQueue.async {
            if !self.isConnected && !self.isConnecting {
                self.seedWifiHostFromSerialIfNeeded()
                self.ensureConnected()
            }
        }
        sendJSON([
            "type": "resolve_file_at_point",
            "normX": normX,
            "normY": normY,
            "dexMode": dexMode,
            "action": action,
        ])
    }
}

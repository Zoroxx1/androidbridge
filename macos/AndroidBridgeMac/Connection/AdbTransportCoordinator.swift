import Darwin
import Foundation

/// Single owner for host `adb` binary resolution, daemon readiness, deterministic serial
/// selection (USB preferred), de-duplicated `adb connect`, and USB -> Wireless handoff.
/// By design, no code path restarts or shuts down the host daemon.
final class AdbTransportCoordinator: @unchecked Sendable {
    static let shared = AdbTransportCoordinator()

    enum Owner: String, Sendable {
        case pairing
        case wirelessSetup
        case transfer
        case cast
        case agent
        case handoff
    }

    enum ConnectOutcome: Equatable, Sendable {
        case alreadyConnected
        case connected
        case failed(String)
    }

    private let stateLock = NSLock()
    private let daemonLock = NSLock()
    private let connectSyncLock = NSLock()
    private var _adbPath: String = ""
    private var lastSerial: String = ""
    private var connectInFlight: [String: Task<ConnectOutcome, Never>] = [:]

    var adbPath: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _adbPath
    }

    private init() {}

    /// Resolves and caches the `adb` path and ensures port 5037 is accepting connections
    /// without launching duplicate daemons.
    @discardableResult
    func bootstrap(preferredPath: String? = nil) -> String {
        let resolved: String
        if let preferredPath, !preferredPath.isEmpty, FileManager.default.isExecutableFile(atPath: preferredPath) {
            resolved = preferredPath
        } else {
            resolved = ScrcpyEnvironment.resolveAdbPath() ?? ""
        }

        if !resolved.isEmpty {
            stateLock.lock()
            _adbPath = resolved
            stateLock.unlock()
            ensureDaemonRunning(adbPath: resolved)
        }
        return resolved
    }

    /// The single serialized entry point for async `adb connect`.
    /// Concurrent callers for the same `endpoint` await the same in-flight `Task`.
    func connectOnce(endpoint: String, owner: Owner) async -> ConnectOutcome {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEndpoint.isEmpty else { return .failed("Empty endpoint") }

        let exe = bootstrap()
        guard !exe.isEmpty else { return .failed("ADB binary not found") }

        if isEndpointOnline(cleanEndpoint, adbPath: exe, owner: owner) {
            updateLastSerial(cleanEndpoint)
            return .alreadyConnected
        }

        let task: Task<ConnectOutcome, Never> = stateLock.withLock {
            if let existing = connectInFlight[cleanEndpoint] {
                return existing
            }
            let created = Task<ConnectOutcome, Never> { [self] in
                defer {
                    _ = self.stateLock.withLock {
                        self.connectInFlight.removeValue(forKey: cleanEndpoint)
                    }
                }
                let out = self.run(["connect", cleanEndpoint], owner: owner, timeout: 5.0, adbPath: exe)
                let lower = out.lowercased()
                if lower.contains("already connected to") || lower.contains("connected to") {
                    if self.isEndpointOnline(cleanEndpoint, adbPath: exe, owner: owner) {
                        self.updateLastSerial(cleanEndpoint)
                        return .connected
                    }
                }
                let msg = out.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failed(msg.isEmpty ? "Unable to reach \(cleanEndpoint)" : msg)
            }
            connectInFlight[cleanEndpoint] = created
            return created
        }

        return await task.value
    }

    /// Executes an `adb` command synchronously with timeout enforcement under the coordinator.
    func run(
        _ args: [String],
        owner: Owner,
        timeout: TimeInterval = 4.0,
        adbPath overridePath: String? = nil
    ) -> String {
        let exe: String
        if let overridePath, !overridePath.isEmpty {
            stateLock.lock()
            if _adbPath.isEmpty { _adbPath = overridePath }
            stateLock.unlock()
            exe = overridePath
        } else if args.first == "start-server" {
            let cur = adbPath
            exe = cur.isEmpty ? (ScrcpyEnvironment.resolveAdbPath() ?? "") : cur
        } else {
            exe = bootstrap()
        }

        guard !exe.isEmpty else { return "" }

        let isConnect = args.first == "connect"
        if isConnect { connectSyncLock.lock() }
        defer { if isConnect { connectSyncLock.unlock() } }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = ScrcpyEnvironment.childEnvironment(adbPath: exe)
        p.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        do {
            try p.run()
        } catch {
            NSLog("AndroidBridge/AdbTransportCoordinator: failed owner=%@ cmd=%@ err=%@",
                  owner.rawValue, args.first ?? "", error.localizedDescription)
            return ""
        }

        let deadline = DispatchWorkItem {
            if p.isRunning { p.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)

        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ d: Data) { lock.lock(); value = d; lock.unlock() }
            func get() -> Data { lock.lock(); defer { lock.unlock() }; return value }
        }
        let group = DispatchGroup()
        let d1 = DataBox()
        let d2 = DataBox()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            d1.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            d2.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        p.waitUntilExit()
        group.wait()
        deadline.cancel()
        return (String(data: d1.get(), encoding: .utf8) ?? "") + (String(data: d2.get(), encoding: .utf8) ?? "")
    }

    /// Deterministic serial selection: Tier 1 USB > Tier 2 `_adb-tls-connect._tcp` > Tier 3 `ip:port`.
    func selectBestSerial(preferredAdbPath: String? = nil) -> (serial: String, isUsb: Bool)? {
        let exe = bootstrap(preferredPath: preferredAdbPath)
        guard !exe.isEmpty else { return nil }

        let out = run(["devices", "-l"], owner: .cast, timeout: 4.0, adbPath: exe)
        var usbCandidates: [String] = []
        var tlsCandidates: [String] = []
        var tcpCandidates: [String] = []

        for rawLine in out.split(separator: "\n").dropFirst() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 2, tokens[1] == "device" else { continue }
            let serial = tokens[0]
            let hasUsbToken = tokens.dropFirst(2).contains { $0.hasPrefix("usb:") }
            if hasUsbToken || (!serial.contains(":") && !serial.contains("._adb-tls-")) {
                usbCandidates.append(serial)
            } else if serial.contains("._adb-tls-") {
                tlsCandidates.append(serial)
            } else {
                tcpCandidates.append(serial)
            }
        }

        if let usb = usbCandidates.first {
            updateLastSerial(usb)
            return (usb, true)
        }
        if let tls = tlsCandidates.first {
            updateLastSerial(tls)
            return (tls, false)
        }
        if let tcp = tcpCandidates.first {
            updateLastSerial(tcp)
            return (tcp, false)
        }
        return nil
    }

    /// USB -> Wireless ADB handoff (`tcpip 5555` -> wait 1.5s -> `connect` -> verify `device`).
    /// Leaves the USB connection untouched if verification fails.
    func switchToWireless(
        from usbSerialOverride: String? = nil,
        port: Int = 5555,
        adbPath overridePath: String? = nil,
        onProgress: @escaping @Sendable (String) -> Void
    ) -> ScrcpyEnvironment.WirelessAdbSetupResult {
        let exe = bootstrap(preferredPath: overridePath)
        guard !exe.isEmpty else {
            return ScrcpyEnvironment.WirelessAdbSetupResult(
                success: false,
                message: "ADB not found — install android-platform-tools",
                connectedEndpoint: nil
            )
        }

        let usbSerial: String
        if let usbSerialOverride, !usbSerialOverride.isEmpty {
            usbSerial = usbSerialOverride
        } else {
            let devicesOut = run(["devices", "-l"], owner: .wirelessSetup, timeout: 4.0, adbPath: exe)
            var usbSerials: [String] = []
            var wirelessSerials: [String] = []
            var hasUnauthorized = false

            for rawLine in devicesOut.split(separator: "\n").dropFirst() {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard tokens.count >= 2 else { continue }
                if tokens[1] == "unauthorized" {
                    hasUnauthorized = true
                    continue
                }
                guard tokens[1] == "device" else { continue }
                let serial = tokens[0]
                let hasUsbToken = tokens.dropFirst(2).contains { $0.hasPrefix("usb:") }
                if hasUsbToken || (!serial.contains(":") && !serial.contains("._adb-tls-")) {
                    usbSerials.append(serial)
                } else {
                    wirelessSerials.append(serial)
                }
            }

            guard let foundUsb = usbSerials.first else {
                if let existing = wirelessSerials.first {
                    updateLastSerial(existing)
                    return ScrcpyEnvironment.WirelessAdbSetupResult(
                        success: true,
                        message: "Already connected wirelessly (\(existing))",
                        connectedEndpoint: existing
                    )
                }
                if hasUnauthorized {
                    return ScrcpyEnvironment.WirelessAdbSetupResult(
                        success: false,
                        message: "Unlock phone & tap Allow USB Debugging",
                        connectedEndpoint: nil
                    )
                }
                return ScrcpyEnvironment.WirelessAdbSetupResult(
                    success: false,
                    message: "Plug in your phone via USB first",
                    connectedEndpoint: nil
                )
            }
            usbSerial = foundUsb
        }

        onProgress("Detecting phone IP…")
        let ipCmd = """
        S=$(ip -4 -o addr show swlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); \
        if [ -z "$S" ]; then S=$(ip -4 -o addr show ap0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); fi; \
        W=$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); \
        echo "SWLAN=$S"; echo "WLAN=$W"
        """
        let ipOut = run(["-s", usbSerial, "shell", ipCmd], owner: .wirelessSetup, timeout: 4.0, adbPath: exe)
        let kv = parseKV(ipOut)
        var rawIps: [String] = []
        for key in ["SWLAN", "WLAN"] {
            if let ip = kv[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ip.isEmpty, ip.split(separator: ".").count == 4, !rawIps.contains(ip) {
                rawIps.append(ip)
            }
        }

        guard !rawIps.isEmpty else {
            return ScrcpyEnvironment.WirelessAdbSetupResult(
                success: false,
                message: "Connect Mac & phone to Wi-Fi or Hotspot first",
                connectedEndpoint: nil
            )
        }

        let macIps = macLocalIPv4Addresses()
        let matchingSubnet = rawIps.filter { cand in macIps.contains { ScrcpyEnvironment.sharesSlash24($0, cand) } }
        let otherIps = rawIps.filter { !matchingSubnet.contains($0) }
        let orderedIps = matchingSubnet + otherIps

        onProgress("Enabling TCP/IP \(port)…")
        _ = run(["-s", usbSerial, "tcpip", "\(port)"], owner: .wirelessSetup, timeout: 6.0, adbPath: exe)
        Thread.sleep(forTimeInterval: 1.5)

        for ip in orderedIps {
            let endpoint = "\(ip):\(port)"
            onProgress("Connecting \(endpoint)…")
            for attempt in 0..<2 {
                let connOut = run(["connect", endpoint], owner: .wirelessSetup, timeout: 5.0, adbPath: exe)
                let lower = connOut.lowercased()
                if lower.contains("connected to"),
                   isEndpointOnline(endpoint, adbPath: exe, owner: .wirelessSetup) {
                    updateLastSerial(endpoint)
                    return ScrcpyEnvironment.WirelessAdbSetupResult(
                        success: true,
                        message: "Wireless ready (\(endpoint)) — safe to unplug",
                        connectedEndpoint: endpoint
                    )
                }
                if attempt == 0 {
                    Thread.sleep(forTimeInterval: 0.8)
                }
            }
        }

        return ScrcpyEnvironment.WirelessAdbSetupResult(
            success: false,
            message: "Could not reach \(orderedIps.joined(separator: " / ")):\(port) — check Wi-Fi/Hotspot",
            connectedEndpoint: nil
        )
    }

    /// Called on unexpected `scrcpy` exit: if a wireless endpoint went stale (`offline`),
    /// `disconnect` it and retry `connectOnce` once.
    func reconcile(afterSerial serial: String) async {
        let candidate: String
        if !serial.isEmpty {
            candidate = serial
        } else {
            candidate = stateLock.withLock { lastSerial }
        }
        guard !candidate.isEmpty, candidate.contains(":") || candidate.contains("._adb-tls-") else { return }

        let exe = bootstrap()
        guard !exe.isEmpty else { return }

        let devicesOut = run(["devices"], owner: .cast, timeout: 3.0, adbPath: exe)
        let matchingLines = devicesOut.split(separator: "\n").dropFirst().compactMap { raw -> String? in
            let tokens = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .map(String.init)
            guard tokens.count >= 2, tokens[0] == candidate else { return nil }
            return tokens[1]
        }

        let isStale = matchingLines.contains { $0 != "device" } || matchingLines.count > 1
        guard isStale else { return }

        NSLog("AndroidBridge/AdbTransportCoordinator: reconciling stale endpoint=%@ states=%@",
              candidate, matchingLines.joined(separator: ","))
        _ = run(["disconnect", candidate], owner: .cast, timeout: 3.0, adbPath: exe)
        _ = await connectOnce(endpoint: candidate, owner: .cast)
    }

    // MARK: - Private Helpers

    private func ensureDaemonRunning(adbPath: String) {
        if isDaemonListeningOn5037() { return }
        daemonLock.lock()
        defer { daemonLock.unlock() }
        if isDaemonListeningOn5037() { return }
        _ = run(["start-server"], owner: .cast, timeout: 6.0, adbPath: adbPath)
    }

    private func isDaemonListeningOn5037() -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(5037).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private func isEndpointOnline(_ endpoint: String, adbPath: String, owner: Owner) -> Bool {
        let verify = run(["devices"], owner: owner, timeout: 3.0, adbPath: adbPath)
        return verify.split(separator: "\n").contains { line in
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            return t.count >= 2 && t[0] == endpoint && t[1] == "device"
        }
    }

    private func updateLastSerial(_ serial: String) {
        guard !serial.isEmpty else { return }
        stateLock.lock()
        lastSerial = serial
        stateLock.unlock()
    }

    private func parseKV(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let k = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { map[k] = v }
        }
        return map
    }

    private func macLocalIPv4Addresses() -> [String] {
        var addrs: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return addrs }
        defer { freeifaddrs(first) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let len = host.firstIndex(of: 0) ?? host.count
                    let ip = String(decoding: host.prefix(len).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !ip.isEmpty, ip != "127.0.0.1", !addrs.contains(ip) {
                        addrs.append(ip)
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return addrs
    }
}

import AppKit
import Combine
import Darwin
import Foundation

// MARK: - Single-Shot AWDL Anti-Stall Guard (Zero Polling Timers)

/// Suppresses macOS `awdl0` (AirDrop / Handoff channel hops) ONLY while a wireless cast is running,
/// provided the user installed `/etc/sudoers.d/androidbridge-awdl` via `./tools/setup_awdl_guard.sh`.
final class AwdlGuard: @unchecked Sendable {
    static let shared = AwdlGuard()
    static let sudoersPath = "/etc/sudoers.d/androidbridge-awdl"

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.androidbridge.awdl.guard", qos: .utility)
    private var suppressed = false

    static var isConfigured: Bool {
        FileManager.default.fileExists(atPath: sudoersPath)
    }

    private init() {}

    func suppressIfConfigured() {
        guard Self.isConfigured else { return }
        lock.lock()
        let alreadySuppressed = suppressed
        if !alreadySuppressed { suppressed = true }
        lock.unlock()
        guard !alreadySuppressed else { return }

        queue.async {
            Self.runIfconfig(action: "down")
        }
    }

    func restoreIfSuppressed(synchronous: Bool = false) {
        lock.lock()
        let wasSuppressed = suppressed
        suppressed = false
        lock.unlock()
        guard wasSuppressed, Self.isConfigured else { return }

        if synchronous {
            Self.runIfconfig(action: "up")
        } else {
            queue.async {
                Self.runIfconfig(action: "up")
            }
        }
    }

    func start() { suppressIfConfigured() }
    func stop() { restoreIfSuppressed(synchronous: false) }

    private static func runIfconfig(action: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/sbin/ifconfig", "awdl0", action]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
        } catch {
            NSLog("AndroidBridge/AwdlGuard: ifconfig awdl0 \(action) failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Single-Daemon Scrcpy & ADB Environment

enum CastTransport: String, Sendable {
    case usb
    case wifi5GHz
    case wifi24GHz
    case mobileHotspot

    var isWireless: Bool { self != .usb }

    var displayLabel: String {
        switch self {
        case .usb: return "USB"
        case .wifi5GHz: return "5 GHz Wi-Fi"
        case .wifi24GHz: return "2.4 GHz Wi-Fi"
        case .mobileHotspot: return "Mobile Hotspot"
        }
    }
}

struct CastPreflightResult: Sendable {
    let serial: String
    let transport: CastTransport
    let dualRadioWarning: Bool
    let previousDexFlag: String
    let wifiFreqMhz: Int
}

struct CastLaunchPlan: Sendable {
    let scrcpyPath: String
    let adbPath: String
    let serial: String
    let dexMode: Bool
    let transport: CastTransport
    let dualRadioWarning: Bool
    let args: [String]
    let serverCmdlineBytes: Int
}

enum ScrcpyEnvironment {

    static let canonicalPathEnv = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    static func resolveScrcpyPath() -> String? {
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("bin/scrcpy").path)
        }
        if let envPath = ProcessInfo.processInfo.environment["SCRCPY"], !envPath.isEmpty {
            candidates.append(envPath)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/scrcpy",
            "/usr/local/bin/scrcpy",
        ])
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    static func resolveAdbPath() -> String? {
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("bin/adb").path)
        }
        if let envPath = ProcessInfo.processInfo.environment["ADB"], !envPath.isEmpty {
            candidates.append(envPath)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
        ])
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    static func isBundledBinary(_ path: String) -> Bool {
        guard let resPath = Bundle.main.resourceURL?.path else { return false }
        return path.hasPrefix(resPath)
    }

    static func childEnvironment(adbPath: String, scrcpyPath: String? = nil) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["ADB"] = adbPath
        env["PATH"] = canonicalPathEnv
        env["SDL_VIDEO_MAC_FULLSCREEN_SPACES"] = "1"
        env["ADB_BURST_MODE"] = "1"
        env["ADB_MDNS"] = "1"
        env["ADB_MDNS_OPENSCREEN"] = "0"
        if let scrcpyPath, isBundledBinary(scrcpyPath),
           let bundledServer = Bundle.main.resourceURL?.appendingPathComponent("bin/scrcpy-server").path,
           FileManager.default.fileExists(atPath: bundledServer) {
            env["SCRCPY_SERVER_PATH"] = bundledServer
        } else {
            env.removeValue(forKey: "SCRCPY_SERVER_PATH")
        }
        return env
    }

    /// Fast TCP check on `127.0.0.1:5037` so we reuse an already-running ADB daemon untouched.
    static func isDaemonListeningOn5037() -> Bool {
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

    /// Starts the single host ADB daemon ONLY if port 5037 is not already accepting connections.
    /// Never restarts or tears down an active daemon.
    static func ensureDaemonRunning(adbPath: String) {
        if isDaemonListeningOn5037() { return }
        _ = runAdb(adbPath: adbPath, args: ["start-server"], timeoutSeconds: 6.0)
    }

    /// Deterministic serial selection: Tier 1 USB > Tier 2 `_adb-tls-connect._tcp` > Tier 3 `ip:port`.
    static func selectBestSerial(adbPath: String) -> (serial: String, isUsb: Bool)? {
        let out = runAdb(adbPath: adbPath, args: ["devices", "-l"], timeoutSeconds: 4.0)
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
            return (usb, true)
        }
        if let tls = tlsCandidates.first {
            return (tls, false)
        }
        if let tcp = tcpCandidates.first {
            return (tcp, false)
        }
        return nil
    }

    /// Single-shot combined preflight probe + DeX desktop-mode staging in one `adb shell` round-trip.
    static func runPreflight(
        adbPath: String,
        serial: String,
        isUsb: Bool,
        dexMode: Bool
    ) -> CastPreflightResult {
        if isUsb && !dexMode {
            // Fast path: USB Mirror only clears stale DeX global flag if needed in one tiny shell call.
            let prevDex = runAdb(
                adbPath: adbPath,
                args: ["-s", serial, "shell", "D=$(settings get global force_desktop_mode_on_external_displays 2>/dev/null); if [ \"$D\" = \"1\" ]; then settings put global force_desktop_mode_on_external_displays 0; fi; echo \"DEX=$D\""],
                timeoutSeconds: 3.0
            )
            let dexVal = parseKV(prevDex)["DEX"] ?? "0"
            return CastPreflightResult(
                serial: serial,
                transport: .usb,
                dualRadioWarning: false,
                previousDexFlag: dexVal,
                wifiFreqMhz: 0
            )
        }

        let dexStageSnippet: String
        if dexMode {
            dexStageSnippet = """
            settings put global force_desktop_mode_on_external_displays 1; \
            settings put global enable_freeform_support 1; \
            settings put global enable_non_resizable_multi_window 1;
            """
        } else {
            dexStageSnippet = """
            if [ "$D" = "1" ]; then settings put global force_desktop_mode_on_external_displays 0; fi;
            """
        }

        let probeCmd = """
        W=$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); \
        S=$(ip -4 -o addr show swlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); \
        if [ -z "$S" ]; then S=$(ip -4 -o addr show ap0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); fi; \
        F=$(dumpsys wifi 2>/dev/null | grep -m1 -oE 'Frequency: [0-9]+' | awk '{print $2}'); \
        D=$(settings get global force_desktop_mode_on_external_displays 2>/dev/null); \
        \(dexStageSnippet) \
        echo "WLAN=$W"; echo "SWLAN=$S"; echo "FREQ=$F"; echo "DEX=$D"
        """

        let out = runAdb(adbPath: adbPath, args: ["-s", serial, "shell", probeCmd], timeoutSeconds: 4.5)
        let kv = parseKV(out)
        let wlan = kv["WLAN"] ?? ""
        let swlan = kv["SWLAN"] ?? ""
        let freq = Int(kv["FREQ"] ?? "") ?? 0
        let prevDex = kv["DEX"] ?? "0"

        // Race-free wait when flipping force_desktop_mode_on_external_displays from 0 -> 1.
        if dexMode && prevDex != "1" {
            Thread.sleep(forTimeInterval: 0.15)
        }

        if isUsb {
            return CastPreflightResult(
                serial: serial,
                transport: .usb,
                dualRadioWarning: false,
                previousDexFlag: prevDex,
                wifiFreqMhz: freq
            )
        }

        let dualRadio = !wlan.isEmpty && !swlan.isEmpty
        let serialHost = serial.split(separator: ":").first.map(String.init) ?? ""
        let sharesSwlanSubnet = !swlan.isEmpty && !serialHost.isEmpty && sharesSlash24(serialHost, swlan)

        let transport: CastTransport
        if !swlan.isEmpty && (wlan.isEmpty || sharesSwlanSubnet) {
            transport = .mobileHotspot
        } else if freq > 0 && freq < 5000 {
            transport = .wifi24GHz
        } else {
            transport = .wifi5GHz
        }

        return CastPreflightResult(
            serial: serial,
            transport: transport,
            dualRadioWarning: dualRadio,
            previousDexFlag: prevDex,
            wifiFreqMhz: freq
        )
    }

    static func resetDexGlobalFlag(adbPath: String, serial: String) {
        guard !serial.isEmpty else { return }
        _ = runAdb(
            adbPath: adbPath,
            args: ["-s", serial, "shell", "settings", "put", "global", "force_desktop_mode_on_external_displays", "0"],
            timeoutSeconds: 3.0
        )
    }

    static func runAdb(adbPath: String, args: [String], timeoutSeconds: TimeInterval = 4.0) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adbPath)
        p.arguments = args
        p.environment = childEnvironment(adbPath: adbPath)
        p.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        do {
            try p.run()
        } catch {
            return ""
        }

        let deadline = DispatchWorkItem {
            if p.isRunning { p.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: deadline)

        let d1 = outPipe.fileHandleForReading.readDataToEndOfFile()
        let d2 = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        deadline.cancel()
        return (String(data: d1, encoding: .utf8) ?? "") + (String(data: d2, encoding: .utf8) ?? "")
    }

    /// Estimates the byte length of the `app_process` server command line that `scrcpy 5.0.1`
    /// forwards to Android (Samsung Android 16/17 truncates `/proc/self/cmdline` past ~215 B).
    /// Client-only flags (`--hwdec`, `--video-buffer`, `--audio-buffer`, `--audio-output-buffer`,
    /// `--window-title`, `--push-target`, `--mouse-bind`, `--keep-active`) cost 0 server bytes.
    static func estimateServerCmdlineBytes(_ args: [String]) -> Int {
        // Base `CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server 5.0.1`
        var bytes = 66
        var idx = 0
        while idx < args.count {
            let a = args[idx]
            func nextVal() -> String {
                if idx + 1 < args.count {
                    idx += 1
                    return args[idx]
                }
                return ""
            }
            if a == "-b" || a == "--video-bit-rate" {
                let v = nextVal()
                bytes += " video_bit_rate=\(v)".utf8.count
            } else if a.hasPrefix("--video-bit-rate=") {
                let v = String(a.dropFirst("--video-bit-rate=".count))
                bytes += " video_bit_rate=\(v)".utf8.count
            } else if a == "--max-fps" {
                let v = nextVal()
                bytes += " max_fps=\(v)".utf8.count
            } else if a.hasPrefix("--max-fps=") {
                let v = String(a.dropFirst("--max-fps=".count))
                bytes += " max_fps=\(v)".utf8.count
            } else if a == "-m" || a == "--max-size" {
                let v = nextVal()
                bytes += " max_size=\(v)".utf8.count
            } else if a.hasPrefix("--max-size=") {
                let v = String(a.dropFirst("--max-size=".count))
                bytes += " max_size=\(v)".utf8.count
            } else if a.hasPrefix("--new-display=") {
                let v = String(a.dropFirst("--new-display=".count))
                bytes += " new_display=\(v)".utf8.count
            } else if a == "--no-vd-destroy-content" {
                bytes += " vd_destroy_content=false".utf8.count
            } else if a == "-S" || a == "--turn-screen-off" {
                bytes += " power_off_on_close=false".utf8.count // client sends screen-off control; small safety budget
            } else if a == "--no-audio" {
                bytes += " audio=false".utf8.count
            } else if a == "-w" || a == "--stay-awake" {
                bytes += " stay_awake=true".utf8.count
            } else if a.hasPrefix("--video-codec=") {
                let v = String(a.dropFirst("--video-codec=".count))
                bytes += " video_codec=\(v)".utf8.count
            } else if a == "--mouse=uhid" || a == "--keyboard=uhid" {
                bytes += " control=true".utf8.count
            }
            idx += 1
        }
        return bytes
    }

    /// Builds the transport-adaptive `scrcpy 5.0.1` argument list and enforces `estimateServerCmdlineBytes < 210`.
    static func buildArguments(
        serial: String,
        dexMode: Bool,
        transport: CastTransport,
        dualRadioWarning: Bool,
        profile: String,
        userBitrateMbps: Int,
        userMaxFps: Int,
        userMaxDimension: Int,
        audioForwarding: Bool,
        stayAwake: Bool,
        mirrorTurnScreenOff: Bool,
        dexResolution: String,
        dexDpi: Int,
        dexTurnScreenOff: Bool,
        useHidOnUsb: Bool,
        phoneDropFolder: String
    ) -> (args: [String], serverBytes: Int) {
        var args: [String] = ["-s", serial]

        // Window title & client-side hardware decode (0 server bytes)
        let titlePrefix = dexMode ? "Samsung DeX" : "AndroidBridge Mirror"
        args.append("--window-title=\(titlePrefix) · \(transport.displayLabel)")
        args.append("--hwdec=videotoolbox")

        if stayAwake {
            args.append("--keep-active")
        }

        let cleanDrop = phoneDropFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDrop.isEmpty {
            let normalizedDrop = cleanDrop.hasSuffix("/") ? cleanDrop : (cleanDrop + "/")
            args.append("--push-target=\(normalizedDrop)")
        }

        if !audioForwarding {
            args.append("--no-audio")
        }

        // Resolve effective wireless tier
        let effectiveResilient = dualRadioWarning || transport == .mobileHotspot || transport == .wifi24GHz
        let resolvedProfile: String
        if !transport.isWireless {
            resolvedProfile = "usb"
        } else if profile == "auto" {
            resolvedProfile = effectiveResilient ? "hotspot" : "balanced"
        } else {
            resolvedProfile = profile
        }

        var bitrateMbps: Int
        var maxFps: Int
        var maxSize: Int = 0
        var videoBufferMs: Int = 0
        var audioBufferMs: Int = 0
        var audioOutputBufferMs: Int = 10
        var effectiveDexRes = dexResolution
        var effectiveDexDpi = dexDpi

        switch resolvedProfile {
        case "usb":
            bitrateMbps = dexMode ? (useHidOnUsb ? 8 : max(userBitrateMbps, 12)) : userBitrateMbps
            maxFps = dexMode ? 60 : userMaxFps
            maxSize = dexMode ? 0 : userMaxDimension
            videoBufferMs = 0
            audioBufferMs = 0
            audioOutputBufferMs = 10

        case "low":
            // Zero-buffer native for clean 5 GHz LAN
            bitrateMbps = min(max(userBitrateMbps, 4), 8)
            maxFps = 60
            maxSize = dexMode ? 0 : (userMaxDimension > 0 ? userMaxDimension : 1920)
            videoBufferMs = 0
            audioBufferMs = 0
            audioOutputBufferMs = 15

        case "balanced":
            // 5 GHz Wi-Fi LAN
            bitrateMbps = min(max(userBitrateMbps, 4), 6)
            maxFps = 60
            maxSize = dexMode ? 0 : (userMaxDimension > 0 ? min(userMaxDimension, 1920) : 1920)
            videoBufferMs = 35
            audioBufferMs = 65
            audioOutputBufferMs = 15
            if dexMode {
                effectiveDexRes = "1920x1080"
            }

        default:
            // "hotspot" — Hotspot / 2.4 GHz / Dual-Radio resilient sweet spot
            bitrateMbps = 4
            maxFps = 60
            maxSize = dexMode ? 0 : (userMaxDimension > 0 ? min(userMaxDimension, 1600) : 1600)
            videoBufferMs = 150
            audioBufferMs = 150
            audioOutputBufferMs = 15
            if dexMode {
                effectiveDexRes = "1920x1080"
                effectiveDexDpi = 160
            }
        }

        // Video bitrate (omit default 8M to save server cmdline bytes)
        if bitrateMbps != 8 {
            args.append(contentsOf: ["-b", "\(bitrateMbps)M"])
        }
        if maxFps > 0 {
            args.append("--max-fps=\(maxFps)")
        }

        if dexMode {
            args.append("--new-display=\(effectiveDexRes)/\(effectiveDexDpi)")
            args.append("--no-vd-destroy-content")
            if dexTurnScreenOff {
                args.append("-S")
            }
            if !transport.isWireless && useHidOnUsb {
                args.append("--mouse=uhid")
                args.append("--keyboard=uhid")
            } else {
                // 0 ms local Mac cursor + native right-click context menus on wireless & default USB DeX
                args.append("--mouse-bind=++++:bhsn")
            }
        } else {
            if maxSize > 0 {
                args.append(contentsOf: ["-m", "\(maxSize)"])
            }
            if mirrorTurnScreenOff {
                args.append("-S")
            }
        }

        // Client-only jitter & audio buffers (0 server bytes)
        if videoBufferMs > 0 {
            args.append("--video-buffer=\(videoBufferMs)")
        }
        if audioForwarding {
            if audioBufferMs > 0 {
                args.append("--audio-buffer=\(audioBufferMs)")
            }
            if audioOutputBufferMs > 0 {
                args.append("--audio-output-buffer=\(audioOutputBufferMs)")
            }
        }

        // Deterministic Samsung < 210 B server cmdline shedding
        var serverBytes = estimateServerCmdlineBytes(args)
        if serverBytes > 208 {
            // 1. Shed -b 8M if present
            if let idx = args.firstIndex(of: "-b"), idx + 1 < args.count, args[idx + 1] == "8M" {
                args.remove(at: idx + 1)
                args.remove(at: idx)
                serverBytes = estimateServerCmdlineBytes(args)
            }
        }
        if serverBytes > 208 {
            // 2. Shed --max-fps=60 (native refresh default)
            if let idx = args.firstIndex(of: "--max-fps=60") {
                args.remove(at: idx)
                serverBytes = estimateServerCmdlineBytes(args)
            }
        }
        if serverBytes > 208 {
            // 3. Shed --no-vd-destroy-content and -S as last resort
            args.removeAll { $0 == "--no-vd-destroy-content" }
            serverBytes = estimateServerCmdlineBytes(args)
            if serverBytes > 208 {
                args.removeAll { $0 == "-S" }
                serverBytes = estimateServerCmdlineBytes(args)
            }
        }

        return (args, serverBytes)
    }

    private static func parseKV(_ text: String) -> [String: String] {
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

    private static func sharesSlash24(_ ip1: String, _ ip2: String) -> Bool {
        let p1 = ip1.split(separator: ".")
        let p2 = ip2.split(separator: ".")
        guard p1.count == 4, p2.count == 4 else { return false }
        return p1[0] == p2[0] && p1[1] == p2[1] && p1[2] == p2[2]
    }
}

// MARK: - Ground-Up Screen Mirror & Samsung DeX Controller

/// Thin, zero-overhead launcher & lifecycle manager for `scrcpy 5.0.1`.
/// Single-daemon ADB, no floating HUD overlay, and no window-list polling.
@MainActor
final class ScreenMirrorWindow: NSWindowController, ObservableObject {
    static let shared = ScreenMirrorWindow()

    @Published private(set) var isCasting: Bool = false
    @Published private(set) var activeDexMode: Bool = false
    @Published private(set) var activeTransportLabel: String = ""
    @Published private(set) var dualRadioWarning: Bool = false
    @Published private(set) var lastDiagnosticsSummary: String = ""
    @Published private(set) var isControlBarVisible: Bool = false

    private(set) var isStreaming: Bool = false
    var isCastActive: Bool { isCasting }

    private var activeProcess: Process?
    private var adoptedPID: pid_t = 0
    private var activeSerial: String = ""
    private var activeAdbPath: String = ""
    private var activeIsWireless: Bool = false
    private var activeStartedAt: Date?
    private var userRequestedStop: Bool = false
    private var launchInFlight: Bool = false

    private init() {
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Public Controls

    func requestStartAndShow(dexMode: Bool = false, hidInputMode: Bool? = nil) {
        guard !launchInFlight else { return }

        if isCasting {
            // If already casting in the same mode, bring scrcpy to front; if switching mode, restart cleanly.
            if activeDexMode == dexMode {
                focusScrcpyWindow()
                return
            }
            stopCast(synchronousTeardown: false)
        }

        launchInFlight = true
        let settings = BridgeSettingsStore.shared
        let profile = settings.wirelessStreamProfile
        let userBitrate = settings.castBitrateMbps
        let userMaxFps = settings.castMaxFps
        let userMaxDim = settings.mirrorMaxDimension
        let audioOn = settings.mirrorAudioForwarding
        let stayAwake = settings.castStayAwake
        let mirrorOff = settings.mirrorTurnScreenOff
        let dexRes = settings.dexResolution
        let dexDpi = settings.dexDpi
        let dexOff = settings.dexTurnScreenOff
        let useHid = hidInputMode ?? settings.castDefaultHidInput
        let dropFolder = settings.phoneDropFolder

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let scrcpyPath = ScrcpyEnvironment.resolveScrcpyPath() else {
                await MainActor.run {
                    self?.launchInFlight = false
                    self?.presentAlert(
                        title: "scrcpy Not Installed",
                        message: "Install scrcpy 5.0.1 and Android Platform Tools via Homebrew in Terminal:\n\nbrew install scrcpy android-platform-tools"
                    )
                }
                return
            }
            guard let adbPath = ScrcpyEnvironment.resolveAdbPath() else {
                await MainActor.run {
                    self?.launchInFlight = false
                    self?.presentAlert(
                        title: "ADB Not Found",
                        message: "Install Android Platform Tools via Homebrew in Terminal:\n\nbrew install android-platform-tools"
                    )
                }
                return
            }

            ScrcpyEnvironment.ensureDaemonRunning(adbPath: adbPath)

            guard let selection = ScrcpyEnvironment.selectBestSerial(adbPath: adbPath) else {
                await MainActor.run {
                    self?.launchInFlight = false
                    self?.presentAlert(
                        title: "No Android Device Found",
                        message: "Connect your phone with a USB cable (USB Debugging enabled) or pair via Wireless Debugging QR in AndroidBridge."
                    )
                }
                return
            }

            let preflight = ScrcpyEnvironment.runPreflight(
                adbPath: adbPath,
                serial: selection.serial,
                isUsb: selection.isUsb,
                dexMode: dexMode
            )

            let built = ScrcpyEnvironment.buildArguments(
                serial: preflight.serial,
                dexMode: dexMode,
                transport: preflight.transport,
                dualRadioWarning: preflight.dualRadioWarning,
                profile: profile,
                userBitrateMbps: userBitrate,
                userMaxFps: userMaxFps,
                userMaxDimension: userMaxDim,
                audioForwarding: audioOn,
                stayAwake: stayAwake,
                mirrorTurnScreenOff: mirrorOff,
                dexResolution: dexRes,
                dexDpi: dexDpi,
                dexTurnScreenOff: dexOff,
                useHidOnUsb: useHid,
                phoneDropFolder: dropFolder
            )

            let plan = CastLaunchPlan(
                scrcpyPath: scrcpyPath,
                adbPath: adbPath,
                serial: preflight.serial,
                dexMode: dexMode,
                transport: preflight.transport,
                dualRadioWarning: preflight.dualRadioWarning,
                args: built.args,
                serverCmdlineBytes: built.serverBytes
            )

            await MainActor.run {
                self?.launchInFlight = false
                self?.spawnScrcpy(plan: plan)
            }
        }
    }

    func stopCast(synchronousTeardown: Bool = false) {
        userRequestedStop = true
        if let proc = activeProcess, proc.isRunning {
            proc.terminate()
        } else if adoptedPID > 0 {
            Darwin.kill(adoptedPID, SIGTERM)
            adoptedPID = 0
            finalizeCastTeardown(synchronous: synchronousTeardown, exitStatus: 0, lastStderrLine: nil)
            return
        }
        if synchronousTeardown {
            if let proc = activeProcess, proc.isRunning {
                proc.waitUntilExit()
            }
            finalizeCastTeardown(synchronous: true, exitStatus: 0, lastStderrLine: nil)
        }
    }

    func restartActiveCastWithCurrentSettings() {
        guard isCasting else { return }
        let mode = activeDexMode
        BridgeSettingsStore.shared.castSettingsDirty = false
        stopCast(synchronousTeardown: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.requestStartAndShow(dexMode: mode)
        }
    }

    func switchCastMode() {
        guard isCasting else { return }
        let nextMode = !activeDexMode
        stopCast(synchronousTeardown: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.requestStartAndShow(dexMode: nextMode)
        }
    }

    func toggleControlBar() {
        if CastControlBar.shared.isVisible {
            CastControlBar.shared.hide()
            isControlBarVisible = false
        } else if isCasting {
            CastControlBar.shared.show(dexMode: activeDexMode, transportLabel: activeTransportLabel)
            isControlBarVisible = true
        }
    }

    /// Sends an Android keyevent (Back=4, Home=3, Recents=187, VolUp=24, VolDown=25, Power=26) off the main thread.
    func sendAndroidKeyEvent(_ keyCode: Int) {
        let serialSnap = activeSerial.isEmpty ? TransferEngine.shared.currentActiveSerial : activeSerial
        let adbSnap = activeAdbPath.isEmpty ? (ScrcpyEnvironment.resolveAdbPath() ?? "") : activeAdbPath
        guard !serialSnap.isEmpty, !adbSnap.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            _ = ScrcpyEnvironment.runAdb(adbPath: adbSnap, args: ["-s", serialSnap, "shell", "input", "keyevent", "\(keyCode)"], timeoutSeconds: 2.5)
        }
    }

    /// Opens the phone's file picker so chosen files transfer straight to Mac and pop DragReadyChip.
    /// Prefers the existing :8765 WebSocket (zero adbd traffic during wireless cast), with agent/ADB fallback.
    func triggerSendFromPhone() {
        let dex = activeDexMode
        let sentOverWs = ConnectionManager.shared.send(type: .pickFileToMac, fields: ["dexMode": dex])
        if sentOverWs {
            ConnectionManager.shared.recordActivity("Select file(s) on phone to send to Mac…")
            return
        }
        if TransferEngine.shared.hasActiveDevice {
            TransferEngine.shared.requestPickFileOnPhone(displayId: dex ? 2 : 0)
            return
        }
        let serialSnap = activeSerial
        let adbSnap = activeAdbPath.isEmpty ? (ScrcpyEnvironment.resolveAdbPath() ?? "") : activeAdbPath
        guard !serialSnap.isEmpty, !adbSnap.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            _ = ScrcpyEnvironment.runAdb(
                adbPath: adbSnap,
                args: ["-s", serialSnap, "shell", "am", "start", "-n", "com.androidbridge/.ui.MainActivity", "--es", "action", "send_file"],
                timeoutSeconds: 3.0
            )
        }
    }

    /// Lightweight adoption via `pgrep -x scrcpy` (no window-list polling).
    func adoptExistingScrcpyIfNeeded() {
        guard !isCasting, activeProcess == nil else { return }
        Task.detached(priority: .utility) { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = ["-x", "scrcpy"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                guard p.terminationStatus == 0,
                      let str = String(data: data, encoding: .utf8),
                      let firstLine = str.split(separator: "\n").first,
                      let pid = pid_t(firstLine.trimmingCharacters(in: .whitespaces)) else {
                    return
                }
                await MainActor.run {
                    guard let self, !self.isCasting, self.activeProcess == nil else { return }
                    self.adoptedPID = pid
                    self.isCasting = true
                    self.activeTransportLabel = "External scrcpy"
                    self.applyIsolation(active: true, dexMode: false, isWireless: true)
                }
            } catch {
                return
            }
        }
    }

    func clearAdoptedScrcpyIfMatches(pid: pid_t) {
        guard adoptedPID == pid, pid > 0 else { return }
        adoptedPID = 0
        finalizeCastTeardown(synchronous: false, exitStatus: 0, lastStderrLine: nil)
    }

    // Legacy WebSocket fallback stubs (kept for FeatureRouter binary compatibility)
    func show() {}
    func handlePermissionNeeded() {}
    func handleDexUnavailable() {}
    func applyRotation(_ json: [String: Any]) {}
    func configureAudio(_ json: [String: Any]) {}
    func receiveAudio(_ data: Data) {}
    func applyFormat(_ json: [String: Any]) {}
    func display(frame data: Data) {}

    // MARK: - Spawn & Teardown

    private func spawnScrcpy(plan: CastLaunchPlan) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: plan.scrcpyPath)
        proc.arguments = plan.args
        proc.environment = ScrcpyEnvironment.childEnvironment(adbPath: plan.adbPath, scrcpyPath: plan.scrcpyPath)
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice

        let errPipe = Pipe()
        proc.standardError = errPipe

        // Bounded tail buffer for stderr so crash alerts have a clean diagnostic line without memory growth.
        final class StderrTail: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            func append(_ chunk: String) {
                lock.lock()
                for line in chunk.split(separator: "\n") {
                    let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty {
                        lines.append(t)
                        if lines.count > 12 { lines.removeFirst() }
                    }
                }
                lock.unlock()
            }
            func lastMeaningfulLine() -> String? {
                lock.lock()
                defer { lock.unlock() }
                return lines.last(where: { $0.contains("ERROR") || $0.contains("error") }) ?? lines.last
            }
        }
        let tail = StderrTail()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                tail.append(text)
            }
        }

        // Engage full Mac + Android cast isolation BEFORE launching scrcpy
        applyIsolation(active: true, dexMode: plan.dexMode, isWireless: plan.transport.isWireless)

        userRequestedStop = false
        activeProcess = proc
        activeSerial = plan.serial
        activeAdbPath = plan.adbPath
        activeIsWireless = plan.transport.isWireless
        activeStartedAt = Date()
        isCasting = true
        activeDexMode = plan.dexMode
        activeTransportLabel = plan.transport.displayLabel
        dualRadioWarning = plan.dualRadioWarning
        lastDiagnosticsSummary = "\(plan.dexMode ? "DeX" : "Mirror") · \(plan.transport.displayLabel) · cmdline \(plan.serverCmdlineBytes)B"
        BridgeSettingsStore.shared.castSettingsDirty = false

        NSLog(
            "AndroidBridge/Scrcpy: launching %@ (%@) serverCmdline=%dB args=%@",
            plan.dexMode ? "DeX" : "Mirror",
            plan.transport.displayLabel,
            plan.serverCmdlineBytes,
            plan.args.joined(separator: " ")
        )

        proc.terminationHandler = { [weak self] terminated in
            errPipe.fileHandleForReading.readabilityHandler = nil
            let status = terminated.terminationStatus
            let lastLine = tail.lastMeaningfulLine()
            Task { @MainActor [weak self] in
                guard let self, self.activeProcess === terminated else { return }
                self.finalizeCastTeardown(synchronous: false, exitStatus: status, lastStderrLine: lastLine)
            }
        }

        do {
            try proc.run()
            CastControlBar.shared.show(dexMode: plan.dexMode, transportLabel: plan.transport.displayLabel)
            isControlBarVisible = true
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            activeProcess = nil
            finalizeCastTeardown(synchronous: false, exitStatus: -1, lastStderrLine: error.localizedDescription)
            presentAlert(title: "Failed to Launch scrcpy", message: error.localizedDescription)
        }
    }

    private func finalizeCastTeardown(synchronous: Bool, exitStatus: Int32, lastStderrLine: String?) {
        let wasDex = activeDexMode
        let serialSnap = activeSerial
        let adbSnap = activeAdbPath
        let startedAt = activeStartedAt
        let wasUserStop = userRequestedStop

        activeProcess = nil
        adoptedPID = 0
        activeSerial = ""
        activeAdbPath = ""
        activeIsWireless = false
        activeStartedAt = nil
        userRequestedStop = false

        isCasting = false
        activeDexMode = false
        activeTransportLabel = ""
        dualRadioWarning = false
        isControlBarVisible = false
        CastControlBar.shared.hide()
        BridgeSettingsStore.shared.castSettingsDirty = false

        // 1. Restore awdl0 immediately if suppressed
        AwdlGuard.shared.restoreIfSuppressed(synchronous: synchronous)

        // 2. Reset Samsung DeX global desktop-mode flag cleanly
        if wasDex && !serialSnap.isEmpty && !adbSnap.isEmpty {
            if synchronous {
                ScrcpyEnvironment.resetDexGlobalFlag(adbPath: adbSnap, serial: serialSnap)
            } else {
                Task.detached(priority: .utility) {
                    ScrcpyEnvironment.resetDexGlobalFlag(adbPath: adbSnap, serial: serialSnap)
                }
            }
        }

        // 3. Release all Mac + Android cast isolation hooks
        applyIsolation(active: false, dexMode: false, isWireless: false)

        // 4. Show concise alert ONLY on unexpected fast crash (< 4s, non-zero exit, not user-stopped)
        if !synchronous, !wasUserStop, exitStatus != 0, let startedAt, Date().timeIntervalSince(startedAt) < 4.0 {
            let cleanErr = sanitizeStderrForAlert(lastStderrLine ?? "scrcpy exited with code \(exitStatus)")
            presentAlert(
                title: wasDex ? "Samsung DeX Stream Ended" : "Screen Mirror Ended",
                message: cleanErr
            )
        }
    }

    private func applyIsolation(active: Bool, dexMode: Bool, isWireless: Bool) {
        ClipboardSync.shared.setCastActive(active)
        TransferEngine.shared.setCastStreamActive(active)
        ConnectionManager.shared.notifyAndSetCastActive(active, dexMode: dexMode, isWireless: isWireless)
        WirelessAdbAutoConnector.shared.setCastActive(active)
        DragBridgeController.shared.setDexCastActive(active && dexMode)

        if active && isWireless && BridgeSettingsStore.shared.suppressAwdlDuringWirelessCast {
            AwdlGuard.shared.suppressIfConfigured()
        } else if !active {
            AwdlGuard.shared.restoreIfSuppressed(synchronous: false)
        }
    }

    private func focusScrcpyWindow() {
        let pid: pid_t = activeProcess?.processIdentifier ?? adoptedPID
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.activate(options: [.activateAllWindows])
    }

    private func sanitizeStderrForAlert(_ raw: String) -> String {
        // Strip any IPv4 addresses or serial-like tokens before showing in UI
        var cleaned = raw
        if let regex = try? NSRegularExpression(pattern: #"\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b"#) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "<device>")
        }
        return cleaned.count > 220 ? String(cleaned.prefix(217)) + "…" : cleaned
    }

    private func presentAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - Zero-Polling Draggable Cast Control Bar (0% Idle CPU)

/// Lightweight, non-activating Liquid Glass control bar for Mirror & DeX.
/// Uses zero timers and zero window-list polling: appears at the user's saved screen position
/// (default top-center) and can be dragged freely anywhere on screen.
@MainActor
final class CastControlBar: NSObject, NSWindowDelegate {
    static let shared = CastControlBar()

    private static let originXKey = "cast_control_bar_origin_x"
    private static let originYKey = "cast_control_bar_origin_y"

    private var panel: NSPanel?
    private var modeLabel: NSTextField?
    private var switchButton: NSButton?

    var isVisible: Bool { panel?.isVisible == true }

    private override init() { super.init() }

    func show(dexMode: Bool, transportLabel: String) {
        ensurePanel()
        guard let panel else { return }
        modeLabel?.stringValue = dexMode ? "DeX · \(transportLabel)" : "Mirror · \(transportLabel)"
        if let btn = switchButton {
            btn.image = NSImage(systemSymbolName: dexMode ? "iphone" : "desktopcomputer", accessibilityDescription: dexMode ? "Switch to Mirror" : "Switch to DeX")
            btn.toolTip = dexMode ? "Switch to Screen Mirror" : "Switch to Samsung DeX"
        }
        positionPanel(panel)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func windowDidMove(_ notification: Notification) {
        guard let frame = panel?.frame else { return }
        UserDefaults.standard.set(Double(frame.origin.x), forKey: Self.originXKey)
        UserDefaults.standard.set(Double(frame.origin.y), forKey: Self.originYKey)
    }

    private func positionPanel(_ panel: NSPanel) {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.originXKey) != nil,
           defaults.object(forKey: Self.originYKey) != nil {
            let savedX = CGFloat(defaults.double(forKey: Self.originXKey))
            let savedY = CGFloat(defaults.double(forKey: Self.originYKey))
            let clampedX = max(screenFrame.minX + 8, min(savedX, screenFrame.maxX - panel.frame.width - 8))
            let clampedY = max(screenFrame.minY + 8, min(savedY, screenFrame.maxY - panel.frame.height - 8))
            panel.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
        } else {
            let x = screenFrame.midX - panel.frame.width / 2
            let y = screenFrame.maxY - panel.frame.height - 14
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let barWidth: CGFloat = 456
        let barHeight: CGFloat = 40

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: barWidth, height: barHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.delegate = self

        let root = NSView(frame: NSRect(x: 0, y: 0, width: barWidth, height: barHeight))
        root.wantsLayer = true

        let glass = LiquidGlassAppKit.makeGlassContainer(frame: root.bounds, cornerRadius: 12, contentView: nil)
        glass.autoresizingMask = [.width, .height]
        root.addSubview(glass)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        let dot = NSView(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = NSColor.systemTeal.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
        ])
        stack.addArrangedSubview(dot)

        let label = NSTextField(labelWithString: "Mirror")
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        modeLabel = label
        stack.addArrangedSubview(label)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(spacer)

        func makeBtn(symbol: String, tooltip: String, tint: NSColor? = nil, action: Selector) -> NSButton {
            let b = NSButton()
            b.bezelStyle = .regularSquare
            b.isBordered = false
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
            b.imageScaling = .scaleProportionallyDown
            b.contentTintColor = tint ?? .labelColor
            b.toolTip = tooltip
            b.target = self
            b.action = action
            b.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                b.widthAnchor.constraint(equalToConstant: 26),
                b.heightAnchor.constraint(equalToConstant: 26),
            ])
            return b
        }

        stack.addArrangedSubview(makeBtn(symbol: "chevron.left", tooltip: "Back (⌥B)", action: #selector(onBack)))
        stack.addArrangedSubview(makeBtn(symbol: "house", tooltip: "Home (⌥H)", action: #selector(onHome)))
        stack.addArrangedSubview(makeBtn(symbol: "square.on.square", tooltip: "Recents (⌥S)", action: #selector(onRecents)))
        stack.addArrangedSubview(makeBtn(symbol: "square.and.arrow.up", tooltip: "Send File from Phone (pops Drag Chip)", tint: .systemTeal, action: #selector(onSendFromPhone)))
        stack.addArrangedSubview(makeBtn(symbol: "folder", tooltip: "Phone Files (⌘⇧P)", action: #selector(onPhoneFiles)))
        stack.addArrangedSubview(makeBtn(symbol: "speaker.wave.1", tooltip: "Volume Down (⌥↓)", action: #selector(onVolDown)))
        stack.addArrangedSubview(makeBtn(symbol: "speaker.wave.3", tooltip: "Volume Up (⌥↑)", action: #selector(onVolUp)))
        stack.addArrangedSubview(makeBtn(symbol: "power", tooltip: "Screen On/Off (⌥O)", action: #selector(onPower)))

        let sw = makeBtn(symbol: "desktopcomputer", tooltip: "Switch Mirror / DeX", action: #selector(onSwitchMode))
        switchButton = sw
        stack.addArrangedSubview(sw)

        stack.addArrangedSubview(makeBtn(symbol: "xmark.circle.fill", tooltip: "Stop Cast", tint: .systemRed, action: #selector(onStop)))

        p.contentView = root
        panel = p
    }

    @objc private func onBack() { ScreenMirrorWindow.shared.sendAndroidKeyEvent(4) }
    @objc private func onHome() { ScreenMirrorWindow.shared.sendAndroidKeyEvent(3) }
    @objc private func onRecents() { ScreenMirrorWindow.shared.sendAndroidKeyEvent(187) }
    @objc private func onSendFromPhone() { ScreenMirrorWindow.shared.triggerSendFromPhone() }
    @objc private func onPhoneFiles() { PhoneFilesWindow.shared.show() }
    @objc private func onVolDown() { ScreenMirrorWindow.shared.sendAndroidKeyEvent(25) }
    @objc private func onVolUp() { ScreenMirrorWindow.shared.sendAndroidKeyEvent(24) }
    @objc private func onPower() { ScreenMirrorWindow.shared.sendAndroidKeyEvent(26) }
    @objc private func onSwitchMode() { ScreenMirrorWindow.shared.switchCastMode() }
    @objc private func onStop() { ScreenMirrorWindow.shared.stopCast() }
}

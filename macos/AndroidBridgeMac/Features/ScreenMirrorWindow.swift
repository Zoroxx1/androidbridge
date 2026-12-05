import AppKit
import ApplicationServices
import Combine
import CoreWLAN
import Darwin
import Foundation

// MARK: - AWDL Anti-Stall Guard

/// Suppresses macOS `awdl0` (AirDrop / Handoff channel hops) ONLY while a wireless cast is running,
/// provided the user installed `/etc/sudoers.d/androidbridge-awdl` via `./tools/setup_awdl_guard.sh`.
final class AwdlGuard: @unchecked Sendable {
    static let shared = AwdlGuard()
    static let sudoersPath = "/etc/sudoers.d/androidbridge-awdl"

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.androidbridge.awdl.guard", qos: .utility)
    private var suppressed = false
    private var priorAwdlWasUp = true
    private var watchdogTimer: DispatchSourceTimer?

    static var isConfigured: Bool {
        FileManager.default.fileExists(atPath: sudoersPath)
    }

    private init() {}

    func suppressIfConfigured() {
        guard Self.isConfigured else { return }
        lock.lock()
        let alreadySuppressed = suppressed
        if !alreadySuppressed {
            priorAwdlWasUp = Self.isAwdlUp()
            suppressed = true
            watchdogTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(150))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let active = self.suppressed
                self.lock.unlock()
                guard active, Self.isAwdlUp() else { return }
                _ = Self.runIfconfig(action: "down")
            }
            watchdogTimer = timer
            timer.resume()
        }
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.suppressed
            self.lock.unlock()
            guard active, Self.isAwdlUp() else { return }
            _ = Self.runIfconfig(action: "down")
        }
    }

    func restoreIfSuppressed(synchronous: Bool = false) {
        lock.lock()
        let wasSuppressed = suppressed
        let shouldRestoreUp = priorAwdlWasUp
        suppressed = false
        priorAwdlWasUp = true
        let timer = watchdogTimer
        watchdogTimer = nil
        timer?.cancel()
        lock.unlock()
        guard wasSuppressed, shouldRestoreUp, Self.isConfigured else { return }

        if synchronous {
            _ = Self.runIfconfig(action: "up", quietFailure: true)
        } else {
            queue.async {
                _ = Self.runIfconfig(action: "up", quietFailure: true)
            }
        }
    }

    func start() { suppressIfConfigured() }
    func stop() { restoreIfSuppressed(synchronous: false) }

    private static func isAwdlUp() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(first) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            if let namePtr = cur.pointee.ifa_name, strcmp(namePtr, "awdl0") == 0 {
                return (cur.pointee.ifa_flags & UInt32(IFF_UP)) != 0
            }
            ptr = cur.pointee.ifa_next
        }
        return false
    }

    @discardableResult
    private static func runIfconfig(action: String, quietFailure: Bool = false) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/sbin/ifconfig", "awdl0", action]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 && !quietFailure {
                NSLog("AndroidBridge/AwdlGuard: ifconfig awdl0 \(action) exited with status \(p.terminationStatus)")
            }
            return p.terminationStatus
        } catch {
            if !quietFailure {
                NSLog("AndroidBridge/AwdlGuard: ifconfig awdl0 \(action) failed: \(error.localizedDescription)")
            }
            return -1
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
    let didMutateDexFlag: Bool
    let wifiFreqMhz: Int
}

struct CastLaunchPlan: Sendable {
    let scrcpyPath: String
    let adbPath: String
    let serial: String
    let dexMode: Bool
    let transport: CastTransport
    let dualRadioWarning: Bool
    let wifiFreqMhz: Int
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
                args: ["-s", serial, "shell", "pkill -f '[c]om.genymobile.scrcpy.Server' >/dev/null 2>&1 || true; D=$(settings get global force_desktop_mode_on_external_displays 2>/dev/null); if [ \"$D\" = \"1\" ]; then settings put global force_desktop_mode_on_external_displays 0; fi; echo \"DEX=$D\""],
                timeoutSeconds: 3.0
            )
            let dexVal = (parseKV(prevDex)["DEX"]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1") ? "1" : "0"
            return CastPreflightResult(
                serial: serial,
                transport: .usb,
                dualRadioWarning: false,
                previousDexFlag: dexVal,
                didMutateDexFlag: dexVal == "1",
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
        pkill -f '[c]om.genymobile.scrcpy.Server' >/dev/null 2>&1 || true; \
        W=$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); \
        S=$(ip -4 -o addr show swlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); \
        if [ -z "$S" ]; then S=$(ip -4 -o addr show ap0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); fi; \
        F=$(dumpsys wifi 2>/dev/null | sed -n 's/.*frequency= *\\([0-9][0-9]*\\).*/\\1/p' | head -n 1); \
        D=$(settings get global force_desktop_mode_on_external_displays 2>/dev/null); \
        \(dexStageSnippet) \
        echo "WLAN=$W"; echo "SWLAN=$S"; echo "FREQ=$F"; echo "DEX=$D"
        """

        let out = runAdb(adbPath: adbPath, args: ["-s", serial, "shell", probeCmd], timeoutSeconds: 4.5)
        let kv = parseKV(out)
        let wlan = kv["WLAN"] ?? ""
        let swlan = kv["SWLAN"] ?? ""
        let freq = Int(kv["FREQ"] ?? "") ?? 0
        let prevDex = ((kv["DEX"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == "1") ? "1" : "0"
        let didMutateDex = dexMode || prevDex == "1"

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
                didMutateDexFlag: didMutateDex,
                wifiFreqMhz: freq
            )
        }

        let dualRadio = !wlan.isEmpty && !swlan.isEmpty
        let serialHost = serial.split(separator: ":").first.map(String.init) ?? ""
        let sharesSwlanSubnet = !swlan.isEmpty && !serialHost.isEmpty && sharesSlash24(serialHost, swlan)
        let macBandMhz = macWifiChannelBandMhz()

        let transport: CastTransport
        let effectiveFreqMhz: Int
        if !swlan.isEmpty && (wlan.isEmpty || sharesSwlanSubnet) {
            transport = .mobileHotspot
            // Hotspot SoftAP runs independently of any phone STA frequency in dumpsys wifi:
            // trust macOS CoreWLAN channel band when available; treat 0/unknown conservatively (not 5 GHz).
            effectiveFreqMhz = macBandMhz > 0 ? macBandMhz : 0
        } else if (macBandMhz > 0 && macBandMhz < 5000) || (macBandMhz == 0 && freq > 0 && freq < 5000) {
            transport = .wifi24GHz
            effectiveFreqMhz = macBandMhz > 0 ? macBandMhz : freq
        } else {
            transport = .wifi5GHz
            effectiveFreqMhz = macBandMhz > 0 ? macBandMhz : freq
        }

        return CastPreflightResult(
            serial: serial,
            transport: transport,
            dualRadioWarning: dualRadio,
            previousDexFlag: prevDex,
            didMutateDexFlag: didMutateDex,
            wifiFreqMhz: effectiveFreqMhz
        )
    }

    private static func macWifiChannelBandMhz() -> Int {
        guard let ch = CWWiFiClient.shared().interface()?.wlanChannel() else { return 0 }
        switch ch.channelBand {
        case .band2GHz: return 2400
        case .band5GHz: return 5000
        case .band6GHz: return 6000
        case .bandUnknown: return 0
        @unknown default: return 0
        }
    }

    static func restoreDexGlobalFlag(adbPath: String, serial: String, value: String = "0") {
        guard !serial.isEmpty else { return }
        let target = (value.trimmingCharacters(in: .whitespacesAndNewlines) == "1") ? "1" : "0"
        _ = runAdb(
            adbPath: adbPath,
            args: ["-s", serial, "shell", "settings", "put", "global", "force_desktop_mode_on_external_displays", target],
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
    /// `--window-title`, `--push-target`, `--mouse-bind`, `-S`/`--turn-screen-off`,
    /// `--mouse=uhid`, `--keyboard=uhid`) cost 0 server bytes.
    static func estimateServerCmdlineBytes(_ args: [String]) -> Int {
        // Exact base: `app_process / com.genymobile.scrcpy.Server 5.0.1 scid=00000000 log_level=info` (77 B)
        var bytes = "app_process / com.genymobile.scrcpy.Server 5.0.1 scid=00000000 log_level=info".utf8.count
        var idx = 0
        func expandBitrate(_ raw: String) -> String {
            let upper = raw.uppercased()
            if upper.hasSuffix("M") {
                return String(upper.dropLast()) + "000000"
            }
            if upper.hasSuffix("K") {
                return String(upper.dropLast()) + "000"
            }
            return raw
        }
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
                let v = expandBitrate(nextVal())
                bytes += " video_bit_rate=\(v)".utf8.count
            } else if a.hasPrefix("--video-bit-rate=") {
                let v = expandBitrate(String(a.dropFirst("--video-bit-rate=".count)))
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
            } else if a == "--new-display" {
                bytes += " new_display=".utf8.count
            } else if a.hasPrefix("--new-display=") {
                let v = String(a.dropFirst("--new-display=".count))
                bytes += " new_display=\(v)".utf8.count
            } else if a == "--no-vd-destroy-content" {
                bytes += " vd_destroy_content=false".utf8.count
            } else if a == "--no-vd-system-decorations" {
                bytes += " vd_system_decorations=false".utf8.count
            } else if a == "--no-audio" {
                bytes += " audio=false".utf8.count
            } else if a == "--audio-bit-rate" {
                let v = expandBitrate(nextVal())
                bytes += " audio_bit_rate=\(v)".utf8.count
            } else if a.hasPrefix("--audio-bit-rate=") {
                let v = expandBitrate(String(a.dropFirst("--audio-bit-rate=".count)))
                bytes += " audio_bit_rate=\(v)".utf8.count
            } else if a.hasPrefix("--audio-codec=") {
                let v = String(a.dropFirst("--audio-codec=".count))
                bytes += " audio_codec=\(v)".utf8.count
            } else if a == "--keep-active" {
                bytes += " keep_active=true".utf8.count
            } else if a == "-w" || a == "--stay-awake" {
                bytes += " stay_awake=true".utf8.count
            } else if a.hasPrefix("--video-codec=") {
                let v = String(a.dropFirst("--video-codec=".count))
                bytes += " video_codec=\(v)".utf8.count
            } else if a.hasPrefix("--video-codec-options=") {
                let v = String(a.dropFirst("--video-codec-options=".count))
                bytes += " video_codec_options=\(v)".utf8.count
            } else if a == "--display-id" {
                let v = nextVal()
                bytes += " display_id=\(v)".utf8.count
            } else if a.hasPrefix("--display-id=") {
                let v = String(a.dropFirst("--display-id=".count))
                bytes += " display_id=\(v)".utf8.count
            } else if a == "--no-power-on" {
                bytes += " power_on=false".utf8.count
            } else if a == "--power-off-on-close" {
                bytes += " power_off_on_close=true".utf8.count
            } else if a.hasPrefix("--screen-off-timeout=") {
                let v = String(a.dropFirst("--screen-off-timeout=".count))
                bytes += " screen_off_timeout=\(v)".utf8.count
            } else if a == "--no-downsize-on-error" {
                bytes += " downsize_on_error=false".utf8.count
            } else if a == "--no-clipboard-autosync" {
                bytes += " clipboard_autosync=false".utf8.count
            } else if a == "--no-control" {
                bytes += " control=false".utf8.count
            }
            idx += 1
        }
        return bytes
    }

    /// Builds the transport-adaptive `scrcpy 5.0.1` argument list and keeps `estimateServerCmdlineBytes < 208`
    /// without ever dropping `--max-fps` or `--no-vd-destroy-content` or injecting video buffer lag.
    static func buildArguments(
        serial: String,
        dexMode: Bool,
        transport: CastTransport,
        dualRadioWarning: Bool,
        wifiFreqMhz: Int = 0,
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

        let effectiveTurnScreenOff = dexMode ? dexTurnScreenOff : mirrorTurnScreenOff
        if stayAwake {
            if !transport.isWireless {
                // Keep USB scrcpy path untouched
                args.append("--stay-awake")
            } else if !effectiveTurnScreenOff {
                // Wireless on battery ignores --stay-awake; --keep-active prevents screen timeout / DOZE.
                // When -S (--turn-screen-off) is requested, omit --keep-active so physical screen stays off.
                args.append("--keep-active")
            }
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
        let resolvedProfile: String
        if !transport.isWireless {
            resolvedProfile = "usb"
        } else if profile == "auto" {
            if dualRadioWarning || transport == .wifi24GHz || (transport == .mobileHotspot && wifiFreqMhz < 5000) {
                resolvedProfile = "auto_resilient"
            } else if transport == .mobileHotspot {
                resolvedProfile = "hotspot_fast"
            } else {
                resolvedProfile = "low"
            }
        } else {
            resolvedProfile = profile
        }

        let sanitizedBitrate = max(userBitrateMbps, 1)
        var bitrateMbps: Int
        var maxFps: Int
        var maxSize: Int = 0
        var audioBufferMs: Int = 0
        var audioOutputBufferMs: Int = 10
        let effectiveDexRes = dexResolution
        let effectiveDexDpi = dexDpi

        switch resolvedProfile {
        case "usb":
            bitrateMbps = dexMode ? (useHidOnUsb ? 8 : max(sanitizedBitrate, 12)) : sanitizedBitrate
            maxFps = dexMode ? (userMaxFps > 0 ? userMaxFps : 60) : userMaxFps
            maxSize = dexMode ? 0 : userMaxDimension
            audioBufferMs = 0
            audioOutputBufferMs = 10

        case "low":
            // Zero-Buffer Native (0 ms — Full user settings)
            bitrateMbps = sanitizedBitrate
            maxFps = userMaxFps
            maxSize = dexMode ? 0 : userMaxDimension
            audioBufferMs = 0
            audioOutputBufferMs = 10

        case "hotspot_fast":
            // Auto on 5 GHz Mobile Hotspot: cap bitrate/resolution to curb TCP Send-Q backlog & heat
            bitrateMbps = min(sanitizedBitrate, 4)
            maxFps = userMaxFps
            maxSize = dexMode ? 0 : (userMaxDimension > 0 ? min(userMaxDimension, 1600) : 1600)
            audioBufferMs = 50
            audioOutputBufferMs = 20

        case "balanced":
            // 5 GHz Wi-Fi Balanced: 0 ms video buffer, <= 50 ms audio jitter cushion, preserve user FPS & DeX res/DPI
            bitrateMbps = min(sanitizedBitrate, 6)
            maxFps = userMaxFps
            maxSize = dexMode ? 0 : (userMaxDimension > 0 ? min(userMaxDimension, 1920) : 1920)
            audioBufferMs = 50
            audioOutputBufferMs = 20

        case "auto_resilient":
            // Auto on 2.4 GHz or Dual-Radio: 0 ms video buffer, 50 ms audio, <=4 Mbps / <=1280 px
            bitrateMbps = min(sanitizedBitrate, 4)
            maxFps = userMaxFps
            maxSize = dexMode ? 0 : (userMaxDimension > 0 ? min(userMaxDimension, 1280) : 1280)
            audioBufferMs = 50
            audioOutputBufferMs = 20

        default:
            // "hotspot" — Hotspot / 2.4 GHz Resilient: 0 ms video buffer, 50 ms audio, <=4 Mbps / <=1600 px
            bitrateMbps = min(sanitizedBitrate, 4)
            maxFps = userMaxFps
            maxSize = dexMode ? 0 : (userMaxDimension > 0 ? min(userMaxDimension, 1600) : 1600)
            audioBufferMs = 50
            audioOutputBufferMs = 20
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
                // Disable scrcpy two-finger/right-click (Option+right-click still passes through)
                // so right-click pops AndroidBridge's Send File / DragReadyChip context menu.
                args.append("--mouse-bind=----:++++")
            }
        } else {
            if maxSize > 0 {
                args.append(contentsOf: ["-m", "\(maxSize)"])
            }
            if mirrorTurnScreenOff {
                args.append("-S")
            }
            if !transport.isWireless && useHidOnUsb {
                args.append("--mouse=uhid")
                args.append("--keyboard=uhid")
            } else {
                args.append("--mouse-bind=----:++++")
            }
        }

        // Client-only audio buffers (0 server bytes; video buffer is always 0 ms across all profiles)
        if audioForwarding {
            if audioBufferMs > 0 {
                args.append("--audio-buffer=\(audioBufferMs)")
            }
            if audioOutputBufferMs > 0 {
                args.append("--audio-output-buffer=\(audioOutputBufferMs)")
            }
        }

        // Hint hardware encoder for real-time low-latency frame pacing when cmdline has safe <204B headroom
        let codecOptsFlag = "--video-codec-options=low-latency=1,priority=0"
        if transport.isWireless, estimateServerCmdlineBytes(args + [codecOptsFlag]) < 204 {
            args.append(codecOptsFlag)
        }

        // Keep server cmdline < 208 B without ever dropping --max-fps or --no-vd-destroy-content
        var serverBytes = estimateServerCmdlineBytes(args)
        if serverBytes >= 208 {
            if let idx = args.firstIndex(of: "--stay-awake") {
                args.remove(at: idx)
                serverBytes = estimateServerCmdlineBytes(args)
            }
        }
        if serverBytes >= 208 {
            if let idx = args.firstIndex(of: "--keep-active") {
                args.remove(at: idx)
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

    struct WirelessAdbSetupResult: Sendable {
        let success: Bool
        let message: String
        let connectedEndpoint: String?
    }

    /// One-click USB -> Wireless ADB bootstrapper (`adb tcpip 5555` + IP detect + `adb connect`).
    /// Never restarts or kills the host ADB daemon.
    static func enableWirelessAdbViaUsb(
        adbPath: String,
        port: Int = 5555,
        onProgress: @Sendable (String) -> Void
    ) -> WirelessAdbSetupResult {
        ensureDaemonRunning(adbPath: adbPath)

        let devicesOut = runAdb(adbPath: adbPath, args: ["devices", "-l"], timeoutSeconds: 4.0)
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

        guard let usbSerial = usbSerials.first else {
            if let existing = wirelessSerials.first {
                return WirelessAdbSetupResult(
                    success: true,
                    message: "Already connected wirelessly (\(existing))",
                    connectedEndpoint: existing
                )
            }
            if hasUnauthorized {
                return WirelessAdbSetupResult(
                    success: false,
                    message: "Unlock phone & tap Allow USB Debugging",
                    connectedEndpoint: nil
                )
            }
            return WirelessAdbSetupResult(
                success: false,
                message: "Plug in your phone via USB first",
                connectedEndpoint: nil
            )
        }

        onProgress("Detecting phone IP…")
        let ipCmd = """
        S=$(ip -4 -o addr show swlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); \
        if [ -z "$S" ]; then S=$(ip -4 -o addr show ap0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); fi; \
        W=$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1); \
        echo "SWLAN=$S"; echo "WLAN=$W"
        """
        let ipOut = runAdb(adbPath: adbPath, args: ["-s", usbSerial, "shell", ipCmd], timeoutSeconds: 4.0)
        let kv = parseKV(ipOut)
        var rawIps: [String] = []
        for key in ["SWLAN", "WLAN"] {
            if let ip = kv[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ip.isEmpty, ip.split(separator: ".").count == 4, !rawIps.contains(ip) {
                rawIps.append(ip)
            }
        }

        guard !rawIps.isEmpty else {
            return WirelessAdbSetupResult(
                success: false,
                message: "Connect Mac & phone to Wi-Fi or Hotspot first",
                connectedEndpoint: nil
            )
        }

        let macIps = macLocalIPv4Addresses()
        let matchingSubnet = rawIps.filter { cand in macIps.contains { sharesSlash24($0, cand) } }
        let otherIps = rawIps.filter { !matchingSubnet.contains($0) }
        let orderedIps = matchingSubnet + otherIps

        onProgress("Enabling TCP/IP \(port)…")
        _ = runAdb(adbPath: adbPath, args: ["-s", usbSerial, "tcpip", "\(port)"], timeoutSeconds: 6.0)
        Thread.sleep(forTimeInterval: 1.5)

        for ip in orderedIps {
            let endpoint = "\(ip):\(port)"
            onProgress("Connecting \(endpoint)…")
            for attempt in 0..<2 {
                let connOut = runAdb(adbPath: adbPath, args: ["connect", endpoint], timeoutSeconds: 5.0)
                let lower = connOut.lowercased()
                if lower.contains("connected to") {
                    let verify = runAdb(adbPath: adbPath, args: ["devices"], timeoutSeconds: 3.0)
                    let online = verify.split(separator: "\n").contains { line in
                        let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                        return t.count >= 2 && t[0] == endpoint && t[1] == "device"
                    }
                    if online {
                        return WirelessAdbSetupResult(
                            success: true,
                            message: "Wireless ready (\(endpoint)) — safe to unplug",
                            connectedEndpoint: endpoint
                        )
                    }
                }
                if attempt == 0 {
                    Thread.sleep(forTimeInterval: 0.8)
                }
            }
        }

        return WirelessAdbSetupResult(
            success: false,
            message: "Could not reach \(orderedIps.joined(separator: " / ")):\(port) — check Wi-Fi/Hotspot",
            connectedEndpoint: nil
        )
    }

    private static func macLocalIPv4Addresses() -> [String] {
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
    @Published private(set) var isEnablingWirelessAdb: Bool = false
    @Published private(set) var wirelessAdbStatus: String = ""
    @Published private(set) var wirelessAdbStatusIsError: Bool = false

    private(set) var isStreaming: Bool = false
    var isCastActive: Bool { isCasting }
    var isWirelessCastActive: Bool { isCasting && activeIsWireless }

    private var activeProcess: Process?
    private var adoptedPID: pid_t = 0
    private var adoptedExitSource: DispatchSourceProcess?
    private var activeSerial: String = ""
    private var activeAdbPath: String = ""
    private var activeIsWireless: Bool = false
    private var activeHidMode: Bool = false
    private var activeStartedAt: Date?
    private var userRequestedStop: Bool = false
    private var launchInFlight: Bool = false
    private var launchGeneration: UInt64 = 0
    private var activeLaunchTask: Task<Void, Never>?
    private var wirelessAdbClearTask: Task<Void, Never>?
    private var sessionOriginalDexFlag: String?
    private var sessionDidMutateDexFlag: Bool = false
    private var sessionDexAdbPath: String = ""
    private var sessionDexSerial: String = ""
    private var isolationEngagedForCast: Bool = false

    private init() {
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Public Controls

    /// One-click USB -> Wireless ADB setup: enables `tcpip 5555`, detects phone Wi-Fi/Hotspot IP, and connects.
    func enableWirelessAdb() {
        guard !isEnablingWirelessAdb else { return }
        wirelessAdbClearTask?.cancel()
        wirelessAdbClearTask = nil
        isEnablingWirelessAdb = true
        wirelessAdbStatus = "Checking USB device…"
        wirelessAdbStatusIsError = false

        Task.detached(priority: .userInitiated) {
            guard let adbPath = ScrcpyEnvironment.resolveAdbPath() else {
                await MainActor.run {
                    ScreenMirrorWindow.shared.finishWirelessAdbSetup(success: false, message: "ADB not found — install android-platform-tools", endpoint: nil)
                }
                return
            }

            let result = ScrcpyEnvironment.enableWirelessAdbViaUsb(adbPath: adbPath) { progress in
                Task { @MainActor in
                    let controller = ScreenMirrorWindow.shared
                    guard controller.isEnablingWirelessAdb else { return }
                    controller.wirelessAdbStatus = progress
                }
            }

            await MainActor.run {
                ScreenMirrorWindow.shared.finishWirelessAdbSetup(success: result.success, message: result.message, endpoint: result.connectedEndpoint)
            }
        }
    }

    private func finishWirelessAdbSetup(success: Bool, message: String, endpoint: String?) {
        isEnablingWirelessAdb = false
        wirelessAdbStatus = message
        wirelessAdbStatusIsError = !success
        if success, let endpoint {
            ConnectionManager.shared.recordActivity("Wireless ADB ready (\(endpoint))")
        }
        wirelessAdbClearTask?.cancel()
        wirelessAdbClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled, !self.isEnablingWirelessAdb else { return }
            self.wirelessAdbStatus = ""
            self.wirelessAdbStatusIsError = false
        }
    }

    func requestStartAndShow(dexMode: Bool = false, hidInputMode: Bool? = nil, forceRestart: Bool = false) {
        if !launchInFlight && isCasting {
            // If already casting in the same mode & HID state, bring scrcpy to front; otherwise restart cleanly.
            if !forceRestart && activeDexMode == dexMode && (hidInputMode == nil || hidInputMode == activeHidMode) {
                focusScrcpyWindow()
                return
            }
        }

        var previousPID: pid_t = 0
        if isCasting {
            if let proc = activeProcess, proc.isRunning {
                previousPID = proc.processIdentifier
            } else if adoptedPID > 0 {
                previousPID = adoptedPID
            }
        }

        let priorLaunchTask = activeLaunchTask
        priorLaunchTask?.cancel()
        launchGeneration &+= 1
        let myGeneration = launchGeneration
        launchInFlight = true
        if isCasting {
            terminateRunningCastProcess(synchronousTeardown: false)
        }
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

        activeLaunchTask = Task.detached(priority: .userInitiated) { [weak self] in
            if let priorLaunchTask {
                await priorLaunchTask.value
            }

            if previousPID > 0 {
                let deadline = Date().addingTimeInterval(0.8)
                while Darwin.kill(previousPID, 0) == 0 && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
                if Darwin.kill(previousPID, 0) == 0 {
                    Darwin.kill(previousPID, SIGKILL)
                    let killDeadline = Date().addingTimeInterval(0.2)
                    while Darwin.kill(previousPID, 0) == 0 && Date() < killDeadline {
                        try? await Task.sleep(nanoseconds: 25_000_000)
                    }
                }
            }

            let stillCurrentBeforePreflight = await MainActor.run { [weak self] in
                guard let self else { return false }
                return self.launchGeneration == myGeneration && !Task.isCancelled
            }
            guard stillCurrentBeforePreflight else {
                await MainActor.run { [weak self] in
                    self?.finalizeAbortedLaunchIfNeeded(generation: myGeneration, adbPath: nil, serial: nil)
                }
                return
            }

            guard let scrcpyPath = ScrcpyEnvironment.resolveScrcpyPath() else {
                await MainActor.run { [weak self] in
                    guard let self, self.launchGeneration == myGeneration else { return }
                    self.finalizeAbortedLaunchIfNeeded(generation: myGeneration, adbPath: nil, serial: nil)
                    self.presentAlert(
                        title: "scrcpy Not Installed",
                        message: "Install scrcpy 5.0.1 and Android Platform Tools via Homebrew in Terminal:\n\nbrew install scrcpy android-platform-tools"
                    )
                }
                return
            }
            guard let adbPath = ScrcpyEnvironment.resolveAdbPath() else {
                await MainActor.run { [weak self] in
                    guard let self, self.launchGeneration == myGeneration else { return }
                    self.finalizeAbortedLaunchIfNeeded(generation: myGeneration, adbPath: nil, serial: nil)
                    self.presentAlert(
                        title: "ADB Not Found",
                        message: "Install Android Platform Tools via Homebrew in Terminal:\n\nbrew install android-platform-tools"
                    )
                }
                return
            }

            ScrcpyEnvironment.ensureDaemonRunning(adbPath: adbPath)

            guard let selection = ScrcpyEnvironment.selectBestSerial(adbPath: adbPath) else {
                await MainActor.run { [weak self] in
                    guard let self, self.launchGeneration == myGeneration else { return }
                    self.finalizeAbortedLaunchIfNeeded(generation: myGeneration, adbPath: adbPath, serial: nil)
                    self.presentAlert(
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

            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.sessionOriginalDexFlag == nil {
                    self.sessionOriginalDexFlag = preflight.previousDexFlag
                }
                if preflight.didMutateDexFlag {
                    self.sessionDidMutateDexFlag = true
                }
                self.sessionDexAdbPath = adbPath
                self.sessionDexSerial = preflight.serial
            }

            let stillCurrentAfterPreflight = await MainActor.run { [weak self] in
                guard let self else { return false }
                return self.launchGeneration == myGeneration && !Task.isCancelled
            }
            guard stillCurrentAfterPreflight else {
                let restoreTarget = await MainActor.run { [weak self] () -> String? in
                    guard let self else { return preflight.didMutateDexFlag ? preflight.previousDexFlag : nil }
                    // Only restore immediately if no newer launch preempted us OR if we were cancelled via stopCast;
                    // if a newer launch is starting right after us, restore the true pre-session value before it runs preflight.
                    let didMutate = self.sessionDidMutateDexFlag || preflight.didMutateDexFlag
                    let target = self.sessionOriginalDexFlag ?? preflight.previousDexFlag
                    if self.launchInFlight == false {
                        self.sessionOriginalDexFlag = nil
                        self.sessionDidMutateDexFlag = false
                        self.sessionDexAdbPath = ""
                        self.sessionDexSerial = ""
                    }
                    return didMutate ? target : nil
                }
                if let restoreTarget {
                    ScrcpyEnvironment.restoreDexGlobalFlag(adbPath: adbPath, serial: preflight.serial, value: restoreTarget)
                }
                await MainActor.run { [weak self] in
                    self?.finalizeAbortedLaunchIfNeeded(generation: myGeneration, adbPath: adbPath, serial: preflight.serial)
                }
                return
            }

            let built = ScrcpyEnvironment.buildArguments(
                serial: preflight.serial,
                dexMode: dexMode,
                transport: preflight.transport,
                dualRadioWarning: preflight.dualRadioWarning,
                wifiFreqMhz: preflight.wifiFreqMhz,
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
                wifiFreqMhz: preflight.wifiFreqMhz,
                args: built.args,
                serverCmdlineBytes: built.serverBytes
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.launchGeneration == myGeneration, !Task.isCancelled else {
                    if self.sessionDidMutateDexFlag && !self.launchInFlight {
                        let target = self.sessionOriginalDexFlag ?? preflight.previousDexFlag
                        Task.detached(priority: .utility) {
                            ScrcpyEnvironment.restoreDexGlobalFlag(adbPath: adbPath, serial: preflight.serial, value: target)
                        }
                        self.sessionOriginalDexFlag = nil
                        self.sessionDidMutateDexFlag = false
                        self.sessionDexAdbPath = ""
                        self.sessionDexSerial = ""
                    }
                    self.finalizeAbortedLaunchIfNeeded(generation: myGeneration, adbPath: adbPath, serial: preflight.serial)
                    return
                }
                self.launchInFlight = false
                self.activeLaunchTask = nil
                self.spawnScrcpy(plan: plan, useHid: useHid)
            }
        }
    }

    private func finalizeAbortedLaunchIfNeeded(generation: UInt64, adbPath: String?, serial: String?) {
        if launchGeneration == generation {
            launchInFlight = false
            activeLaunchTask = nil
        }
        guard !launchInFlight, !isCasting else { return }
        if sessionDidMutateDexFlag,
           let restoreSerial = serial ?? (sessionDexSerial.isEmpty ? nil : sessionDexSerial),
           let restoreAdb = adbPath ?? (sessionDexAdbPath.isEmpty ? nil : sessionDexAdbPath) {
            let target = sessionOriginalDexFlag ?? "0"
            Task.detached(priority: .utility) {
                ScrcpyEnvironment.restoreDexGlobalFlag(adbPath: restoreAdb, serial: restoreSerial, value: target)
            }
        }
        sessionOriginalDexFlag = nil
        sessionDidMutateDexFlag = false
        sessionDexAdbPath = ""
        sessionDexSerial = ""
        if isolationEngagedForCast {
            applyIsolation(active: false, dexMode: false, isWireless: false)
        }
    }

    func stopCast(synchronousTeardown: Bool = false) {
        launchGeneration &+= 1
        launchInFlight = false
        let launchTask = activeLaunchTask
        activeLaunchTask = nil
        launchTask?.cancel()
        if !isCasting {
            if sessionDidMutateDexFlag && !sessionDexSerial.isEmpty && !sessionDexAdbPath.isEmpty {
                let adbSnap = sessionDexAdbPath
                let serialSnap = sessionDexSerial
                let target = sessionOriginalDexFlag ?? "0"
                if synchronousTeardown {
                    ScrcpyEnvironment.restoreDexGlobalFlag(adbPath: adbSnap, serial: serialSnap, value: target)
                } else {
                    Task.detached(priority: .utility) {
                        ScrcpyEnvironment.restoreDexGlobalFlag(adbPath: adbSnap, serial: serialSnap, value: target)
                    }
                }
            }
            sessionOriginalDexFlag = nil
            sessionDidMutateDexFlag = false
            sessionDexAdbPath = ""
            sessionDexSerial = ""
            if isolationEngagedForCast {
                AwdlGuard.shared.restoreIfSuppressed(synchronous: synchronousTeardown)
                applyIsolation(active: false, dexMode: false, isWireless: false)
            }
            return
        }
        terminateRunningCastProcess(synchronousTeardown: synchronousTeardown)
    }

    private func terminateRunningCastProcess(synchronousTeardown: Bool) {
        userRequestedStop = true
        if let proc = activeProcess, proc.isRunning {
            proc.terminate()
            if synchronousTeardown {
                let deadline = Date().addingTimeInterval(1.0)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.025)
                }
                if proc.isRunning {
                    Darwin.kill(proc.processIdentifier, SIGKILL)
                    let killDeadline = Date().addingTimeInterval(0.2)
                    while proc.isRunning && Date() < killDeadline {
                        Thread.sleep(forTimeInterval: 0.025)
                    }
                }
            }
        } else if adoptedPID > 0 {
            let pid = adoptedPID
            Darwin.kill(pid, SIGTERM)
            if synchronousTeardown {
                let deadline = Date().addingTimeInterval(1.0)
                while Darwin.kill(pid, 0) == 0 && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.025)
                }
                if Darwin.kill(pid, 0) == 0 {
                    Darwin.kill(pid, SIGKILL)
                    let killDeadline = Date().addingTimeInterval(0.2)
                    while Darwin.kill(pid, 0) == 0 && Date() < killDeadline {
                        Thread.sleep(forTimeInterval: 0.025)
                    }
                }
            }
            adoptedPID = 0
            finalizeCastTeardown(synchronous: synchronousTeardown, exitStatus: 0, lastStderrLine: nil)
            return
        }
        if synchronousTeardown {
            finalizeCastTeardown(synchronous: true, exitStatus: 0, lastStderrLine: nil)
        }
    }

    func restartActiveCastWithCurrentSettings() {
        guard isCasting else { return }
        let mode = activeDexMode
        BridgeSettingsStore.shared.castSettingsDirty = false
        requestStartAndShow(dexMode: mode, forceRestart: true)
    }

    func switchCastMode() {
        guard isCasting else { return }
        requestStartAndShow(dexMode: !activeDexMode, forceRestart: true)
    }

    func toggleControlBar() {
        if CastControlBar.shared.isVisible {
            CastControlBar.shared.hide()
            isControlBarVisible = false
        } else if isCasting {
            let pid = activeProcess?.processIdentifier ?? adoptedPID
            CastControlBar.shared.show(
                serial: activeSerial,
                dexMode: activeDexMode,
                hidInputMode: activeHidMode,
                scrcpyPID: pid
            )
            isControlBarVisible = true
        }
    }

    /// Sends an Android keyevent (Back=4, Home=3, Recents=187, Apps=284, VolUp=24, VolDown=25, Power=26)
    /// targeting the DeX virtual display when appropriate.
    func sendAndroidKeyEvent(_ keyCode: Int, targetVirtualDisplay: Bool = true) {
        let serialSnap = activeSerial.isEmpty ? TransferEngine.shared.currentActiveSerial : activeSerial
        let adbSnap = activeAdbPath.isEmpty ? (ScrcpyEnvironment.resolveAdbPath() ?? "") : activeAdbPath
        guard !serialSnap.isEmpty, !adbSnap.isEmpty else { return }
        let dex = activeDexMode && targetVirtualDisplay
        let cachedDid = CastControlBar.shared.cachedDexDisplayId
        Task.detached(priority: .userInitiated) {
            var resolvedDid = cachedDid
            if dex && resolvedDid == nil {
                let q = ScrcpyEnvironment.runAdb(
                    adbPath: adbSnap,
                    args: ["-s", serialSnap, "shell", "dumpsys window displays | sed -n 's/.*mDisplayId=\\([1-9][0-9]*\\).*/\\1/p' | tail -n 1"],
                    timeoutSeconds: 2.5
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                if !q.isEmpty {
                    resolvedDid = q
                    await MainActor.run { CastControlBar.shared.cachedDexDisplayId = q }
                }
            }
            var args = ["-s", serialSnap, "shell", "input"]
            if dex, let did = resolvedDid {
                args.append(contentsOf: ["-d", did])
            }
            args.append(contentsOf: ["keyevent", "\(keyCode)"])
            _ = ScrcpyEnvironment.runAdb(adbPath: adbSnap, args: args, timeoutSeconds: 2.5)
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
            let dexDid = Int(CastControlBar.shared.cachedDexDisplayId ?? "") ?? 0
            TransferEngine.shared.requestPickFileOnPhone(displayId: dex ? dexDid : 0)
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
        guard !isCasting, !launchInFlight, activeProcess == nil, adoptedPID == 0 else { return }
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
                    guard let self, !self.isCasting, !self.launchInFlight, self.activeProcess == nil, self.adoptedPID == 0 else { return }
                    guard Darwin.kill(pid, 0) == 0 else { return }
                    let adoptedWireless = Self.isAdoptedProcessWireless(pid: pid)
                    self.adoptedPID = pid
                    self.activeIsWireless = adoptedWireless
                    self.isCasting = true
                    self.activeTransportLabel = adoptedWireless ? "External scrcpy (Wireless)" : "External scrcpy (USB)"
                    self.adoptedExitSource?.cancel()
                    let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
                    src.setEventHandler { [weak self] in
                        Task { @MainActor in
                            self?.clearAdoptedScrcpyIfMatches(pid: pid)
                        }
                    }
                    self.adoptedExitSource = src
                    src.resume()
                    self.applyIsolation(active: true, dexMode: false, isWireless: adoptedWireless)
                }
            } catch {
                return
            }
        }
    }

    func clearAdoptedScrcpyIfMatches(pid: pid_t) {
        adoptedExitSource?.cancel()
        adoptedExitSource = nil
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

    private func spawnScrcpy(plan: CastLaunchPlan, useHid: Bool) {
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
            let pid = proc.processIdentifier
            let resolvedHid = !plan.transport.isWireless && useHid
            activeHidMode = resolvedHid
            CastControlBar.shared.show(
                serial: plan.serial,
                dexMode: plan.dexMode,
                hidInputMode: resolvedHid,
                scrcpyPID: pid
            )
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
        adoptedExitSource?.cancel()
        adoptedExitSource = nil
        activeSerial = ""
        activeAdbPath = ""
        activeIsWireless = false
        activeHidMode = false
        activeStartedAt = nil
        userRequestedStop = false

        isCasting = false
        activeDexMode = false
        activeTransportLabel = ""
        dualRadioWarning = false
        isControlBarVisible = false
        CastControlBar.shared.hide()
        BridgeSettingsStore.shared.castSettingsDirty = false

        if !launchInFlight {
            // 1. Restore awdl0 immediately if suppressed
            AwdlGuard.shared.restoreIfSuppressed(synchronous: synchronous)

            // 2. Restore prior Samsung DeX global desktop-mode flag cleanly
            let restoreSerial = serialSnap.isEmpty ? sessionDexSerial : serialSnap
            let restoreAdb = adbSnap.isEmpty ? sessionDexAdbPath : adbSnap
            if (wasDex || sessionDidMutateDexFlag) && !restoreSerial.isEmpty && !restoreAdb.isEmpty {
                let restoreValue = sessionOriginalDexFlag ?? "0"
                if synchronous {
                    ScrcpyEnvironment.restoreDexGlobalFlag(adbPath: restoreAdb, serial: restoreSerial, value: restoreValue)
                } else {
                    Task.detached(priority: .utility) {
                        ScrcpyEnvironment.restoreDexGlobalFlag(adbPath: restoreAdb, serial: restoreSerial, value: restoreValue)
                    }
                }
            }
            sessionOriginalDexFlag = nil
            sessionDidMutateDexFlag = false
            sessionDexAdbPath = ""
            sessionDexSerial = ""

            // 3. Release all Mac + Android cast isolation hooks
            applyIsolation(active: false, dexMode: false, isWireless: false)
        }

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
        isolationEngagedForCast = active
        ClipboardSync.shared.setCastActive(active)
        TransferEngine.shared.setCastStreamActive(active)
        ConnectionManager.shared.notifyAndSetCastActive(active, dexMode: dexMode, isWireless: isWireless)
        WirelessAdbAutoConnector.shared.setCastActive(active)
        // Keep DragBridgeController right-click (two-finger tap -> Send File / DragReadyChip) active in BOTH Mirror & DeX.
        DragBridgeController.shared.setDexCastActive(false)

        if active && isWireless && BridgeSettingsStore.shared.suppressAwdlDuringWirelessCast {
            AwdlGuard.shared.suppressIfConfigured()
        } else {
            AwdlGuard.shared.restoreIfSuppressed(synchronous: false)
        }
    }

    nonisolated private static func isAdoptedProcessWireless(pid: pid_t) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", "\(pid)", "-o", "args="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let args = String(data: data, encoding: .utf8) ?? ""
            if args.contains("._adb-tls-") || args.contains(":5555") {
                return true
            }
            if let range = args.range(of: "-s ") {
                let tail = args[range.upperBound...].split(separator: " ").first ?? ""
                return tail.contains(":")
            }
        } catch {}
        return true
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

// MARK: - Docked Liquid Glass Cast Control Bar (Event-Driven AXObserver + Volume + DragBridge Sync)

@MainActor
private final class CastStripHoverView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

@MainActor
private final class CastStripGrabHandle: NSView {
    var onDragBegan: ((NSPoint) -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    private let iconView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 18).isActive = true
        heightAnchor.constraint(equalToConstant: 18).isActive = true

        iconView.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: "Move Control Bar")
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        iconView.contentTintColor = NSColor(white: 0.78, alpha: 1.0)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
        ])
        toolTip = "Drag to move control bar"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        NSCursor.closedHand.push()
        onDragBegan?(NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) {
        onDragMoved?(NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.pop()
        onDragEnded?()
    }
}

@MainActor
final class CastControlBar: NSObject {
    static let shared = CastControlBar()

    private var panel: NSPanel?
    private var axObserver: AXObserver?
    private var observedAppElement: AXUIElement?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var fallbackSyncTimer: Timer?
    private var fallbackTimerInterval: TimeInterval = 0
    private var bootstrapRetryCount = 0
    private var serial: String = ""
    private var isDexMode: Bool = false
    private var isHidMode: Bool = false
    private var isCollapsed: Bool = false
    private var isHovered: Bool = false
    private var scrcpyPID: pid_t = 0
    var cachedDexDisplayId: String?

    private var customOffsetFromAnchor: NSPoint?
    private var isUserDraggingBar: Bool = false
    private var dragStartMouseScreen: NSPoint = .zero
    private var dragStartPanelOrigin: NSPoint = .zero
    private var lastAnchorOrigin: NSPoint = .zero
    private var lastVisibleFrame: NSRect = .zero
    private var lastObservedScrcpyRect: CGRect?
    private var isScrcpyMovingOrResizing: Bool = false
    private var windowSettleTimer: Timer?
    private var spaceSettleTimer: Timer?
    private let windowQueryQueue = DispatchQueue(label: "com.androidbridge.castbar.windowquery", qos: .utility)
    private var inFlightWindowQuery: Bool = false
    private var pendingWindowResync: Bool = false
    private var syncGeneration: UInt64 = 0

    private var innerHostView: CastStripHoverView?
    private var controlsStackView: NSStackView?
    private var grabHandle: CastStripGrabHandle?
    private var actionButtons: [NSButton] = []
    private var modeButton: NSButton?
    private var hidButton: NSButton?
    private var collapseButton: NSButton?
    private var batteryLabel: NSTextField?
    private var batteryCancellables = Set<AnyCancellable>()

    var isVisible: Bool { panel?.isVisible == true }
    var currentScrcpyPID: pid_t { scrcpyPID }
    var currentSerial: String { serial }

    private static let expandedWidth: CGFloat = 358
    private static let collapsedWidth: CGFloat = 50
    private static let stripHeight: CGFloat = 24
    private static let idleAlpha: CGFloat = 0.62
    private static let hoverAlpha: CGFloat = 1.0

    private override init() { super.init() }

    func show(serial: String, dexMode: Bool, hidInputMode: Bool, scrcpyPID: pid_t) {
        self.serial = serial
        self.isDexMode = dexMode
        self.isHidMode = hidInputMode
        self.scrcpyPID = scrcpyPID
        self.cachedDexDisplayId = nil
        self.bootstrapRetryCount = 0
        self.isHovered = false
        self.customOffsetFromAnchor = nil
        self.isUserDraggingBar = false
        self.lastObservedScrcpyRect = nil
        self.isScrcpyMovingOrResizing = false
        self.windowSettleTimer?.invalidate()
        self.windowSettleTimer = nil
        self.spaceSettleTimer?.invalidate()
        self.spaceSettleTimer = nil
        self.syncGeneration &+= 1
        self.inFlightWindowQuery = false
        self.pendingWindowResync = false
        if panel == nil {
            buildPanel()
            observeBattery()
        }
        panel?.alphaValue = Self.idleAlpha
        updateBatteryBadge()
        updateButtonStates()
        startObservingScrcpy()
        syncToScrcpyWindow()
    }

    func hide() {
        stopObservingScrcpy()
        scrcpyPID = 0
        cachedDexDisplayId = nil
        isHovered = false
        customOffsetFromAnchor = nil
        isUserDraggingBar = false
        lastObservedScrcpyRect = nil
        isScrcpyMovingOrResizing = false
        windowSettleTimer?.invalidate()
        windowSettleTimer = nil
        spaceSettleTimer?.invalidate()
        spaceSettleTimer = nil
        syncGeneration &+= 1
        inFlightWindowQuery = false
        pendingWindowResync = false
        panel?.orderOut(nil)
        DragBridgeController.shared.hide()
    }

    private func setHovered(_ hovering: Bool) {
        guard isHovered != hovering, let panel else { return }
        isHovered = hovering
        let targetAlpha = (hovering || isUserDraggingBar) ? Self.hoverAlpha : Self.idleAlpha
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = targetAlpha
        }
    }

    private func handleGrabDragBegan(at screenPt: NSPoint) {
        guard let panel else { return }
        isUserDraggingBar = true
        dragStartMouseScreen = screenPt
        dragStartPanelOrigin = panel.frame.origin
        panel.alphaValue = Self.hoverAlpha
    }

    private func handleGrabDragMoved(to screenPt: NSPoint) {
        guard isUserDraggingBar, let panel else { return }
        let dx = screenPt.x - dragStartMouseScreen.x
        let dy = screenPt.y - dragStartMouseScreen.y
        var nextOrigin = NSPoint(
            x: dragStartPanelOrigin.x + dx,
            y: dragStartPanelOrigin.y + dy
        )
        let clampFrame = lastVisibleFrame.width > 0
            ? lastVisibleFrame
            : (NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
        nextOrigin.x = min(max(nextOrigin.x, clampFrame.minX + 4), clampFrame.maxX - panel.frame.width - 4)
        nextOrigin.y = min(max(nextOrigin.y, clampFrame.minY + 4), clampFrame.maxY - panel.frame.height - 4)
        let rounded = NSPoint(x: round(nextOrigin.x), y: round(nextOrigin.y))
        panel.setFrameOrigin(rounded)
        customOffsetFromAnchor = NSPoint(
            x: rounded.x - lastAnchorOrigin.x,
            y: rounded.y - lastAnchorOrigin.y
        )
    }

    private func handleGrabDragEnded() {
        isUserDraggingBar = false
        if !isHovered, let panel {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                panel.animator().alphaValue = Self.idleAlpha
            }
        }
    }

    private nonisolated static func cfBridge<T: AnyObject>(_ cf: CFTypeRef?, expectedTypeID: CFTypeID, as _: T.Type) -> T? {
        guard let cf, CFGetTypeID(cf) == expectedTypeID else { return nil }
        return Unmanaged<T>.fromOpaque(Unmanaged.passUnretained(cf).toOpaque()).takeUnretainedValue()
    }

    private nonisolated static func makeAXObserver(pid: pid_t) -> (AXObserver, AXUIElement)? {
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, _ in
            Task { @MainActor in
                CastControlBar.shared.syncToScrcpyWindow()
            }
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let observer = obs else {
            return nil
        }
        let appEl = AXUIElementCreateApplication(pid)
        let notes: [CFString] = [
            kAXMovedNotification as CFString,
            kAXResizedNotification as CFString,
            kAXMainWindowChangedNotification as CFString,
            kAXFocusedWindowChangedNotification as CFString,
            kAXWindowMiniaturizedNotification as CFString,
            kAXWindowDeminiaturizedNotification as CFString,
            kAXApplicationHiddenNotification as CFString,
            kAXApplicationShownNotification as CFString,
            kAXUIElementDestroyedNotification as CFString,
            kAXWindowCreatedNotification as CFString,
        ]
        for n in notes {
            AXObserverAddNotification(observer, appEl, n, nil)
        }
        return (observer, appEl)
    }

    private nonisolated static func installWorkspaceObservers() -> [NSObjectProtocol] {
        let nc = NSWorkspace.shared.notificationCenter
        let spaceObs = nc.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                CastControlBar.shared.handleActiveSpaceChanged()
            }
        }
        let syncNames: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ]
        var list: [NSObjectProtocol] = [spaceObs]
        for name in syncNames {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    CastControlBar.shared.syncToScrcpyWindow()
                }
            }
            list.append(obs)
        }
        return list
    }

    private func handleActiveSpaceChanged() {
        panel?.orderOut(nil)
        windowSettleTimer?.invalidate()
        windowSettleTimer = nil
        isScrcpyMovingOrResizing = false
        spaceSettleTimer?.invalidate()
        spaceSettleTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.spaceSettleTimer = nil
                self.lastObservedScrcpyRect = nil
                self.syncToScrcpyWindow()
            }
        }
    }

    private func scheduleWindowSettleReappear() {
        windowSettleTimer?.invalidate()
        windowSettleTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if (NSEvent.pressedMouseButtons & 1) != 0 {
                    self.scheduleWindowSettleReappear()
                    return
                }
                self.windowSettleTimer = nil
                self.isScrcpyMovingOrResizing = false
                self.syncToScrcpyWindow()
            }
        }
    }

    private func startObservingScrcpy() {
        stopObservingScrcpy()
        guard scrcpyPID > 0 else { return }
        attachAXObserverIfPossible()
        scheduleFallbackTimer(interval: axObserver != nil ? 3.0 : 0.75)
        workspaceObservers = Self.installWorkspaceObservers()
    }

    private func scheduleFallbackTimer(interval: TimeInterval) {
        if fallbackSyncTimer != nil, abs(fallbackTimerInterval - interval) < 0.01 {
            return
        }
        fallbackSyncTimer?.invalidate()
        fallbackTimerInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.scrcpyPID > 0 else { return }
                if self.axObserver == nil {
                    self.attachAXObserverIfPossible()
                    if self.axObserver != nil {
                        self.scheduleFallbackTimer(interval: 3.0)
                    }
                }
                self.syncToScrcpyWindow()
            }
        }
        timer.tolerance = interval * 0.25
        RunLoop.main.add(timer, forMode: .common)
        fallbackSyncTimer = timer
    }

    private func attachAXObserverIfPossible() {
        guard axObserver == nil, scrcpyPID > 0, AXIsProcessTrusted(),
              let (observer, appEl) = Self.makeAXObserver(pid: scrcpyPID) else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        axObserver = observer
        observedAppElement = appEl
    }

    private func stopObservingScrcpy() {
        fallbackSyncTimer?.invalidate()
        fallbackSyncTimer = nil
        fallbackTimerInterval = 0
        if let obs = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            axObserver = nil
        }
        observedAppElement = nil
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }

    private struct ScrcpyWindowMatch: Sendable {
        let rect: CGRect
        let windowNumber: Int
    }

    private struct WindowSnapshotEntry: Sendable {
        let ownerPID: pid_t
        let rect: CGRect
    }

    private struct WindowQuerySnapshot: Sendable {
        let scrcpyMatch: ScrcpyWindowMatch?
        let entries: [WindowSnapshotEntry]
    }

    private func refineScrcpyRectWithAX(_ onscreen: ScrcpyWindowMatch) -> ScrcpyWindowMatch {
        if let appEl = observedAppElement {
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) != .success || winRef == nil {
                var windowsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                   let list = windowsRef as? [AXUIElement], let first = list.first {
                    winRef = first
                }
            }
            if let winEl = Self.cfBridge(winRef, expectedTypeID: AXUIElementGetTypeID(), as: AXUIElement.self) {
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(winEl, kAXPositionAttribute as CFString, &posRef) == .success,
                   AXUIElementCopyAttributeValue(winEl, kAXSizeAttribute as CFString, &sizeRef) == .success,
                   let posVal = Self.cfBridge(posRef, expectedTypeID: AXValueGetTypeID(), as: AXValue.self),
                   let sizeVal = Self.cfBridge(sizeRef, expectedTypeID: AXValueGetTypeID(), as: AXValue.self) {
                    var pt = CGPoint.zero
                    var sz = CGSize.zero
                    let okPos = AXValueGetValue(posVal, .cgPoint, &pt)
                    let okSize = AXValueGetValue(sizeVal, .cgSize, &sz)
                    if okPos, okSize, pt.x.isFinite, pt.y.isFinite, sz.width.isFinite, sz.height.isFinite, sz.width > 120, sz.height > 120 {
                        return ScrcpyWindowMatch(rect: CGRect(origin: pt, size: sz), windowNumber: onscreen.windowNumber)
                    }
                }
            }
        }
        return onscreen
    }

    private nonisolated static func fetchWindowSnapshot(pid: pid_t) -> WindowQuerySnapshot {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return WindowQuerySnapshot(scrcpyMatch: nil, entries: [])
        }
        var bestRect: CGRect?
        var bestWinNum = 0
        var bestArea: CGFloat = 0
        var entries: [WindowSnapshotEntry] = []
        entries.reserveCapacity(list.count)

        for info in list {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? true
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let ownerPID = pid_t(pidNum.int32Value)
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.origin.x.isFinite, rect.origin.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
                continue
            }
            if ownerPID == pid, isOnscreen, rect.width > 120, rect.height > 120 {
                let area = rect.width * rect.height
                if area > bestArea {
                    bestArea = area
                    bestRect = rect
                    bestWinNum = (info[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
                }
            }
            if alpha > 0.05, rect.width > 80, rect.height > 80 {
                entries.append(WindowSnapshotEntry(ownerPID: ownerPID, rect: rect))
            }
        }
        let match = bestRect.map { ScrcpyWindowMatch(rect: $0, windowNumber: bestWinNum) }
        return WindowQuerySnapshot(scrcpyMatch: match, entries: entries)
    }

    private nonisolated static func isScrcpyOccluded(
        entries: [WindowSnapshotEntry],
        scrcpyPID: pid_t,
        selfPID: pid_t,
        cgRect: CGRect,
        hudZoneCG: CGRect
    ) -> Bool {
        let scrcpyArea = max(1.0, cgRect.width * cgRect.height)
        let hudZoneArea = max(1.0, hudZoneCG.width * hudZoneCG.height)

        for entry in entries {
            if entry.ownerPID == selfPID { continue }
            let winRect = entry.rect

            if entry.ownerPID == scrcpyPID {
                let match = winRect.intersection(cgRect)
                if !match.isNull, (match.width * match.height) >= scrcpyArea * 0.50 {
                    return false
                }
                continue
            }

            let bodyHit = winRect.intersection(cgRect)
            if !bodyHit.isNull, (bodyHit.width * bodyHit.height) >= scrcpyArea * 0.80 {
                return true
            }
            let hudHit = winRect.intersection(hudZoneCG)
            if !hudHit.isNull, (hudHit.width * hudHit.height) >= hudZoneArea * 0.55 {
                return true
            }
        }
        return false
    }

    private func applyPanelContentSize(_ size: NSSize) {
        let boundsRect = NSRect(origin: .zero, size: size)
        if let cv = panel?.contentView {
            if cv.frame != boundsRect { cv.frame = boundsRect }
            cv.needsLayout = true
            cv.layoutSubtreeIfNeeded()
        }
        if let inner = innerHostView {
            if inner.frame != boundsRect { inner.frame = boundsRect }
            inner.needsLayout = true
            inner.layoutSubtreeIfNeeded()
        }
        controlsStackView?.needsLayout = true
        controlsStackView?.layoutSubtreeIfNeeded()
    }

    private func syncToScrcpyWindow() {
        guard scrcpyPID > 0, panel != nil else { return }

        if kill(scrcpyPID, 0) != 0 && errno == ESRCH {
            ScreenMirrorWindow.shared.clearAdoptedScrcpyIfMatches(pid: scrcpyPID)
            hide()
            return
        }

        if inFlightWindowQuery {
            pendingWindowResync = true
            return
        }
        inFlightWindowQuery = true
        pendingWindowResync = false
        let pid = scrcpyPID
        let gen = syncGeneration
        windowQueryQueue.async { [weak self] in
            let snap = Self.fetchWindowSnapshot(pid: pid)
            Task { @MainActor [weak self] in
                guard let self, self.syncGeneration == gen else { return }
                self.inFlightWindowQuery = false
                guard self.scrcpyPID == pid, self.panel != nil else {
                    self.pendingWindowResync = false
                    return
                }
                self.applyWindowSnapshot(snap)
                if self.pendingWindowResync {
                    self.pendingWindowResync = false
                    self.syncToScrcpyWindow()
                }
            }
        }
    }

    private func applyWindowSnapshot(_ snap: WindowQuerySnapshot) {
        guard scrcpyPID > 0, let panel else { return }
        guard let matched = snap.scrcpyMatch else {
            panel.orderOut(nil)
            DragBridgeController.shared.update(cocoaVideoRect: .zero, cgVideoRect: .zero, serial: serial, dexMode: isDexMode, scrcpyPID: 0, active: false)
            if bootstrapRetryCount < 60 {
                bootstrapRetryCount += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.syncToScrcpyWindow()
                }
            }
            return
        }
        bootstrapRetryCount = 60
        let winInfo = refineScrcpyRectWithAX(matched)

        let cgRect = winInfo.rect
        let scrcpyWinNum = winInfo.windowNumber
        let primaryHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
        let appKitWinRect = NSRect(
            x: cgRect.origin.x,
            y: primaryHeight - (cgRect.origin.y + cgRect.height),
            width: cgRect.width,
            height: cgRect.height
        )
        let hostScreen = NSScreen.screens.max(by: {
            $0.frame.intersection(appKitWinRect).width * $0.frame.intersection(appKitWinRect).height <
                $1.frame.intersection(appKitWinRect).width * $1.frame.intersection(appKitWinRect).height
        }) ?? NSScreen.main
        let screenFrame = hostScreen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: primaryHeight)
        let visibleFrame = hostScreen?.visibleFrame ?? screenFrame
        let isFullscreen = (cgRect.width >= screenFrame.width - 2 && cgRect.height >= screenFrame.height - 2)
        let titlebarH: CGFloat = isFullscreen ? 0 : 28

        if spaceSettleTimer != nil {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }

        if !isUserDraggingBar, let prev = lastObservedScrcpyRect {
            let moved = abs(cgRect.origin.x - prev.origin.x) > 1.5
                || abs(cgRect.origin.y - prev.origin.y) > 1.5
                || abs(cgRect.width - prev.width) > 1.5
                || abs(cgRect.height - prev.height) > 1.5
            if moved {
                lastObservedScrcpyRect = cgRect
                isScrcpyMovingOrResizing = true
                if panel.isVisible { panel.orderOut(nil) }
                scheduleWindowSettleReappear()
                return
            }
        }
        lastObservedScrcpyRect = cgRect
        if isScrcpyMovingOrResizing {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }

        let anchorOrigin = isFullscreen ? screenFrame.origin : appKitWinRect.origin
        lastAnchorOrigin = anchorOrigin
        lastVisibleFrame = visibleFrame

        let pillW = isCollapsed ? Self.collapsedWidth : Self.expandedWidth
        let pillH = Self.stripHeight
        let rightAlignedX = min(
            max(appKitWinRect.maxX - pillW, visibleFrame.minX + 6),
            visibleFrame.maxX - pillW - 6
        )

        let targetOrigin: NSPoint
        if isUserDraggingBar {
            targetOrigin = panel.frame.origin
        } else if let customOffset = customOffsetFromAnchor {
            targetOrigin = NSPoint(
                x: min(max(anchorOrigin.x + customOffset.x, visibleFrame.minX + 4), visibleFrame.maxX - pillW - 4),
                y: min(max(anchorOrigin.y + customOffset.y, visibleFrame.minY + 4), visibleFrame.maxY - pillH - 4)
            )
        } else if isFullscreen {
            targetOrigin = NSPoint(
                x: visibleFrame.maxX - pillW - 14,
                y: visibleFrame.maxY - pillH - 8
            )
        } else if appKitWinRect.width >= 760 {
            let titlebarX = max(appKitWinRect.maxX - pillW - 10, appKitWinRect.minX + 78)
            targetOrigin = NSPoint(x: titlebarX, y: appKitWinRect.maxY - 26)
        } else if appKitWinRect.maxX + 8 + pillW <= visibleFrame.maxX {
            targetOrigin = NSPoint(
                x: appKitWinRect.maxX + 8,
                y: min(appKitWinRect.maxY - pillH - 2, visibleFrame.maxY - pillH - 4)
            )
        } else if appKitWinRect.maxY + 4 + pillH <= visibleFrame.maxY {
            targetOrigin = NSPoint(x: rightAlignedX, y: appKitWinRect.maxY + 4)
        } else if appKitWinRect.minY - pillH - 4 >= visibleFrame.minY {
            targetOrigin = NSPoint(x: rightAlignedX, y: appKitWinRect.minY - pillH - 4)
        } else if appKitWinRect.minX - 8 - pillW >= visibleFrame.minX {
            targetOrigin = NSPoint(
                x: appKitWinRect.minX - 8 - pillW,
                y: min(appKitWinRect.maxY - pillH - 2, visibleFrame.maxY - pillH - 4)
            )
        } else {
            targetOrigin = NSPoint(x: visibleFrame.maxX - pillW - 10, y: visibleFrame.maxY - pillH - 6)
        }

        let targetFrame = NSRect(x: round(targetOrigin.x), y: round(targetOrigin.y), width: pillW, height: pillH)
        let hudZoneCG = CGRect(
            x: targetFrame.origin.x,
            y: primaryHeight - (targetFrame.origin.y + targetFrame.height),
            width: targetFrame.width,
            height: targetFrame.height
        )

        let occluded = Self.isScrcpyOccluded(
            entries: snap.entries,
            scrcpyPID: scrcpyPID,
            selfPID: ProcessInfo.processInfo.processIdentifier,
            cgRect: cgRect,
            hudZoneCG: hudZoneCG
        )
        if occluded && !DragBridgeController.shared.isDragInFlight && !isUserDraggingBar {
            if panel.isVisible { panel.orderOut(nil) }
        } else {
            let sizeChanged = panel.frame.size != targetFrame.size
            if !isUserDraggingBar && panel.frame != targetFrame {
                panel.setFrame(targetFrame, display: true)
            }
            if sizeChanged {
                applyPanelContentSize(targetFrame.size)
            }
            if scrcpyWinNum > 0 {
                panel.order(.above, relativeTo: scrcpyWinNum)
            } else if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        }

        // Feed exact scrcpy video bounds to DragBridgeController so two-finger click (right-click)
        // pops the Send File / DragReadyChip context menu seamlessly in BOTH Mirror and DeX.
        let videoH = max(0, cgRect.height - titlebarH)
        let cocoaVideoRect = NSRect(
            x: cgRect.origin.x,
            y: primaryHeight - (cgRect.origin.y + cgRect.height),
            width: cgRect.width,
            height: videoH
        )
        let cgVideoRect = CGRect(
            x: cgRect.origin.x,
            y: cgRect.origin.y + titlebarH,
            width: cgRect.width,
            height: videoH
        )
        DragBridgeController.shared.update(
            cocoaVideoRect: cocoaVideoRect,
            cgVideoRect: cgVideoRect,
            serial: serial,
            dexMode: isDexMode,
            scrcpyPID: scrcpyPID,
            active: true
        )
    }

    private func buildPanel() {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.expandedWidth, height: Self.stripHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = false
        p.level = .normal
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.alphaValue = Self.idleAlpha
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]

        let inner = CastStripHoverView(frame: NSRect(x: 0, y: 0, width: Self.expandedWidth, height: Self.stripHeight))
        inner.autoresizingMask = [.width, .height]
        inner.onHoverChanged = { [weak self] hovering in
            self?.setHovered(hovering)
        }

        let grab = CastStripGrabHandle(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        grab.onDragBegan = { [weak self] pt in self?.handleGrabDragBegan(at: pt) }
        grab.onDragMoved = { [weak self] pt in self?.handleGrabDragMoved(to: pt) }
        grab.onDragEnded = { [weak self] in self?.handleGrabDragEnded() }
        grabHandle = grab

        let backBtn = makeIconBtn("chevron.left", tooltip: "Back", action: #selector(tapBack))
        let homeBtn = makeIconBtn("circle", tooltip: "Home", action: #selector(tapHome))
        let recentsBtn = makeIconBtn("square.on.square", tooltip: "Recents", action: #selector(tapRecents))
        let appsBtn = makeIconBtn("square.grid.2x2", tooltip: "Apps Drawer", action: #selector(tapApps))
        let sendBtn = makeIconBtn("square.and.arrow.up", tooltip: "Pick & Send File from Phone to Mac (Drag Chip)", action: #selector(pickFileFromPhone))
        let filesBtn = makeIconBtn("folder", tooltip: "Open Phone Files (⌘⇧P)", action: #selector(openPhoneFiles))
        let volDownBtn = makeIconBtn("speaker.wave.1", tooltip: "Volume Down", action: #selector(tapVolDown))
        let volUpBtn = makeIconBtn("speaker.wave.3", tooltip: "Volume Up", action: #selector(tapVolUp))
        let powerBtn = makeIconBtn("power", tooltip: "Phone Screen On/Off", action: #selector(tapPower))
        let modeBtn = makeIconBtn("desktopcomputer", tooltip: "Switch DeX / Normal Cast", action: #selector(toggleCastMode))
        let hidBtn = makeIconBtn("keyboard", tooltip: "Hardware UHID Input (USB)", action: #selector(toggleHidMode))
        let toggleBtn = makeIconBtn("chevron.left.2", tooltip: "Collapse Controls", action: #selector(toggleCollapse))

        let batLabel = NSTextField(labelWithString: "")
        batLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        batLabel.textColor = NSColor(white: 0.92, alpha: 1.0)
        batLabel.alignment = .center
        batLabel.lineBreakMode = .byClipping
        batLabel.isHidden = true
        batteryLabel = batLabel

        actionButtons = [backBtn, homeBtn, recentsBtn, appsBtn, sendBtn, filesBtn, volDownBtn, volUpBtn, powerBtn, modeBtn, hidBtn]
        modeButton = modeBtn
        hidButton = hidBtn
        collapseButton = toggleBtn

        let stack = NSStackView(views: [grab] + actionButtons + [batLabel, toggleBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 1
        stack.detachesHiddenViews = true
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false

        inner.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: inner.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: inner.centerYAnchor),
        ])

        innerHostView = inner
        controlsStackView = stack

        let container = LiquidGlassAppKit.makeGlassContainer(
            frame: NSRect(x: 0, y: 0, width: Self.expandedWidth, height: Self.stripHeight),
            cornerRadius: Self.stripHeight * 0.5,
            contentView: inner
        )
        container.wantsLayer = true
        container.layer?.cornerRadius = Self.stripHeight * 0.5
        container.layer?.borderWidth = 0.5
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        p.contentView = container
        panel = p
    }

    private func makeIconBtn(_ symbol: String, tooltip: String, action: Selector) -> NSButton {
        let b = NSButton(frame: NSRect(x: 0, y: 0, width: 22, height: 18))
        b.isBordered = false
        b.bezelStyle = .inline
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        b.imageScaling = .scaleProportionallyDown
        b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        b.contentTintColor = NSColor(white: 0.92, alpha: 1.0)
        b.toolTip = tooltip
        b.target = self
        b.action = action
        b.widthAnchor.constraint(equalToConstant: 22).isActive = true
        b.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return b
    }

    private func updateButtonStates() {
        modeButton?.image = NSImage(
            systemSymbolName: isDexMode ? "iphone" : "desktopcomputer",
            accessibilityDescription: isDexMode ? "Switch to Normal Cast" : "Switch to DeX Mode"
        )
        modeButton?.toolTip = isDexMode ? "Switch to Normal Cast" : "Switch to DeX Mode"
        modeButton?.contentTintColor = isDexMode ? .systemTeal : NSColor(white: 0.92, alpha: 1.0)
        hidButton?.contentTintColor = isHidMode ? .systemGreen : NSColor(white: 0.92, alpha: 1.0)

        for btn in actionButtons { btn.isHidden = isCollapsed }
        updateBatteryBadge()
        if isCollapsed { batteryLabel?.isHidden = true }

        let collapsePrimary = isCollapsed ? "slider.horizontal.3" : "chevron.left.2"
        let collapseFallback = isCollapsed ? "chevron.right" : "chevron.left"
        let collapseDesc = isCollapsed ? "Expand Controls" : "Collapse Controls"
        collapseButton?.image = NSImage(systemSymbolName: collapsePrimary, accessibilityDescription: collapseDesc)
            ?? NSImage(systemSymbolName: collapseFallback, accessibilityDescription: collapseDesc)
        collapseButton?.isHidden = false
        collapseButton?.toolTip = isCollapsed ? "Expand Cast Controls" : "Collapse Cast Controls"
    }

    private func observeBattery() {
        guard batteryCancellables.isEmpty else { return }
        BatteryStore.shared.$level
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in Task { @MainActor in self?.updateBatteryBadge() } }
            .store(in: &batteryCancellables)
        BatteryStore.shared.$isCharging
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in Task { @MainActor in self?.updateBatteryBadge() } }
            .store(in: &batteryCancellables)
    }

    private func updateBatteryBadge() {
        guard let lbl = batteryLabel else { return }
        if isCollapsed { lbl.isHidden = true; return }
        let bat = BatteryStore.shared
        if let txt = bat.compactText {
            lbl.stringValue = txt
            lbl.textColor = bat.isLow ? .systemRed : (bat.isCharging ? .systemGreen : NSColor(white: 0.92, alpha: 1.0))
            lbl.toolTip = "Phone Battery: \(bat.statusDescription)"
            lbl.isHidden = false
        } else {
            lbl.isHidden = true
        }
    }

    @objc nonisolated private func tapBack() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.sendAndroidKeyEvent(4) }
    }
    @objc nonisolated private func tapHome() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.sendAndroidKeyEvent(3) }
    }
    @objc nonisolated private func tapRecents() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.sendAndroidKeyEvent(187) }
    }
    @objc nonisolated private func tapApps() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.sendAndroidKeyEvent(284) }
    }
    @objc nonisolated private func pickFileFromPhone() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.triggerSendFromPhone() }
    }
    @objc nonisolated private func openPhoneFiles() {
        MainActor.assumeIsolated { PhoneFilesWindow.shared.show() }
    }
    @objc nonisolated private func tapVolDown() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.sendAndroidKeyEvent(25, targetVirtualDisplay: false) }
    }
    @objc nonisolated private func tapVolUp() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.sendAndroidKeyEvent(24, targetVirtualDisplay: false) }
    }
    @objc nonisolated private func tapPower() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.sendAndroidKeyEvent(26, targetVirtualDisplay: false) }
    }
    @objc nonisolated private func toggleCastMode() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.requestStartAndShow(dexMode: !isDexMode, hidInputMode: isHidMode) }
    }
    @objc nonisolated private func toggleHidMode() {
        MainActor.assumeIsolated { ScreenMirrorWindow.shared.requestStartAndShow(dexMode: isDexMode, hidInputMode: !isHidMode) }
    }
    @objc nonisolated private func toggleCollapse() {
        MainActor.assumeIsolated {
            isCollapsed.toggle()
            updateButtonStates()
            if let p = panel {
                let targetW = isCollapsed ? Self.collapsedWidth : Self.expandedWidth
                let newSize = NSSize(width: targetW, height: Self.stripHeight)
                let newOrigin = NSPoint(x: p.frame.midX - targetW * 0.5, y: p.frame.origin.y)
                p.setFrame(NSRect(origin: newOrigin, size: newSize), display: true)
                applyPanelContentSize(newSize)
            }
            syncToScrcpyWindow()
        }
    }
}

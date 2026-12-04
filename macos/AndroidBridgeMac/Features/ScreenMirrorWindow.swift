import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreMedia
import Darwin
import Foundation
import VideoToolbox

/// Scoped wireless anti-stall guard: suppresses macOS `awdl0` channel-hop sweeps ONLY while
/// a wireless Mirror/DeX cast is active (requires one-time `./tools/setup_awdl_guard.sh`).
/// RC-POSTSET-6: Checks `IFF_UP` in-process via `Darwin.getifaddrs()` (~3 µs, zero forks)
/// and only spawns `/usr/bin/sudo -n /sbin/ifconfig awdl0 down` if `awdl0` is actually UP.
final class AwdlGuard: @unchecked Sendable {
    static let shared = AwdlGuard()
    private static let sudoersPath = "/etc/sudoers.d/androidbridge-awdl"

    static var isConfigured: Bool {
        FileManager.default.fileExists(atPath: sudoersPath)
    }

    nonisolated static func isAwdlUp() -> Bool {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return false }
        defer { freeifaddrs(first) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cur {
            if let cName = entry.pointee.ifa_name,
               String(cString: cName) == "awdl0",
               (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0 {
                return true
            }
            cur = entry.pointee.ifa_next
        }
        return false
    }

    private let queue = DispatchQueue(label: "com.androidbridge.awdl.guard", qos: .utility)
    private var timer: DispatchSourceTimer?

    private init() {}

    func start() {
        queue.async {
            guard Self.isConfigured else { return }
            self.stopOnQueue()
            self.suppressOnce()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in
                self?.suppressOnce()
            }
            self.timer = t
            t.resume()
            NSLog("AndroidBridge/AwdlGuard: started zero-spawn wireless awdl0 guard")
        }
    }

    func stop() {
        queue.async {
            self.stopOnQueue()
        }
    }

    private func stopOnQueue() {
        if let existing = timer {
            existing.cancel()
            timer = nil
            NSLog("AndroidBridge/AwdlGuard: stopped wireless awdl0 guard")
        }
    }

    private func suppressOnce() {
        guard Self.isAwdlUp() else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/sbin/ifconfig", "awdl0", "down"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                NSLog("AndroidBridge/AwdlGuard: non-interactive sudo returned \(p.terminationStatus); pausing guard")
                stopOnQueue()
            }
        } catch {
            stopOnQueue()
        }
    }
}

/// Thread-safe in-memory cache of wireless serials that already had background Wi-Fi/BLE/Nearby
/// scans disabled in this session (RC-POSTSET-6: avoids redundant adb shell preflight on restarts).
private final class WirelessScanPreflightCache: @unchecked Sendable {
    static let shared = WirelessScanPreflightCache()
    private let lock = NSLock()
    private var serials = Set<String>()
    private var checkedAdbBurstDaemon = false

    func markIfNeeded(_ serial: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return serials.insert(serial).inserted
    }

    func markBurstCheckNeeded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if checkedAdbBurstDaemon { return false }
        checkedAdbBurstDaemon = true
        return true
    }
}

/// Screen mirror — Mac side.
///
/// - Handles `mirror_permission_needed` alert ("Tap 'Start Now' on your phone to begin mirroring.")
/// - Handles `video_rotation` (width/height aspect-preserving resize keeping same area)
/// - Plays forwarded system audio via AVAudioEngine + AVAudioPlayerNode
/// - Sends tap, drag-swipe, scrollWheel swipe (0.3 scale), keyDown keyCode, and >500ms hold-drag file requests
/// - Toolbar includes "Samsung DeX" toggle button and handles `dex_unavailable` alert
@MainActor
final class ScreenMirrorWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate {

    static let shared = ScreenMirrorWindow()

    private static let toolbarIdentifier = NSToolbar.Identifier("ScreenMirrorToolbar")
    private static let saveFrameItemIdentifier = NSToolbarItem.Identifier("SaveFrame")
    private static let dexItemIdentifier = NSToolbarItem.Identifier("SamsungDeX")

    private var displayLayer: AVSampleBufferDisplayLayer?
    private var formatDescription: CMVideoFormatDescription?
    /// BAT-04: Lightweight encoded AVCC GOP ring buffer (reset on IDR NAL type 5) decoded ONLY on "Save Frame" click.
    private var gopRingBuffer: [Data] = []
    private static let maxGopFrames = 120

    private var audioEngine: AVAudioEngine?
    private var audioPlayerNode: AVAudioPlayerNode?
    private var audioFormat: AVAudioFormat?

    private let mirrorView: MirrorView
    private let statusLabel = NSTextField(labelWithString: "Waiting for phone screen capture…")

    private var formatApplied = false

    private(set) var isStreaming = false

    private init() {
        let view = MirrorView(frame: NSRect(x: 0, y: 0, width: 420, height: 780))
        mirrorView = view

        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AndroidBridge — Screen"
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: Self.toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar

        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = view.bounds
        layer.videoGravity = .resizeAspect
        view.layer?.addSublayer(layer)
        displayLayer = layer

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
        ])

        view.onTap = { [weak self] x, y in
            self?.sendTap(x: x, y: y)
        }
        view.onSwipe = { [weak self] x1, y1, x2, y2 in
            self?.sendSwipe(x1: x1, y1: y1, x2: x2, y2: y2)
        }
        view.onKeyDown = { [weak self] keyCode, text in
            self?.sendKey(keyCode: keyCode, text: text)
        }
        view.onDropFilesToPhone = { [weak self] urls in
            self?.handleDroppedFinderURLs(urls)
        }
        view.isStreamingProvider = { [weak self] in
            self?.isStreaming == true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private var scrcpyProcess: Process?
    private var adoptedScrcpyPID: pid_t = 0

    /// Launches direct zero-prompt screen cast via scrcpy (USB or wireless ADB).
    /// Set `dexMode: true` to open a 1920x1080 virtual desktop display (Samsung DeX style).
    private var activeCastSerial: String?
    private var activeDexMode: Bool = false
    private var activeHidInputMode: Bool = false

    func clearAdoptedScrcpyIfMatches(pid: pid_t) {
        if adoptedScrcpyPID == pid {
            adoptedScrcpyPID = 0
        }
    }

    /// Re-attaches CastControlsHUD, DragBridgeController, and Android DeX/Mirror overlays
    /// if a scrcpy session is already open when AndroidBridgeMac starts or reconnects.
    func adoptExistingScrcpyIfNeeded() {
        if let existing = scrcpyProcess, existing.isRunning {
            TransferEngine.shared.requestEnsureOverlays()
            return
        }
        guard let pid = Self.findOnScreenScrcpyPID() else { return }
        let fallbackSerial = TransferEngine.shared.currentActiveSerial
        if adoptedScrcpyPID == pid, CastControlsHUD.shared.currentScrcpyPID == pid {
            if !fallbackSerial.isEmpty {
                CastControlsHUD.shared.updateSerialIfEmpty(fallbackSerial)
            }
            TransferEngine.shared.requestEnsureOverlays()
            return
        }
        let adbPath = TransferEngine.resolveAdbPath()
        DispatchQueue.global(qos: .utility).async {
            let info = Self.inspectRunningScrcpy(pid: pid, adbPath: adbPath, fallbackSerial: fallbackSerial)
            Task { @MainActor in
                let mgr = ScreenMirrorWindow.shared
                if let existing = mgr.scrcpyProcess, existing.isRunning { return }
                guard kill(pid, 0) == 0 else { return }
                mgr.adoptedScrcpyPID = pid
                mgr.activeCastSerial = info.serial.isEmpty ? nil : info.serial
                mgr.activeDexMode = info.dexMode
                mgr.activeHidInputMode = info.hidMode
                CastControlsHUD.shared.show(
                    serial: info.serial,
                    dexMode: info.dexMode,
                    hidInputMode: info.hidMode,
                    scrcpyPID: pid
                )
            }
        }
    }

    private nonisolated static func findOnScreenScrcpyPID() -> pid_t? {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var bestPID: pid_t?
        var bestArea: CGFloat = 0
        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            let owner = (info[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            let title = info[kCGWindowName as String] as? String ?? ""
            guard owner == "scrcpy" || title.hasPrefix("AndroidBridge —") else { continue }
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pid_t(pidNum.int32Value)
            guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { continue }
            guard let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let w = bounds["Width"] ?? 0
            let h = bounds["Height"] ?? 0
            let area = w * h
            if w > 120, h > 120, area > bestArea {
                bestArea = area
                bestPID = pid
            }
        }
        return bestPID
    }

    private nonisolated static func inspectRunningScrcpy(
        pid: pid_t,
        adbPath: String,
        fallbackSerial: String
    ) -> (serial: String, dexMode: Bool, hidMode: Bool) {
        var cmdLine = ""
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-p", "\(pid)", "-o", "command="]
        let psPipe = Pipe()
        ps.standardOutput = psPipe
        ps.standardError = FileHandle.nullDevice
        if (try? ps.run()) != nil {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                if ps.isRunning { ps.terminate() }
            }
            let data = psPipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            cmdLine = String(data: data, encoding: .utf8) ?? ""
        }
        let dexMode = cmdLine.contains("--new-display")
        let hidMode = cmdLine.contains("--mouse=uhid")
        var resolvedSerial = ""
        let tokens = cmdLine.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        for (idx, tok) in tokens.enumerated() {
            if (tok == "-s" || tok == "--serial"), idx + 1 < tokens.count {
                resolvedSerial = tokens[idx + 1]
                break
            } else if tok.hasPrefix("--serial=") {
                resolvedSerial = String(tok.dropFirst("--serial=".count))
                break
            }
        }
        if resolvedSerial.isEmpty {
            resolvedSerial = fallbackSerial
        }
        if resolvedSerial.isEmpty, FileManager.default.isExecutableFile(atPath: adbPath) {
            let adb = Process()
            adb.executableURL = URL(fileURLWithPath: adbPath)
            adb.arguments = ["devices"]
            let outPipe = Pipe()
            adb.standardOutput = outPipe
            adb.standardError = FileHandle.nullDevice
            if (try? adb.run()) != nil {
                DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) {
                    if adb.isRunning { adb.terminate() }
                }
                let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                adb.waitUntilExit()
                for line in out.split(separator: "\n").dropFirst() {
                    let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                    if parts.count >= 2, parts[1] == "device" {
                        resolvedSerial = String(parts[0])
                        break
                    }
                }
            }
        }
        return (resolvedSerial, dexMode, hidMode)
    }

    struct ScrcpyLaunchConfig: Sendable {
        let bitrateMbps: Int
        let maxFps: Int
        let stayAwake: Bool
        let mirrorMaxDimension: Int
        let audioForwarding: Bool
        let mirrorTurnScreenOff: Bool
        let dexResolution: String
        let dexDpi: Int
        let dexTurnScreenOff: Bool
        let pushTarget: String
        let wirelessStreamProfile: String
        let suppressAwdl: Bool
    }

    var isCastActive: Bool {
        if let existing = scrcpyProcess, existing.isRunning { return true }
        if adoptedScrcpyPID > 0, kill(adoptedScrcpyPID, 0) == 0 { return true }
        return false
    }

    func restartActiveCastWithCurrentSettings() {
        guard isCastActive else { return }
        requestStartAndShow(dexMode: activeDexMode, hidInputMode: activeHidInputMode)
    }

    private var launchGeneration: UInt64 = 0

    func requestStartAndShow(dexMode: Bool = false, hidInputMode: Bool? = nil) {
        launchGeneration &+= 1
        let currentGen = launchGeneration

        var previousPID: pid_t = 0
        if let existing = scrcpyProcess, existing.isRunning {
            previousPID = existing.processIdentifier
            existing.terminate()
            scrcpyProcess = nil
        }
        if adoptedScrcpyPID > 0 {
            if previousPID == 0 { previousPID = adoptedScrcpyPID }
            kill(adoptedScrcpyPID, SIGTERM)
            adoptedScrcpyPID = 0
        }

        let scrcpyPath = TransferEngine.resolveScrcpyPath()
        let adbPath = TransferEngine.resolveAdbPath()

        guard FileManager.default.isExecutableFile(atPath: scrcpyPath) else {
            show()
            ConnectionManager.shared.send(type: .mirrorStart)
            return
        }

        let settings = BridgeSettingsStore.shared
        let effectiveHid = hidInputMode ?? settings.castDefaultHidInput
        let rawPush = settings.phoneDropFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let pushTarget = rawPush.isEmpty ? "/sdcard/Download/AndroidBridge" : rawPush
        let config = ScrcpyLaunchConfig(
            bitrateMbps: max(2, min(settings.castBitrateMbps, 32)),
            maxFps: max(15, min(settings.castMaxFps, 120)),
            stayAwake: settings.castStayAwake,
            mirrorMaxDimension: settings.mirrorMaxDimension,
            audioForwarding: settings.mirrorAudioForwarding,
            mirrorTurnScreenOff: settings.mirrorTurnScreenOff,
            dexResolution: settings.dexResolution,
            dexDpi: settings.dexDpi,
            dexTurnScreenOff: settings.dexTurnScreenOff,
            pushTarget: pushTarget,
            wirelessStreamProfile: settings.wirelessStreamProfile,
            suppressAwdl: settings.suppressAwdlDuringWirelessCast
        )
        settings.castSettingsDirty = false

        let rawHost = ConnectionManager.shared.connectedHost ?? ""
        let phoneIP = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        Self.launchScrcpyInBackground(
            scrcpyPath: scrcpyPath,
            adbPath: adbPath,
            phoneIP: phoneIP,
            dexMode: dexMode,
            hidInputMode: effectiveHid,
            config: config,
            previousPID: previousPID,
            generation: currentGen
        )
    }

    /// RC-CRASH-1: Conservative byte estimator for Android `app_process` `/proc/self/cmdline`
    /// (base 98 B including wireless `tunnel_forward=true` worst case + server-forwarded key=value\0).
    /// Samsung `libsfplugin_ccodec.so` stack-smashes around 255 B; keep strictly < 215 B.
    nonisolated static func estimateServerCmdlineBytes(for cliArgs: [String]) -> Int {
        var total = 98
        for arg in cliArgs {
            if arg.hasPrefix("--video-bit-rate=") {
                let v = String(arg.dropFirst("--video-bit-rate=".count))
                let bps = v.hasSuffix("M") ? (Int(v.dropLast()) ?? 8) * 1_000_000 : (Int(v) ?? 8_000_000)
                total += "video_bit_rate=\(bps)".utf8.count + 1
            } else if arg.hasPrefix("--audio-bit-rate=") {
                let v = String(arg.dropFirst("--audio-bit-rate=".count))
                total += "audio_bit_rate=\(v)000".utf8.count + 1
            } else if arg.hasPrefix("--max-fps=") {
                let v = String(arg.dropFirst("--max-fps=".count))
                total += "max_fps=\(v)".utf8.count + 1
            } else if arg.hasPrefix("--max-size=") {
                let v = String(arg.dropFirst("--max-size=".count))
                total += "max_size=\(v)".utf8.count + 1
            } else if arg.hasPrefix("--new-display=") {
                let v = String(arg.dropFirst("--new-display=".count))
                total += "new_display=\(v)".utf8.count + 1
            } else if arg == "--stay-awake" {
                total += "stay_awake=true".utf8.count + 1
            } else if arg == "--power-off-on-close" {
                total += "power_off_on_close=true".utf8.count + 1
            } else if arg == "--no-audio" {
                total += "audio=false".utf8.count + 1
            } else if arg.hasPrefix("--video-codec-options=") {
                let v = String(arg.dropFirst("--video-codec-options=".count))
                total += "video_codec_options=\(v)".utf8.count + 1
            }
        }
        return total
    }

    private nonisolated static func launchScrcpyInBackground(
        scrcpyPath: String,
        adbPath: String,
        phoneIP: String,
        dexMode: Bool,
        hidInputMode: Bool,
        config: ScrcpyLaunchConfig,
        previousPID: pid_t,
        generation: UInt64
    ) {
        let adbDir = (adbPath as NSString).deletingLastPathComponent
        DispatchQueue.global(qos: .userInitiated).async {
            // RC-CRASH-3: Check launchGeneration BEFORE terminating anything.
            let stillCurrentSem = DispatchSemaphore(value: 0)
            final class BoolBox: @unchecked Sendable { var value = false }
            let currentBox = BoolBox()
            Task { @MainActor in
                currentBox.value = (ScreenMirrorWindow.shared.launchGeneration == generation)
                stillCurrentSem.signal()
            }
            stillCurrentSem.wait()
            guard currentBox.value else { return }

            if previousPID > 0 {
                let deadline = Date().addingTimeInterval(0.9)
                while Date() < deadline && kill(previousPID, 0) == 0 {
                    usleep(40_000)
                }
                if kill(previousPID, 0) == 0 {
                    kill(previousPID, SIGKILL)
                    usleep(80_000)
                }
                // RC-POSTSET-4: Give Android VirtualDisplay + AudioRecord (REMOTE_SUBMIX) + encoder
                // 350 ms to release cleanly over wireless ADB before starting the next cast.
                Thread.sleep(forTimeInterval: 0.35)
            }

            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(adbDir):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["ADB"] = adbPath
            env["ADB_BURST_MODE"] = "1"

            func runAdb(_ args: [String], timeoutSec: TimeInterval = 5.0) -> String {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: adbPath)
                p.arguments = args
                p.environment = env
                let outPipe = Pipe()
                let errPipe = Pipe()
                p.standardOutput = outPipe
                p.standardError = errPipe
                do {
                    try p.run()
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSec) {
                        if p.isRunning { p.terminate() }
                    }
                    p.waitUntilExit()
                } catch {
                    return error.localizedDescription
                }
                let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                return out + err
            }

            func onlineSerials() -> [String] {
                let out = runAdb(["devices"])
                return out.split(separator: "\n").dropFirst().compactMap { line in
                    let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                    guard parts.count >= 2, parts[1] == "device" else { return nil }
                    return String(parts[0])
                }
            }

            /// RC-CRASH-2: Group transports by ro.serialno, prefer USB -> direct ip:port -> mDNS,
            /// and disconnect duplicate wireless endpoints for the same physical device.
            func resolveCanonicalSerialAndPruneDuplicates() -> String? {
                var serials = onlineSerials()
                if serials.isEmpty, !phoneIP.isEmpty {
                    let target = "\(phoneIP):5555"
                    _ = runAdb(["connect", target], timeoutSec: 3.0)
                    serials = onlineSerials()
                }
                guard !serials.isEmpty else { return nil }
                if serials.count == 1 { return serials[0] }

                func priority(for s: String) -> Int {
                    if !s.contains(":") && !s.contains("_adb-tls") { return 0 } // USB
                    if s.contains(":") { return 1 } // direct IPv4:port
                    return 2 // mDNS _adb-tls-connect._tcp
                }

                var byHardwareId: [String: [String]] = [:]
                for s in serials {
                    let hw = runAdb(["-s", s, "shell", "getprop", "ro.serialno"], timeoutSec: 1.5)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if hw.isEmpty || hw.lowercased().contains("error") || hw.lowercased().contains("offline") {
                        if s.contains(":") { _ = runAdb(["disconnect", s], timeoutSec: 1.5) }
                        continue
                    }
                    byHardwareId[hw, default: []].append(s)
                }
                var chosen: String?
                for (_, group) in byHardwareId {
                    let sorted = group.sorted { priority(for: $0) < priority(for: $1) }
                    if let winner = sorted.first {
                        if chosen == nil || priority(for: winner) < priority(for: chosen!) {
                            chosen = winner
                        }
                        for dup in sorted.dropFirst() where dup.contains(":") {
                            _ = runAdb(["disconnect", dup], timeoutSec: 1.5)
                        }
                    }
                }
                return chosen ?? serials.sorted { priority(for: $0) < priority(for: $1) }.first
            }

            guard let chosenSerial = resolveCanonicalSerialAndPruneDuplicates() else {
                let hint = phoneIP.isEmpty
                    ? "Make sure your phone is connected in AndroidBridge first, then plug in USB once and run: adb tcpip 5555"
                    : "Could not reach ADB on \(phoneIP):5555. Plug your phone in via USB once and run: adb tcpip 5555 (or enable Wireless Debugging and run adb connect)."
                Task { @MainActor in
                    let alert = NSAlert()
                    alert.messageText = "Wireless Cast Not Ready"
                    alert.informativeText = hint
                    alert.alertStyle = .informational
                    alert.addButton(withTitle: "OK")
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
                return
            }

            let isWirelessSerial = chosenSerial.contains(":") || chosenSerial.contains("_adb-tls")
            // Genymobile/scrcpy #7080: Check `adb server-status` (NOT host-features) for `burst_mode: true`.
            // If the running ADB daemon was started without ADB_BURST_MODE=1, restart it cleanly once.
            if isWirelessSerial {
                let serverStatus = runAdb(["server-status"], timeoutSec: 2.0)
                if !serverStatus.contains("burst_mode: true") {
                    NSLog("AndroidBridge/ScreenMirror: ADB daemon missing burst_mode; restarting with ADB_BURST_MODE=1")
                    _ = runAdb(["kill-server"], timeoutSec: 3.0)
                    _ = runAdb(["start-server"], timeoutSec: 4.0)
                    if chosenSerial.contains(":") {
                        _ = runAdb(["connect", chosenSerial], timeoutSec: 3.0)
                    }
                }
            }

            // Ensure no orphaned scrcpy-server remains on the phone before launching the new session.
            _ = runAdb(["-s", chosenSerial, "shell", "pkill -f '[c]om.genymobile.scrcpy.Server' 2>/dev/null || true"])
            usleep(180_000)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: scrcpyPath)
            proc.environment = env

            if dexMode {
                _ = runAdb(["-s", chosenSerial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"])
                _ = runAdb(["-s", chosenSerial, "shell", "settings", "put", "global", "enable_freeform_support", "1"])
                _ = runAdb(["-s", chosenSerial, "shell", "settings", "put", "global", "force_desktop_mode_on_external_displays", "1"])
            } else {
                // RC-JITTER-3: Always clear dirty DeX global flag when starting normal Mirror Cast.
                _ = runAdb(["-s", chosenSerial, "shell", "settings", "put", "global", "force_desktop_mode_on_external_displays", "0"])
            }

            let cleanPushDir = config.pushTarget.hasSuffix("/") ? String(config.pushTarget.dropLast()) : config.pushTarget
            let pushTargetArg = cleanPushDir + "/"
            if isWirelessSerial && WirelessScanPreflightCache.shared.markIfNeeded(chosenSerial) {
                // RC-POSTSET-6: One-time per wireless serial preflight disabling background Wi-Fi/BLE/Nearby scans.
                _ = runAdb([
                    "-s", chosenSerial, "shell",
                    "mkdir -p '\(cleanPushDir)' && cmd wifi set-scan-always-available disabled 2>/dev/null || true; settings put global wifi_scan_always_enabled 0; settings put global ble_scan_always_enabled 0; settings put system nearby_scanning_enabled 0"
                ], timeoutSec: 3.0)
            } else {
                _ = runAdb(["-s", chosenSerial, "shell", "mkdir", "-p", cleanPushDir], timeoutSec: 3.0)
            }

            let effectiveBitrateMbps = (isWirelessSerial && config.wirelessStreamProfile == "hotspot")
                ? min(config.bitrateMbps, 4)
                : config.bitrateMbps
            var args = [
                "-s", chosenSerial,
                "--window-title", dexMode ? "AndroidBridge — Desktop (DeX)" : "AndroidBridge — Screen Cast",
                "--video-bit-rate=\(effectiveBitrateMbps)M",
                "--max-fps=\(config.maxFps)",
                "--mouse-bind=----:++++",
                "--push-target=\(pushTargetArg)",
            ]
            if config.stayAwake {
                args.append("--stay-awake")
            }
            if isWirelessSerial {
                // Branch B + scrcpy #4055/#7080: Hotspot Safe matches the verified 4M + 150ms/150ms/15ms profile.
                // USB casts always use full Settings bitrate at 0 ms zero-buffer.
                switch config.wirelessStreamProfile {
                case "hotspot":
                    args.append("--video-buffer=150")
                    if !config.audioForwarding {
                        args.append("--no-audio")
                    } else {
                        args.append("--audio-buffer=150")
                        args.append("--audio-output-buffer=15")
                    }
                case "balanced":
                    args.append("--video-buffer=25")
                    if !config.audioForwarding {
                        args.append("--no-audio")
                    } else {
                        args.append("--audio-buffer=50")
                    }
                case "smooth":
                    args.append("--video-buffer=50")
                    if !config.audioForwarding {
                        args.append("--no-audio")
                    } else {
                        args.append("--audio-buffer=80")
                    }
                default:
                    if !config.audioForwarding {
                        args.append("--no-audio")
                    }
                }
            } else if !config.audioForwarding {
                args.append("--no-audio")
            }
            if dexMode {
                args.append("--new-display=\(config.dexResolution)/\(config.dexDpi)")
                if config.dexTurnScreenOff {
                    args.append("--turn-screen-off")
                    args.append("--power-off-on-close")
                }
            } else {
                if config.mirrorMaxDimension > 0 {
                    args.append("--max-size=\(config.mirrorMaxDimension)")
                }
                if config.mirrorTurnScreenOff {
                    args.append("--turn-screen-off")
                }
            }
            if hidInputMode {
                args.append(contentsOf: ["--mouse=uhid", "--keyboard=uhid"])
            }

            // RC-CRASH-1 Hard Samsung <215 B cmdline guard.
            var estBytes = Self.estimateServerCmdlineBytes(for: args)
            if estBytes > 215, let stayIdx = args.firstIndex(of: "--stay-awake") {
                args.remove(at: stayIdx)
                _ = runAdb(["-s", chosenSerial, "shell", "svc", "power", "stayon", isWirelessSerial ? "wireless" : "usb"], timeoutSec: 2.0)
                estBytes = Self.estimateServerCmdlineBytes(for: args)
                NSLog("AndroidBridge/ScreenMirror: trimmed --stay-awake out-of-band to keep Samsung cmdline safe (est=\(estBytes) B)")
            }
            NSLog("AndroidBridge/ScreenMirror: launching scrcpy (wireless=\(isWirelessSerial), estCmdline=\(estBytes) B)")
            proc.arguments = args

            let stderrLogURL = Self.prepareScrcpyStderrLogFile()
            let stderrHandle = stderrLogURL.flatMap { try? FileHandle(forWritingTo: $0) }
            if let header = ("[launch] " + ([scrcpyPath] + args).joined(separator: " ") + "\n").data(using: .utf8) {
                try? stderrHandle?.write(contentsOf: header)
            }
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = stderrHandle ?? FileHandle.nullDevice

            Self.installScrcpyTerminationHandler(
                proc: proc,
                stderrLogURL: stderrLogURL,
                serial: chosenSerial,
                wasDexMode: dexMode,
                adbPath: adbPath,
                generation: generation
            )

            // Pause competing wireless adbd/mDNS/WebRTC traffic BEFORE scrcpy starts so scrcpy gets
            // exclusive access to the wireless ADB socket (matching standalone Terminal performance).
            TransferEngine.shared.setScrcpyActive(true)

            do {
                try proc.run()
                try? stderrHandle?.close()
                let scrcpyPID = proc.processIdentifier
                if isWirelessSerial && config.suppressAwdl {
                    AwdlGuard.shared.start()
                } else {
                    AwdlGuard.shared.stop()
                }
                Task { @MainActor in
                    let mgr = ScreenMirrorWindow.shared
                    guard mgr.launchGeneration == generation else {
                        if proc.isRunning { proc.terminate() }
                        return
                    }
                    mgr.adoptedScrcpyPID = 0
                    mgr.scrcpyProcess = proc
                    mgr.activeCastSerial = chosenSerial
                    mgr.activeDexMode = dexMode
                    mgr.activeHidInputMode = hidInputMode
                    ConnectionManager.shared.setCastActive(true)
                    ClipboardSync.shared.setCastActive(true)
                    CastControlsHUD.shared.show(serial: chosenSerial, dexMode: dexMode, hidInputMode: hidInputMode, scrcpyPID: scrcpyPID)
                    if BridgeSettingsStore.shared.dragOutEnabled {
                        TransferEngine.shared.requestEnsureOverlays()
                    }
                }
            } catch {
                try? stderrHandle?.close()
                TransferEngine.shared.setScrcpyActive(false)
                AwdlGuard.shared.stop()
                NSLog("AndroidBridge: scrcpy launch failed: \(error.localizedDescription)")
                Task { @MainActor in
                    ConnectionManager.shared.setCastActive(false)
                    ClipboardSync.shared.setCastActive(false)
                    ScreenMirrorWindow.shared.show()
                    ConnectionManager.shared.send(type: .mirrorStart)
                }
            }
        }
    }

    private nonisolated static func prepareScrcpyStderrLogFile() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches.appendingPathComponent("com.androidbridge.mac", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        let logURL = dir.appendingPathComponent("scrcpy-stderr.log")
        FileManager.default.createFile(
            atPath: logURL.path,
            contents: Data(),
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        )
        return logURL
    }

    private nonisolated static func installScrcpyTerminationHandler(
        proc: Process,
        stderrLogURL: URL?,
        serial: String,
        wasDexMode: Bool,
        adbPath: String,
        generation: UInt64
    ) {
        proc.terminationHandler = { terminated in
            let status = terminated.terminationStatus
            let pid = terminated.processIdentifier
            var errTail = ""
            if status != 0, status != 15, let stderrLogURL,
               let data = try? Data(contentsOf: stderrLogURL), !data.isEmpty {
                let slice = data.suffix(2048)
                errTail = String(data: slice, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            let errSnap = errTail
            Task { @MainActor in
                let mgr = ScreenMirrorWindow.shared
                // RC-POSTSET-4: Guard ALL teardown actions behind launchGeneration so terminating
                // proc1 during Mirror <-> DeX / HID / Settings restart never kills AwdlGuard,
                // never flips force_desktop_mode_on_external_displays=0 under proc2, and never
                // unpauses TransferEngine/ConnectionManager/ClipboardSync for the new cast.
                guard mgr.launchGeneration == generation else { return }
                TransferEngine.shared.setScrcpyActive(false)
                AwdlGuard.shared.stop()
                if mgr.scrcpyProcess?.processIdentifier == pid {
                    mgr.scrcpyProcess = nil
                    mgr.activeCastSerial = nil
                    CastControlsHUD.shared.hide()
                }
                if !mgr.isCastActive {
                    ConnectionManager.shared.setCastActive(false)
                    ClipboardSync.shared.setCastActive(false)
                }
                if wasDexMode, !serial.isEmpty {
                    DispatchQueue.global(qos: .utility).async {
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: adbPath)
                        p.arguments = ["-s", serial, "shell", "settings", "put", "global", "force_desktop_mode_on_external_displays", "0"]
                        var env = ProcessInfo.processInfo.environment
                        env["ADB"] = adbPath
                        p.environment = env
                        p.standardOutput = FileHandle.nullDevice
                        p.standardError = FileHandle.nullDevice
                        try? p.run()
                        p.waitUntilExit()
                    }
                }
                if status != 0, status != 15, !errSnap.isEmpty {
                    NSLog("[MirrorClickGuard] scrcpy exited (\(status)): \(errSnap)")
                }
            }
        }
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(mirrorView)
    }

    func handlePermissionNeeded() {
        let alert = NSAlert()
        alert.messageText = "Screen Mirror Permission Needed"
        alert.informativeText = "Tap 'Start Now' on your phone to begin mirroring."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func handleDexUnavailable() {
        let alert = NSAlert()
        alert.messageText = "Samsung DeX"
        alert.informativeText = "DeX is not available on this device."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func windowWillClose(_ notification: Notification) {
        isStreaming = false
        formatApplied = false
        formatDescription = nil
        gopRingBuffer.removeAll(keepingCapacity: false)
        stopMirrorAudio()
        statusLabel.stringValue = "Waiting for phone screen capture…"
        statusLabel.isHidden = false
        ConnectionManager.shared.send(
            type: .mirrorControl,
            fields: ["action": "stop"]
        )
    }

    // ------------------------------------------------------------ toolbar

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.dexItemIdentifier, Self.saveFrameItemIdentifier, .flexibleSpace]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.dexItemIdentifier, .flexibleSpace, Self.saveFrameItemIdentifier]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        if itemIdentifier == Self.dexItemIdentifier {
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Samsung DeX"
            item.toolTip = "Toggle Samsung DeX mode on phone"
            item.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "Samsung DeX")
            item.target = self
            item.action = #selector(toggleSamsungDex)
            return item
        }
        guard itemIdentifier == Self.saveFrameItemIdentifier else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = "Save Frame"
        item.toolTip = "Save current screen frame to Desktop"
        item.image = NSImage(systemSymbolName: "camera", accessibilityDescription: "Save Frame")
        item.target = self
        item.action = #selector(saveFrameToDesktop)
        return item
    }

    @objc private func toggleSamsungDex() {
        ConnectionManager.shared.send(type: .dexToggle)
    }

    @objc private func saveFrameToDesktop() {
        guard let data = latestFramePNGData() else {
            flashStatus("No frame available yet")
            return
        }
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = desktop.appendingPathComponent("AndroidBridge_\(stamp).png")
        do {
            try data.write(to: destination)
            flashStatus("Saved \(destination.lastPathComponent) to Desktop")
        } catch {
            flashStatus("Save failed: \(error.localizedDescription)")
        }
    }

    private func flashStatus(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.textColor = .white
        statusLabel.isHidden = false
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self else { return }
            if self.isStreaming {
                self.statusLabel.isHidden = true
            }
        }
    }

    // ------------------------------------------------------------ rotation & audio

    /// Resizes the window to match the new aspect ratio (width/height) while keeping the same area.
    func applyRotation(_ json: [String: Any]) {
        guard let window else { return }
        let w = Double(Packet.int64(json, "width"))
        let h = Double(Packet.int64(json, "height"))
        guard w > 0, h > 0 else { return }

        let currentSize = mirrorView.bounds.size
        let area = max(Double(currentSize.width * currentSize.height), 420.0 * 780.0)
        let aspect = w / h
        let newWidth = max(min(sqrt(area * aspect), 1100.0), 280.0)
        let newHeight = max(min(newWidth / aspect, 900.0), 280.0)

        let oldFrame = window.frame
        let contentRect = NSRect(origin: .zero, size: NSSize(width: newWidth, height: newHeight))
        let newFrameSize = window.frameRect(forContentRect: contentRect).size
        let newOrigin = NSPoint(
            x: oldFrame.midX - newFrameSize.width / 2,
            y: oldFrame.midY - newFrameSize.height / 2
        )
        window.setFrame(NSRect(origin: newOrigin, size: newFrameSize), display: true, animate: true)
    }

    func configureAudio(_ json: [String: Any]) {
        let sampleRate = Packet.double(json, "sampleRate")
        let channels = AVAudioChannelCount(max(Packet.int64(json, "channels"), 1))
        let rate = sampleRate > 0 ? sampleRate : 44_100
        startMirrorAudio(sampleRate: rate, channels: channels)
    }

    private func startMirrorAudio(sampleRate: Double, channels: AVAudioChannelCount) {
        stopMirrorAudio()
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: true
        ) else { return }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)

        do {
            try engine.start()
            player.play()
            audioEngine = engine
            audioPlayerNode = player
            audioFormat = format
        } catch {
            NSLog("AndroidBridge: mirror audio engine failed: \(error.localizedDescription)")
        }
    }

    func receiveAudio(_ data: Data) {
        if audioPlayerNode == nil {
            startMirrorAudio(sampleRate: 44_100, channels: 2)
        }
        guard let player = audioPlayerNode, let format = audioFormat else { return }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return }
        let frameCount = AVAudioFrameCount(data.count / bytesPerFrame)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return
        }
        buffer.frameLength = frameCount
        let audioBuffer = buffer.audioBufferList.pointee.mBuffers
        guard let dst = audioBuffer.mData else { return }
        let copyLen = min(data.count, Int(audioBuffer.mDataByteSize))
        data.withUnsafeBytes { raw in
            guard let src = raw.baseAddress else { return }
            memcpy(dst, src, copyLen)
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    private func stopMirrorAudio() {
        audioPlayerNode?.stop()
        audioEngine?.stop()
        audioPlayerNode = nil
        audioEngine = nil
        audioFormat = nil
    }

    // ------------------------------------------------------------ inbound video

    func applyFormat(_ json: [String: Any]) {
        let width = Int32(Packet.int64(json, "width"))
        let height = Int32(Packet.int64(json, "height"))
        guard width > 0, height > 0 else { return }

        let csd0 = Data(base64Encoded: Packet.string(json, "csd0")) ?? Data()
        let csd1 = Data(base64Encoded: Packet.string(json, "csd1")) ?? Data()

        let nalus = splitAnnexBNalus(csd0) + splitAnnexBNalus(csd1)
        var sps = [UInt8]()
        var pps = [UInt8]()
        for nal in nalus where !nal.isEmpty {
            let nalType = nal[0] & 0x1F
            if nalType == 7 && sps.isEmpty {
                sps = nal
            } else if nalType == 8 && pps.isEmpty {
                pps = nal
            }
        }
        if sps.isEmpty, !csd0.isEmpty {
            sps = [UInt8](csd0)
            stripStartCode(&sps)
        }
        if pps.isEmpty, !csd1.isEmpty {
            pps = [UInt8](csd1)
            stripStartCode(&pps)
        }
        guard !sps.isEmpty, !pps.isEmpty else { return }

        var descriptionOut: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBufferPointer { spsBuffer in
            pps.withUnsafeBufferPointer { ppsBuffer in
                guard let spsPtr = spsBuffer.baseAddress,
                      let ppsPtr = ppsBuffer.baseAddress else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes = [spsBuffer.count, ppsBuffer.count]
                return pointers.withUnsafeBufferPointer { pointerBuffer in
                    sizes.withUnsafeBufferPointer { sizeBuffer in
                        guard let ptrBase = pointerBuffer.baseAddress,
                              let sizeBase = sizeBuffer.baseAddress else {
                            return -1
                        }
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBase,
                            parameterSetSizes: sizeBase,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &descriptionOut
                        )
                    }
                }
            }
        }

        guard status == noErr, let description = descriptionOut else {
            NSLog("AndroidBridge: format description failed (\(status))")
            return
        }

        formatDescription = description
        gopRingBuffer.removeAll(keepingCapacity: true)
        formatApplied = true
        isStreaming = true
        statusLabel.isHidden = true
        show()
    }

    func display(frame data: Data) {
        guard formatApplied, data.count > 4, let displayLayer else { return }

        let declaredLength = Int(data[0]) << 24
            | Int(data[1]) << 16
            | Int(data[2]) << 8
            | Int(data[3])
        let payloadStart = 4
        guard declaredLength > 0, declaredLength <= data.count - payloadStart else { return }

        let accessUnit = Data(data[payloadStart..<(payloadStart + declaredLength)])
        guard let description = formatDescription else { return }

        let avcc = annexBToAVCC(accessUnit)
        guard !avcc.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let buffer = blockBuffer else { return }

        status = avcc.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: buffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard status == noErr else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = avcc.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: buffer,
            formatDescription: description,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sample = sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sample,
            createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately)
                .toOpaque()
            let value = Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            CFDictionarySetValue(first, key, value)
        }

        if displayLayer.isReadyForMoreMediaData {
            displayLayer.enqueue(sample)
        }
        recordGopFrame(avcc)
    }

    // ------------------------------------------------------------- On-Demand VideoToolbox Capture (BAT-04)

    private func recordGopFrame(_ avcc: Data) {
        if containsIDRNal(avcc) {
            gopRingBuffer.removeAll(keepingCapacity: true)
        }
        if gopRingBuffer.count >= Self.maxGopFrames {
            gopRingBuffer.removeFirst()
        }
        gopRingBuffer.append(avcc)
    }

    private func containsIDRNal(_ avcc: Data) -> Bool {
        var idx = 0
        while idx + 4 < avcc.count {
            let len = Int(avcc[idx]) << 24 | Int(avcc[idx + 1]) << 16 | Int(avcc[idx + 2]) << 8 | Int(avcc[idx + 3])
            idx += 4
            guard len > 0, idx + len <= avcc.count else { break }
            if (avcc[idx] & 0x1F) == 5 { return true }
            idx += len
        }
        return false
    }

    private func makeSampleBuffer(avcc: Data, description: CMVideoFormatDescription) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let buffer = blockBuffer else { return nil }
        status = avcc.withUnsafeBytes { rawBuffer -> OSStatus in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard status == noErr else { return nil }
        var sampleBuffer: CMSampleBuffer?
        var sampleSize = avcc.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: buffer,
            formatDescription: description,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        return status == noErr ? sampleBuffer : nil
    }

    private final class PixelBufferBox: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: CVPixelBuffer?
        func set(_ b: CVPixelBuffer) { lock.lock(); buffer = b; lock.unlock() }
        func get() -> CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return buffer }
    }

    private func latestFramePNGData() -> Data? {
        guard let description = formatDescription, !gopRingBuffer.isEmpty else {
            NSLog("[MirrorClickGuard] Save Frame skipped: no keyframe buffered yet")
            return nil
        }
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
        var sessionOut: VTDecompressionSession?
        guard VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: description,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sessionOut
        ) == noErr, let session = sessionOut else { return nil }
        defer { VTDecompressionSessionInvalidate(session) }

        let box = PixelBufferBox()
        for avcc in gopRingBuffer {
            guard let sample = makeSampleBuffer(avcc: avcc, description: description) else { continue }
            var infoFlags = VTDecodeInfoFlags()
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &infoFlags) { status, _, imageBuffer, _, _ in
                if status == noErr, let imageBuffer {
                    box.set(imageBuffer)
                }
            }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        guard let pixelBuffer = box.get() else { return nil }
        var cgImageOut: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImageOut)
        guard status == noErr, let cgImage = cgImageOut else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }

    // ------------------------------------------------------------- outbound

    private func sendTap(x: Double, y: Double) {
        ConnectionManager.shared.send(
            type: .input,
            fields: ["x": x, "y": y, "action": "tap"]
        )
    }

    private func sendSwipe(x1: Double, y1: Double, x2: Double, y2: Double) {
        ConnectionManager.shared.send(
            type: .input,
            fields: ["x1": x1, "y1": y1, "x2": x2, "y2": y2, "action": "swipe"]
        )
    }

    private func sendKey(keyCode: Int, text: String) {
        ConnectionManager.shared.send(
            type: .input,
            fields: ["keyCode": keyCode, "text": text, "action": "key"]
        )
    }

    private func sendDragFileRequest(x: Double, y: Double) {
        ConnectionManager.shared.send(
            type: .dragFileRequest,
            fields: ["x": x, "y": y]
        )
        flashStatus("Requesting dragged file from phone…")
    }

    private func handleDroppedFinderURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let rawDir = BridgeSettingsStore.shared.phoneDropFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let dropDir = rawDir.isEmpty ? "/sdcard/Download/AndroidBridge" : rawDir
        if TransferEngine.shared.hasActiveDevice {
            flashStatus("Sending \(urls.count) item(s) to \(dropDir)…")
            for url in urls {
                TransferEngine.shared.push(
                    localURL: url,
                    toRemoteDir: dropDir
                ) { [weak self] err in
                    Task { @MainActor in
                        if let err {
                            self?.flashStatus("Send failed: \(err.localizedDescription)")
                        } else {
                            self?.flashStatus("✓ Sent \(url.lastPathComponent) to phone")
                        }
                    }
                }
            }
        } else {
            flashStatus("Sending \(urls.count) file(s) over Wi-Fi…")
            FileTransfer.shared.send(urls: urls)
        }
    }

    // ------------------------------------------------------------ plumbing

    private func splitAnnexBNalus(_ data: Data) -> [[UInt8]] {
        guard !data.isEmpty else { return [] }
        let bytes = [UInt8](data)
        var nalus: [[UInt8]] = []
        var i = 0
        var start = -1
        while i < bytes.count {
            let scLen: Int
            if i + 3 < bytes.count,
               bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 0, bytes[i + 3] == 1 {
                scLen = 4
            } else if i + 2 < bytes.count,
                      bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                scLen = 3
            } else {
                scLen = 0
            }
            if scLen > 0 {
                if start >= 0 && i > start {
                    nalus.append(Array(bytes[start..<i]))
                }
                i += scLen
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0 && start < bytes.count {
            nalus.append(Array(bytes[start..<bytes.count]))
        } else if start < 0 {
            nalus.append(bytes)
        }
        return nalus
    }

    private func annexBToAVCC(_ data: Data) -> Data {
        var nalus: [Data] = []
        var current = Data()
        var index = 0
        var sawStartCode = false

        while index < data.count {
            if index + 3 < data.count,
               data[index] == 0, data[index + 1] == 0,
               data[index + 2] == 0, data[index + 3] == 1 {
                if !current.isEmpty { nalus.append(current) }
                current = Data()
                sawStartCode = true
                index += 4
            } else if index + 2 < data.count,
                      data[index] == 0, data[index + 1] == 0,
                      data[index + 2] == 1 {
                if !current.isEmpty { nalus.append(current) }
                current = Data()
                sawStartCode = true
                index += 3
            } else {
                current.append(data[index])
                index += 1
            }
        }
        if !current.isEmpty { nalus.append(current) }

        guard sawStartCode else { return data }

        var out = Data()
        for nalu in nalus where !nalu.isEmpty {
            var length = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(nalu)
        }
        return out
    }

    private func stripStartCode(_ nal: inout [UInt8]) {
        while nal.count > 4, nal[0] == 0, nal[1] == 0, nal[2] == 0, nal[3] == 1 {
            nal.removeFirst(4)
        }
        while nal.count > 3, nal[0] == 0, nal[1] == 0, nal[2] == 1 {
            nal.removeFirst(3)
        }
    }
}

/// Content view supporting taps, swipe gestures, scrollWheel swipes, keyboard input,
/// and >500ms hold-drag file requests.
@MainActor
final class MirrorView: NSView {
    var onTap: ((Double, Double) -> Void)?
    var onSwipe: ((Double, Double, Double, Double) -> Void)?
    var onKeyDown: ((Int, String) -> Void)?
    var onDropFilesToPhone: (([URL]) -> Void)?
    var isStreamingProvider: (() -> Bool)?

    private var dragStart: NSPoint?
    private var lastScrollSentAt: Date = .distantPast

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        onDropFilesToPhone?(urls)
        return true
    }

    override func layout() {
        super.layout()
        if let sublayers = layer?.sublayers {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sublayers.forEach { $0.frame = bounds }
            CATransaction.commit()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragStart = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        // STAGE 2: Never intercept mouseDragged with legacy Accessibility label scraping.
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragStart = nil
        }
        guard let start = dragStart,
              bounds.width > 1, bounds.height > 1 else {
            if bounds.width <= 1 || bounds.height <= 1 {
                NSLog("[MirrorClickGuard] Ignored MirrorView click with invalid bounds: \(NSStringFromRect(bounds))")
            }
            return
        }
        let end = convert(event.locationInWindow, from: nil)
        let dist = hypot(end.x - start.x, end.y - start.y)
        guard dist.isFinite else { return }

        if dist >= 12 {
            let p1 = normalized(start)
            let p2 = normalized(end)
            onSwipe?(p1.x, p1.y, p2.x, p2.y)
        } else {
            let p = normalized(end)
            onTap?(p.x, p.y)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let now = Date()
        guard now.timeIntervalSince(lastScrollSentAt) >= 0.12 else { return }

        let rawDX = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaX) : Double(event.deltaX) * 15.0
        let rawDY = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY) : Double(event.deltaY) * 15.0
        guard rawDX.isFinite, rawDY.isFinite, abs(rawDX) > 2 || abs(rawDY) > 2 else { return }

        lastScrollSentAt = now
        let point = convert(event.locationInWindow, from: nil)
        let center = normalized(point)
        let dx = (rawDX / Double(bounds.width)) * 0.3
        let dy = (rawDY / Double(bounds.height)) * 0.3
        let x2 = min(max(center.x + dx, 0.02), 0.98)
        let y2 = min(max(center.y + dy, 0.02), 0.98)
        onSwipe?(center.x, center.y, x2, y2)
    }

    override func keyDown(with event: NSEvent) {
        onKeyDown?(Int(event.keyCode), event.characters ?? "")
    }

    private func normalized(_ point: NSPoint) -> (x: Double, y: Double) {
        guard bounds.width > 1, bounds.height > 1, point.x.isFinite, point.y.isFinite else {
            return (0.5, 0.5)
        }
        let x = Double(point.x / bounds.width)
        let y = Double((bounds.height - point.y) / bounds.height)
        guard x.isFinite, y.isFinite else { return (0.5, 0.5) }
        return (min(max(x, 0), 1), min(max(y, 0), 1))
    }
}


// MARK: - Minimal Embedded Cast Controls Strip (iPhone Mirroring-Style Titlebar Continuity Strip)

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
final class CastControlsHUD: NSObject {
    static let shared = CastControlsHUD()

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
    private var cachedDexDisplayId: String?

    /// Session-only user drag offset (relative to scrcpy window origin, or screen origin in fullscreen).
    /// Always reset to nil every time scrcpy starts in Mirror or DeX mode.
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

    private var innerHostView: CastStripHoverView?
    private var controlsStackView: NSStackView?
    private var grabHandle: CastStripGrabHandle?
    private var actionButtons: [NSButton] = []
    private var modeButton: NSButton?
    private var hidButton: NSButton?
    private var collapseButton: NSButton?
    private var batteryLabel: NSTextField?
    private var batteryCancellables = Set<AnyCancellable>()

    var currentScrcpyPID: pid_t { scrcpyPID }
    var currentSerial: String { serial }

    private static let expandedWidth: CGFloat = 310
    private static let collapsedWidth: CGFloat = 50
    private static let stripHeight: CGFloat = 24
    private static let idleAlpha: CGFloat = 0.62
    private static let hoverAlpha: CGFloat = 1.0

    private override init() { super.init() }

    func updateSerialIfEmpty(_ newSerial: String) {
        guard serial.isEmpty, !newSerial.isEmpty else { return }
        serial = newSerial
        TransferEngine.shared.updatePreferredSerial(newSerial)
        DragBridgeController.shared.ensurePhoneAgentReady(serial: newSerial)
        syncToScrcpyWindow()
    }

    func forceSyncNow() {
        syncToScrcpyWindow()
    }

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
        if panel == nil {
            buildPanel()
            observeBattery()
        }
        panel?.alphaValue = Self.idleAlpha
        updateBatteryBadge()
        if !serial.isEmpty {
            TransferEngine.shared.updatePreferredSerial(serial)
            DragBridgeController.shared.ensurePhoneAgentReady(serial: serial)
        }
        TransferEngine.shared.requestEnsureOverlays()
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

    /// Safe CoreFoundation type-checked bridge (never uses Swift unsafeDowncast on __NSCFType).
    private nonisolated static func cfBridge<T: AnyObject>(_ cf: CFTypeRef?, expectedTypeID: CFTypeID, as _: T.Type) -> T? {
        guard let cf, CFGetTypeID(cf) == expectedTypeID else { return nil }
        return Unmanaged<T>.fromOpaque(Unmanaged.passUnretained(cf).toOpaque()).takeUnretainedValue()
    }

    private nonisolated static func makeAXObserver(pid: pid_t) -> (AXObserver, AXUIElement)? {
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, _ in
            Task { @MainActor in
                CastControlsHUD.shared.syncToScrcpyWindow()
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
                CastControlsHUD.shared.handleActiveSpaceChanged()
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
                    CastControlsHUD.shared.syncToScrcpyWindow()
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
                // Wait until the user actually releases the mouse button before reappearing.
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

    /// Event-driven AXObserver (.commonModes) + workspace Space/App observers + low-frequency 1.5s
    /// safety-net timer when AXObserver is active (0.50s lightweight fallback in Zero-AX mode).
    private func startObservingScrcpy() {
        stopObservingScrcpy()
        guard scrcpyPID > 0 else { return }

        attachAXObserverIfPossible()
        scheduleFallbackTimer(interval: axObserver != nil ? 1.5 : 0.50)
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
                        self.scheduleFallbackTimer(interval: 1.5)
                    }
                }
                self.syncToScrcpyWindow()
            }
        }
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

    private func queryScrcpyWindowInfo() -> (rect: CGRect, windowNumber: Int)? {
        guard scrcpyPID > 0 else { return nil }
        // Always gate on WindowServer onscreen list so a scrcpy window on another macOS Space,
        // minimized to Dock, or hidden NEVER causes the strip to bleed onto the active Space.
        guard let onscreen = Self.findOnScreenScrcpyWindow(pid: scrcpyPID) else {
            return nil
        }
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
                        return (CGRect(origin: pt, size: sz), onscreen.windowNumber)
                    }
                }
            }
        }
        return onscreen
    }

    /// Picks the largest onscreen layer-0 window owned by scrcpyPID on the current active Space.
    private nonisolated static func findOnScreenScrcpyWindow(pid: pid_t) -> (rect: CGRect, windowNumber: Int)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var bestRect: CGRect?
        var bestWinNum = 0
        var bestArea: CGFloat = 0
        for info in list {
            guard let owner = info[kCGWindowOwnerPID as String] as? Int32, owner == pid else { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            if let isOnscreen = info[kCGWindowIsOnscreen as String] as? Bool, !isOnscreen { continue }
            if let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
               rect.origin.x.isFinite, rect.origin.y.isFinite, rect.width.isFinite, rect.height.isFinite,
               rect.width > 120, rect.height > 120 {
                let area = rect.width * rect.height
                if area > bestArea {
                    bestArea = area
                    bestRect = rect
                    bestWinNum = (info[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
                }
            }
        }
        guard let bestRect else { return nil }
        return (bestRect, bestWinNum)
    }

    /// Detects whether another app's window currently sits above scrcpy or covers the titlebar strip zone.
    private func isScrcpyOccluded(
        scrcpyPID: pid_t,
        cgRect: CGRect,
        hudZoneCG: CGRect
    ) -> Bool {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let scrcpyArea = max(1.0, cgRect.width * cgRect.height)
        let hudZoneArea = max(1.0, hudZoneCG.width * hudZoneCG.height)

        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.05 else { continue }
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let ownerPID = pid_t(pidNum.int32Value)
            if ownerPID == selfPID { continue }
            guard let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let winRect = CGRect(
                x: bounds["X"] ?? 0,
                y: bounds["Y"] ?? 0,
                width: bounds["Width"] ?? 0,
                height: bounds["Height"] ?? 0
            )
            guard winRect.width > 80, winRect.height > 80 else { continue }

            if ownerPID == scrcpyPID {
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
            if cv.frame != boundsRect {
                cv.frame = boundsRect
            }
            cv.needsLayout = true
            cv.layoutSubtreeIfNeeded()
        }
        if let inner = innerHostView {
            if inner.frame != boundsRect {
                inner.frame = boundsRect
            }
            inner.needsLayout = true
            inner.layoutSubtreeIfNeeded()
        }
        controlsStackView?.needsLayout = true
        controlsStackView?.layoutSubtreeIfNeeded()
    }

    private func syncToScrcpyWindow() {
        guard scrcpyPID > 0, let panel else { return }

        if kill(scrcpyPID, 0) != 0 && errno == ESRCH {
            ScreenMirrorWindow.shared.clearAdoptedScrcpyIfMatches(pid: scrcpyPID)
            hide()
            return
        }

        guard let winInfo = queryScrcpyWindowInfo() else {
            panel.orderOut(nil)
            DragBridgeController.shared.update(cocoaVideoRect: .zero, cgVideoRect: .zero, serial: serial, dexMode: isDexMode, scrcpyPID: 0, active: false)
            // Bounded bootstrap retry (up to 15s for DeX --new-display initialization).
            if bootstrapRetryCount < 60 {
                bootstrapRetryCount += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.syncToScrcpyWindow()
                }
            }
            return
        }
        bootstrapRetryCount = 60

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

        // While a Space transition is settling, keep the bar hidden.
        if spaceSettleTimer != nil {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }

        // Hide the control bar immediately while the user is moving or resizing scrcpy,
        // and reappear cleanly once they release the window (zero frame-chasing & zero Space bleed).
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
            // Fullscreen DeX / Mirror: default to top-right corner so top-center phone status/content is never covered
            targetOrigin = NSPoint(
                x: visibleFrame.maxX - pillW - 14,
                y: visibleFrame.maxY - pillH - 8
            )
        } else if appKitWinRect.width >= 760 {
            // Wide windowed DeX / landscape cast: top-right of titlebar (ample room right of centered title text)
            let titlebarX = max(appKitWinRect.maxX - pillW - 10, appKitWinRect.minX + 78)
            targetOrigin = NSPoint(
                x: titlebarX,
                y: appKitWinRect.maxY - 26
            )
        } else if appKitWinRect.maxX + 8 + pillW <= visibleFrame.maxX {
            // Portrait Mirror window: dock cleanly outside the top-right edge (0px overlap with title text, traffic lights, or video)
            targetOrigin = NSPoint(
                x: appKitWinRect.maxX + 8,
                y: min(appKitWinRect.maxY - pillH - 2, visibleFrame.maxY - pillH - 4)
            )
        } else if appKitWinRect.maxY + 4 + pillH <= visibleFrame.maxY {
            // Near right screen edge: right-aligned 4pt above titlebar
            targetOrigin = NSPoint(x: rightAlignedX, y: appKitWinRect.maxY + 4)
        } else if appKitWinRect.minY - pillH - 4 >= visibleFrame.minY {
            // Pushed against menu bar & right edge: right-aligned 4pt below window
            targetOrigin = NSPoint(x: rightAlignedX, y: appKitWinRect.minY - pillH - 4)
        } else if appKitWinRect.minX - 8 - pillW >= visibleFrame.minX {
            targetOrigin = NSPoint(
                x: appKitWinRect.minX - 8 - pillW,
                y: min(appKitWinRect.maxY - pillH - 2, visibleFrame.maxY - pillH - 4)
            )
        } else {
            targetOrigin = NSPoint(x: visibleFrame.maxX - pillW - 10, y: visibleFrame.maxY - pillH - 6)
        }

        let targetFrame = NSRect(
            x: round(targetOrigin.x),
            y: round(targetOrigin.y),
            width: pillW,
            height: pillH
        )
        let hudZoneCG = CGRect(
            x: targetFrame.origin.x,
            y: primaryHeight - (targetFrame.origin.y + targetFrame.height),
            width: targetFrame.width,
            height: targetFrame.height
        )

        let occluded = isScrcpyOccluded(
            scrcpyPID: scrcpyPID,
            cgRect: cgRect,
            hudZoneCG: hudZoneCG
        )
        if occluded && !DragBridgeController.shared.isDragInFlight && !isUserDraggingBar {
            if panel.isVisible {
                panel.orderOut(nil)
            }
        } else {
            if !isUserDraggingBar && panel.frame != targetFrame {
                panel.setFrame(targetFrame, display: true)
            }
            applyPanelContentSize(targetFrame.size)
            if scrcpyWinNum > 0 {
                panel.order(.above, relativeTo: scrcpyWinNum)
            } else if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        }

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
        let sendBtn = makeIconBtn("square.and.arrow.up", tooltip: "Pick & Send File from Phone to Mac", action: #selector(pickFileFromPhone))
        let filesBtn = makeIconBtn("folder", tooltip: "Open Phone Files (⌘⇧P)", action: #selector(openPhoneFiles))
        let powerBtn = makeIconBtn("power", tooltip: "Phone Screen On/Off", action: #selector(tapPower))
        let modeBtn = makeIconBtn("desktopcomputer", tooltip: "Switch DeX / Normal Cast", action: #selector(toggleCastMode))
        let hidBtn = makeIconBtn(
            "keyboard",
            tooltip: "Hardware UHID Input (captures cursor for gaming/DeX right-click)",
            action: #selector(toggleHidMode)
        )
        let toggleBtn = makeIconBtn("chevron.left.2", tooltip: "Collapse Controls", action: #selector(toggleCollapse))

        let batLabel = NSTextField(labelWithString: "")
        batLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        batLabel.textColor = NSColor(white: 0.92, alpha: 1.0)
        batLabel.alignment = .center
        batLabel.lineBreakMode = .byClipping
        batLabel.isHidden = true
        batteryLabel = batLabel

        actionButtons = [backBtn, homeBtn, recentsBtn, appsBtn, sendBtn, filesBtn, powerBtn, modeBtn, hidBtn]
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

        for btn in actionButtons {
            btn.isHidden = isCollapsed
        }
        updateBatteryBadge()
        if isCollapsed {
            batteryLabel?.isHidden = true
        }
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
        if isCollapsed {
            lbl.isHidden = true
            return
        }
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

    /// Sends an Android keyevent. In DeX mode, caches the virtual secondary display ID per session.
    private func sendKeyEvent(_ keycode: String, targetVirtualDisplay: Bool = true) {
        let target = serial
        let dex = isDexMode && targetVirtualDisplay
        guard !target.isEmpty else { return }
        Self.runKeyEventInBackground(
            target: target,
            keycode: keycode,
            dex: dex,
            existingDisplayId: cachedDexDisplayId
        )
    }

    private nonisolated static func runKeyEventInBackground(
        target: String,
        keycode: String,
        dex: Bool,
        existingDisplayId: String?
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let adbPath = TransferEngine.resolveAdbPath()
            var resolvedDisplayId = existingDisplayId
            if dex && resolvedDisplayId == nil {
                let query = Process()
                query.executableURL = URL(fileURLWithPath: adbPath)
                query.arguments = ["-s", target, "shell", "dumpsys window displays | sed -n 's/.*mDisplayId=\\([1-9][0-9]*\\).*/\\1/p' | tail -n 1"]
                let pipe = Pipe()
                query.standardOutput = pipe
                query.standardError = Pipe()
                if (try? query.run()) != nil {
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    query.waitUntilExit()
                    let did = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !did.isEmpty {
                        resolvedDisplayId = did
                        Task { @MainActor in
                            CastControlsHUD.shared.cachedDexDisplayId = did
                        }
                    }
                }
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: adbPath)
            if dex, let did = resolvedDisplayId {
                p.arguments = ["-s", target, "shell", "input", "-d", did, "keyevent", keycode]
            } else {
                p.arguments = ["-s", target, "shell", "input", "keyevent", keycode]
            }
            try? p.run()
        }
    }

    @objc nonisolated private func tapBack() {
        MainActor.assumeIsolated { sendKeyEvent("KEYCODE_BACK") }
    }
    @objc nonisolated private func tapHome() {
        MainActor.assumeIsolated { sendKeyEvent("KEYCODE_HOME") }
    }
    @objc nonisolated private func tapRecents() {
        MainActor.assumeIsolated { sendKeyEvent("KEYCODE_APP_SWITCH") }
    }
    @objc nonisolated private func tapApps() {
        MainActor.assumeIsolated { sendKeyEvent("KEYCODE_ALL_APPS") }
    }
    @objc nonisolated private func tapPower() {
        MainActor.assumeIsolated { sendKeyEvent("KEYCODE_POWER", targetVirtualDisplay: false) }
    }

    func triggerPickFileFromPhone() {
        let did = isDexMode ? (Int(cachedDexDisplayId ?? "0") ?? 0) : 0
        TransferEngine.shared.requestPickFileOnPhone(displayId: did)
    }

    func triggerBackKey() {
        sendKeyEvent("KEYCODE_BACK")
    }

    @objc nonisolated private func pickFileFromPhone() {
        MainActor.assumeIsolated {
            triggerPickFileFromPhone()
        }
    }

    @objc nonisolated private func openPhoneFiles() {
        MainActor.assumeIsolated {
            PhoneFilesWindow.shared.show()
        }
    }

    @objc nonisolated private func toggleCastMode() {
        MainActor.assumeIsolated {
            ScreenMirrorWindow.shared.requestStartAndShow(dexMode: !isDexMode, hidInputMode: isHidMode)
        }
    }

    @objc nonisolated private func toggleHidMode() {
        MainActor.assumeIsolated {
            ScreenMirrorWindow.shared.requestStartAndShow(dexMode: isDexMode, hidInputMode: !isHidMode)
        }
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

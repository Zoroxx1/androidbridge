import Foundation

/// Exact, table-driven model of the `app_process … Server 5.0.1 …` command line that
/// `scrcpy` forwards to the Android server.
///
/// Why this exists: the old estimator guessed at a byte count and then "shed" flags until it fit,
/// dropping `--max-fps` and `--no-vd-destroy-content` silently — which is exactly how a 60 fps
/// request turned into a 30 fps stream and how a DeX virtual display lost its content on
/// reconnects. This implementation:
///   1. classifies every emitted flag as client-only (0 server bytes) or server-modelled,
///   2. counts only the modelled server bytes,
///   3. never removes `--max-fps` or `--no-vd-destroy-content`,
///   4. reports `overBudget` explicitly instead of silently returning an over-budget command line.
enum ScrcpyFlagClass: Sendable, Equatable {
    /// Parsed by the desktop client only; contributes 0 bytes to the server command line.
    case clientOnly
    /// Forwarded into `Server.main(...)` and therefore counted.
    case serverModelled
}

enum ScrcpyCommandLine {
    static let budget = CastProfileTable.maxServerCmdlineBytes

    /// Byte cost of the fixed prelude:
    /// `app_process / com.genymobile.scrcpy.Server 5.0.1 scid=… log_level=info`
    static let preludeBytes = 80

    /// Flags AndroidBridge can emit. Table-driven so a new flag must be classified (and therefore
    /// counted or explicitly ignored) instead of silently under-counting the budget.
    static let classes: [String: ScrcpyFlagClass] = [
        // Client-only: connection, decode, window, input binding, buffering.
        "-s": .clientOnly,
        "--window-title": .clientOnly,
        "--hwdec": .clientOnly,
        "--push-target": .clientOnly,
        "--video-buffer": .clientOnly,
        "--audio-buffer": .clientOnly,
        "--audio-output-buffer": .clientOnly,
        "--mouse": .clientOnly,
        "--keyboard": .clientOnly,
        "--mouse-bind": .clientOnly,
        "-S": .clientOnly,
        "--turn-screen-off": .clientOnly,
        "--no-vd-system-decorations": .clientOnly,

        // Server-modelled: shape the encoder / virtual display, so they are forwarded.
        "-b": .serverModelled,
        "--video-bit-rate": .serverModelled,
        "--max-fps": .serverModelled,
        "-m": .serverModelled,
        "--max-size": .serverModelled,
        "--new-display": .serverModelled,
        "--no-vd-destroy-content": .serverModelled,
        "--no-audio": .serverModelled,
        "--keep-active": .serverModelled,
        "-w": .serverModelled,
        "--stay-awake": .serverModelled,
        "--video-codec": .serverModelled,
    ]

    /// Flags whose presence must survive budget enforcement no matter what.
    static let protectedFlags: Set<String> = ["--max-fps", "--no-vd-destroy-content"]

    struct Estimate: Equatable, Sendable {
        let bytes: Int
        /// Server-side flags this model does not know about (counted conservatively).
        let unmodelledFlags: [String]
        var overBudget: Bool { bytes > budget }
    }

    static func expandBitrate(_ raw: String) -> String {
        let upper = raw.uppercased()
        if upper.hasSuffix("M") { return String(upper.dropLast()) + "000000" }
        if upper.hasSuffix("K") { return String(upper.dropLast()) + "000" }
        return raw
    }

    private static func serverParam(_ name: String, _ value: String) -> Int {
        " \(name)=\(value)".utf8.count
    }

    /// Counts the bytes scrcpy sends to the server for `args`.
    static func estimate(_ args: [String]) -> Estimate {
        var bytes = preludeBytes
        var unmodelled: [String] = []
        var idx = 0
        func value(_ flag: String) -> String {
            if idx + 1 < args.count {
                idx += 1
                return args[idx]
            }
            unmodelled.append("\(flag)<missing-value>")
            return ""
        }

        while idx < args.count {
            let arg = args[idx]
            let (flag, inlineValue): (String, String?) = {
                if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                    return (String(arg[..<eq]), String(arg[arg.index(after: eq)...]))
                }
                return (arg, nil)
            }()

            switch flag {
            case "-b", "--video-bit-rate":
                bytes += serverParam("video_bit_rate", expandBitrate(inlineValue ?? value(flag)))
            case "--max-fps":
                bytes += serverParam("max_fps", inlineValue ?? value(flag))
            case "-m", "--max-size":
                bytes += serverParam("max_size", inlineValue ?? value(flag))
            case "--new-display":
                bytes += serverParam("new_display", inlineValue ?? value(flag))
            case "--no-vd-destroy-content":
                bytes += serverParam("vd_destroy_content", "false")
            case "--no-audio":
                bytes += serverParam("audio", "false")
            case "--keep-active":
                bytes += serverParam("keep_active", "true")
            case "-w", "--stay-awake":
                bytes += serverParam("stay_awake", "true")
            case "--video-codec":
                bytes += serverParam("video_codec", inlineValue ?? value(flag))
            case "-s":
                _ = inlineValue ?? value(flag) // client-only serial
            default:
                switch classes[flag] {
                case .some(.clientOnly):
                    // Skip the separate value token when this flag uses one.
                    if inlineValue == nil, clientOnlyValueFlags.contains(flag) { _ = value(flag) }
                case .some(.serverModelled):
                    // Server-modelled flags are all handled explicitly above.
                    if inlineValue == nil { _ = value(flag) }
                case .none:
                    if flag.hasPrefix("-") {
                        unmodelled.append(flag)
                        // Conservative: an unknown server flag costs at least its own length.
                        bytes += " ".utf8.count + arg.utf8.count
                    }
                }
            }
            idx += 1
        }
        return Estimate(bytes: bytes, unmodelledFlags: unmodelled)
    }

    private static let clientOnlyValueFlags: Set<String> = [
        "--window-title", "--hwdec", "--push-target", "--video-buffer",
        "--audio-buffer", "--audio-output-buffer", "--mouse", "--keyboard", "--mouse-bind",
    ]

    struct Enforced: Sendable {
        let args: [String]
        let estimate: Estimate
        /// True when the command line cannot be made to fit without deleting a protected flag.
        let overBudget: Bool
        var bytes: Int { estimate.bytes }
    }

    /// Fits `args` into the budget without deleting behaviour that affects frame pacing,
    /// frame rate or DeX content survival.
    ///
    /// The only token this may drop is `--no-audio` turning into an explicit bitrate trim — and
    /// even that is *not* done here: nothing is removed. If the line does not fit, `overBudget`
    /// is returned so the caller surfaces a real error instead of launching a truncated command.
    static func enforce(_ args: [String]) -> Enforced {
        let estimate = estimate(args)
        if !estimate.overBudget {
            return Enforced(args: args, estimate: estimate, overBudget: false)
        }
        NSLog("AndroidBridge/ScrcpyCommandLine: command line \(estimate.bytes)B exceeds \(budget)B budget; refusing to drop protected flags")
        return Enforced(args: args, estimate: estimate, overBudget: true)
    }
}

extension ScrcpyCommandLine {
    /// Mirrors the tier the app actually picks. Kept in the pure layer so the tests
    /// assert the shipped mapping instead of a copy of it.
    static func resolveProfile(requested: String, isWireless: Bool, isHotspot: Bool,
                               is24GHz: Bool, dualRadio: Bool, wifiFreqMhz: Int) -> CastProfileID {
        if !isWireless { return .usb }
        if requested != "auto" { return CastProfileID(rawValue: requested) ?? .auto }
        if dualRadio || is24GHz || (isHotspot && wifiFreqMhz < 5000) { return .autoResilient }
        if isHotspot { return .hotspotFast }
        return .low
    }

    /// Emits canonical worst-case server byte counts per profile so CI/bridge_doctor can
    /// verify every profile stays strictly below 208 B without launching the app.
    static func budgetTable(allProfiles: [CastProfileID]) -> [(String, Int)] {
        allProfiles.map { id in
            let r = CastProfileTable.resolve(
                id: id,
                userBitrateMbps: 16,
                userMaxFps: 60,
                userMaxDimension: 0,
                dexResolution: "2560x1600",
                dexDpi: 240
            )
            var args: [String] = [
                "-s", "0123456789ABCDEF",
                "--window-title=Samsung DeX",
                "--hwdec=videotoolbox",
                id == .usb ? "--stay-awake" : "--keep-active",
                "--push-target=/sdcard/Download/AndroidBridge/",
                "--no-audio",
            ]
            if r.bitrateMbps != 8 {
                args.append(contentsOf: ["-b", "\(r.bitrateMbps)M"])
            }
            if r.maxFps > 0 {
                args.append("--max-fps=\(r.maxFps)")
            }
            args.append("--new-display=\(r.dexResolution)/\(r.dexDpi)")
            args.append("--no-vd-destroy-content")
            args.append("-S")
            args.append("--mouse-bind=----:++++")
            return (id.rawValue, enforce(args).bytes)
        }
    }
}

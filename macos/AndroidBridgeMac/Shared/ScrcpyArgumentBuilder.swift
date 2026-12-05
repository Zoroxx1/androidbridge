import Foundation

/// Pure argument assembly for `scrcpy 5.0.1` (no AppKit, no process launching) so the mapping can
/// be unit-tested with `swiftc` alone. `ScrcpyEnvironment.buildArguments` is a thin adapter over this.
enum ScrcpyArgumentBuilder {

    struct Input: Sendable {
        let serial: String
        let dexMode: Bool
        let transportIsWireless: Bool
        let mobileHotspot: Bool
        let transportLabel: String
        let dualRadioWarning: Bool
        let wifiFreqMhz: Int
        let profile: String
        let userBitrateMbps: Int
        let userMaxFps: Int
        let userMaxDimension: Int
        let audioForwarding: Bool
        let stayAwake: Bool
        let mirrorTurnScreenOff: Bool
        let dexResolution: String
        let dexDpi: Int
        let dexTurnScreenOff: Bool
        let useHidOnUsb: Bool
        let phoneDropFolder: String
    }

    struct Output: Sendable {
        let args: [String]
        let serverBytes: Int
        let overBudget: Bool
        let resolved: ResolvedCastProfile
    }

    static func build(_ input: Input) -> Output {
        var args: [String] = ["-s", input.serial]

        // Window title & client-side hardware decode (0 server bytes)
        let titlePrefix = input.dexMode ? "Samsung DeX" : "AndroidBridge Mirror"
        args.append("--window-title=\(titlePrefix) · \(input.transportLabel)")
        args.append("--hwdec=videotoolbox")

        if input.stayAwake {
            args.append("--stay-awake")
        }

        let cleanDrop = input.phoneDropFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDrop.isEmpty {
            let normalizedDrop = cleanDrop.hasSuffix("/") ? cleanDrop : (cleanDrop + "/")
            args.append("--push-target=\(normalizedDrop)")
        }

        if !input.audioForwarding {
            args.append("--no-audio")
        }

        let resolved = CastProfileTable.resolve(
            profile: input.profile,
            transportIsWireless: input.transportIsWireless,
            dualRadioWarning: input.dualRadioWarning,
            wifiFreqMhz: input.wifiFreqMhz,
            mobileHotspot: input.mobileHotspot,
            userBitrateMbps: input.userBitrateMbps,
            userMaxFps: input.userMaxFps,
            userMaxDimension: input.userMaxDimension,
            dexResolution: input.dexResolution,
            dexDpi: input.dexDpi
        )

        // Bitrate (omit the 8M default to save server cmdline bytes)
        if resolved.bitrateMbps != 8 {
            args.append(contentsOf: ["-b", "\(resolved.bitrateMbps)M"])
        }
        if resolved.maxFps > 0 {
            args.append("--max-fps=\(resolved.maxFps)")
        }

        if input.dexMode {
            args.append("--new-display=\(resolved.dexResolution)/\(resolved.dexDpi)")
            args.append("--no-vd-destroy-content")
            if input.dexTurnScreenOff {
                args.append("-S")
            }
            appendInputBinding(to: &args, isWireless: input.transportIsWireless, useHidOnUsb: input.useHidOnUsb)
        } else {
            if resolved.maxSize > 0 {
                args.append(contentsOf: ["-m", "\(resolved.maxSize)"])
            }
            if input.mirrorTurnScreenOff {
                args.append("-S")
            }
            appendInputBinding(to: &args, isWireless: input.transportIsWireless, useHidOnUsb: input.useHidOnUsb)
        }

        // Client-only buffers (0 server bytes). Video buffer stays 0 for every profile.
        if resolved.videoBufferMs > 0 {
            args.append("--video-buffer=\(resolved.videoBufferMs)")
        }
        if input.audioForwarding {
            if resolved.audioBufferMs > 0 {
                args.append("--audio-buffer=\(resolved.audioBufferMs)")
            }
            if resolved.audioOutputBufferMs > 0 {
                args.append("--audio-output-buffer=\(resolved.audioOutputBufferMs)")
            }
        }

        let enforced = ScrcpyCommandLine.enforce(args)
        return Output(args: enforced.args, serverBytes: enforced.bytes, overBudget: enforced.overBudget, resolved: resolved)
    }

    private static func appendInputBinding(to args: inout [String], isWireless: Bool, useHidOnUsb: Bool) {
        if !isWireless && useHidOnUsb {
            args.append("--mouse=uhid")
            args.append("--keyboard=uhid")
        } else {
            // Disable scrcpy two-finger/right-click (Option+right-click still passes through)
            // so right-click pops AndroidBridge's Send File / DragReadyChip context menu.
            args.append("--mouse-bind=----:++++")
        }
    }
}

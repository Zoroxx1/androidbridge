import Foundation

/// Single source of truth for every scrcpy tuning profile.
///
/// Hard rules encoded by this table (regression guard for the "settings jitter" bug):
/// 1. A profile NEVER changes the user's frame rate. There is no `maxFps` field at all —
///    `--max-fps` is always emitted from `castMaxFps`, so `balanced` can no longer force 60 fps
///    on a user who selected 30 fps.
/// 2. A profile NEVER changes the Samsung DeX resolution or DPI. DeX load is reduced through
///    bitrate only; `--new-display` always carries the user's `dexResolution` / `dexDpi`.
/// 3. A preset may only *lower* load: bitrate and the Mirror dimension cap are clamped with `min`,
///    so a preset can never raise the user's bitrate or resolution.
/// 4. Video latency buffer is 0 ms for every profile. `--video-buffer` adds a client-side
///    de-jitter queue that produced the 150 ms sluggishness / burst stalls; pacing is left to
///    scrcpy's default frame scheduler.
/// 5. Audio buffers are consistent per transport instead of three different magic numbers
///    per preset (50 ms / 10 ms on wireless, disabled on USB and zero-buffer native).
enum CastProfileID: String, CaseIterable, Sendable {
    case auto
    case low
    case balanced
    case hotspot

    /// Auto resolves to one of these concrete rows at launch time.
    case usb
    case hotspotFast
    case autoResilient
}

struct CastProfileSpec: Sendable {
    let id: CastProfileID
    /// `nil` = keep the user's bitrate exactly.
    let bitrateCapMbps: Int?
    /// `nil` = keep the user's Mirror max dimension (0 = native).
    let mirrorDimensionCap: Int?
    let videoBufferMs: Int
    let audioBufferMs: Int
    let audioOutputBufferMs: Int
    let pickerTitle: String
    let summary: String
}

enum CastProfileTable {
    /// Server-side command budget. Samsung Android 16/17 truncates `/proc/self/cmdline`
    /// past ~215 bytes, so the historical guard is "strictly less than 208 bytes".
    /// Inclusive maximum is therefore 207.
    static let maxServerCmdlineBytes = 207

    static let all: [CastProfileSpec] = [
        CastProfileSpec(
            id: .auto,
            bitrateCapMbps: nil,
            mirrorDimensionCap: nil,
            videoBufferMs: 0,
            audioBufferMs: 0,
            audioOutputBufferMs: 10,
            pickerTitle: "Auto (adapts to USB / 5 GHz / hotspot)",
            summary: "Auto uses your bitrate and native resolution on USB and clean 5 GHz Wi-Fi, caps at 6 Mbps / 1920 px on a 5 GHz hotspot, and drops to 4 Mbps / 1600 px on 2.4 GHz or dual-radio links."
        ),
        CastProfileSpec(
            id: .low,
            bitrateCapMbps: nil,
            mirrorDimensionCap: nil,
            videoBufferMs: 0,
            audioBufferMs: 0,
            audioOutputBufferMs: 10,
            pickerTitle: "Zero-Buffer Native (your bitrate, native resolution, 0 ms video buffer)",
            summary: "Zero-Buffer Native forwards your bitrate and native resolution with no video or audio de-jitter buffer. Best on USB and a clean 5 GHz LAN."
        ),
        CastProfileSpec(
            id: .balanced,
            bitrateCapMbps: 6,
            mirrorDimensionCap: 1920,
            videoBufferMs: 0,
            audioBufferMs: 50,
            audioOutputBufferMs: 10,
            pickerTitle: "5 GHz Wi-Fi Balanced (up to 6 Mbps, 1920 px cap, 0 ms video buffer)",
            summary: "5 GHz Balanced caps bitrate at 6 Mbps and Mirror width at 1920 px, with a 50 ms audio buffer. It never raises your settings and never changes frame rate or DeX resolution."
        ),
        CastProfileSpec(
            id: .hotspot,
            bitrateCapMbps: 4,
            mirrorDimensionCap: 1600,
            videoBufferMs: 0,
            audioBufferMs: 50,
            audioOutputBufferMs: 10,
            pickerTitle: "Hotspot / 2.4 GHz Resilient (up to 4 Mbps, 1600 px cap, 0 ms video buffer)",
            summary: "Hotspot / 2.4 GHz Resilient caps bitrate at 4 Mbps and Mirror width at 1600 px, with a 50 ms audio buffer. Lower load without the 150 ms video delay that caused stalls."
        ),
        CastProfileSpec(
            id: .usb,
            bitrateCapMbps: nil,
            mirrorDimensionCap: nil,
            videoBufferMs: 0,
            audioBufferMs: 0,
            audioOutputBufferMs: 10,
            pickerTitle: "USB",
            summary: "USB: your bitrate, native resolution, no latency buffers."
        ),
        CastProfileSpec(
            id: .hotspotFast,
            bitrateCapMbps: 6,
            mirrorDimensionCap: 1920,
            videoBufferMs: 0,
            audioBufferMs: 50,
            audioOutputBufferMs: 10,
            pickerTitle: "5 GHz hotspot",
            summary: "5 GHz hotspot: up to 6 Mbps, Mirror capped at 1920 px."
        ),
        CastProfileSpec(
            id: .autoResilient,
            bitrateCapMbps: 4,
            mirrorDimensionCap: 1600,
            videoBufferMs: 0,
            audioBufferMs: 50,
            audioOutputBufferMs: 10,
            pickerTitle: "2.4 GHz / dual-radio",
            summary: "2.4 GHz or dual-radio: up to 4 Mbps, Mirror capped at 1600 px."
        ),
    ]

    static func spec(_ id: CastProfileID) -> CastProfileSpec {
        all.first { $0.id == id } ?? all[0]
    }

    static func spec(forProfileString raw: String) -> CastProfileSpec {
        spec(CastProfileID(rawValue: raw) ?? .auto)
    }

    /// Transport-aware resolution of the user's selected profile. Pure function, table driven.
    static func resolve(
        profile: String,
        transportIsWireless: Bool,
        dualRadioWarning: Bool,
        wifiFreqMhz: Int,
        mobileHotspot: Bool,
        userBitrateMbps: Int,
        userMaxFps: Int,
        userMaxDimension: Int,
        dexResolution: String,
        dexDpi: Int
    ) -> ResolvedCastProfile {
        let id: CastProfileID
        if !transportIsWireless {
            id = .usb
        } else if profile == CastProfileID.auto.rawValue {
            if dualRadioWarning || (mobileHotspot && wifiFreqMhz > 0 && wifiFreqMhz < 5000) || (wifiFreqMhz > 0 && wifiFreqMhz < 5000) {
                id = .autoResilient
            } else if mobileHotspot {
                id = .hotspotFast
            } else {
                id = .low
            }
        } else {
            id = CastProfileID(rawValue: profile) ?? .auto
        }
        return resolve(id: id,
                       userBitrateMbps: userBitrateMbps,
                       userMaxFps: userMaxFps,
                       userMaxDimension: userMaxDimension,
                       dexResolution: dexResolution,
                       dexDpi: dexDpi)
    }

    static func resolve(
        id: CastProfileID,
        userBitrateMbps: Int,
        userMaxFps: Int,
        userMaxDimension: Int,
        dexResolution: String,
        dexDpi: Int
    ) -> ResolvedCastProfile {
        let spec = spec(id)
        let safeUserBitrate = max(userBitrateMbps, 1)
        let bitrate = spec.bitrateCapMbps.map { min(safeUserBitrate, $0) } ?? safeUserBitrate
        let dimension: Int
        if let cap = spec.mirrorDimensionCap {
            dimension = userMaxDimension > 0 ? min(userMaxDimension, cap) : cap
        } else {
            dimension = max(userMaxDimension, 0)
        }
        return ResolvedCastProfile(
            id: id,
            bitrateMbps: bitrate,
            maxFps: min(max(userMaxFps, 0), 240),
            maxSize: dimension,
            dexResolution: dexResolution,
            dexDpi: dexDpi,
            videoBufferMs: spec.videoBufferMs,
            audioBufferMs: spec.audioBufferMs,
            audioOutputBufferMs: spec.audioOutputBufferMs
        )
    }
}

struct ResolvedCastProfile: Sendable, Equatable {
    let id: CastProfileID
    let bitrateMbps: Int
    /// Always the user's `castMaxFps`; profiles never override it.
    let maxFps: Int
    /// Mirror max width in px; 0 = native.
    let maxSize: Int
    /// Always the user's DeX resolution; profiles never override it.
    let dexResolution: String
    /// Always the user's DeX DPI; profiles never override it.
    let dexDpi: Int
    let videoBufferMs: Int
    let audioBufferMs: Int
    let audioOutputBufferMs: Int

    var spec: CastProfileSpec { CastProfileTable.spec(id) }
}

/// Human-readable description of the flags a resolved profile will actually emit.
enum CastFlagSummary {
    static func describe(_ r: ResolvedCastProfile, dexMode: Bool) -> String {
        var parts: [String] = []
        parts.append("\(r.bitrateMbps) Mbps")
        parts.append(r.maxSize > 0 ? "Mirror \(r.maxSize) px" : "native resolution")
        parts.append(r.maxFps > 0 ? "\(r.maxFps) fps" : "native fps")
        parts.append(r.videoBufferMs > 0 ? "video buffer \(r.videoBufferMs) ms" : "0 ms video buffer")
        if dexMode {
            parts.append("DeX \(r.dexResolution) @ \(r.dexDpi) dpi")
        }
        return parts.joined(separator: " · ")
    }
}

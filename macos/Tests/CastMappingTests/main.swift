import Foundation

// Table-driven tests for the cast mapping + scrcpy command-line budget.
// Run with: ./tools/run_cast_mapping_tests.command  (no Xcode build required)

var failures = 0
var checks = 0

@MainActor
func expect(_ condition: Bool, _ label: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(label)")
    }
}

@MainActor
func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    checks += 1
    if actual != expected {
        failures += 1
        print("FAIL: \(label) → got \(actual), expected \(expected)")
    }
}

// MARK: - Profile resolution table

struct ResolveCase {
    let label: String
    let id: CastProfileID
    let bitrate: Int
    let fps: Int
    let dim: Int
    let expectBitrate: Int
    let expectFps: Int
    let expectDim: Int
    let expectVideoBuffer: Int
}

let resolveCases: [ResolveCase] = [
    .init(label: "low keeps user fps 30", id: .low, bitrate: 8, fps: 30, dim: 0,
          expectBitrate: 8, expectFps: 30, expectDim: 0, expectVideoBuffer: 0),
    .init(label: "low keeps user fps 60", id: .low, bitrate: 8, fps: 60, dim: 0,
          expectBitrate: 8, expectFps: 60, expectDim: 0, expectVideoBuffer: 0),
    .init(label: "low keeps 12 Mbps", id: .low, bitrate: 12, fps: 60, dim: 0,
          expectBitrate: 12, expectFps: 60, expectDim: 0, expectVideoBuffer: 0),
    .init(label: "hotspot caps 12→4", id: .hotspot, bitrate: 12, fps: 60, dim: 0,
          expectBitrate: 4, expectFps: 60, expectDim: 1600, expectVideoBuffer: 0),
    .init(label: "hotspot never raises 4", id: .hotspot, bitrate: 4, fps: 30, dim: 0,
          expectBitrate: 4, expectFps: 30, expectDim: 1600, expectVideoBuffer: 0),
    .init(label: "hotspot respects lower user dim", id: .hotspot, bitrate: 8, fps: 30, dim: 1280,
          expectBitrate: 4, expectFps: 30, expectDim: 1280, expectVideoBuffer: 0),
    .init(label: "hotspot respects user fps 30", id: .hotspot, bitrate: 8, fps: 30, dim: 0,
          expectBitrate: 4, expectFps: 30, expectDim: 1600, expectVideoBuffer: 0),
    .init(label: "balanced caps 16→6", id: .balanced, bitrate: 16, fps: 60, dim: 0,
          expectBitrate: 6, expectFps: 60, expectDim: 1920, expectVideoBuffer: 0),
    .init(label: "balanced does NOT force 60 fps", id: .balanced, bitrate: 8, fps: 30, dim: 0,
          expectBitrate: 6, expectFps: 30, expectDim: 1920, expectVideoBuffer: 0),
    .init(label: "balanced respects 1280 cap", id: .balanced, bitrate: 8, fps: 60, dim: 1280,
          expectBitrate: 6, expectFps: 60, expectDim: 1280, expectVideoBuffer: 0),
    .init(label: "balanced never raises 4→4", id: .balanced, bitrate: 4, fps: 60, dim: 0,
          expectBitrate: 4, expectFps: 60, expectDim: 1920, expectVideoBuffer: 0),
    .init(label: "usb keeps everything", id: .usb, bitrate: 16, fps: 60, dim: 0,
          expectBitrate: 16, expectFps: 60, expectDim: 0, expectVideoBuffer: 0),
    .init(label: "usb keeps user fps 30", id: .usb, bitrate: 8, fps: 30, dim: 0,
          expectBitrate: 8, expectFps: 30, expectDim: 0, expectVideoBuffer: 0),
    .init(label: "hotspotFast caps 4/1600", id: .hotspotFast, bitrate: 12, fps: 60, dim: 0,
          expectBitrate: 4, expectFps: 60, expectDim: 1600, expectVideoBuffer: 0),
    .init(label: "autoResilient caps 4/1280 and keeps fps", id: .autoResilient, bitrate: 12, fps: 30, dim: 0,
          expectBitrate: 4, expectFps: 30, expectDim: 1280, expectVideoBuffer: 0),
]

for c in resolveCases {
    let r = CastProfileTable.resolve(id: c.id,
                                     userBitrateMbps: c.bitrate,
                                     userMaxFps: c.fps,
                                     userMaxDimension: c.dim,
                                     dexResolution: "2560x1440",
                                     dexDpi: 200)
    expectEqual(r.bitrateMbps, c.expectBitrate, "\(c.label) bitrate")
    expectEqual(r.maxFps, c.expectFps, "\(c.label) fps")
    expectEqual(r.maxSize, c.expectDim, "\(c.label) dim")
    expectEqual(r.videoBufferMs, c.expectVideoBuffer, "\(c.label) video buffer")
    // DeX resolution / DPI must always be the user's values.
    expectEqual(r.dexResolution, "2560x1440", "\(c.label) keeps DeX resolution")
    expectEqual(r.dexDpi, 200, "\(c.label) keeps DeX DPI")
}

// Every profile must be jitter-free: 0 ms video buffer, and audio buffers bounded.
for spec in CastProfileTable.all {
    expectEqual(spec.videoBufferMs, 0, "profile \(spec.id.rawValue) has 0 ms video buffer")
    expect(spec.audioBufferMs <= 50, "profile \(spec.id.rawValue) audio buffer ≤ 50 ms")
    expect(spec.audioOutputBufferMs <= 15, "profile \(spec.id.rawValue) audio output buffer ≤ 15 ms")
    expect(!spec.pickerTitle.isEmpty, "profile \(spec.id.rawValue) has a UI title")
}

// No profile may ever produce a 150 ms latency buffer (the old "hotspot" bug).
for spec in CastProfileTable.all {
    expect(spec.videoBufferMs != 150, "profile \(spec.id.rawValue) is not 150 ms")
}

// Auto resolution table.
struct AutoCase {
    let label: String
    let wireless: Bool
    let is24GHz: Bool
    let dualRadio: Bool
    let freq: Int
    let hotspot: Bool
    let expect: CastProfileID
}

let autoCases: [AutoCase] = [
    .init(label: "usb wins", wireless: false, is24GHz: false, dualRadio: false, freq: 0, hotspot: false, expect: .usb),
    .init(label: "usb wins even if flagged hotspot", wireless: false, is24GHz: false, dualRadio: true, freq: 0, hotspot: true, expect: .usb),
    .init(label: "hotspot 5 GHz → hotspotFast", wireless: true, is24GHz: false, dualRadio: false, freq: 5180, hotspot: true, expect: .hotspotFast),
    .init(label: "hotspot 2.4 GHz → autoResilient", wireless: true, is24GHz: false, dualRadio: false, freq: 2437, hotspot: true, expect: .autoResilient),
    .init(label: "hotspot unknown freq → autoResilient", wireless: true, is24GHz: false, dualRadio: false, freq: 0, hotspot: true, expect: .autoResilient),
    .init(label: "dual radio → autoResilient", wireless: true, is24GHz: false, dualRadio: true, freq: 5180, hotspot: true, expect: .autoResilient),
    .init(label: "lan 5 GHz → low", wireless: true, is24GHz: false, dualRadio: false, freq: 5180, hotspot: false, expect: .low),
    .init(label: "lan 2.4 GHz → autoResilient", wireless: true, is24GHz: true, dualRadio: false, freq: 2412, hotspot: false, expect: .autoResilient),
    .init(label: "lan 2.4 GHz with unknown freq 0 → autoResilient", wireless: true, is24GHz: true, dualRadio: false, freq: 0, hotspot: false, expect: .autoResilient),
    .init(label: "unknown freq 5GHz lan → low", wireless: true, is24GHz: false, dualRadio: false, freq: 0, hotspot: false, expect: .low),
]

for c in autoCases {
    let r = CastProfileTable.resolve(profile: "auto",
                                     transportIsWireless: c.wireless,
                                     transport24GHz: c.is24GHz,
                                     dualRadioWarning: c.dualRadio,
                                     wifiFreqMhz: c.freq,
                                     mobileHotspot: c.hotspot,
                                     userBitrateMbps: 8,
                                     userMaxFps: 60,
                                     userMaxDimension: 0,
                                     dexResolution: "1920x1080",
                                     dexDpi: 160)
    expectEqual(r.id, c.expect, "auto: \(c.label)")
}

// Explicit profile strings (unknown values fall back to auto, never crash).
expectEqual(CastProfileTable.resolve(profile: "hotspot", transportIsWireless: true, dualRadioWarning: false,
                                     wifiFreqMhz: 5180, mobileHotspot: false, userBitrateMbps: 8,
                                     userMaxFps: 30, userMaxDimension: 0, dexResolution: "1920x1080",
                                     dexDpi: 160).id, .hotspot, "explicit hotspot honoured on LAN")
expectEqual(CastProfileTable.resolve(profile: "nonsense", transportIsWireless: true, dualRadioWarning: false,
                                     wifiFreqMhz: 5180, mobileHotspot: false, userBitrateMbps: 8,
                                     userMaxFps: 60, userMaxDimension: 0, dexResolution: "1920x1080",
                                     dexDpi: 160).id, .auto, "unknown profile falls back to auto")

// MARK: - Command-line budget

let flags = ScrcpyCommandLine.classes
expect(flags["-s"] == .clientOnly, "-s is client only")
expect(flags["--hwdec"] == .clientOnly, "--hwdec is client only")
expect(flags["--video-buffer"] == .clientOnly, "--video-buffer is client only")
expect(flags["--mouse-bind"] == .clientOnly, "--mouse-bind is client only")
expect(flags["--max-fps"] == .serverModelled, "--max-fps is server modelled")
expect(flags["--no-vd-destroy-content"] == .serverModelled, "--no-vd-destroy-content is server modelled")
expect(flags["--new-display"] == .serverModelled, "--new-display is server modelled")

// Client-only flags must cost 0 bytes.
let base = ScrcpyCommandLine.estimate(["-s", "SERIAL", "--hwdec=videotoolbox"])
expectEqual(base.bytes, ScrcpyCommandLine.preludeBytes, "client-only flags cost 0 server bytes")
expectEqual(base.unmodelledFlags.count, 0, "known client flags are not reported as unmodelled")

// Server flags must be counted exactly once each.
let fps30 = ScrcpyCommandLine.estimate(["--max-fps=30"])
expectEqual(fps30.bytes, ScrcpyCommandLine.preludeBytes + " max_fps=30".utf8.count, "--max-fps=30 counted")
let fps60 = ScrcpyCommandLine.estimate(["--max-fps", "60"])
expectEqual(fps60.bytes, ScrcpyCommandLine.preludeBytes + " max_fps=60".utf8.count, "--max-fps 60 counted")
expectEqual(ScrcpyCommandLine.expandBitrate("8M"), "8000000", "8M expands to 8000000")
expectEqual(ScrcpyCommandLine.expandBitrate("1500K"), "1500000", "1500K expands to 1500000")
let br = ScrcpyCommandLine.estimate(["-b", "6M"])
expectEqual(br.bytes, ScrcpyCommandLine.preludeBytes + " video_bit_rate=6000000".utf8.count, "-b 6M counted as bps")

// A realistic worst case must fit inside the strict < 208 B budget.
let worstCase: [String] = [
    "-s", "0123456789ABCDEF",
    "--window-title=Samsung DeX · Mobile Hotspot",
    "--hwdec=videotoolbox",
    "--stay-awake",
    "--push-target=/sdcard/Download/AndroidBridge/",
    "-b", "16M",
    "--max-fps=60",
    "--new-display=2560x1600/240",
    "--no-vd-destroy-content",
    "-S",
    "--mouse-bind=----:++++",
    "--audio-buffer=50",
    "--audio-output-buffer=10",
]
let enforced = ScrcpyCommandLine.enforce(worstCase)
expectEqual(enforced.args, worstCase, "nothing is silently dropped")
expect(enforced.args.contains("--max-fps=60"), "--max-fps survives enforcement")
expect(enforced.args.contains("--no-vd-destroy-content"), "--no-vd-destroy-content survives enforcement")
expectEqual(enforced.overBudget, false, "worst-case Mirror/DeX command line fits the budget")
expect(enforced.bytes < 208, "worst-case bytes strictly < 208 (got \(enforced.bytes))")

// Over-budget input must be reported, never silently trimmed.
let huge: [String] = [
    "-b", "16M",
    "--max-fps=60",
    "--new-display=2560x1600/240",
    "--no-vd-destroy-content",
    "--push-target=/sdcard/Download/A-Very-Long-Custom-Drop-Folder-Name/",
]
let hugeResult = ScrcpyCommandLine.enforce(huge)
if hugeResult.overBudget {
    expectEqual(hugeResult.args, huge, "over-budget keeps all args")
    expect(hugeResult.args.contains("--max-fps=60"), "over-budget keeps --max-fps")
    expect(hugeResult.args.contains("--no-vd-destroy-content"), "over-budget keeps --no-vd-destroy-content")
} else {
    expect(hugeResult.bytes < 208, "huge case under budget means it fits: \(hugeResult.bytes)")
}

// Unknown server flags are counted conservatively (never under-counted).
let unknown = ScrcpyCommandLine.estimate(["--future-flag=abc"])
expect(unknown.bytes > ScrcpyCommandLine.preludeBytes, "unknown flag is counted")
expectEqual(unknown.unmodelledFlags, ["--future-flag"], "unknown flag is reported")

// buildArguments-level regression: fps and DeX resolution are the user's, and the budget holds.
struct BuiltOutput {
    let args: [String]
    let serverBytes: Int
    let overBudget: Bool
    let resolved: ResolvedCastProfile
}

func built(_ profile: String, dex: Bool, fps: Int, dim: Int, bitrate: Int, audio: Bool = true,
           wireless: Bool = true, hotspot: Bool = true, is24GHz: Bool = false,
           dualRadio: Bool = false, wifiFreqMhz: Int = 5180, stayAwake: Bool = true,
           mirrorTurnScreenOff: Bool = false, dexTurnScreenOff: Bool = true,
           useHidOnUsb: Bool = false) -> BuiltOutput {
    let resolved = CastProfileTable.resolve(
        profile: profile,
        transportIsWireless: wireless,
        transport24GHz: is24GHz,
        dualRadioWarning: dualRadio,
        wifiFreqMhz: wifiFreqMhz,
        mobileHotspot: hotspot,
        dexMode: dex,
        useHidOnUsb: useHidOnUsb,
        userBitrateMbps: bitrate,
        userMaxFps: fps,
        userMaxDimension: dim,
        dexResolution: "2560x1600",
        dexDpi: 200
    )
    var args: [String] = ["-s", "0123456789ABCDEF"]
    let titlePrefix = dex ? "Samsung DeX" : "AndroidBridge Mirror"
    args.append("--window-title=\(titlePrefix) · Mobile Hotspot")
    args.append("--hwdec=videotoolbox")
    let effectiveTurnOff = dex ? dexTurnScreenOff : mirrorTurnScreenOff
    if stayAwake {
        if !wireless {
            args.append("--stay-awake")
        } else if !effectiveTurnOff {
            args.append("--keep-active")
        }
    }
    args.append("--push-target=/sdcard/Download/AndroidBridge/")
    if !audio { args.append("--no-audio") }
    if resolved.bitrateMbps != 8 { args.append(contentsOf: ["-b", "\(resolved.bitrateMbps)M"]) }
    if resolved.maxFps > 0 { args.append("--max-fps=\(resolved.maxFps)") }
    if dex {
        args.append("--new-display=\(resolved.dexResolution)/\(resolved.dexDpi)")
        args.append("--no-vd-destroy-content")
        if dexTurnScreenOff { args.append("-S") }
    } else {
        if resolved.maxSize > 0 { args.append(contentsOf: ["-m", "\(resolved.maxSize)"]) }
        if mirrorTurnScreenOff { args.append("-S") }
    }
    if !wireless && useHidOnUsb {
        args.append("--mouse=uhid")
        args.append("--keyboard=uhid")
    } else {
        args.append("--mouse-bind=----:++++")
    }
    if resolved.videoBufferMs > 0 { args.append("--video-buffer=\(resolved.videoBufferMs)") }
    if wireless && (hotspot || is24GHz) {
        args.append("--video-buffer=50")
    }
    if audio {
        if resolved.audioBufferMs > 0 { args.append("--audio-buffer=\(resolved.audioBufferMs)") }
        if resolved.audioOutputBufferMs > 0 { args.append("--audio-output-buffer=\(resolved.audioOutputBufferMs)") }
    }
    let enforced = ScrcpyCommandLine.enforce(args)
    return BuiltOutput(args: enforced.args, serverBytes: enforced.bytes, overBudget: enforced.overBudget, resolved: resolved)
}

let mirrored = built("hotspot", dex: false, fps: 30, dim: 0, bitrate: 16).args
expect(mirrored.contains("--max-fps=30"), "Mirror hotspot keeps the user's 30 fps")
expect(!mirrored.contains("--max-fps=60"), "Mirror hotspot no longer forces 60 fps")
expect(mirrored.contains("-b") && mirrored.contains("4M"), "Mirror hotspot caps bitrate at 4M")
expect(mirrored.contains("-m") && mirrored.contains("1600"), "Mirror hotspot caps dimension at 1600")
expect(mirrored.contains("--video-buffer=50"), "Mirror hotspot emits client-only --video-buffer=50")
let lan5GHz = built("auto", dex: false, fps: 60, dim: 0, bitrate: 8, wireless: true, hotspot: false, is24GHz: false).args
expect(!lan5GHz.contains { $0.hasPrefix("--video-buffer") }, "5 GHz LAN emits no video buffer")
let usbMirror = built("auto", dex: false, fps: 60, dim: 0, bitrate: 8, wireless: false, hotspot: false, is24GHz: false).args
expect(!usbMirror.contains { $0.hasPrefix("--video-buffer") }, "USB emits no video buffer")

let dexed = built("hotspot", dex: true, fps: 30, dim: 0, bitrate: 16).args
expect(dexed.contains("--new-display=2560x1600/200"), "DeX keeps the user's resolution/DPI under hotspot preset")
expect(dexed.contains("--no-vd-destroy-content"), "DeX keeps --no-vd-destroy-content")
expect(dexed.contains("--max-fps=30"), "DeX keeps the user's 30 fps")

let dexedBalanced = built("balanced", dex: true, fps: 60, dim: 0, bitrate: 8).args
expect(dexedBalanced.contains("--new-display=2560x1600/200"), "DeX keeps resolution under balanced preset")
expect(dexedBalanced.contains("--max-fps=60"), "DeX balanced keeps 60 fps as chosen")

// Silence path: --no-audio must appear when audio forwarding is off, and cost server bytes.
let silent = built("low", dex: false, fps: 60, dim: 0, bitrate: 8, audio: false).args
expect(silent.contains("--no-audio"), "--no-audio present when audio is off")

// -S and --keep-active must never co-occur (Mirror -S or DeX -S).
let mirrorOff = built("auto", dex: false, fps: 60, dim: 0, bitrate: 8, wireless: true, hotspot: false, mirrorTurnScreenOff: true).args
expect(mirrorOff.contains("-S"), "Mirror -S emits -S")
expect(!mirrorOff.contains("--keep-active"), "Mirror -S never emits --keep-active")
let dexOff = built("auto", dex: true, fps: 60, dim: 0, bitrate: 8, wireless: true, hotspot: false, dexTurnScreenOff: true).args
expect(dexOff.contains("-S"), "DeX -S emits -S")
expect(!dexOff.contains("--keep-active"), "DeX -S never emits --keep-active")

// USB DeX bitrate policy (12M floor when HID off; 8M when HID on).
let usbDexNoHid = built("auto", dex: true, fps: 60, dim: 0, bitrate: 6, wireless: false, hotspot: false, useHidOnUsb: false)
expectEqual(usbDexNoHid.resolved.bitrateMbps, 12, "USB DeX without HID enforces 12M floor")
let usbDexHid = built("auto", dex: true, fps: 60, dim: 0, bitrate: 16, wireless: false, hotspot: false, useHidOnUsb: true)
expectEqual(usbDexHid.resolved.bitrateMbps, 8, "USB DeX with HID sets 8M")


// MARK: - Builder output invariants across every profile / transport / mode combination

let profiles = ["auto", "low", "balanced", "hotspot"]
let transports: [(wireless: Bool, hotspot: Bool, label: String)] = [
    (false, false, "USB"),
    (true, false, "5 GHz Wi-Fi"),
    (true, true, "Mobile Hotspot"),
    (true, false, "2.4 GHz Wi-Fi"),
]
for profile in profiles {
    for t in transports {
        for dex in [false, true] {
            for fps in [30, 60] {
                for bitrate in [4, 8, 12, 16] {
                    let is24 = t.label.contains("2.4")
                    let out = built(profile, dex: dex, fps: fps, dim: 0, bitrate: bitrate,
                                    wireless: t.wireless, hotspot: t.hotspot, is24GHz: is24,
                                    wifiFreqMhz: is24 ? 2437 : 5180)
                    let tag = "\(profile)/\(t.label)/dex=\(dex)/\(fps)fps/\(bitrate)M"
                    expect(!out.overBudget, "\(tag) fits the command budget")
                    expect(out.serverBytes < 208, "\(tag) bytes < 208 (got \(out.serverBytes))")
                    expect(out.args.contains("--max-fps=\(fps)"), "\(tag) keeps the user's fps")
                    if !t.wireless || (!t.hotspot && !is24) {
                        expect(!out.args.contains { $0.hasPrefix("--video-buffer") }, "\(tag) has no video buffer")
                    } else {
                        expect(out.args.contains("--video-buffer=50"), "\(tag) has 50ms hotspot/2.4GHz video buffer")
                    }
                    expect(out.resolved.maxFps == fps, "\(tag) resolved fps equals request")
                    if dex {
                        expect(out.args.contains("--new-display=2560x1600/200"), "\(tag) keeps DeX resolution/DPI")
                        expect(out.args.contains("--no-vd-destroy-content"), "\(tag) keeps --no-vd-destroy-content")
                    }
                }
            }
        }
    }
}

// A user dimension cap must never be raised by a profile.
for dim in [0, 1280, 1600, 1920] {
    for profile in profiles {
        let out = built(profile, dex: false, fps: 60, dim: dim, bitrate: 16)
        if dim > 0 {
            expect(out.resolved.maxSize <= dim, "\(profile) never raises dim \(dim)")
        }
        if out.resolved.maxSize > 0 {
            expect(out.args.contains("-m"), "\(profile) emits -m when it caps dimension")
        }
    }
}

// MARK: - Drag target policy

expect(DragTargetPolicy.allowedOverlayDisplays(defaultDisplayId: 0, activeCastDisplayId: -1, discovered: [0, 2, 3]) == [0], "unknown cast display → default only")
expect(DragTargetPolicy.allowedOverlayDisplays(defaultDisplayId: 0, activeCastDisplayId: 2, discovered: [0, 2, 3]) == [0, 2], "scoped to default + cast display")
expect(DragTargetPolicy.allowedOverlayDisplays(defaultDisplayId: 0, activeCastDisplayId: 5, discovered: [0, 2]) == [0], "missing cast display is not invented")
expect(DragTargetPolicy.allowedOverlayDisplays(defaultDisplayId: 0, activeCastDisplayId: 0, discovered: [0, 2]) == [0], "display 0 is never duplicated")

expect(DragTargetPolicy.shouldAcknowledgeCaptureArm(hostAttached: true, armSucceeded: true, displayMatchesRequest: true),
       "ACK only when attached, armed and on the requested display")
expect(!DragTargetPolicy.shouldAcknowledgeCaptureArm(hostAttached: true, armSucceeded: true, displayMatchesRequest: false),
       "no ACK when the host is on another display")
expect(!DragTargetPolicy.shouldAcknowledgeCaptureArm(hostAttached: false, armSucceeded: true, displayMatchesRequest: true),
       "no ACK when nothing is armed")
expect(!DragTargetPolicy.shouldAcknowledgeCaptureArm(hostAttached: true, armSucceeded: false, displayMatchesRequest: true),
       "no ACK when the arm call failed")

let complete = DragTargetPolicy.assessDrop(totalUris: 70, described: Array(repeating: (hasUri: true, hasLocalPath: false, name: "a.jpg"), count: 70))
expect(complete.isComplete, "70 described URIs are complete")
let short = DragTargetPolicy.assessDrop(totalUris: 70, described: Array(repeating: (hasUri: true, hasLocalPath: false, name: "a.jpg"), count: 27))
expect(!short.isComplete, "27 of 70 is not complete")
let unnamed = DragTargetPolicy.assessDrop(totalUris: 2, described: [(hasUri: true, hasLocalPath: false, name: ""), (hasUri: true, hasLocalPath: false, name: "b.zip")])
expect(!unnamed.isComplete, "missing names are not complete")
let localOnly = DragTargetPolicy.assessDrop(totalUris: 2, described: [(hasUri: false, hasLocalPath: true, name: "a"), (hasUri: true, hasLocalPath: false, name: "b")])
expect(localOnly.isComplete, "local path counts as identity")
let noIdentity = DragTargetPolicy.assessDrop(totalUris: 1, described: [(hasUri: false, hasLocalPath: false, name: "a")])
expect(!noIdentity.isComplete, "no URI and no path is not complete")
expect(!DragTargetPolicy.assessDrop(totalUris: 0, described: []).isComplete, "empty drop is not complete")

expectEqual(DragTargetPolicy.promiseKey(dragId: "d1", index: 7), "d1#7", "promise key format")
expect(DragTargetPolicy.parsePromiseKey("d1#7")?.index == 7, "promise key parse index")
expect(DragTargetPolicy.parsePromiseKey("d#1#7")?.dragId == "d#1", "promise key parse with hash in id")
expect(DragTargetPolicy.parsePromiseKey("nohash") == nil, "promise key without index is rejected")
expect(DragTargetPolicy.parsePromiseKey("d1#-2") == nil, "negative index is rejected")

expect(!DragTargetPolicy.shouldUseSeamlessDrag(isWireless: true, itemCount: 70, phoneDragActive: true),
       "70-item wireless drop does not start a seamless session")
expect(DragTargetPolicy.shouldUseSeamlessDrag(isWireless: false, itemCount: 70, phoneDragActive: true),
       "70-item USB drop may start a seamless session")
expect(!DragTargetPolicy.shouldUseSeamlessDrag(isWireless: false, itemCount: 1, phoneDragActive: false),
       "no seamless session without an active phone drag")
expect(DragTargetPolicy.lazyBatchSize(itemCount: 70) == 12, "lazy batch capped at 12")
expect(DragTargetPolicy.lazyBatchSize(itemCount: 3) == 3, "lazy batch smaller than cap")

// Phase 3A-R (R1) frozenCount, acceptsFolderEnumeration, decideDrop, transferShape, planBatch
let fcHeaderWins = DragTargetPolicy.frozenCount(header: 70, clip: 9)
expect(fcHeaderWins.count == 70 && fcHeaderWins.source == .header, "frozenCount prefers larger header")
let fcTie = DragTargetPolicy.frozenCount(header: 12, clip: 12)
expect(fcTie.count == 12 && fcTie.source == .header, "frozenCount tie prefers header")
let fcClip = DragTargetPolicy.frozenCount(header: nil, clip: 27)
expect(fcClip.count == 27 && fcClip.source == .clip, "frozenCount falls back to clip when header nil")
let fcUnknown = DragTargetPolicy.frozenCount(header: 0, clip: -1)
expect(fcUnknown.count == nil && fcUnknown.source == .unknown, "frozenCount 0/negative is unknown")

expect(DragTargetPolicy.acceptsFolderEnumeration(frozenCount: 70, enumeratedCount: 70, distinctParentFolders: 1, hiddenExcluded: true),
       "exact 70 enumeration accepted")
expect(!DragTargetPolicy.acceptsFolderEnumeration(frozenCount: 70, enumeratedCount: 75, distinctParentFolders: 1, hiddenExcluded: true),
       "over-enumerated 75 vs 70 refused (exact equality required)")
expect(!DragTargetPolicy.acceptsFolderEnumeration(frozenCount: 70, enumeratedCount: 70, distinctParentFolders: 2, hiddenExcluded: true),
       "multi-folder refused")
expect(!DragTargetPolicy.acceptsFolderEnumeration(frozenCount: nil, enumeratedCount: 70, distinctParentFolders: 1, hiddenExcluded: true),
       "unknown frozen count refused")
expect(!DragTargetPolicy.acceptsFolderEnumeration(frozenCount: 70, enumeratedCount: 70, distinctParentFolders: 1, hiddenExcluded: false),
       "hidden not excluded refused")
expect(DragTargetPolicy.acceptsFolderEnumeration(frozenCount: 100_000, enumeratedCount: 100_000, distinctParentFolders: 1, hiddenExcluded: true),
       "100k cap accepted")
expect(!DragTargetPolicy.acceptsFolderEnumeration(frozenCount: 100_001, enumeratedCount: 100_001, distinctParentFolders: 1, hiddenExcluded: true),
       "100,001 over cap refused")

expectEqual(DragTargetPolicy.decideDrop(frozenCount: 70, resolvedCount: 9, distinctParentFolders: 1, enumeratedCount: 70, hiddenExcluded: true),
            .readyFolder(count: 70), "70 selected / 9 visible / 70 folder → readyFolder")
expectEqual(DragTargetPolicy.decideDrop(frozenCount: 3000, resolvedCount: 9, distinctParentFolders: 1, enumeratedCount: 5000, hiddenExcluded: true),
            .refuse(.folderMismatch), "3000-of-5000 subset → refuse folderMismatch")
expectEqual(DragTargetPolicy.decideDrop(frozenCount: 70, resolvedCount: 9, distinctParentFolders: 2, enumeratedCount: 70, hiddenExcluded: true),
            .refuse(.multiFolder), "multi-folder → refuse multiFolder")
expectEqual(DragTargetPolicy.decideDrop(frozenCount: nil, resolvedCount: 9, distinctParentFolders: 1, enumeratedCount: 70, hiddenExcluded: true),
            .refuse(.countUnknown), "unknown count → refuse countUnknown")
expectEqual(DragTargetPolicy.decideDrop(frozenCount: 0, resolvedCount: 0, distinctParentFolders: 0, enumeratedCount: 0, hiddenExcluded: true),
            .refuse(.noItems), "0 items → refuse noItems")
expectEqual(DragTargetPolicy.decideDrop(frozenCount: 9, resolvedCount: 9, distinctParentFolders: 1, enumeratedCount: 50, hiddenExcluded: true, source: .header),
            .ready(count: 9, source: .header), "9-of-50 all visible → ready")
expectEqual(DragTargetPolicy.decideDrop(frozenCount: 100_001, resolvedCount: 9, distinctParentFolders: 1, enumeratedCount: 100_001, hiddenExcluded: true),
            .refuse(.tooMany), "over 100k cap → refuse tooMany")

expectEqual(DragTargetPolicy.transferShape(itemCount: 499), .perItem, "499 items → perItem")
expectEqual(DragTargetPolicy.transferShape(itemCount: 500), .perItem, "500 items → perItem")
expectEqual(DragTargetPolicy.transferShape(itemCount: 501), .singleDirectory, "501 items → singleDirectory")
expectEqual(DragTargetPolicy.transferShape(itemCount: 3000), .singleDirectory, "3000 items → singleDirectory")
expectEqual(DragTargetPolicy.transferShape(itemCount: 100_000), .singleDirectory, "100k items → singleDirectory")

let mixedBatch: [DragTargetPolicy.BatchItem] = (0..<20).map { idx in
    if idx == 0 { return .init(index: idx, sizeBytes: 0, isDir: true) }
    if idx == 1 { return .init(index: idx, sizeBytes: 0, isDir: false) }
    return .init(index: idx, sizeBytes: 1_000_000, isDir: false)
}
let wirelessPlan = DragTargetPolicy.planBatch(items: mixedBatch, isWireless: true)
expectEqual(wirelessPlan.metadataOnlyIndices, [0, 1], "dirs and 0-byte items are metadata-only")
expectEqual(wirelessPlan.preStageIndices.count, 8, "wireless pre-stage stops at 8 MB budget")
expectEqual(wirelessPlan.preStageTotalBytes, 8_000_000, "wireless pre-stage total <= 8 MB")
expectEqual(wirelessPlan.lazyIndices.count, 10, "remaining items stay lazy")

let manySmall: [DragTargetPolicy.BatchItem] = (0..<20).map { .init(index: $0, sizeBytes: 10_000, isDir: false) }
let smallPlan = DragTargetPolicy.planBatch(items: manySmall, isWireless: true)
expectEqual(smallPlan.preStageIndices.count, 12, "wireless pre-stage capped at 12 items")
expectEqual(smallPlan.lazyIndices.count, 8, "items 12..19 stay lazy")

// Verify the 26-combination matrix never overflows 208 B (overflow fallback never fires).
let twentySixCombos: [(label: String, profile: String, dex: Bool, wireless: Bool, hotspot: Bool, is24GHz: Bool, dual: Bool, freq: Int, bitrate: Int, fps: Int, audio: Bool, turnOff: Bool, hid: Bool)] = [
    ("usb_mirror_auto_def", "auto", false, false, false, false, false, 0, 8, 60, true, false, false),
    ("usb_mirror_uhid", "auto", false, false, false, false, false, 0, 8, 60, true, false, true),
    ("usb_dex_def", "auto", true, false, false, false, false, 0, 8, 60, true, true, false),
    ("usb_dex_6m", "auto", true, false, false, false, false, 0, 6, 60, true, true, false),
    ("usb_dex_uhid", "auto", true, false, false, false, false, 0, 8, 60, true, true, true),
    ("wifi5_mirror_auto", "auto", false, true, false, false, false, 5180, 8, 60, true, false, false),
    ("wifi5_mirror_auto_S", "auto", false, true, false, false, false, 5180, 8, 60, true, true, false),
    ("wifi5_mirror_low", "low", false, true, false, false, false, 5180, 8, 60, true, false, false),
    ("wifi5_mirror_balanced", "balanced", false, true, false, false, false, 5180, 8, 60, true, false, false),
    ("wifi5_mirror_hotspot", "hotspot", false, true, false, false, false, 5180, 8, 60, true, false, false),
    ("wifi5_dex_auto", "auto", true, true, false, false, false, 5180, 8, 60, true, true, false),
    ("wifi5_dex_balanced", "balanced", true, true, false, false, false, 5180, 8, 60, true, true, false),
    ("wifi5_dex_hotspot", "hotspot", true, true, false, false, false, 5180, 8, 60, true, true, false),
    ("hs5_mirror_auto", "auto", false, true, true, false, false, 5180, 8, 60, true, false, false),
    ("hs5_mirror_balanced", "balanced", false, true, true, false, false, 5180, 8, 60, true, false, false),
    ("hs5_mirror_hotspot", "hotspot", false, true, true, false, false, 5180, 8, 60, true, false, false),
    ("hs5_dex_auto", "auto", true, true, true, false, false, 5180, 8, 60, true, true, false),
    ("hs0_mirror_auto", "auto", false, true, true, false, false, 0, 8, 60, true, false, false),
    ("wifi24_mirror_auto", "auto", false, true, false, true, false, 2437, 8, 60, true, false, false),
    ("wifi24_mirror_auto_no_freq", "auto", false, true, false, true, false, 0, 8, 60, true, false, false),
    ("wifi24_dex_auto", "auto", true, true, false, true, false, 2437, 8, 60, true, true, false),
    ("dual5_mirror_auto", "auto", false, true, false, false, true, 5180, 8, 60, true, false, false),
    ("dual5_dex_auto", "auto", true, true, false, false, true, 5180, 8, 60, true, true, false),
    ("wifi5_mirror_noaudio", "auto", false, true, false, false, false, 5180, 8, 60, false, false, false),
    ("usb_dex_overbudget_60fps", "auto", true, false, false, false, false, 0, 12, 60, true, true, false),
    ("wifi5_dex_overbudget_dim", "low", true, true, false, false, false, 5180, 16, 120, true, true, false),
]
var overflowFallbackCount = 0
for c in twentySixCombos {
    let out = built(c.profile, dex: c.dex, fps: c.fps, dim: 0, bitrate: c.bitrate,
                    audio: c.audio, wireless: c.wireless, hotspot: c.hotspot,
                    is24GHz: c.is24GHz, dualRadio: c.dual, wifiFreqMhz: c.freq,
                    mirrorTurnScreenOff: c.turnOff, dexTurnScreenOff: c.turnOff,
                    useHidOnUsb: c.hid)
    if out.overBudget { overflowFallbackCount += 1 }
    expect(!out.overBudget, "26-combo[\(c.label)] does not trigger overflow fallback (bytes=\(out.serverBytes))")
}
expectEqual(overflowFallbackCount, 0, "zero overflow fallback across 26 combinations")

for (label, bytes) in ScrcpyCommandLine.budgetTable(allProfiles: CastProfileID.allCases) {
    print("BUDGET \(label) = \(bytes)")
}
print("SAFETY_MARGIN = \(ScrcpyCommandLine.safetyMarginBytes)")
print("OVERFLOW_FALLBACK_COUNT = \(overflowFallbackCount)")

print("\(checks - failures)/\(checks) cast mapping checks passed")
if failures > 0 {
    print("FAILED: \(failures)")
    exit(1)
}
print("OK")

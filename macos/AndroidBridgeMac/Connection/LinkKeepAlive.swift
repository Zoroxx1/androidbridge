import Foundation
import os

/// Step 1 proof gate: 5 Hz round trip on the existing :8765 TLS lane while a
/// WIRELESS cast is active. Sole owner of the only keep-alive timer in the system.
@MainActor
final class LinkKeepAlive {
    static let shared = LinkKeepAlive()

    private static let logger = Logger(subsystem: "com.androidbridge.mac", category: "keepalive")
    private static let intervalSeconds: TimeInterval = 0.2   // 5 Hz (200 ms) — was 50 Hz, reduced to cut idle CPU
    private static let failureLimit = 3
    private static let reportEveryTicks = 50                 // 10 s at 5 Hz
    private static let maxRttSamples = 18000               // 60 min at 5 Hz
    private var harnessObserversRegistered = false

    private var timer: Timer?
    private var seq: UInt32 = 0
    private var lastSentSeq: UInt32 = 0
    private var lastRx: Int64 = 0
    private var awaitingPong = false
    private var sent = 0
    private var pongs = 0
    private var misses = 0
    private var consecutiveMisses = 0
    private var stale = 0
    private var stallEpisodes = 0
    private var consecutiveSendFailures = 0
    private var rtts: [Double] = []
    private var longestGapMs: Double = 0
    private var lastPongAt: Date?
    private var ticks = 0
    private var stopReason = ""

    private init() {}

    func registerHarnessObserverIfNeeded() {
        guard !harnessObserversRegistered else { return }
        harnessObserversRegistered = true
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            forName: Notification.Name("com.androidbridge.mac.testKeepAlive.start"),
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                UserDefaults.standard.synchronize()
                guard FeatureFlags.isEnabled(FeatureFlags.linkKeepAlive) else { return }
                ConnectionManager.shared.notifyAndSetCastActive(true, dexMode: false, isWireless: true)
            }
        }
        dnc.addObserver(
            forName: Notification.Name("com.androidbridge.mac.testKeepAlive.stop"),
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                ConnectionManager.shared.notifyAndSetCastActive(false, dexMode: false, isWireless: true)
            }
        }
    }

    /// Entry point — called only from ConnectionManager.notifyAndSetCastActive.
    func setCastActive(_ active: Bool, isWireless: Bool) {
        guard active, isWireless, FeatureFlags.isEnabled(FeatureFlags.linkKeepAlive) else {
            stop(reason: active ? (isWireless ? "flag_off" : "usb") : "cast_stopped")
            return
        }
        start()
    }

    private func start() {
        guard timer == nil else { return }
        seq = 0
        lastSentSeq = 0
        lastRx = 0
        sent = 0
        pongs = 0
        misses = 0
        consecutiveMisses = 0
        stale = 0
        stallEpisodes = 0
        consecutiveSendFailures = 0
        rtts.removeAll(keepingCapacity: true)
        longestGapMs = 0
        lastPongAt = nil
        ticks = 0

        let t = Timer(timeInterval: Self.intervalSeconds, repeats: true) { _ in
            Task { @MainActor in LinkKeepAlive.shared.tick() }
        }
        t.tolerance = 0.002
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let intervalMs = Int(Self.intervalSeconds * 1000)
        Self.logger.notice("AndroidBridge/keepalive START interval_ms=\(intervalMs, privacy: .public)")
    }

    private func stop(reason: String) {
        let wasRunning = timer != nil
        timer?.invalidate()
        timer = nil
        awaitingPong = false
        consecutiveMisses = 0
        stopReason = reason
        guard wasRunning else { return }
        let line = String(
            format: "AndroidBridge/keepalive STOP reason=%@ sent=%d pongs=%d miss=%d stale=%d rx=%lld stalls=%d rtt_max=%.1f gap_max=%.0f",
            reason as NSString,
            sent,
            pongs,
            misses,
            stale,
            lastRx,
            stallEpisodes,
            rtts.max() ?? 0,
            longestGapMs
        )
        Self.logger.notice("\(line, privacy: .public)")
        rtts.removeAll(keepingCapacity: true)
    }

    private func tick() {
        guard timer != nil else { return }
        guard FeatureFlags.isEnabled(FeatureFlags.linkKeepAlive) else {
            stop(reason: "flag_off")
            return
        }
        guard case .connected = ConnectionManager.shared.state else { return }  // skip, do not tear down

        if awaitingPong {
            misses += 1
            consecutiveMisses += 1
            if consecutiveMisses == 3 {
                stallEpisodes += 1
                let stallLine = String(
                    format: "AndroidBridge/keepalive STALL reason=consec_miss seq=%u consec_miss=%d",
                    lastSentSeq,
                    consecutiveMisses
                )
                Self.logger.notice("\(stallLine, privacy: .public)")
            }
        }

        seq &+= 1
        let candidateSeq = seq
        let ok = ConnectionManager.shared.send(
            type: .linkPing,
            fields: ["seq": Int(candidateSeq), "t": Int(Date().timeIntervalSince1970 * 1000)]
        )
        if ok {
            lastSentSeq = candidateSeq
            awaitingPong = true
            sent += 1
            consecutiveSendFailures = 0
        } else {
            awaitingPong = false
            consecutiveSendFailures += 1
            if consecutiveSendFailures >= Self.failureLimit {
                stop(reason: "send_failed")
                return
            }
        }

        ticks += 1
        if ticks % Self.reportEveryTicks == 0 { report() }
    }

    func notePong(_ json: [String: Any]) {
        guard timer != nil else { return }
        let s = UInt32(truncatingIfNeeded: Packet.int64(json, "seq"))
        let rx = Packet.int64(json, "rx")
        if rx > lastRx { lastRx = rx }
        guard s == lastSentSeq, awaitingPong else {
            stale += 1
            return
        }
        let t = Packet.double(json, "t")
        guard t > 0 else { return }
        let now = Date()
        let nowMs = now.timeIntervalSince1970 * 1000
        let rtt = max(0, nowMs - t)
        if let prevPong = lastPongAt {
            longestGapMs = max(longestGapMs, now.timeIntervalSince(prevPong) * 1000)
        }
        lastPongAt = now
        awaitingPong = false
        consecutiveMisses = 0
        pongs += 1
        consecutiveSendFailures = 0
        if rtt > 500.0 {
            stallEpisodes += 1
            let stallLine = String(
                format: "AndroidBridge/keepalive STALL reason=rtt seq=%u rtt_ms=%.1f",
                s,
                rtt
            )
            Self.logger.notice("\(stallLine, privacy: .public)")
        }
        rtts.append(rtt)
        if rtts.count > Self.maxRttSamples {
            rtts.removeFirst(rtts.count - Self.maxRttSamples)
        }
    }

    private func report() {
        guard !rtts.isEmpty else {
            let line = String(
                format: "AndroidBridge/keepalive sent=%d pongs=%d miss=%d stale=%d rx=%lld stalls=%d no_rtt",
                sent,
                pongs,
                misses,
                stale,
                lastRx,
                stallEpisodes
            )
            Self.logger.notice("\(line, privacy: .public)")
            return
        }
        let sorted = rtts.sorted()
        func pct(_ p: Double) -> Double {
            sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
        }
        let line = String(
            format: "AndroidBridge/keepalive sent=%d pongs=%d miss=%d stale=%d rx=%lld stalls=%d rtt_p50=%.1f p95=%.1f max=%.1f gap_max=%.0f",
            sent,
            pongs,
            misses,
            stale,
            lastRx,
            stallEpisodes,
            pct(0.5),
            pct(0.95),
            sorted.last ?? 0,
            longestGapMs
        )
        Self.logger.notice("\(line, privacy: .public)")
    }
}

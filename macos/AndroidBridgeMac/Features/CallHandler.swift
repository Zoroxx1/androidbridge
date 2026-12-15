import AppKit
import SwiftUI
import AVFoundation
import Foundation
import UserNotifications

/// Observable call state for MenuBarView and the floating ActiveCallHUD.
@MainActor
final class CallState: ObservableObject {
    enum Phase: Equatable {
        case idle
        case dialing
        case ringing
        case active
        case held
    }

    static let shared = CallState()

    @Published var phase: Phase = .idle
    @Published var callerName: String = ""
    @Published var callerNumber: String = ""
    @Published var callerPhoto: NSImage?
    @Published var elapsedSeconds: Int = 0
    @Published var isMuted: Bool = false
    @Published var isMicUnavailableForSim: Bool = false

    var activeCallNotificationId: String?
    var lastCallPacketAt: Date = Date()

    var isRinging: Bool { phase == .ringing }
    var isCallVisible: Bool { phase != .idle }

    var formattedDuration: String {
        let mins = elapsedSeconds / 60
        let secs = elapsedSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private var timer: Timer?
    private var watchdogTimer: Timer?

    private init() {}

    func beginPhase(_ newPhase: Phase, name: String? = nil, number: String? = nil, photo: NSImage? = nil) {
        if newPhase == .idle {
            stopTimer()
            stopWatchdog()
            clearDeliveredCallBannerIfNeeded()
            elapsedSeconds = 0
            isMuted = false
            isMicUnavailableForSim = false
            callerName = ""
            callerNumber = ""
            callerPhoto = nil
            phase = .idle
            AudioHandoffCoordinator.shared.onCallPhaseChanged(.idle, isRelayAudio: false)
            ActiveCallHUD.shared.hide()
            return
        }

        lastCallPacketAt = Date()
        startWatchdogIfNeeded()

        let incomingNumber = number?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incomingName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let numberProvided = (number != nil)
        let numberChanged = (!incomingNumber.isEmpty && !callerNumber.isEmpty && !Self.numbersMatch(incomingNumber, callerNumber))
            || (numberProvided && incomingNumber.isEmpty && !callerNumber.isEmpty)
        let isNewCallStart = (phase == .idle)
            || (newPhase == .dialing && phase != .dialing && phase != .active && phase != .held)
            || (newPhase == .ringing && phase != .ringing)

        if isNewCallStart || numberChanged {
            callerName = ""
            callerNumber = ""
            callerPhoto = photo
        } else if let photo {
            callerPhoto = photo
        }

        if !incomingName.isEmpty { callerName = incomingName }
        if !incomingNumber.isEmpty { callerNumber = incomingNumber }
        phase = newPhase

        switch newPhase {
        case .active:
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        self?.elapsedSeconds += 1
                    }
                }
            }
            AudioHandoffCoordinator.shared.onCallPhaseChanged(.active, isRelayAudio: CallHandler.isAudioActive)
            ActiveCallHUD.shared.show()
        case .held:
            stopTimer()
            AudioHandoffCoordinator.shared.onCallPhaseChanged(.held, isRelayAudio: CallHandler.isAudioActive)
            ActiveCallHUD.shared.show()
        case .dialing:
            stopTimer()
            elapsedSeconds = 0
            isMuted = false
            AudioHandoffCoordinator.shared.onCallPhaseChanged(.dialing, isRelayAudio: CallHandler.isAudioActive)
            ActiveCallHUD.shared.show()
        case .ringing:
            stopTimer()
            elapsedSeconds = 0
            isMuted = false
            AudioHandoffCoordinator.shared.onCallPhaseChanged(.ringing, isRelayAudio: CallHandler.isAudioActive)
            ActiveCallHUD.shared.show()
        case .idle:
            break
        }
    }

    func noteCallPacketActivity() {
        lastCallPacketAt = Date()
    }

    private func clearDeliveredCallBannerIfNeeded() {
        guard let bannerId = activeCallNotificationId else { return }
        activeCallNotificationId = nil
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [bannerId])
        center.removePendingNotificationRequests(withIdentifiers: [bannerId])
    }

    private func startWatchdogIfNeeded() {
        guard watchdogTimer == nil else { return }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase != .idle else { return }
                if Date().timeIntervalSince(self.lastCallPacketAt) >= 15.0 {
                    NSLog("AndroidBridge/Call: call_watchdog fired after 15s silence — forcing idle")
                    CallHandler.handleCallEnded()
                }
            }
        }
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private static func numbersMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let da = a.filter(\.isNumber)
        let db = b.filter(\.isNumber)
        if da.isEmpty || db.isEmpty { return false }
        if da == db { return true }
        if da.count >= 7 && db.count >= 7 {
            return da.suffix(10) == db.suffix(10)
        }
        return false
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// Compact floating HUD so active call status, live timer, Mute, and End Call stay visible
/// even after the menu bar popover closes.
@MainActor
final class ActiveCallHUD {
    static let shared = ActiveCallHUD()
    private var panel: NSPanel?

    func show() {
        if panel == nil {
            let hosting = NSHostingController(rootView: ActiveCallHUDView())
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 290, height: 112),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
            p.contentViewController = hosting
            p.isFloatingPanel = true
            p.level = .floating
            p.hidesOnDeactivate = false
            if let screen = NSScreen.main {
                let frame = screen.visibleFrame
                p.setFrameOrigin(NSPoint(x: frame.maxX - 310, y: frame.maxY - 132))
            }
            panel = p
        }
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

@MainActor
private struct ActiveCallHUDView: View {
    @ObservedObject private var call = CallState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let photo = call.callerPhoto {
                    Image(nsImage: photo)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 38, height: 38)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "phone.circle.fill")
                        .resizable()
                        .foregroundStyle(.green)
                        .frame(width: 38, height: 38)
                }

                VStack(alignment: .leading, spacing: 2) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(call.callerName.isEmpty ? (call.callerNumber.isEmpty ? "Call" : call.callerNumber) : call.callerName)
                            .font(.system(size: 13, weight: .bold))
                            .lineLimit(1)
                        Text(statusLine)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(call.phase == .dialing ? Color.secondary.opacity(0.75) : .secondary)
                        if call.isMicUnavailableForSim {
                            Text("Mic unavailable during SIM call")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }

            HStack(spacing: 8) {
                if call.phase == .ringing {
                    Button {
                        CallHandler.perform(action: "accept")
                    } label: {
                        Text("✆ Answer")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color(red: 0.18, green: 0.49, blue: 0.20))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)

                    Button {
                        CallHandler.perform(action: "decline")
                    } label: {
                        Text("✕ Decline")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color(red: 0.78, green: 0.16, blue: 0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        CallHandler.toggleMute()
                    } label: {
                        Text(call.isMuted ? "Unmute" : "Mute")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(call.isMuted ? Color.orange : Color.gray.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)

                    Button {
                        CallHandler.hangUp()
                    } label: {
                        Text("End Call")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color(red: 0.78, green: 0.16, blue: 0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(width: 290)
        .abLiquidGlass(cornerRadius: 14)
    }

    private var statusLine: String {
        switch call.phase {
        case .ringing: return "Incoming call…"
        case .dialing: return "Calling… 00:00"
        case .active: return "On Call · \(call.formattedDuration)"
        case .held: return "On Hold · \(call.formattedDuration)"
        case .idle: return ""
        }
    }
}

/// Incoming/outgoing call control, low-latency 20ms bidirectional Mac <-> Phone
/// call audio relay, and the 3-tab Dialer NSPanel (Recents, Contacts, Keypad).
@MainActor
enum CallHandler {

    private static let categoryID = NotificationRouter.incomingCallCategoryID
    private static var engine: AVAudioEngine?
    private static var playerNode: AVAudioPlayerNode?
    private static var pcm16Format: AVAudioFormat?
    private static var queuedPlaybackBuffers = 0
    private(set) static var isAudioActive = false

    /// Hook installed by MenuBarManager so incoming calls auto-open the popover.
    static var onIncomingCall: (@MainActor () -> Void)?

    static func activate() {
        NotificationRouter.activate()
    }

    /// Initiates an outgoing call from Mac on the paired Android phone without hijacking phone/Mac audio.
    static func dialOut(number: String) {
        let cleaned = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let resolvedName = ContactsStore.shared.contactName(for: cleaned) ?? cleaned
        let resolvedPhoto = ContactsStore.shared.contactPhoto(for: cleaned)
        CallState.shared.beginPhase(.dialing, name: resolvedName, number: cleaned, photo: resolvedPhoto)
        ConnectionManager.shared.send(
            type: .dialOut,
            fields: ["number": cleaned]
        )
    }

    /// Cuts / hangs up an ongoing or dialing call from Mac.
    static func hangUp() {
        ConnectionManager.shared.send(
            type: .callAction,
            fields: ["action": "hangup"]
        )
        stopAudio()
        CallState.shared.beginPhase(.idle)
    }

    /// Toggles microphone mute on the phone & Mac relay.
    static func toggleMute() {
        CallState.shared.isMuted.toggle()
        ConnectionManager.shared.send(
            type: .callAction,
            fields: ["action": "mute", "muted": CallState.shared.isMuted]
        )
    }

    /// Handles `{"type":"call_state","state":...,"phase":"dialing"|"ringing"|"active"|"held"|"idle",...}` from Android.
    static func handleCallState(_ json: [String: Any]) {
        CallState.shared.noteCallPacketActivity()
        let rawPhase = Packet.string(json, "phase")
        let phaseStr = rawPhase.isEmpty ? Packet.string(json, "state") : rawPhase
        let from = Packet.string(json, "from")
        let name = Packet.string(json, "contact_name")
        let photoBase64 = Packet.string(json, "contact_photo")
        let resolvedName = name.isEmpty
            ? (ContactsStore.shared.contactName(for: from) ?? (from.isEmpty ? CallState.shared.callerName : from))
            : name
        let decodedPhoto: NSImage? = (!photoBase64.isEmpty ? Data(base64Encoded: photoBase64).flatMap { NSImage(data: $0) } : nil)
        let photo = decodedPhoto ?? (!from.isEmpty ? ContactsStore.shared.contactPhoto(for: from) : nil)

        switch phaseStr {
        case "dialing":
            CallState.shared.beginPhase(.dialing, name: resolvedName, number: from, photo: photo)
        case "ringing":
            let wasIdle = (CallState.shared.phase == .idle)
            CallState.shared.beginPhase(.ringing, name: resolvedName, number: from, photo: photo)
            if wasIdle {
                onIncomingCall?()
            }
        case "active":
            CallState.shared.beginPhase(.active, name: resolvedName, number: from, photo: photo)
        case "held":
            CallState.shared.beginPhase(.held, name: resolvedName, number: from, photo: photo)
        case "idle":
            handleCallEnded()
        default:
            break
        }
    }

    /// Handles an inbound `incoming_call` frame.
    static func handle(_ json: [String: Any]) {
        CallState.shared.noteCallPacketActivity()
        let from = Packet.string(json, "from")
        let name = Packet.string(json, "contact_name")
        let photoBase64 = Packet.string(json, "contact_photo")
        let title = name.isEmpty ? (ContactsStore.shared.contactName(for: from) ?? (from.isEmpty ? "Unknown" : from)) : name
        let decodedPhoto: NSImage? = (!photoBase64.isEmpty ? Data(base64Encoded: photoBase64).flatMap { NSImage(data: $0) } : nil)
        let photo = decodedPhoto ?? (!from.isEmpty ? ContactsStore.shared.contactPhoto(for: from) : nil)

        CallState.shared.beginPhase(.ringing, name: title, number: from, photo: photo)
        onIncomingCall?()

        let bannerId = "call-\(UUID().uuidString)"
        CallState.shared.activeCallNotificationId = bannerId

        let content = UNMutableNotificationContent()
        content.title = "Incoming call"
        content.subtitle = title
        content.body = from.isEmpty ? "Answer or decline from your Mac" : from
        content.categoryIdentifier = categoryID
        content.userInfo = ["bridge_call_from": from]

        if let attachment = photoAttachment(base64: photoBase64) {
            content.attachments = [attachment]
        }

        let request = UNNotificationRequest(
            identifier: bannerId,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("AndroidBridge: call banner failed: \(error.localizedDescription)")
            }
        }
    }

    /// Hides the call bar and stops audio when Android reports `call_ended`.
    static func handleCallEnded() {
        stopAudio()
        CallState.shared.beginPhase(.idle)
    }

    static func perform(action value: String) {
        if value == "hangup" || value == "end" {
            hangUp()
            return
        }
        guard value == "accept" || value == "decline" else { return }
        ConnectionManager.shared.send(
            type: .callAction,
            fields: ["action": value]
        )
        if value == "accept" {
            CallState.shared.beginPhase(.dialing)
        } else {
            stopAudio()
            CallState.shared.beginPhase(.idle)
        }
    }

    static func handleAudioStart() {
        CallState.shared.noteCallPacketActivity()
        if CallState.shared.phase == .ringing || CallState.shared.phase == .dialing {
            CallState.shared.beginPhase(.active)
        }
    }

    static func handleAudioStop(_ json: [String: Any]) {
        CallState.shared.noteCallPacketActivity()
        if Packet.string(json, "reason") == "sim_call_active" {
            CallState.shared.isMicUnavailableForSim = true
        }
        stopAudio()
    }

    private nonisolated static func installMicTap(
        on input: AVAudioInputNode,
        tapFrames: AVAudioFrameCount,
        inputFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter?
    ) {
        input.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { buffer, _ in
            guard let converter else { return }
            let ratio = 16_000.0 / inputFormat.sampleRate
            let outCapacity = max(AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16, 320)
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }
            var error: NSError?
            var consumed = false
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, converted.frameLength > 0,
                  let channelData = converted.int16ChannelData else { return }
            let byteCount = Int(converted.frameLength) * MemoryLayout<Int16>.size
            let payload = Data(bytes: channelData[0], count: byteCount)
            Task { @MainActor in
                guard CallHandler.isAudioActive else { return }
                ConnectionManager.shared.sendBinary(payload)
            }
        }
    }

    private nonisolated static func schedulePlaybackBuffer(
        on player: AVAudioPlayerNode,
        buffer: AVAudioPCMBuffer
    ) {
        player.scheduleBuffer(buffer) {
            Task { @MainActor in
                CallHandler.queuedPlaybackBuffers = max(CallHandler.queuedPlaybackBuffers - 1, 0)
            }
        }
    }

    /// Starts low-latency 16kHz mono 16-bit PCM capture & playback (20ms frames).
    static func startAudio() {
        guard !isAudioActive else { return }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else { return }

        let audioEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        audioEngine.attach(player)
        audioEngine.connect(player, to: audioEngine.mainMixerNode, format: targetFormat)

        let input = audioEngine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            NSLog("AndroidBridge: no audio input available on Mac")
            return
        }

        // 20ms tap buffer at input sample rate to keep end-to-end latency minimal.
        let tapFrames = max(AVAudioFrameCount(inputFormat.sampleRate * 0.02), 256)
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        Self.installMicTap(
            on: input,
            tapFrames: tapFrames,
            inputFormat: inputFormat,
            targetFormat: targetFormat,
            converter: converter
        )

        do {
            try audioEngine.start()
            player.play()
            engine = audioEngine
            playerNode = player
            pcm16Format = targetFormat
            queuedPlaybackBuffers = 0
            isAudioActive = true
            ConnectionManager.shared.send(type: .audioStart)
        } catch {
            NSLog("AndroidBridge: audio engine failed: \(error.localizedDescription)")
            input.removeTap(onBus: 0)
        }
    }

    static func receiveAudio(_ data: Data) {
        guard isAudioActive, let player = playerNode, let format = pcm16Format else { return }
        // Drop stale frames if playback queue backs up past ~60ms (3 x 20ms buffers).
        if queuedPlaybackBuffers >= 4 {
            return
        }
        let frameCount = UInt32(data.count / MemoryLayout<Int16>.size)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let dst = buffer.int16ChannelData else { return }
        buffer.frameLength = frameCount
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(dst[0], base, Int(frameCount) * MemoryLayout<Int16>.size)
        }
        queuedPlaybackBuffers += 1
        Self.schedulePlaybackBuffer(on: player, buffer: buffer)
    }

    static func stopAudio() {
        let wasActive = isAudioActive || engine != nil
        isAudioActive = false
        queuedPlaybackBuffers = 0
        playerNode?.stop()
        if let audioEngine = engine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            audioEngine.reset()
        }
        engine = nil
        playerNode = nil
        pcm16Format = nil
        if wasActive {
            ConnectionManager.shared.send(type: .audioStop)
        }
    }

    private static func photoAttachment(base64: String) -> UNNotificationAttachment? {
        guard !base64.isEmpty, let data = Data(base64Encoded: base64) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("caller-\(UUID().uuidString).png")
        do {
            try data.write(to: url)
            let attachment = try UNNotificationAttachment(identifier: "contact", url: url)
            // UNNotificationAttachment copies the data at init time — remove the temp file.
            try? FileManager.default.removeItem(at: url)
            return attachment
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }
}

// MARK: - 3-Tab Dialer Window (Recents, Contacts, Apple-Phone Keypad)

@MainActor
final class DialerPanel: NSObject {

    static let shared = DialerPanel()

    private var panel: NSWindow?

    private override init() {
        super.init()
    }

    func show() {
        if panel == nil {
            buildPanel()
        }
        if ContactsStore.shared.contacts.isEmpty && ContactsStore.shared.callLogs.isEmpty {
            ConnectionManager.shared.send(type: .syncContacts)
        }
        if let win = panel {
            ABWindowRegistry.shared.add(win)
            ABAppearance.shared.apply(to: win)
            AppVisibilityCoordinator.shared.presentWindow(win)
        }
    }

    private func buildPanel() {
        let controller = LiquidGlassAppKit.makeGlassWindowController(rootView: DialerRootView())
        let win = NSWindow(contentViewController: controller)
        win.title = "Calls"
        AppVisibilityCoordinator.shared.configureStandardWindow(
            win,
            autosaveName: "ABCallsWindow",
            minSize: NSSize(width: 380, height: 540),
            initialSize: NSSize(width: 420, height: 610)
        )
        ABWindowRegistry.shared.add(win)
        panel = win
    }
}

private enum DialerTab: String, CaseIterable, Identifiable {
    case recents = "Recents"
    case contacts = "Contacts"
    case keypad = "Keypad"
    var id: String { rawValue }
}

@MainActor
private final class DialerUIState: ObservableObject {
    @Published var selectedTab: DialerTab = .keypad
    @Published var contactSearch: String = ""
    @Published var enteredNumber: String = ""
}

@MainActor
private struct DialerRootView: View {
    @ObservedObject private var store = ContactsStore.shared
    @ObservedObject private var appearance = ABAppearance.shared
    @StateObject private var ui = DialerUIState()

    private var filteredContacts: [ContactEntry] {
        let q = ui.contactSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.contacts }
        return store.contacts.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.number.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: ABSpace.s) {
            HStack {
                Text("Calls")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, ABSpace.m)

            Picker("", selection: $ui.selectedTab) {
                ForEach(DialerTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.large)
            .frame(maxWidth: 260)

            Group {
                switch ui.selectedTab {
                case .recents:
                    recentsTab
                case .contacts:
                    contactsTab
                case .keypad:
                    keypadTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.top, 26)
        .frame(minWidth: 380, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .abLiquidGlassWindow()
    }

    // MARK: Recents

    private var recentsTab: some View {
        Group {
            if store.callLogs.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("No recent calls")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else {
                List(store.callLogs) { entry in
                    let resolvedName = entry.name.isEmpty
                        ? (store.contactName(for: entry.number) ?? entry.number)
                        : entry.name
                    Button {
                        CallHandler.dialOut(number: entry.number)
                    } label: {
                        HStack(spacing: ABSpace.s) {
                            ABAvatarView(
                                name: resolvedName,
                                photo: store.contactPhoto(for: entry.number),
                                size: 40
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(resolvedName)
                                    .font(.body.weight(.semibold))
                                    .lineLimit(1)
                                Text("\(formatDuration(entry.duration)) · \(relativeTime(entry.timestamp))")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            recentTypeBadge(entry.callType)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Color.clear)
            }
        }
    }

    private func recentTypeBadge(_ callType: String) -> some View {
        let symbol: String
        let tint: Color
        switch callType {
        case "outgoing":
            symbol = "arrow.up.right"
            tint = ABDesignTokens.Colors.emerald
        case "missed":
            symbol = "phone.down.fill"
            tint = ABDesignTokens.Colors.coral
        default:
            symbol = "arrow.down.left"
            tint = ABDesignTokens.Colors.cobalt
        }
        return ZStack {
            Circle()
                .fill(tint.opacity(0.20))
                .frame(width: 24, height: 24)
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(tint)
        }
    }

    // MARK: Contacts

    private var contactsTab: some View {
        VStack(spacing: ABSpace.xs) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search name or number…", text: $ui.contactSearch)
                    .textFieldStyle(.plain)
                    .font(.body)
                if !ui.contactSearch.isEmpty {
                    Button {
                        ui.contactSearch = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier), in: Capsule())
            .rimHighlight(ABRadius.pill)
            .padding(.horizontal, ABSpace.m)

            List(filteredContacts) { entry in
                Button {
                    CallHandler.dialOut(number: entry.number)
                } label: {
                    HStack(spacing: ABSpace.s) {
                        ABAvatarView(name: entry.name, photo: entry.photo, size: 38)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.body.weight(.semibold))
                                .lineLimit(1)
                            Text(entry.number)
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "phone.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(ABDesignTokens.Colors.emerald)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.clear)
        }
    }

    // MARK: Apple Phone Keypad

    private static let keyRows: [[(digit: String, letters: String)]] = [
        [("1", " "), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ","), ("0", "+"), ("#", ";")],
    ]

    private var keypadTab: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 4)

            HStack(spacing: 8) {
                Text(ui.enteredNumber.isEmpty ? " " : ui.enteredNumber)
                    .font(.system(size: 34, weight: .light, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .center)
            }
            .overlay(alignment: .trailing) {
                if !ui.enteredNumber.isEmpty {
                    Button {
                        ui.enteredNumber.removeLast()
                    } label: {
                        Image(systemName: "delete.backward.fill")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }
            .padding(.horizontal, ABSpace.xl)

            VStack(spacing: 14) {
                ForEach(0..<Self.keyRows.count, id: \.self) { rowIdx in
                    HStack(spacing: 14) {
                        ForEach(Self.keyRows[rowIdx], id: \.digit) { item in
                            DialerKeyCircleButton(digit: item.digit, letters: item.letters) {
                                ui.enteredNumber.append(item.digit)
                            }
                        }
                    }
                }
            }

            Button {
                let num = ui.enteredNumber.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !num.isEmpty else { return }
                CallHandler.dialOut(number: num)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("Call")
                        .font(.system(size: 16, weight: .bold))
                }
                .foregroundStyle(.white)
                .frame(width: 176, height: 54)
                .background(
                    Color(nsColor: .systemGreen).opacity(ui.enteredNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.38 : 0.85),
                    in: Capsule()
                )
                .rimHighlight(ABRadius.pill)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(ui.enteredNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .padding(.top, 4)

            Spacer(minLength: 10)
        }
        .padding(.bottom, ABSpace.s)
    }

    private func formatDuration(_ seconds: Int) -> String {
        if seconds <= 0 { return "0s" }
        let mins = seconds / 60
        let secs = seconds % 60
        return mins > 0 ? "\(mins)m \(secs)s" : "\(secs)s"
    }

    private func relativeTime(_ date: Date) -> String {
        let diff = Int(Date().timeIntervalSince(date))
        if diff < 60 { return "just now" }
        if diff < 3600 { return "\(diff / 60)m ago" }
        if diff < 86400 { return "\(diff / 3600)h ago" }
        return "\(diff / 86400)d ago"
    }
}

private struct DialerKeyCircleButton: View {
    let digit: String
    let letters: String
    let action: () -> Void
    @ObservedObject private var appearance = ABAppearance.shared

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(digit)
                    .font(.system(size: 28, weight: .regular, design: .rounded))
                Text(letters)
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 68, height: 68)
            .background(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier), in: Circle())
            .rimHighlight(ABRadius.pill)
            .contentShape(Circle())
        }
        .buttonStyle(DialerCirclePressStyle())
        .focusEffectDisabled()
    }
}

private struct DialerCirclePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .brightness(configuration.isPressed ? 0.08 : 0.0)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}

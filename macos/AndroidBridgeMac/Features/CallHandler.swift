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
            return try UNNotificationAttachment(identifier: "contact", url: url)
        } catch {
            return nil
        }
    }
}

// MARK: - 3-Tab Dialer NSPanel (Recents, Contacts, Keypad)

@MainActor
final class DialerPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {

    static let shared = DialerPanel()

    private var panel: NSWindow?
    private let recentsTable = NSTableView()
    private let contactsTable = NSTableView()
    private let contactSearchField = NSSearchField()
    private let keypadDisplay = NSTextField(string: "")

    private var filteredContacts: [ContactEntry] = []

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleContactsUpdated),
            name: .contactsUpdated,
            object: nil
        )
    }

    func show() {
        if panel == nil {
            buildPanel()
        }
        reloadAll()
        if ContactsStore.shared.contacts.isEmpty && ContactsStore.shared.callLogs.isEmpty {
            ConnectionManager.shared.send(type: .syncContacts)
        }
        if let win = panel {
            AppVisibilityCoordinator.shared.presentWindow(win)
        }
    }

    @objc nonisolated private func handleContactsUpdated() {
        Task { @MainActor in
            self.reloadAll()
        }
    }

    private func reloadAll() {
        applyContactFilter()
        recentsTable.reloadData()
        contactsTable.reloadData()
    }

    private func applyContactFilter() {
        let q = contactSearchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            filteredContacts = ContactsStore.shared.contacts
        } else {
            filteredContacts = ContactsStore.shared.contacts.filter {
                $0.name.localizedCaseInsensitiveContains(q) ||
                $0.number.localizedCaseInsensitiveContains(q)
            }
        }
    }

    private func buildPanel() {
        let initialRect = NSRect(x: 0, y: 0, width: 430, height: 590)
        let p = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.title = "Calls"

        let container = NSView(frame: initialRect)
        container.autoresizingMask = [.width, .height]

        let headerLabel = NSTextField(labelWithString: "Calls")
        headerLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        headerLabel.textColor = .labelColor
        headerLabel.alignment = .center
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        let tabView = NSTabView()
        tabView.translatesAutoresizingMaskIntoConstraints = false

        let recentsTab = NSTabViewItem(identifier: "recents")
        recentsTab.label = "Recents"
        recentsTab.view = buildRecentsView()

        let contactsTab = NSTabViewItem(identifier: "contacts")
        contactsTab.label = "Contacts"
        contactsTab.view = buildContactsView()

        let keypadTab = NSTabViewItem(identifier: "keypad")
        keypadTab.label = "Keypad"
        keypadTab.view = buildKeypadView()

        tabView.addTabViewItem(recentsTab)
        tabView.addTabViewItem(contactsTab)
        tabView.addTabViewItem(keypadTab)

        container.addSubview(headerLabel)
        container.addSubview(tabView)
        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            headerLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            tabView.topAnchor.constraint(equalTo: container.topAnchor, constant: 36),
            tabView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            tabView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            tabView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])

        LiquidGlassAppKit.applyGlassWindowRoot(to: p, contentView: container)
        AppVisibilityCoordinator.shared.configureStandardWindow(
            p,
            autosaveName: "ABCallsWindow",
            minSize: NSSize(width: 380, height: 500),
            initialSize: NSSize(width: 430, height: 590)
        )
        panel = p
    }

    // Tab 1: Recents
    private func buildRecentsView() -> NSView {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("recent"))
        col.width = 310
        recentsTable.addTableColumn(col)
        recentsTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        recentsTable.backgroundColor = .clear
        recentsTable.headerView = nil
        recentsTable.rowHeight = 46
        recentsTable.dataSource = self
        recentsTable.delegate = self
        recentsTable.target = self
        recentsTable.action = #selector(recentRowClicked)

        let scroll = NSScrollView()
        scroll.documentView = recentsTable
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        return scroll
    }

    // Tab 2: Contacts
    private func buildContactsView() -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 390))

        contactSearchField.placeholderString = "Search name or number..."
        contactSearchField.delegate = self
        contactSearchField.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("contact"))
        col.width = 300
        contactsTable.addTableColumn(col)
        contactsTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        contactsTable.backgroundColor = .clear
        contactsTable.headerView = nil
        contactsTable.rowHeight = 46
        contactsTable.dataSource = self
        contactsTable.delegate = self
        contactsTable.target = self
        contactsTable.action = #selector(contactRowClicked)

        let scroll = NSScrollView()
        scroll.documentView = contactsTable
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(contactSearchField)
        container.addSubview(scroll)

        NSLayoutConstraint.activate([
            contactSearchField.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            contactSearchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            contactSearchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: contactSearchField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    // Tab 3: Keypad (3x4 grid, number display, delete, green call button)
    private func buildKeypadView() -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 390))

        keypadDisplay.placeholderString = "Enter number"
        keypadDisplay.font = .monospacedSystemFont(ofSize: 22, weight: .semibold)
        keypadDisplay.alignment = .center
        keypadDisplay.isBordered = true
        keypadDisplay.translatesAutoresizingMaskIntoConstraints = false

        let deleteBtn = NSButton(title: "", target: self, action: #selector(keypadDelete))
        deleteBtn.image = NSImage(systemSymbolName: "delete.backward", accessibilityDescription: "Delete")
        deleteBtn.imagePosition = .imageOnly
        deleteBtn.bezelStyle = .rounded
        deleteBtn.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSStackView(views: [keypadDisplay, deleteBtn])
        topRow.orientation = .horizontal
        topRow.spacing = 8
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let rows: [[String]] = [
            ["1", "2", "3"],
            ["4", "5", "6"],
            ["7", "8", "9"],
            ["*", "0", "#"],
        ]

        let grid = NSStackView()
        grid.orientation = .vertical
        grid.spacing = 8
        grid.distribution = .fillEqually
        grid.translatesAutoresizingMaskIntoConstraints = false

        for row in rows {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.spacing = 8
            rowStack.distribution = .fillEqually
            for digit in row {
                let btn = NSButton(title: digit, target: self, action: #selector(keypadDigitTapped(_:)))
                btn.bezelStyle = .rounded
                btn.font = .systemFont(ofSize: 18, weight: .semibold)
                btn.heightAnchor.constraint(equalToConstant: 44).isActive = true
                rowStack.addArrangedSubview(btn)
            }
            grid.addArrangedSubview(rowStack)
        }

        let callBtn = NSButton(title: "Call", target: self, action: #selector(keypadCallTapped))
        callBtn.image = NSImage(systemSymbolName: "phone.fill", accessibilityDescription: "Call")
        callBtn.imagePosition = .imageLeading
        callBtn.bezelStyle = .rounded
        callBtn.contentTintColor = .white
        callBtn.wantsLayer = true
        callBtn.layer?.backgroundColor = NSColor(srgbRed: 0.145, green: 0.565, blue: 0.255, alpha: 1).cgColor
        callBtn.layer?.cornerRadius = 10
        callBtn.font = .systemFont(ofSize: 15, weight: .bold)
        callBtn.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(topRow)
        container.addSubview(grid)
        container.addSubview(callBtn)

        NSLayoutConstraint.activate([
            topRow.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            topRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            topRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            deleteBtn.widthAnchor.constraint(equalToConstant: 44),

            grid.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 16),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),

            callBtn.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 18),
            callBtn.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            callBtn.widthAnchor.constraint(equalToConstant: 160),
            callBtn.heightAnchor.constraint(equalToConstant: 42),
        ])
        return container
    }

    @objc nonisolated private func keypadDigitTapped(_ sender: NSButton) {
        MainActor.assumeIsolated {
            keypadDisplay.stringValue += sender.title
        }
    }

    @objc nonisolated private func keypadDelete() {
        MainActor.assumeIsolated {
            let current = keypadDisplay.stringValue
            if !current.isEmpty {
                keypadDisplay.stringValue = String(current.dropLast())
            }
        }
    }

    @objc nonisolated private func keypadCallTapped() {
        MainActor.assumeIsolated {
            let number = keypadDisplay.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !number.isEmpty else { return }
            CallHandler.dialOut(number: number)
        }
    }

    @objc nonisolated private func recentRowClicked() {
        MainActor.assumeIsolated {
            let row = recentsTable.clickedRow
            guard row >= 0, row < ContactsStore.shared.callLogs.count else { return }
            let entry = ContactsStore.shared.callLogs[row]
            CallHandler.dialOut(number: entry.number)
        }
    }

    @objc nonisolated private func contactRowClicked() {
        MainActor.assumeIsolated {
            let row = contactsTable.clickedRow
            guard row >= 0, row < filteredContacts.count else { return }
            let entry = filteredContacts[row]
            CallHandler.dialOut(number: entry.number)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        applyContactFilter()
        contactsTable.reloadData()
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === recentsTable {
            return ContactsStore.shared.callLogs.count
        }
        return filteredContacts.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === recentsTable {
            return makeRecentCell(ContactsStore.shared.callLogs[row])
        }
        return makeContactCell(filteredContacts[row])
    }

    private func makeRecentCell(_ entry: CallLogEntry) -> NSView {
        let cell = NSView(frame: NSRect(x: 0, y: 0, width: 310, height: 46))

        let iconName: String
        let iconColor: NSColor
        switch entry.callType {
        case "outgoing":
            iconName = "arrow.up.right.circle.fill"
            iconColor = .systemGreen
        case "missed":
            iconName = "phone.down.circle.fill"
            iconColor = .systemRed
        default:
            iconName = "arrow.down.left.circle.fill"
            iconColor = .systemBlue
        }

        let iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: iconName, accessibilityDescription: entry.callType)
        iconView.contentTintColor = iconColor
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let resolvedName = entry.name.isEmpty
            ? (ContactsStore.shared.contactName(for: entry.number) ?? entry.number)
            : entry.name
        let titleLabel = NSTextField(labelWithString: resolvedName)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitle = "\(formatDuration(entry.duration)) · \(relativeTime(entry.timestamp))"
        let subLabel = NSTextField(labelWithString: subtitle)
        subLabel.font = .systemFont(ofSize: 11)
        subLabel.textColor = .secondaryLabelColor
        subLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(iconView)
        cell.addSubview(titleLabel)
        cell.addSubview(subLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            titleLabel.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),

            subLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            subLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
        ])
        return cell
    }

    private func makeContactCell(_ entry: ContactEntry) -> NSView {
        let cell = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 46))

        let avatar = NSView()
        avatar.wantsLayer = true
        avatar.layer?.cornerRadius = 16
        avatar.layer?.masksToBounds = true
        avatar.layer?.backgroundColor = NSColor.systemGray.withAlphaComponent(0.35).cgColor
        avatar.translatesAutoresizingMaskIntoConstraints = false

        if let photo = entry.photo {
            let imgView = NSImageView(image: photo)
            imgView.imageScaling = .scaleProportionallyUpOrDown
            imgView.translatesAutoresizingMaskIntoConstraints = false
            avatar.addSubview(imgView)
            NSLayoutConstraint.activate([
                imgView.topAnchor.constraint(equalTo: avatar.topAnchor),
                imgView.bottomAnchor.constraint(equalTo: avatar.bottomAnchor),
                imgView.leadingAnchor.constraint(equalTo: avatar.leadingAnchor),
                imgView.trailingAnchor.constraint(equalTo: avatar.trailingAnchor),
            ])
        } else {
            let initials = entry.name
                .split(separator: " ")
                .prefix(2)
                .compactMap { $0.first }
                .map(String.init)
                .joined()
                .uppercased()
            let initialsLabel = NSTextField(labelWithString: initials.isEmpty ? "#" : initials)
            initialsLabel.font = .systemFont(ofSize: 12, weight: .bold)
            initialsLabel.textColor = .white
            initialsLabel.alignment = .center
            initialsLabel.translatesAutoresizingMaskIntoConstraints = false
            avatar.addSubview(initialsLabel)
            NSLayoutConstraint.activate([
                initialsLabel.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
                initialsLabel.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            ])
        }

        let nameLabel = NSTextField(labelWithString: entry.name)
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        let numLabel = NSTextField(labelWithString: entry.number)
        numLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        numLabel.textColor = .secondaryLabelColor
        numLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(avatar)
        cell.addSubview(nameLabel)
        cell.addSubview(numLabel)

        NSLayoutConstraint.activate([
            avatar.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            avatar.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: 32),
            avatar.heightAnchor.constraint(equalToConstant: 32),

            nameLabel.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 10),
            nameLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            nameLabel.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),

            numLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            numLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            numLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
        ])
        return cell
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

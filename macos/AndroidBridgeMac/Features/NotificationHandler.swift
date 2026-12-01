import AppKit
import Foundation
import UserNotifications

/// In-memory notification record kept on Mac (up to 200 most recent).
struct NotificationEntry: Identifiable {
    let id: String
    let app: String
    let appIcon: NSImage?
    let title: String
    let body: String
    let actions: [String]
    let timestamp: Date
    let packageName: String
    var dismissedOnPhone: Bool = false
}

/// Shared notification router and delegate for calls, mirrored notifications, SMS,
/// file transfer completions, and Handoff.
@MainActor
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {

    static let shared = NotificationRouter()

    static let incomingCallCategoryID = "ANDROIDBRIDGE_INCOMING_CALL"
    static let notificationCategoryID = "ANDROIDBRIDGE_NOTIFICATION"
    static let smsCategoryID = "ANDROIDBRIDGE_SMS"
    static let smsOtpCategoryID = "ANDROIDBRIDGE_SMS_OTP"
    static let fileSavedCategoryID = "ANDROIDBRIDGE_FILE_SAVED"
    static let handoffCategoryID = "ANDROIDBRIDGE_HANDOFF"

    static let acceptActionID = "ACCEPT"
    static let declineActionID = "DECLINE"
    static let replyActionID = "REPLY"
    static let markReadActionID = "MARK_READ"
    static let openActionID = "OPEN"
    static let copyOtpActionID = "COPY_OTP"
    static let showInFinderActionID = "SHOW_IN_FINDER"
    static let openHandoffActionID = "OPEN_HANDOFF"

    private var activated = false

    private override init() {
        super.init()
    }

    static func activate() {
        shared.activateOnce()
    }

    private func activateOnce() {
        guard !activated else { return }
        activated = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(Self.allCategories())

        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                NSLog("AndroidBridge: notification authorization failed: \(error.localizedDescription)")
            } else if !granted {
                NSLog("AndroidBridge: notification permission denied by the user")
            }
        }
    }

    private static func allCategories() -> Set<UNNotificationCategory> {
        let accept = UNNotificationAction(identifier: acceptActionID, title: "Accept", options: [])
        let decline = UNNotificationAction(identifier: declineActionID, title: "Decline", options: [.destructive])
        let incomingCall = UNNotificationCategory(
            identifier: incomingCallCategoryID,
            actions: [accept, decline],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let reply = UNTextInputNotificationAction(identifier: replyActionID, title: "Reply", options: [])
        let markRead = UNNotificationAction(identifier: markReadActionID, title: "Mark as read", options: [.destructive])
        let open = UNNotificationAction(identifier: openActionID, title: "Open", options: [])
        let mirrored = UNNotificationCategory(
            identifier: notificationCategoryID,
            actions: [reply, markRead, open],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let copyOtp = UNNotificationAction(identifier: copyOtpActionID, title: "Copy OTP", options: [])
        let smsPlain = UNNotificationCategory(identifier: smsCategoryID, actions: [], intentIdentifiers: [], options: [.customDismissAction])
        let smsOtp = UNNotificationCategory(identifier: smsOtpCategoryID, actions: [copyOtp], intentIdentifiers: [], options: [.customDismissAction])

        let showInFinder = UNNotificationAction(identifier: showInFinderActionID, title: "Show in Finder", options: [.foreground])
        let fileSaved = UNNotificationCategory(identifier: fileSavedCategoryID, actions: [showInFinder], intentIdentifiers: [], options: [])

        let openHandoff = UNNotificationAction(identifier: openHandoffActionID, title: "Open", options: [.foreground])
        let handoff = UNNotificationCategory(identifier: handoffCategoryID, actions: [openHandoff], intentIdentifiers: [], options: [])

        return [incomingCall, mirrored, smsPlain, smsOtp, fileSaved, handoff]
    }

    // MARK: - UNUserNotificationCenterDelegate

    private struct NotificationActionPayload: Sendable {
        let actionIdentifier: String
        let bridgeID: String
        let bridgeOTP: String?
        let filePath: String?
        let handoffURL: String?
        let replyText: String
    }

    private final class SendableCompletion: @unchecked Sendable {
        let call: () -> Void
        init(_ call: @escaping () -> Void) { self.call = call }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let payload = NotificationActionPayload(
            actionIdentifier: response.actionIdentifier,
            bridgeID: userInfo["bridge_id"] as? String ?? "",
            bridgeOTP: userInfo["bridge_otp"] as? String,
            filePath: userInfo["bridge_file_path"] as? String,
            handoffURL: userInfo["bridge_handoff_url"] as? String,
            replyText: (response as? UNTextInputNotificationResponse)?.userText ?? ""
        )
        let finish = SendableCompletion(completionHandler)
        Task { @MainActor in
            self.handle(payload)
            finish.call()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    @MainActor
    private func handle(_ payload: NotificationActionPayload) {
        let bridgeID = payload.bridgeID

        switch payload.actionIdentifier {

        case Self.acceptActionID:
            CallHandler.perform(action: "accept")

        case Self.declineActionID:
            CallHandler.perform(action: "decline")

        case Self.showInFinderActionID:
            if let path = payload.filePath, !path.isEmpty {
                NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
            }

        case Self.openHandoffActionID:
            if let urlStr = payload.handoffURL, let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            }

        case Self.replyActionID:
            ConnectionManager.shared.send(
                type: .notifAction,
                fields: ["id": bridgeID, "action": "Reply", "text": payload.replyText]
            )
            ConnectionManager.shared.send(type: .notifRemoved, fields: ["id": bridgeID])

        case Self.markReadActionID:
            ConnectionManager.shared.send(
                type: .notifAction,
                fields: ["id": bridgeID, "action": "Mark as read", "text": ""]
            )
            ConnectionManager.shared.send(type: .notifRemoved, fields: ["id": bridgeID])

        case Self.copyOtpActionID:
            if let otp = payload.bridgeOTP {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(otp, forType: .string)
            }

        case Self.openActionID, UNNotificationDefaultActionIdentifier,
             UNNotificationDismissActionIdentifier:
            if let urlStr = payload.handoffURL, let url = URL(string: urlStr),
               payload.actionIdentifier == UNNotificationDefaultActionIdentifier {
                NSWorkspace.shared.open(url)
                return
            }
            if let path = payload.filePath, !path.isEmpty,
               payload.actionIdentifier == UNNotificationDefaultActionIdentifier {
                NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
                return
            }
            if !bridgeID.isEmpty {
                ConnectionManager.shared.send(type: .notifRemoved, fields: ["id": bridgeID])
            }

        default:
            break
        }
    }
}

/// Phone notifications store (up to 200 entries) + macOS banner display.
@MainActor
final class NotificationHandler: ObservableObject {

    static let shared = NotificationHandler()
    static let maxEntries = 200

    @Published private(set) var entries: [NotificationEntry] = []

    private init() {}

    func activate() {
        NotificationRouter.activate()
    }

    @MainActor
    func handle(_ json: [String: Any]) {
        let rawId = Packet.string(json, "id")
        let id = rawId.isEmpty ? UUID().uuidString : rawId
        let app = Packet.string(json, "app")
        let title = Packet.string(json, "title")
        let body = Packet.string(json, "body")
        let iconBase64 = Packet.string(json, "appIcon")
        let packageName = Packet.string(json, "packageName")
        let tsMs = Packet.int64(json, "timestamp")
        let timestamp = tsMs > 0 ? Date(timeIntervalSince1970: Double(tsMs) / 1000.0) : Date()
        let actions = (json["actions"] as? [String]) ?? []

        NSLog("AndroidBridge: showing notification from \(app): \(title)")
        if !app.isEmpty {
            ConnectionManager.shared.recordActivity("Notification · \(app)")
        }

        let iconImage: NSImage?
        if !iconBase64.isEmpty, let data = Data(base64Encoded: iconBase64) {
            iconImage = NSImage(data: data)
        } else {
            iconImage = nil
        }

        let entry = NotificationEntry(
            id: id,
            app: app,
            appIcon: iconImage,
            title: title,
            body: body,
            actions: actions,
            timestamp: timestamp,
            packageName: packageName,
            dismissedOnPhone: false
        )

        entries.removeAll { $0.id == id }
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        NotificationsPanel.shared.reloadIfVisible()

        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? app : title
        content.body = body
        content.subtitle = app
        content.sound = .default
        content.categoryIdentifier = NotificationRouter.notificationCategoryID
        content.userInfo = ["bridge_id": id]

        if let attachment = iconAttachment(base64: iconBase64) {
            content.attachments = [attachment]
        }

        let request = UNNotificationRequest(
            identifier: "phone-\(id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("AndroidBridge: notification failed: \(error.localizedDescription)")
            }
        }
    }

    /// Marks the notification as dismissed on phone without removing it from Mac's panel.
    @MainActor
    func remove(id: String) {
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].dismissedOnPhone = true
            NotificationsPanel.shared.reloadIfVisible()
        }
    }

    /// Dismisses a notification card from Mac and sends dismiss to Android.
    @MainActor
    func dismissFromMac(id: String) {
        entries.removeAll { $0.id == id }
        ConnectionManager.shared.send(
            type: .notifAction,
            fields: ["id": id, "action": "dismiss"]
        )
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: ["phone-\(id)"])
        NotificationsPanel.shared.reloadIfVisible()
    }

    /// Clears all cards from the Mac panel only.
    @MainActor
    func clearAllLocal() {
        entries.removeAll()
        NotificationsPanel.shared.reloadIfVisible()
    }

    private func iconAttachment(base64: String) -> UNNotificationAttachment? {
        guard !base64.isEmpty, let data = Data(base64Encoded: base64) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("icon-\(UUID().uuidString).png")
        do {
            try data.write(to: url)
            return try UNNotificationAttachment(identifier: "appicon", url: url)
        } catch {
            return nil
        }
    }
}

// MARK: - Notifications NSPanel with Two-Finger Trackpad Swipe to Dismiss

@MainActor
final class NotificationsPanel: NSObject {

    static let shared = NotificationsPanel()

    private var panel: NSPanel?
    private let stackView = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "No notifications yet")

    private override init() {
        super.init()
    }

    func show() {
        if panel == nil {
            buildPanel()
        }
        reloadCards()
        panel?.orderFrontRegardless()
    }

    func reloadIfVisible() {
        guard panel?.isVisible == true else { return }
        reloadCards()
    }

    private func buildPanel() {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 500),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.title = "Notifications"
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.center()

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 500))

        let titleLbl = NSTextField(labelWithString: "Notifications")
        titleLbl.font = .systemFont(ofSize: 15, weight: .bold)
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        let clearBtn = NSButton(title: "Clear All", target: self, action: #selector(clearAllTapped))
        clearBtn.bezelStyle = .rounded
        clearBtn.controlSize = .small
        clearBtn.translatesAutoresizingMaskIntoConstraints = false

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titleLbl)
        header.addSubview(clearBtn)

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 10
        stackView.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(stackView)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = docView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(header)
        root.addSubview(scroll)
        root.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 42),

            titleLbl.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            titleLbl.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            clearBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            clearBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            docView.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            stackView.topAnchor.constraint(equalTo: docView.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: docView.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])

        p.contentView = root
        panel = p
    }

    @objc private func clearAllTapped() {
        NotificationHandler.shared.clearAllLocal()
    }

    private func reloadCards() {
        stackView.arrangedSubviews.forEach { view in
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let entries = NotificationHandler.shared.entries
        emptyLabel.isHidden = !entries.isEmpty

        for entry in entries {
            let card = NotificationCardView(entry: entry) { id in
                NotificationHandler.shared.dismissFromMac(id: id)
            } onAction: { id, actionTitle in
                ConnectionManager.shared.send(
                    type: .notifAction,
                    fields: ["id": id, "action": actionTitle, "text": ""]
                )
            }
            stackView.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: stackView.widthAnchor, constant: -24).isActive = true
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class NotificationCardView: NSView {
    private let entry: NotificationEntry
    private let onDismiss: (String) -> Void
    private let onAction: (String, String) -> Void
    private var dismissed = false
    private var accumulatedDeltaX: CGFloat = 0

    init(
        entry: NotificationEntry,
        onDismiss: @escaping (String) -> Void,
        onAction: @escaping (String, String) -> Void
    ) {
        self.entry = entry
        self.onDismiss = onDismiss
        self.onAction = onAction
        super.init(frame: .zero)
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupUI() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.image = entry.appIcon ?? NSImage(systemSymbolName: "bell.fill", accessibilityDescription: "Notification")
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 6
        iconView.layer?.masksToBounds = true
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let formatter = DateFormatter()
        formatter.timeStyle = .short
        let appLineText = entry.dismissedOnPhone
            ? "\(entry.app) · \(formatter.string(from: entry.timestamp)) · cleared on phone"
            : "\(entry.app) · \(formatter.string(from: entry.timestamp))"

        let appLabel = NSTextField(labelWithString: appLineText)
        appLabel.font = .systemFont(ofSize: 11, weight: .medium)
        appLabel.textColor = .secondaryLabelColor
        appLabel.lineBreakMode = .byTruncatingTail

        let titleLabel = NSTextField(labelWithString: entry.title.isEmpty ? entry.app : entry.title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .bold)
        titleLabel.lineBreakMode = .byTruncatingTail

        let bodyLabel = NSTextField(wrappingLabelWithString: entry.body)
        bodyLabel.font = .systemFont(ofSize: 12)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.maximumNumberOfLines = 2
        bodyLabel.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: [appLabel, titleLabel, bodyLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        if !entry.actions.isEmpty {
            let btnRow = NSStackView()
            btnRow.orientation = .horizontal
            btnRow.spacing = 6
            for act in entry.actions.prefix(3) {
                let btn = NSButton(title: act, target: self, action: #selector(actionButtonTapped(_:)))
                btn.bezelStyle = .rounded
                btn.controlSize = .mini
                btnRow.addArrangedSubview(btn)
            }
            textStack.addArrangedSubview(btnRow)
        }

        addSubview(iconView)
        addSubview(textStack)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            iconView.widthAnchor.constraint(equalToConstant: 32),
            iconView.heightAnchor.constraint(equalToConstant: 32),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    @objc private func actionButtonTapped(_ sender: NSButton) {
        onAction(entry.id, sender.title)
    }

    /// Two-finger trackpad swipe left (`deltaX > 30`): slide card out right and dismiss on Android.
    override func scrollWheel(with event: NSEvent) {
        guard !dismissed else { return }
        let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX * 10
        if dx > 0 {
            accumulatedDeltaX += dx
            if accumulatedDeltaX > 30 {
                dismissed = true
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.22
                    self.animator().frame.origin.x += self.bounds.width + 40
                    self.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.onDismiss(self.entry.id)
                    }
                })
                return
            }
        } else if event.phase == .ended || event.phase == .cancelled {
            accumulatedDeltaX = 0
        }
        super.scrollWheel(with: event)
    }
}

import AppKit
import Foundation
import SwiftUI
import UserNotifications

/// In-memory notification record kept on Mac (up to 200 most recent).
struct NotificationEntry: Identifiable, Equatable {
    let id: String
    let app: String
    let appIcon: NSImage?
    let title: String
    let body: String
    let actions: [String]
    let hasReply: Bool
    let timestamp: Date
    let timestampMs: Int64
    let packageName: String
    let otp: String?
    var dismissedOnPhone: Bool = false

    static func == (lhs: NotificationEntry, rhs: NotificationEntry) -> Bool {
        lhs.id == rhs.id &&
            lhs.timestampMs == rhs.timestampMs &&
            lhs.title == rhs.title &&
            lhs.body == rhs.body &&
            lhs.dismissedOnPhone == rhs.dismissedOnPhone
    }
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
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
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
            Self.shared.routeAction(payload)
            finish.call()
        }
    }

    private func routeAction(_ payload: NotificationActionPayload) {
        let bridgeID = payload.bridgeID
        switch payload.actionIdentifier {
        case Self.acceptActionID:
            CallHandler.perform(action: "accept")

        case Self.declineActionID:
            CallHandler.perform(action: "decline")

        case Self.copyOtpActionID:
            if let otp = payload.bridgeOTP, !otp.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(otp, forType: .string)
            }

        case Self.replyActionID:
            if !bridgeID.isEmpty, !payload.replyText.isEmpty {
                NotificationHandler.shared.sendAction(id: bridgeID, action: "reply", replyText: payload.replyText)
            }

        case Self.markReadActionID:
            if !bridgeID.isEmpty {
                NotificationHandler.shared.sendAction(id: bridgeID, action: "mark_read")
            }

        case Self.openActionID:
            if !bridgeID.isEmpty {
                NotificationHandler.shared.sendAction(id: bridgeID, action: "open")
            }

        case Self.showInFinderActionID:
            if let path = payload.filePath, !path.isEmpty {
                NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
            }

        case Self.openHandoffActionID:
            if let urlStr = payload.handoffURL, let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            }

        case UNNotificationDismissActionIdentifier:
            if !bridgeID.isEmpty {
                NotificationHandler.shared.dismissFromMac(id: bridgeID)
            }

        case UNNotificationDefaultActionIdentifier:
            if let urlStr = payload.handoffURL, let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
                return
            }
            if let path = payload.filePath, !path.isEmpty {
                NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
                return
            }
            if !bridgeID.isEmpty {
                NotificationsPanel.shared.show()
                NotificationHandler.shared.sendAction(id: bridgeID, action: "open")
            }

        default:
            break
        }
    }
}

/// Phone notifications store (up to 200 entries), dual-transport sync (TLS WebSocket + ADB socket),
/// deduplication, and macOS banner display.
@MainActor
final class NotificationHandler: ObservableObject {

    static let shared = NotificationHandler()
    static let maxEntries = 200

    @Published private(set) var entries: [NotificationEntry] = []
    @Published private(set) var phoneAccessGranted: Bool = true
    @Published private(set) var phoneMirroringEnabled: Bool = true
    @Published private(set) var lastHydratedAt: Date?

    /// Tracks `(id -> lastSeenTimestampMs)` so receiving the same frame over both Wi-Fi WebSocket
    /// and USB/ADB socket never duplicates banners or list items.
    private var seenKeys: [String: Int64] = [:]

    private init() {}

    func activate() {
        NotificationRouter.activate()
        NotificationCenter.default.addObserver(
            forName: TransferEngine.connectionStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { note in
            let connected = (note.userInfo?["connected"] as? Bool) ?? false
            guard connected else { return }
            Task { @MainActor in
                TransferEngine.shared.requestNotificationSync()
            }
        }
    }

    func handleStatus(_ json: [String: Any]) {
        if let granted = json["access_granted"] as? Bool {
            phoneAccessGranted = granted
        }
        if let enabled = json["enabled"] as? Bool {
            phoneMirroringEnabled = enabled
        }
    }

    func requestSyncNow() {
        _ = ConnectionManager.shared.send(type: .syncNotifications)
        TransferEngine.shared.requestNotificationSync()
        lastHydratedAt = Date()
    }

    func openPhoneNotificationSettings() {
        _ = ConnectionManager.shared.send(type: .openNotifSettings)
        TransferEngine.shared.openPhoneNotificationSettings()
    }

    func handle(_ json: [String: Any]) {
        guard FeatureToggle.notifications else { return }

        let rawId = Packet.string(json, "id")
        let id = rawId.isEmpty ? UUID().uuidString : rawId
        let app = Packet.string(json, "app")
        let title = Packet.string(json, "title")
        let body = Packet.string(json, "body")
        let iconBase64 = Packet.string(json, "appIcon")
        let packageName = Packet.string(json, "packageName")
        let rawTs = Packet.int64(json, "timestamp")
        let tsMs = rawTs > 0 ? rawTs : Int64(Date().timeIntervalSince1970 * 1000.0)
        let timestamp = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
        let actions = (json["actions"] as? [String]) ?? []
        let hasReply = (json["has_reply"] as? Bool) ?? actions.contains { $0.localizedCaseInsensitiveContains("reply") }
        let initialSync = (json["initial_sync"] as? Bool) ?? false
        let settings = BridgeSettingsStore.shared

        // Suppress silenced apps completely on Mac (no banner push and no Notification Center clutter).
        if settings.isAppMuted(packageName: packageName, appName: app) {
            UNUserNotificationCenter.current()
                .removeDeliveredNotifications(withIdentifiers: ["phone-\(id.hashValue)", "phone-\(id)"])
            return
        }

        if let prevTs = seenKeys[id], prevTs == tsMs,
           let existing = entries.first(where: { $0.id == id }),
           existing.title == title, existing.body == body, !existing.dismissedOnPhone {
            return
        }
        seenKeys[id] = tsMs
        phoneAccessGranted = true

        if !initialSync, !app.isEmpty {
            ConnectionManager.shared.recordActivity("Notification · \(app)")
        }

        let iconImage: NSImage?
        if !iconBase64.isEmpty, let data = Data(base64Encoded: iconBase64) {
            iconImage = NSImage(data: data)
        } else {
            iconImage = entries.first(where: { $0.packageName == packageName })?.appIcon
        }

        let otp = Self.extractOTP(from: "\(title) \(body)")
        let entry = NotificationEntry(
            id: id,
            app: app.isEmpty ? "Phone" : app,
            appIcon: iconImage,
            title: title,
            body: body,
            actions: actions,
            hasReply: hasReply,
            timestamp: timestamp,
            timestampMs: tsMs,
            packageName: packageName,
            otp: otp,
            dismissedOnPhone: false
        )

        entries.removeAll { $0.id == id }
        entries.append(entry)
        entries.sort { $0.timestampMs > $1.timestampMs }
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        lastHydratedAt = Date()
        NotificationsPanel.shared.reloadIfVisible()

        // Hydrated pre-existing notifications populate the window silently without banner storm.
        guard !initialSync else { return }
        guard settings.notificationsEnabled else { return }

        let content = UNMutableNotificationContent()
        if settings.notifShowPreview {
            content.title = title.isEmpty ? entry.app : title
            content.body = body
            content.subtitle = entry.app
        } else {
            content.title = entry.app
            content.body = "New notification from \(entry.app)"
        }
        if settings.notifBannerSound {
            content.sound = .default
        }
        if settings.notifShowQuickActions {
            content.categoryIdentifier = NotificationRouter.notificationCategoryID
        }
        var info: [String: Any] = ["bridge_id": id]
        if settings.notifShowPreview, let otp { info["bridge_otp"] = otp }
        content.userInfo = info

        if settings.notifShowPreview, let attachment = iconAttachment(base64: iconBase64) {
            content.attachments = [attachment]
        }

        let request = UNNotificationRequest(
            identifier: "phone-\(id.hashValue)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("AndroidBridge: notification banner failed: \(error.localizedDescription)")
            }
        }
    }

    /// Marks the notification as dismissed on phone without deleting history if panel is open,
    /// or removes delivered macOS banner.
    func remove(id: String) {
        guard !id.isEmpty else { return }
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: ["phone-\(id.hashValue)", "phone-\(id)"])
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries.remove(at: idx)
            seenKeys.removeValue(forKey: id)
            NotificationsPanel.shared.reloadIfVisible()
        }
    }

    func sendAction(id: String, action: String, replyText: String = "") {
        var fields: [String: Any] = ["id": id, "action": action]
        if !replyText.isEmpty {
            fields["reply_text"] = replyText
        }
        _ = ConnectionManager.shared.send(type: .notifAction, fields: fields)
        TransferEngine.shared.sendNotificationAction(id: id, action: action, replyText: replyText)
    }

    /// Dismisses a notification card from Mac and sends dismiss to Android over both transports.
    func dismissFromMac(id: String) {
        entries.removeAll { $0.id == id }
        seenKeys.removeValue(forKey: id)
        sendAction(id: id, action: "dismiss")
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: ["phone-\(id.hashValue)", "phone-\(id)"])
        NotificationsPanel.shared.reloadIfVisible()
    }

    /// Silences an app on Mac immediately so it stops pushing banners or cluttering Notification Center.
    func muteApp(for entry: NotificationEntry) {
        let settings = BridgeSettingsStore.shared
        settings.muteNotificationApp(packageName: entry.packageName, appName: entry.app)
        let removed = entries.filter { settings.isAppMuted(packageName: $0.packageName, appName: $0.app) }
        let bannerIDs = removed.flatMap { ["phone-\($0.id.hashValue)", "phone-\($0.id)"] }
        if !bannerIDs.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: bannerIDs)
        }
        for item in removed {
            seenKeys.removeValue(forKey: item.id)
        }
        entries.removeAll { settings.isAppMuted(packageName: $0.packageName, appName: $0.app) }
        NotificationsPanel.shared.reloadIfVisible()
    }

    func clearAllLocal(alsoDismissOnPhone: Bool = false) {
        entries.removeAll()
        seenKeys.removeAll()
        if alsoDismissOnPhone {
            sendAction(id: "*", action: "dismiss_all")
        }
        NotificationsPanel.shared.reloadIfVisible()
    }

    private static func extractOTP(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\b(\\d{4,8})\\b") else { return nil }
        let lower = text.lowercased()
        let looksLikeCode = lower.contains("code") || lower.contains("otp") || lower.contains("verification") || lower.contains("passcode") || lower.contains("pin")
        guard looksLikeCode else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let codeRange = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[codeRange])
    }

    private func iconAttachment(base64: String) -> UNNotificationAttachment? {
        guard !base64.isEmpty, let data = Data(base64Encoded: base64) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("icon-\(UUID().uuidString).png")
        do {
            try data.write(to: url)
            let attachment = try UNNotificationAttachment(identifier: "appicon", url: url)
            // UNNotificationAttachment copies the data at init time — remove the temp file.
            try? FileManager.default.removeItem(at: url)
            return attachment
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }
}

// MARK: - Standard Resizable / Minimizable / Fullscreen Liquid Glass Notifications Window

@MainActor
final class NotificationsPanel: NSObject {

    static let shared = NotificationsPanel()

    private var window: NSWindow?

    private override init() {
        super.init()
    }

    func show() {
        if window == nil {
            buildWindow()
        }
        NotificationHandler.shared.requestSyncNow()
        if let win = window {
            ABWindowRegistry.shared.add(win)
            ABAppearance.shared.apply(to: win)
            AppVisibilityCoordinator.shared.presentWindow(win)
        }
    }

    func toggle() {
        if let win = window, win.isVisible && !win.isMiniaturized {
            win.close()
        } else {
            show()
        }
    }

    func reloadIfVisible() {
        // SwiftUI observes `NotificationHandler.shared` reactive @Published properties automatically.
    }

    private func buildWindow() {
        let controller = LiquidGlassAppKit.makeGlassWindowController(rootView: NotificationsCenterView())
        let win = NSWindow(contentViewController: controller)
        win.title = "Notifications"
        AppVisibilityCoordinator.shared.configureStandardWindow(
            win,
            autosaveName: "ABNotificationsWindow",
            minSize: NSSize(width: 420, height: 480),
            initialSize: NSSize(width: 520, height: 640)
        )
        ABWindowRegistry.shared.add(win)
        window = win
    }
}

@MainActor
private final class NotificationsCenterUIState: ObservableObject {
    @Published var searchText: String = ""
    @Published var replyingID: String?
    @Published var replyDraft: String = ""
    @Published var copiedOTPForID: String?
    @Published var showMutedPopover: Bool = false
}

@MainActor
private struct NotificationsCenterView: View {
    @ObservedObject private var store = NotificationHandler.shared
    @ObservedObject private var connection = ConnectionManager.shared
    @ObservedObject private var settings = BridgeSettingsStore.shared
    @ObservedObject private var appearance = ABAppearance.shared
    @StateObject private var ui = NotificationsCenterUIState()

    private var filteredEntries: [NotificationEntry] {
        let q = ui.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.entries }
        return store.entries.filter {
            $0.app.localizedCaseInsensitiveContains(q) ||
                $0.title.localizedCaseInsensitiveContains(q) ||
                $0.body.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            headerBar
            if !store.phoneAccessGranted {
                permissionBanner
            }
            searchBar
            if filteredEntries.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredEntries) { entry in
                            notificationCard(entry)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 16)
                }
                .scrollContentBackground(.hidden)
                .background(Color.clear)
            }
        }
        .padding(.top, 26)
        .frame(minWidth: 420, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .abLiquidGlassWindow()
    }

    private var headerBar: some View {
        HStack(alignment: .firstTextBaseline, spacing: ABSpace.s) {
            Image(systemName: "bell.badge.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text("Notifications")
                .font(.title3.weight(.semibold))
            if !store.entries.isEmpty {
                Text("\(store.entries.count)")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: ABSpace.m)
            LiquidGlassContainer(spacing: ABSpace.xs) {
                HStack(spacing: ABSpace.xs) {
                    if !settings.mutedNotificationApps.isEmpty {
                        headerPill(
                            title: "Muted (\(settings.mutedNotificationApps.count))",
                            symbol: "bell.slash",
                            tint: .orange.opacity(0.28)
                        ) {
                            ui.showMutedPopover.toggle()
                        }
                        .help("View or unmute silenced apps")
                        .popover(isPresented: $ui.showMutedPopover, arrowEdge: .bottom) {
                            mutedAppsPopover
                        }
                    }

                    headerPill(title: "Sync", symbol: "arrow.triangle.2.circlepath") {
                        store.requestSyncNow()
                    }
                    .help("Sync active notifications from phone")

                    if !store.entries.isEmpty {
                        headerPill(title: "Clear", symbol: "trash") {
                            store.clearAllLocal(alsoDismissOnPhone: true)
                        }
                        .help("Clear all notifications")
                    }
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 14)
    }

    private func headerPill(
        title: String,
        symbol: String,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .lineLimit(1)
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier), in: Capsule())
        .overlay(
            Group {
                if let tint {
                    Capsule().fill(tint)
                }
            }
        )
        .rimHighlight(ABRadius.pill)
        .abLiquidGlass(cornerRadius: ABRadius.pill, isCapsule: true, tint: tint, interactive: true)
        .fixedSize()
        .layoutPriority(1)
        .focusEffectDisabled()
    }

    private var permissionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Notification Access Needed on Phone")
                    .font(.system(size: 12, weight: .semibold))
                Text("Enable AndroidBridge in Android Notification Access to mirror active & incoming alerts.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open Phone Settings") {
                store.openPhoneNotificationSettings()
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75)
        )
        .padding(.horizontal, 14)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            TextField("Filter by app, sender, or message…", text: $ui.searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !ui.searchText.isEmpty {
                Button {
                    ui.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        )
        .padding(.horizontal, 14)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "bell.slash")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(ui.searchText.isEmpty ? "All caught up" : "No matching notifications")
                .font(.system(size: 14, weight: .semibold))
            Text(
                TransferEngine.shared.hasActiveDevice || isWifiConnected
                    ? "Active phone notifications sync here automatically."
                    : "Waiting for paired phone over Wi-Fi or USB…"
            )
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            Button("Sync Active Notifications") {
                store.requestSyncNow()
            }
            .controlSize(.small)
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func notificationCard(_ entry: NotificationEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
                        .fill(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier))
                        .frame(width: 28, height: 28)
                        .overlay(
                            RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                        )
                    if let icon = entry.appIcon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Image(systemName: "app.badge.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(entry.app)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text(Self.relativeTime(entry.timestamp))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                        Button {
                            store.muteApp(for: entry)
                        } label: {
                            Image(systemName: "bell.slash")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .controlSize(.small)
                        .help("Silence notifications from \(entry.app) on Mac")
                        Button {
                            store.dismissFromMac(id: entry.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .controlSize(.small)
                        .help("Dismiss on Mac and Phone")
                    }

                    if !entry.title.isEmpty {
                        Text(entry.title)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if !entry.body.isEmpty {
                        Text(entry.body)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                    }
                }
            }

            LiquidGlassContainer(spacing: 6) {
                HStack(spacing: 6) {
                    if let otp = entry.otp {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(otp, forType: .string)
                            ui.copiedOTPForID = entry.id
                        } label: {
                            Label(ui.copiedOTPForID == entry.id ? "Copied \(otp)" : "Copy \(otp)", systemImage: "key.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .abLiquidGlass(cornerRadius: 8, isCapsule: true, tint: .green.opacity(0.45), interactive: true)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        store.sendAction(id: entry.id, action: "open")
                    } label: {
                        Text("Open")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .abLiquidGlass(cornerRadius: 8, isCapsule: true, interactive: true)
                    }
                    .buttonStyle(.plain)

                    if settings.notifShowQuickActions {
                        if entry.hasReply {
                            Button {
                                if ui.replyingID == entry.id {
                                    ui.replyingID = nil
                                } else {
                                    ui.replyingID = entry.id
                                    ui.replyDraft = ""
                                }
                            } label: {
                                Label("Reply", systemImage: "arrowshape.turn.up.left.fill")
                                    .font(.system(size: 11, weight: .medium))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .abLiquidGlass(cornerRadius: 8, isCapsule: true, interactive: true)
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(entry.actions.filter { !$0.localizedCaseInsensitiveContains("reply") }.prefix(2), id: \.self) { act in
                            Button {
                                store.sendAction(id: entry.id, action: act)
                            } label: {
                                Text(act)
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .abLiquidGlass(cornerRadius: 8, isCapsule: true, interactive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Spacer()
                }
            }

            if ui.replyingID == entry.id {
                HStack(spacing: 8) {
                    TextField("Reply on phone…", text: $ui.replyDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onSubmit {
                            submitReply(for: entry.id)
                        }
                    Button("Send") {
                        submitReply(for: entry.id)
                    }
                    .controlSize(.small)
                    .disabled(ui.replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .abSurfaceCard(cornerRadius: 14, isContent: true)
        .abHoverLift(scale: 1.006)
    }

    private var mutedAppsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Silenced Apps")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if settings.mutedNotificationApps.count > 1 {
                    Button("Unmute All") {
                        settings.unmuteAllNotificationApps()
                        store.requestSyncNow()
                        ui.showMutedPopover = false
                    }
                    .controlSize(.small)
                }
            }
            Divider()
            let muted = settings.sortedMutedNotificationApps
            if muted.isEmpty {
                Text("No apps silenced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(muted, id: \.key) { item in
                            HStack(spacing: 8) {
                                Image(systemName: "bell.slash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Text(item.name)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                Spacer()
                                Button("Unmute") {
                                    settings.unmuteNotificationApp(key: item.key)
                                    store.requestSyncNow()
                                    if settings.mutedNotificationApps.isEmpty {
                                        ui.showMutedPopover = false
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
        .frame(width: 260)
    }

    private func submitReply(for id: String) {
        let trimmed = ui.replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.sendAction(id: id, action: "reply", replyText: trimmed)
        ui.replyDraft = ""
        ui.replyingID = nil
    }

    private var isWifiConnected: Bool {
        if case .connected = connection.state { return true }
        return false
    }

    private static func relativeTime(_ date: Date) -> String {
        let delta = max(0, Int(Date().timeIntervalSince(date)))
        if delta < 60 { return "now" }
        if delta < 3600 { return "\(delta / 60)m" }
        if delta < 86_400 { return "\(delta / 3600)h" }
        return "\(delta / 86_400)d"
    }
}

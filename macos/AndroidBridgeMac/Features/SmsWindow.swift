import AppKit
import Foundation
import SwiftUI
import UserNotifications

/// Thread-keyed conversation model matching Android's `thread_id` (prevents group MMS splitting).
struct SmsConversation: Identifiable, Hashable {
    let id: String              // primary participant / address key for outgoing send
    var threadId: Int64         // canonical Android thread_id (negative synthetic key until synced)
    var displayName: String
    var snippet: String
    var lastTimestamp: Int64
    var messageCount: Int
    var shownCount: Int
    var unreadCount: Int
    var isRead: Bool
    var isTruncated: Bool
    var truncatedTotal: Int
    var messages: [SmsMessage]
}

struct SmsMessage: Identifiable, Hashable {
    let id: String
    let messageId: Int64
    let threadId: Int64
    let from: String
    let body: String
    let timestamp: Int64
    let outgoing: Bool
    var read: Bool
}

@MainActor
final class SmsStore: ObservableObject {
    static let shared = SmsStore()

    @Published var conversations: [SmsConversation] = []
    @Published var selectedThreadID: Int64?

    private static let otpRegex = try? NSRegularExpression(pattern: #"(?<!\d)\d{6}(?!\d)"#)

    private init() {
        NotificationCenter.default.addObserver(
            forName: .contactsUpdated,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshDisplayNames()
            }
        }
    }

    func refreshDisplayNames() {
        for idx in conversations.indices {
            let number = conversations[idx].id
            let resolved = ContactsStore.shared.contactName(for: number) ?? number
            if !number.isEmpty, conversations[idx].displayName != resolved {
                conversations[idx].displayName = resolved
            }
        }
    }

    func applyThreads(_ json: [String: Any]) {
        guard let rawThreads = json["threads"] as? [[String: Any]] else { return }
        for entry in rawThreads {
            let tid = (entry["thread_id"] as? NSNumber)?.int64Value ?? 0
            guard tid > 0 else { continue }
            let address = entry["address"] as? String ?? ""
            let contactName = entry["contact_name"] as? String ?? ""
            let snippet = entry["snippet"] as? String ?? ""
            let ts = (entry["timestamp"] as? NSNumber)?.int64Value ?? 0
            let msgCount = (entry["message_count"] as? NSNumber)?.intValue ?? 0
            let unreadCount = (entry["unread_count"] as? NSNumber)?.intValue ?? 0
            let isRead = (entry["read"] as? Bool) ?? (unreadCount == 0)
            let resolvedName = resolveName(address: address, explicit: contactName)

            if let idx = findThreadIndex(threadId: tid, address: address) {
                conversations[idx].threadId = tid
                if !address.isEmpty, conversations[idx].displayName == conversations[idx].id || conversations[idx].displayName.isEmpty {
                    conversations[idx].displayName = resolvedName
                } else if resolvedName != address && !resolvedName.isEmpty {
                    conversations[idx].displayName = resolvedName
                }
                if !snippet.isEmpty { conversations[idx].snippet = snippet }
                if ts > conversations[idx].lastTimestamp { conversations[idx].lastTimestamp = ts }
                conversations[idx].messageCount = max(conversations[idx].messageCount, msgCount)
                conversations[idx].unreadCount = unreadCount
                conversations[idx].isRead = isRead
            } else {
                let addrKey = address.isEmpty ? "thread-\(tid)" : address
                conversations.append(
                    SmsConversation(
                        id: addrKey,
                        threadId: tid,
                        displayName: resolvedName.isEmpty ? addrKey : resolvedName,
                        snippet: snippet,
                        lastTimestamp: ts,
                        messageCount: max(msgCount, 1),
                        shownCount: 0,
                        unreadCount: unreadCount,
                        isRead: isRead,
                        isTruncated: false,
                        truncatedTotal: max(msgCount, 1),
                        messages: []
                    )
                )
            }
        }
        sortConversations()
    }

    func applyReadState(_ json: [String: Any]) {
        let tid = Packet.int64(json, "thread_id")
        guard tid > 0, let idx = conversations.firstIndex(where: { $0.threadId == tid }) else { return }
        let isRead = (json["read"] as? Bool) ?? true
        let unreadCount = (json["unread_count"] as? NSNumber)?.intValue ?? (isRead ? 0 : 1)
        conversations[idx].isRead = isRead
        conversations[idx].unreadCount = unreadCount
        if isRead {
            for mIdx in conversations[idx].messages.indices {
                conversations[idx].messages[mIdx].read = true
            }
        }
    }

    func applyTruncated(_ json: [String: Any]) {
        let tid = Packet.int64(json, "thread_id")
        guard tid > 0, let idx = conversations.firstIndex(where: { $0.threadId == tid }) else { return }
        let shown = (json["shown"] as? NSNumber)?.intValue ?? conversations[idx].messages.count
        let total = (json["total"] as? NSNumber)?.intValue ?? shown
        conversations[idx].isTruncated = shown < total
        conversations[idx].shownCount = shown
        conversations[idx].truncatedTotal = total
        conversations[idx].messageCount = max(conversations[idx].messageCount, total)
    }

    func receive(
        from: String,
        body: String,
        timestamp: Int64,
        outgoing: Bool = false,
        notify: Bool = true,
        contactName: String = "",
        messageId: Int64 = 0,
        threadId: Int64 = 0,
        read: Bool = true
    ) {
        let resolvedName = resolveName(address: from, explicit: contactName)
        let effectiveTid = threadId > 0 ? threadId : syntheticThreadId(for: from)
        let msgKey = messageId > 0 ? "msg-\(messageId)" : "ts-\(timestamp)-\(outgoing ? 1 : 0)-\(body.hashValue)"
        let message = SmsMessage(
            id: msgKey,
            messageId: messageId,
            threadId: effectiveTid,
            from: from,
            body: body,
            timestamp: timestamp,
            outgoing: outgoing,
            read: read
        )

        if let index = findThreadIndex(threadId: effectiveTid, address: from) {
            if threadId > 0 { conversations[index].threadId = threadId }
            if !resolvedName.isEmpty && resolvedName != from {
                conversations[index].displayName = resolvedName
            }
            let duplicate = conversations[index].messages.contains {
                (messageId > 0 && $0.messageId == messageId) ||
                ($0.timestamp == timestamp && $0.body == body && $0.outgoing == outgoing)
            }
            if !duplicate {
                conversations[index].messages.append(message)
                conversations[index].messages.sort { $0.timestamp < $1.timestamp }
                conversations[index].shownCount = max(conversations[index].shownCount, conversations[index].messages.count)
            }
            if timestamp >= conversations[index].lastTimestamp {
                conversations[index].lastTimestamp = timestamp
                if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    conversations[index].snippet = body
                }
            }
            if !read && !outgoing {
                conversations[index].isRead = false
                conversations[index].unreadCount = max(conversations[index].unreadCount, 1)
            }
            if notify {
                moveToFront(index: index)
            }
        } else {
            conversations.insert(
                SmsConversation(
                    id: from,
                    threadId: effectiveTid,
                    displayName: resolvedName.isEmpty ? from : resolvedName,
                    snippet: body.isEmpty ? "[Attachment]" : body,
                    lastTimestamp: timestamp,
                    messageCount: 1,
                    shownCount: 1,
                    unreadCount: (!read && !outgoing) ? 1 : 0,
                    isRead: read || outgoing,
                    isTruncated: false,
                    truncatedTotal: 1,
                    messages: [message]
                ),
                at: 0
            )
            if selectedThreadID == nil || notify {
                selectedThreadID = effectiveTid
            }
        }
        if notify && !outgoing {
            Self.notify(from: resolvedName.isEmpty ? from : resolvedName, body: body)
        }
    }

    func requestThreadPage(threadId: Int64, offset: Int) {
        guard threadId > 0 else { return }
        ConnectionManager.shared.send(
            type: .syncSmsThread,
            fields: ["thread_id": threadId, "offset": offset, "limit": 50]
        )
    }

    func delegateMarkRead(threadIds: [Int64]) {
        let valid = threadIds.filter { $0 > 0 }
        guard !valid.isEmpty else { return }
        ConnectionManager.shared.send(
            type: .smsMarkRead,
            fields: ["thread_ids": valid]
        )
    }

    func resolveRecipient(_ input: String) -> (number: String, displayName: String)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let match = ContactsStore.shared.contacts.first(where: {
            $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame ||
            $0.name.localizedCaseInsensitiveContains(trimmed)
        }) {
            return (match.number, match.name)
        }

        let digits = trimmed.filter { $0.isNumber || $0 == "+" }
        guard digits.filter(\.isNumber).count >= 3 else { return nil }
        let resolvedName = ContactsStore.shared.contactName(for: digits) ?? digits
        return (digits, resolvedName)
    }

    func sortConversations(threadId: Int64 = 0) {
        if threadId > 0, let idx = conversations.firstIndex(where: { $0.threadId == threadId }) {
            conversations[idx].messages.sort { $0.timestamp < $1.timestamp }
            conversations[idx].shownCount = max(conversations[idx].shownCount, conversations[idx].messages.count)
            conversations[idx].isTruncated = conversations[idx].shownCount < conversations[idx].truncatedTotal
            return
        }
        for idx in conversations.indices {
            conversations[idx].messages.sort { $0.timestamp < $1.timestamp }
            conversations[idx].shownCount = max(conversations[idx].shownCount, conversations[idx].messages.count)
            conversations[idx].isTruncated = conversations[idx].shownCount < conversations[idx].truncatedTotal
            if let lastTs = conversations[idx].messages.last?.timestamp, lastTs > conversations[idx].lastTimestamp {
                conversations[idx].lastTimestamp = lastTs
            }
        }
        conversations.sort { $0.lastTimestamp > $1.lastTimestamp }
        if selectedThreadID == nil {
            selectedThreadID = conversations.first?.threadId
        }
    }

    func startOrSelectConversation(number: String, displayName: String) -> Int64 {
        if let existingIdx = conversations.firstIndex(where: { $0.id == number }) {
            let tid = conversations[existingIdx].threadId
            selectedThreadID = tid
            return tid
        }
        let tid = syntheticThreadId(for: number)
        conversations.insert(
            SmsConversation(
                id: number,
                threadId: tid,
                displayName: displayName,
                snippet: "",
                lastTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
                messageCount: 0,
                shownCount: 0,
                unreadCount: 0,
                isRead: true,
                isTruncated: false,
                truncatedTotal: 0,
                messages: []
            ),
            at: 0
        )
        selectedThreadID = tid
        return tid
    }

    func send(to number: String, threadId: Int64, body: String) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        ConnectionManager.shared.send(
            type: .sendSms,
            fields: ["to": number, "body": trimmed]
        )

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let message = SmsMessage(
            id: "local-\(UUID().uuidString)",
            messageId: 0,
            threadId: threadId,
            from: number,
            body: trimmed,
            timestamp: now,
            outgoing: true,
            read: true
        )
        if let idx = findThreadIndex(threadId: threadId, address: number) {
            conversations[idx].messages.append(message)
            conversations[idx].lastTimestamp = now
            conversations[idx].snippet = trimmed
            moveToFront(index: idx)
        } else {
            let tid = threadId != 0 ? threadId : syntheticThreadId(for: number)
            let resolvedName = ContactsStore.shared.contactName(for: number) ?? number
            conversations.insert(
                SmsConversation(
                    id: number,
                    threadId: tid,
                    displayName: resolvedName,
                    snippet: trimmed,
                    lastTimestamp: now,
                    messageCount: 1,
                    shownCount: 1,
                    unreadCount: 0,
                    isRead: true,
                    isTruncated: false,
                    truncatedTotal: 1,
                    messages: [message]
                ),
                at: 0
            )
            selectedThreadID = tid
        }
    }

    // MARK: - Helpers

    private func resolveName(address: String, explicit: String) -> String {
        if let contact = ContactsStore.shared.contactName(for: address), !contact.isEmpty {
            return contact
        }
        let cleaned = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? address : cleaned
    }

    private func syntheticThreadId(for address: String) -> Int64 {
        let normalized = address.filter { $0.isNumber || $0 == "+" }
        let base = normalized.isEmpty ? address : normalized
        var h: Int64 = 5381
        for byte in base.utf8 {
            h = ((h &<< 5) &+ h) &+ Int64(byte)
        }
        let positive = max(1, h == Int64.min ? 1 : abs(h))
        return -positive
    }

    private func findThreadIndex(threadId: Int64, address: String) -> Int? {
        if threadId > 0, let idx = conversations.firstIndex(where: { $0.threadId == threadId }) {
            return idx
        }
        if !address.isEmpty, let idx = conversations.firstIndex(where: { $0.id == address || $0.threadId == syntheticThreadId(for: address) }) {
            return idx
        }
        return nil
    }

    private func moveToFront(index: Int) {
        let conversation = conversations.remove(at: index)
        conversations.insert(conversation, at: 0)
    }

    private static func firstOTP(in body: String) -> String? {
        guard let regex = otpRegex else { return nil }
        let nsRange = NSRange(body.startIndex..<body.endIndex, in: body)
        guard let match = regex.firstMatch(in: body, range: nsRange),
              let range = Range(match.range, in: body) else {
            return nil
        }
        return String(body[range])
    }

    private static func notify(from: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = from
        content.body = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "New attachment / MMS" : body

        if let otp = firstOTP(in: body) {
            content.categoryIdentifier = NotificationRouter.smsOtpCategoryID
            content.userInfo = ["bridge_otp": otp]
        } else {
            content.categoryIdentifier = NotificationRouter.smsCategoryID
        }

        let request = UNNotificationRequest(
            identifier: "sms-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("AndroidBridge: SMS notification failed: \(error.localizedDescription)")
            }
        }
    }
}

@MainActor
final class SmsWindow {
    static let shared = SmsWindow()

    private var window: NSWindow?

    func show() {
        if window == nil {
            let controller = LiquidGlassAppKit.makeGlassWindowController(rootView: SmsView())
            let newWindow = NSWindow(contentViewController: controller)
            newWindow.title = "Messages"
            newWindow.titlebarAppearsTransparent = true
            AppVisibilityCoordinator.shared.configureStandardWindow(
                newWindow,
                autosaveName: "ABSmsWindow",
                minSize: NSSize(width: 680, height: 480),
                initialSize: NSSize(width: 860, height: 600)
            )
            ABWindowRegistry.shared.add(newWindow)
            window = newWindow
        }
        if let win = window {
            ABWindowRegistry.shared.add(win)
            ABAppearance.shared.apply(to: win)
            AppVisibilityCoordinator.shared.presentWindow(win)
        }
        if SmsStore.shared.conversations.isEmpty {
            ConnectionManager.shared.send(type: .syncSms)
        }
    }
}

@MainActor
private final class SmsDraftState: ObservableObject {
    @Published var draft = ""
    @Published var newRecipient = ""
    @Published var searchQuery = ""
    @Published var showUnreadSheet = false
    @Published var showComposeBar = false
}

private struct SmsDayGroup: Identifiable {
    let dayStart: Date
    let title: String
    let items: [SmsRenderItem]
    var id: TimeInterval { dayStart.timeIntervalSince1970 }
}

private struct SmsRenderItem: Identifiable {
    let message: SmsMessage
    let showTail: Bool
    let showGroupTimestamp: Bool
    var id: String { message.id }
}

@MainActor
struct SmsView: View {
    @ObservedObject private var store = SmsStore.shared
    @ObservedObject private var contactsStore = ContactsStore.shared
    @ObservedObject private var appearance = ABAppearance.shared
    @StateObject private var input = SmsDraftState()

    private var filteredConversations: [SmsConversation] {
        let query = input.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.conversations }
        return store.conversations.filter { conversation in
            conversation.displayName.localizedCaseInsensitiveContains(query) ||
                conversation.id.contains(query) ||
                conversation.snippet.localizedCaseInsensitiveContains(query) ||
                conversation.messages.contains { $0.body.localizedCaseInsensitiveContains(query) }
        }
    }

    private var recipientSuggestions: [ContactEntry] {
        let q = input.newRecipient.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 1 else { return [] }
        return Array(
            contactsStore.contacts.filter {
                $0.name.localizedCaseInsensitiveContains(q) ||
                $0.number.contains(q)
            }.prefix(6)
        )
    }

    private var selected: SmsConversation? {
        store.conversations.first { $0.threadId == store.selectedThreadID }
    }

    private var unreadThreads: [SmsConversation] {
        store.conversations.filter { !$0.isRead && $0.threadId > 0 }
    }

    var body: some View {
        HSplitView {
            conversationList
                .frame(minWidth: 240, idealWidth: 260, maxWidth: 300)
            messagePane
                .frame(minWidth: 420)
        }
        .frame(minWidth: 680, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .abLiquidGlassWindow()
        .onChange(of: store.selectedThreadID) { _, newTid in
            guard let tid = newTid, tid > 0,
                  let conv = store.conversations.first(where: { $0.threadId == tid }),
                  conv.messages.isEmpty else { return }
            store.requestThreadPage(threadId: tid, offset: 0)
        }
        .sheet(isPresented: $input.showUnreadSheet) {
            unreadChooserSheet
        }
    }

    private var newMessageBar: some View {
        HStack(spacing: 8) {
            Text("To:")
                .font(.callout)
                .foregroundStyle(.secondary)

            TextField("Type contact name or phone number…", text: $input.newRecipient)
                .textFieldStyle(.plain)
                .font(.body)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier), in: Capsule())
                .rimHighlight(ABRadius.pill)
                .onSubmit(startConversation)

            Button("Start", action: startConversation)
                .controlSize(.small)
                .disabled(store.resolveRecipient(input.newRecipient) == nil)
        }
        .padding(.horizontal, ABSpace.s)
        .padding(.vertical, 7)
        .background(Color.white.opacity(ABSurface.base(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier))
    }

    private var suggestionsBar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(recipientSuggestions) { contact in
                Button {
                    input.newRecipient = contact.number
                    startConversation(number: contact.number, displayName: contact.name)
                } label: {
                    HStack(spacing: 8) {
                        if let photo = contact.photo {
                            Image(nsImage: photo)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 24, height: 24)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: "person.crop.circle.fill")
                                .resizable()
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                        }
                        Text(contact.name)
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text(contact.number)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .background(Color.white.opacity(ABSurface.content(appearance.effectiveTransparency)))
        .rimHighlight(ABRadius.card)
    }

    private func startConversation() {
        guard let resolved = store.resolveRecipient(input.newRecipient) else { return }
        startConversation(number: resolved.number, displayName: resolved.displayName)
    }

    private func startConversation(number: String, displayName: String) {
        _ = store.startOrSelectConversation(number: number, displayName: displayName)
        input.newRecipient = ""
    }

    private var conversationList: some View {
        VStack(spacing: ABSpace.xs) {
            HStack {
                Spacer()
                Text("Messages")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(.top, 26)
            .padding(.horizontal, ABSpace.s)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("Search conversations…", text: $input.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(ABSurface.card(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier), in: Capsule())
            .rimHighlight(ABRadius.pill)
            .padding(.horizontal, ABSpace.xs)

            List(filteredConversations, id: \.threadId, selection: $store.selectedThreadID) { conversation in
                let rowName = ContactsStore.shared.contactName(for: conversation.id) ?? conversation.displayName
                let rowPhoto = ContactsStore.shared.contactPhoto(for: conversation.id)
                let isSelected = (store.selectedThreadID == conversation.threadId)
                HStack(alignment: .center, spacing: 9) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(isSelected ? Color.accentColor : Color.clear)
                        .frame(width: 3, height: 26)

                    ABAvatarView(name: rowName, photo: rowPhoto, size: 30)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(rowName)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                            Spacer()
                            if conversation.unreadCount > 0 {
                                Text("\(conversation.unreadCount)")
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor))
                            }
                        }
                        if rowName != conversation.id && !conversation.id.hasPrefix("thread-") {
                            Text(conversation.id)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        let preview = conversation.messages.last?.body ?? conversation.snippet
                        Text(preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "[Attachment]" : preview)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 3)
                .listRowBackground(
                    isSelected
                        ? RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous).fill(Color.white.opacity(ABSurface.cardHover(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier))
                        : RoundedRectangle(cornerRadius: ABRadius.control, style: .continuous).fill(Color.clear)
                )
                .tag(conversation.threadId)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .tint(.clear)
            .background(Color.clear)
        }
        .background(Color.white.opacity(ABSurface.base(appearance.effectiveTransparency) * appearance.surfaceOpacityMultiplier))
    }

    private var messagePane: some View {
        VStack(spacing: 0) {
            if let conversation = selected {
                let headerTitle = ContactsStore.shared.contactName(for: conversation.id) ?? conversation.displayName
                let headerPhoto = ContactsStore.shared.contactPhoto(for: conversation.id)
                HStack(spacing: 10) {
                    ABAvatarView(name: headerTitle, photo: headerPhoto, size: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(headerTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                        if headerTitle != conversation.id && !conversation.id.hasPrefix("thread-") {
                            Text(conversation.id)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    LiquidGlassContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            if !conversation.isRead && conversation.threadId > 0 {
                                Button {
                                    store.delegateMarkRead(threadIds: [conversation.threadId])
                                } label: {
                                    Text("Open on Phone")
                                        .font(.system(size: 11, weight: .semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .abLiquidGlass(cornerRadius: 12, isCapsule: true, interactive: true)
                                }
                                .buttonStyle(.plain)
                                .help("Opens the thread on your phone to clear unread status (Android limits marking read to default SMS apps)")
                            }
                            Button {
                                CallHandler.dialOut(number: conversation.id)
                            } label: {
                                Label("Call", systemImage: "phone.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .abLiquidGlass(cornerRadius: 12, isCapsule: true, tint: Color(red: 0.18, green: 0.49, blue: 0.20).opacity(0.65), interactive: true)
                            }
                            .buttonStyle(.plain)
                            Button {
                                input.showComposeBar.toggle()
                            } label: {
                                Image(systemName: "square.and.pencil")
                                    .font(.system(size: 12, weight: .semibold))
                                    .padding(6)
                                    .abLiquidGlass(cornerRadius: 12, isCapsule: true, interactive: true)
                            }
                            .buttonStyle(.plain)
                            .help("New Conversation")
                        }
                    }
                }
                .padding(.top, 26)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                Rectangle()
                    .fill(Color.white.opacity(ABSurface.separator))
                    .frame(height: 1)
            } else {
                HStack {
                    Spacer()
                    Button {
                        input.showComposeBar.toggle()
                    } label: {
                        Label("New Message", systemImage: "square.and.pencil")
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .abLiquidGlass(cornerRadius: 12, isCapsule: true, interactive: true)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 26)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            if input.showComposeBar || !input.newRecipient.isEmpty {
                newMessageBar
                if !recipientSuggestions.isEmpty {
                    suggestionsBar
                }
                Rectangle()
                    .fill(Color.white.opacity(ABSurface.separator))
                    .frame(height: 1)
            }

            if selected == nil {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(ABDesignTokens.Colors.cobalt.opacity(0.65))
                    Text("Select a Conversation")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Choose a thread on the left or enter a contact above to start messaging.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4, pinnedViews: [.sectionHeaders]) {
                            if let conversation = selected {
                                if conversation.isTruncated {
                                    HStack(spacing: 8) {
                                        Text("Showing \(conversation.shownCount) of \(conversation.truncatedTotal) messages · Earlier messages not loaded")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                        Button("Load 50 Earlier") {
                                            store.requestThreadPage(threadId: conversation.threadId, offset: conversation.shownCount)
                                        }
                                        .controlSize(.small)
                                    }
                                    .padding(.vertical, 8)
                                }

                                if conversation.messages.isEmpty {
                                    Text("No messages loaded yet.")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .padding(.top, 24)
                                }

                                ForEach(groupedByDay(conversation.messages)) { day in
                                    Section {
                                        ForEach(day.items) { item in
                                            bubble(item, maxBubbleWidth: max(220, geo.size.width * 0.72))
                                                .id(item.id)
                                        }
                                    } header: {
                                        Text(day.title)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.white.opacity(0.10)))
                                            .padding(.vertical, 6)
                                    }
                                }
                            }
                        }
                        .padding(12)
                    }
                    .scrollContentBackground(.hidden)
                    .onChange(of: store.conversations) { _, _ in
                        if let last = selected?.messages.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
            }

            Rectangle()
                .fill(Color.white.opacity(ABSurface.separator))
                .frame(height: 1)

            LiquidGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    TextField("iMessage / SMS", text: $input.draft)
                        .textFieldStyle(.plain)
                        .onSubmit(send)

                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(Color.accentColor)
                            .opacity(input.draft.trimmingCharacters(in: .whitespaces).isEmpty ? 0.35 : 1.0)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(input.draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    .focusEffectDisabled()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .abLiquidGlass(cornerRadius: 18, isCapsule: true, interactive: true)
                .padding(10)
            }
        }
    }

    private func bubble(_ item: SmsRenderItem, maxBubbleWidth: CGFloat) -> some View {
        let message = item.message
        let trimmedBody = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEmptyAttachment = trimmedBody.isEmpty
        let displayText = isEmptyAttachment ? "[Attachment / MMS]" : message.body

        let bubbleShape = UnevenRoundedRectangle(
            topLeadingRadius: 14,
            bottomLeadingRadius: (!message.outgoing && item.showTail) ? 4 : 14,
            bottomTrailingRadius: (message.outgoing && item.showTail) ? 4 : 14,
            topTrailingRadius: 14,
            style: .continuous
        )

        return VStack(alignment: message.outgoing ? .trailing : .leading, spacing: 2) {
            HStack {
                if message.outgoing { Spacer(minLength: 40) }

                Text(displayText)
                    .font(.body)
                    .italic(isEmptyAttachment)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: maxBubbleWidth, alignment: message.outgoing ? .trailing : .leading)
                    .background(
                        bubbleShape.fill(
                            message.outgoing
                                ? appearance.effectiveAccentColor.opacity(0.24)
                                : Color.white.opacity(ABSurface.content(appearance.effectiveTransparency))
                        )
                    )
                    .overlay(
                        bubbleShape.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.26), .white.opacity(0.04)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                    )
                    .foregroundStyle(Color.primary)

                if !message.outgoing { Spacer(minLength: 40) }
            }

            if item.showGroupTimestamp {
                Text(Self.timeFormatter.string(from: Date(timeIntervalSince1970: Double(message.timestamp) / 1000.0)))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 4)
            }
        }
    }

    private var unreadChooserSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Open Unread Thread on Phone")
                .font(.headline)
            Text("Android restricts marking SMS as read to your default messaging app. Choose a thread to open directly on your phone.")
                .font(.caption)
                .foregroundStyle(.secondary)

            List(unreadThreads, id: \.threadId) { t in
                HStack {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    VStack(alignment: .leading) {
                        Text(t.displayName).font(.body.weight(.semibold))
                        Text(t.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button("Open on Phone") {
                        store.delegateMarkRead(threadIds: [t.threadId])
                        input.showUnreadSheet = false
                    }
                    .controlSize(.small)
                }
            }
            .frame(minHeight: 200)

            HStack {
                Spacer()
                Button("Done") { input.showUnreadSheet = false }
            }
        }
        .padding(16)
        .frame(width: 420)
    }

    private func groupedByDay(_ messages: [SmsMessage]) -> [SmsDayGroup] {
        let cal = Calendar.current
        var groups: [SmsDayGroup] = []
        var currentDay: Date?
        var currentBucket: [SmsMessage] = []

        func flushBucket(_ day: Date, _ msgs: [SmsMessage]) {
            var renderItems: [SmsRenderItem] = []
            for idx in msgs.indices {
                let cur = msgs[idx]
                let next = (idx + 1 < msgs.count) ? msgs[idx + 1] : nil
                let sameSenderNext = next != nil && next!.outgoing == cur.outgoing && (next!.timestamp - cur.timestamp) <= 120_000
                let isLastInGroup = !sameSenderNext
                renderItems.append(
                    SmsRenderItem(
                        message: cur,
                        showTail: isLastInGroup,
                        showGroupTimestamp: isLastInGroup
                    )
                )
            }
            groups.append(SmsDayGroup(dayStart: day, title: Self.dayTitle(for: day), items: renderItems))
        }

        for msg in messages {
            let d = cal.startOfDay(for: Date(timeIntervalSince1970: Double(msg.timestamp) / 1000.0))
            if currentDay != d {
                if let existing = currentDay, !currentBucket.isEmpty {
                    flushBucket(existing, currentBucket)
                }
                currentDay = d
                currentBucket = [msg]
            } else {
                currentBucket.append(msg)
            }
        }
        if let existing = currentDay, !currentBucket.isEmpty {
            flushBucket(existing, currentBucket)
        }
        return groups
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private static func dayTitle(for day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "Today" }
        if cal.isDateInYesterday(day) { return "Yesterday" }
        return dayFormatter.string(from: day)
    }

    private func send() {
        guard let conv = selected else { return }
        store.send(to: conv.id, threadId: conv.threadId, body: input.draft)
        input.draft = ""
    }
}

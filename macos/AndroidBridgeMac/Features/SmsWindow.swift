import AppKit
import Foundation
import SwiftUI
import UserNotifications

/// Conversation model. One entry per sender.
struct SmsConversation: Identifiable, Hashable {
    let id: String          // phone number, used as the conversation identity
    var displayName: String // resolved from ContactsStore or fallback to id
    var messages: [SmsMessage]
}

struct SmsMessage: Identifiable, Hashable {
    let id = UUID()
    let from: String
    let body: String
    let timestamp: Int64
    let outgoing: Bool
}

@MainActor
final class SmsStore: ObservableObject {
    static let shared = SmsStore()

    @Published var conversations: [SmsConversation] = []
    @Published var selectedID: String?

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

    /// Re-resolves every conversation's displayName from ContactsStore when contacts sync completes.
    func refreshDisplayNames() {
        for idx in conversations.indices {
            let number = conversations[idx].id
            let resolved = ContactsStore.shared.contactName(for: number) ?? number
            if conversations[idx].displayName != resolved {
                conversations[idx].displayName = resolved
            }
        }
    }

    func receive(
        from: String,
        body: String,
        timestamp: Int64,
        outgoing: Bool = false,
        notify: Bool = true,
        contactName: String = ""
    ) {
        let syncedName = ContactsStore.shared.contactName(for: from)
        let resolvedName = syncedName
            ?? (contactName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? from : contactName)

        let message = SmsMessage(from: from, body: body, timestamp: timestamp, outgoing: outgoing)
        if let index = conversations.firstIndex(where: { $0.id == from }) {
            if resolvedName != from {
                conversations[index].displayName = resolvedName
            }
            let duplicate = conversations[index].messages.contains {
                $0.timestamp == timestamp && $0.body == body && $0.outgoing == outgoing
            }
            if !duplicate {
                conversations[index].messages.append(message)
                conversations[index].messages.sort { $0.timestamp < $1.timestamp }
            }
            if notify {
                moveToFront(index: index)
            }
        } else {
            conversations.insert(
                SmsConversation(id: from, displayName: resolvedName, messages: [message]),
                at: 0
            )
            if selectedID == nil || notify {
                selectedID = from
            }
        }
        if notify {
            Self.notify(from: resolvedName, body: body)
        }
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

    func sortConversations() {
        for idx in conversations.indices {
            conversations[idx].messages.sort { $0.timestamp < $1.timestamp }
        }
        conversations.sort {
            ($0.messages.last?.timestamp ?? 0) > ($1.messages.last?.timestamp ?? 0)
        }
        if selectedID == nil {
            selectedID = conversations.first?.id
        }
    }

    func send(to number: String, body: String) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        ConnectionManager.shared.send(
            type: .sendSms,
            fields: ["to": number, "body": trimmed]
        )

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let message = SmsMessage(from: number, body: trimmed, timestamp: now, outgoing: true)
        if let index = conversations.firstIndex(where: { $0.id == number }) {
            conversations[index].messages.append(message)
            moveToFront(index: index)
        } else {
            let resolvedName = ContactsStore.shared.contactName(for: number) ?? number
            conversations.insert(
                SmsConversation(id: number, displayName: resolvedName, messages: [message]),
                at: 0
            )
            selectedID = number
        }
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
        content.body = body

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
            let hosting = NSHostingController(rootView: SmsView())
            let newWindow = NSWindow(contentViewController: hosting)
            newWindow.title = "Messages"
            newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            newWindow.collectionBehavior = [.fullScreenPrimary]
            newWindow.titlebarAppearsTransparent = true
            newWindow.setContentSize(NSSize(width: 740, height: 500))
            newWindow.minSize = NSSize(width: 640, height: 420)
            newWindow.isReleasedWhenClosed = false
            newWindow.center()
            AppVisibilityCoordinator.shared.register(
                newWindow,
                autosaveName: "AndroidBridgeSmsWindow",
                minSize: NSSize(width: 640, height: 420)
            )
            window = newWindow
        }
        if let win = window {
            AppVisibilityCoordinator.shared.present(
                win,
                autosaveName: "AndroidBridgeSmsWindow",
                minSize: NSSize(width: 640, height: 420)
            )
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
}

@MainActor
struct SmsView: View {
    @ObservedObject private var store = SmsStore.shared
    @ObservedObject private var contactsStore = ContactsStore.shared
    @StateObject private var input = SmsDraftState()

    private var filteredConversations: [SmsConversation] {
        let query = input.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.conversations }
        return store.conversations.filter { conversation in
            conversation.displayName.localizedCaseInsensitiveContains(query) ||
                conversation.id.contains(query) ||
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
        store.conversations.first { $0.id == store.selectedID }
    }

    var body: some View {
        VStack(spacing: 0) {
            newMessageBar
            if !recipientSuggestions.isEmpty {
                suggestionsBar
            }
            Divider()
            HSplitView {
                conversationList
                    .frame(minWidth: 210, idealWidth: 245, maxWidth: 300)
                messagePane
                    .frame(minWidth: 380)
            }
        }
        .frame(minWidth: 640, minHeight: 420)
        .abLiquidGlassWindow()
    }

    private var newMessageBar: some View {
        HStack(spacing: 8) {
            Text("New message")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("Type contact name or phone number...", text: $input.newRecipient)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .onSubmit(startConversation)

            Button("Start", action: startConversation)
                .controlSize(.small)
                .disabled(store.resolveRecipient(input.newRecipient) == nil)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func startConversation() {
        guard let resolved = store.resolveRecipient(input.newRecipient) else { return }
        startConversation(number: resolved.number, displayName: resolved.displayName)
    }

    private func startConversation(number: String, displayName: String) {
        if !store.conversations.contains(where: { $0.id == number }) {
            store.conversations.insert(
                SmsConversation(id: number, displayName: displayName, messages: []),
                at: 0
            )
        }
        store.selectedID = number
        input.newRecipient = ""
    }

    private var conversationList: some View {
        VStack(spacing: 6) {
            TextField("Search name or number...", text: $input.searchQuery)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .padding([.horizontal, .top], 8)

            List(filteredConversations, selection: $store.selectedID) { conversation in
                VStack(alignment: .leading, spacing: 2) {
                    Text(conversation.displayName)
                        .font(.system(size: 13, weight: .medium))
                    if conversation.displayName != conversation.id {
                        Text(conversation.id)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    Text(conversation.messages.last?.body ?? "")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .tag(conversation.id)
            }
            .listStyle(.inset)
        }
    }

    private var messagePane: some View {
        VStack(spacing: 0) {
            if let conversation = selected {
                let headerTitle = ContactsStore.shared.contactName(for: conversation.id) ?? conversation.displayName
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(headerTitle)
                            .font(.system(size: 13, weight: .semibold))
                        if headerTitle != conversation.id {
                            Text(conversation.id)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        CallHandler.dialOut(number: conversation.id)
                    } label: {
                        Label("Call", systemImage: "phone.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color(red: 0.18, green: 0.49, blue: 0.20))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .abLiquidGlass(cornerRadius: 0)
                Divider()
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if let conversation = selected, conversation.messages.isEmpty {
                            Text("No messages yet — say hi.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.top, 24)
                        }
                        ForEach(selected?.messages ?? []) { message in
                            bubble(message)
                                .id(message.id)
                        }
                    }
                    .padding(12)
                }
                .scrollContentBackground(.hidden)
                .onChange(of: store.conversations) { _ in
                    if let last = selected?.messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                TextField("Type a message", text: $input.draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)

                Button("Send", action: send)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(input.draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(10)
        }
    }

    private func bubble(_ message: SmsMessage) -> some View {
        HStack {
            if message.outgoing { Spacer(minLength: 60) }

            Text(message.body)
                .font(.system(size: 13))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    message.outgoing
                        ? Color.accentColor.opacity(0.85)
                        : Color(nsColor: .controlBackgroundColor)
                )
                .foregroundStyle(message.outgoing ? Color.white : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            if !message.outgoing { Spacer(minLength: 60) }
        }
    }

    private func send() {
        guard let number = selected?.id else { return }
        store.send(to: number, body: input.draft)
        input.draft = ""
    }
}

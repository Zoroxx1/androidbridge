import AppKit
import Foundation

extension Notification.Name {
    static let contactsUpdated = Notification.Name("contactsUpdated")
}

struct ContactEntry: Identifiable {
    let id: String
    let name: String
    let number: String
    let photo: NSImage?

    init(name: String, number: String, photo: NSImage?) {
        self.id = number
        self.name = name
        self.number = number
        self.photo = photo
    }
}

struct CallLogEntry: Identifiable {
    let id = UUID()
    let number: String
    let name: String
    let timestamp: Date
    let duration: Int
    let callType: String
}

/// Singleton holding phone contacts and recent call logs synced from Android.
@MainActor
final class ContactsStore: ObservableObject {

    static let shared = ContactsStore()

    @Published private(set) var contacts: [ContactEntry] = []
    @Published private(set) var callLogs: [CallLogEntry] = []

    private var incomingContacts: [ContactEntry] = []
    private var incomingCallLogs: [CallLogEntry] = []

    private init() {}

    func handleContact(_ json: [String: Any]) {
        let name = Packet.string(json, "name")
        let number = Packet.string(json, "number")
        guard !number.isEmpty else { return }

        let photoBase64 = Packet.string(json, "photo")
        let image: NSImage?
        if !photoBase64.isEmpty, let data = Data(base64Encoded: photoBase64) {
            image = NSImage(data: data)
        } else {
            image = nil
        }

        let entry = ContactEntry(
            name: name.isEmpty ? number : name,
            number: number,
            photo: image
        )
        incomingContacts.append(entry)
    }

    func handleContactsDone() {
        contacts = incomingContacts.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        incomingContacts.removeAll()
        NotificationCenter.default.post(name: .contactsUpdated, object: nil)
    }

    func handleCallLog(_ json: [String: Any]) {
        let number = Packet.string(json, "number")
        guard !number.isEmpty else { return }
        let name = Packet.string(json, "name")
        let ms = Packet.int64(json, "timestamp")
        let duration = Int(Packet.int64(json, "duration"))
        let callType = Packet.string(json, "callType")

        let entry = CallLogEntry(
            number: number,
            name: name,
            timestamp: Date(timeIntervalSince1970: Double(ms) / 1000.0),
            duration: duration,
            callType: callType.isEmpty ? "incoming" : callType
        )
        incomingCallLogs.append(entry)
    }

    func handleCallLogDone() {
        callLogs = incomingCallLogs.sorted { $0.timestamp > $1.timestamp }
        incomingCallLogs.removeAll()
        NotificationCenter.default.post(name: .contactsUpdated, object: nil)
    }

    /// Resolves a phone number to a synced contact entry, tolerating country-code formatting.
    private func contact(for number: String) -> ContactEntry? {
        guard !number.isEmpty else { return nil }
        if let exact = contacts.first(where: { $0.number == number }) {
            return exact
        }
        let targetDigits = number.filter(\.isNumber)
        guard targetDigits.count >= 7 else { return nil }
        let suffix = String(targetDigits.suffix(10))
        return contacts.first {
            let digits = $0.number.filter(\.isNumber)
            return digits == targetDigits || (digits.count >= 7 && digits.hasSuffix(suffix))
        }
    }

    /// Resolves a phone number to a synced contact display name, tolerating country-code formatting.
    func contactName(for number: String) -> String? {
        contact(for: number)?.name
    }

    /// Resolves a phone number to a synced contact thumbnail photo, tolerating country-code formatting.
    func contactPhoto(for number: String) -> NSImage? {
        contact(for: number)?.photo
    }
}

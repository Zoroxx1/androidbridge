import Foundation
import Security

/// Stores the two secrets this app owns, both in the macOS Keychain:
///
///   `paired_mac_token`       — the 256-bit token the phone minted during pairing,
///                              read on every launch so the link re-establishes
///                              without ever asking the user for anything.
///   `peer_cert_fingerprint`  — SHA-256 of the phone's TLS certificate, pinned on
///                              first pairing and enforced on every later handshake.
///
/// Nothing is written to defaults, a file, or a plist.
enum KeychainManager {

    private static let service = "com.androidbridge.pairing"
    private static let tokenAccount = "paired_mac_token"
    private static let fingerprintAccount = "peer_cert_fingerprint"

    // ---------------------------------------------------------------- token

    @discardableResult
    static func save(token: String) -> Bool {
        save(value: token, account: tokenAccount)
    }

    static func load() -> String? {
        load(account: tokenAccount)
    }

    // ----------------------------------------------------------- fingerprint

    @discardableResult
    static func save(fingerprint: String) -> Bool {
        save(value: fingerprint, account: fingerprintAccount)
    }

    static func loadFingerprint() -> String? {
        load(account: fingerprintAccount)
    }

    /// True once this Mac has paired (token present).
    static var isPaired: Bool {
        load() != nil
    }

    /// Removes the token and the pin: "Disconnect / Unpair" on both ends.
    static func delete() {
        delete(account: tokenAccount)
        delete(account: fingerprintAccount)
    }

    // ------------------------------------------------------------- plumbing

    private static func save(value: String, account: String) -> Bool {
        let data = Data(value.utf8)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
        ]

        // Try update first so a failed SecItemAdd never erases working credentials.
        let updateQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(updateQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus != errSecItemNotFound {
            NSLog("AndroidBridge: Keychain update failed for \(account): \(updateStatus)")
        }

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus != errSecSuccess {
            NSLog("AndroidBridge: Keychain add failed for \(account): \(addStatus)")
        }
        return addStatus == errSecSuccess
    }

    private static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

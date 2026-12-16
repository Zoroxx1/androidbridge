import Foundation
import CryptoKit
import Security
import Starscream

/// TLS peer verification by certificate fingerprint.
///
/// No certificate ships with this app. The phone generates its own identity on
/// first run (see DeviceIdentity.kt) and the two devices establish trust like this:
///
///   1. First pairing — the pinner accepts whatever self-signed certificate the
///      phone presents, records its SHA-256, and the phone *also* reports that same
///      fingerprint inside the `pair_ok` frame. The Mac compares the two: they must
///      match, or pairing fails. The user's typed six-digit code is what makes this
///      exchange authoritative.
///   2. Every later connection — the pinner requires the presented certificate to
///      hash exactly to the fingerprint stored in the Keychain. No match, no TLS.
///
/// So there is no bundled `.cer` to go missing and no static private key anywhere
/// in the repository.
final class ConnectionTrust: @unchecked Sendable {

    static let shared = ConnectionTrust()

    enum TrustError: Error {
        case evaluationFailed
        case noCertificate
        case fingerprintMismatch
        case pairingRequired

        var cfError: CFError {
            let code: CFIndex
            switch self {
            case .evaluationFailed: code = 1
            case .noCertificate: code = 2
            case .fingerprintMismatch: code = 3
            case .pairingRequired: code = 4
            }
            return CFErrorCreate(kCFAllocatorDefault, "com.androidbridge.ConnectionTrust" as CFString, code, nil)
        }
    }

    private let lock = NSLock()
    private var lastSeen: String?

    private init() {}

    /// Records the fingerprint seen during the current handshake.
    func noteSeen(_ fingerprint: String) {
        lock.lock()
        lastSeen = fingerprint
        lock.unlock()
    }

    /// Fingerprint observed on the live connection, if the handshake completed.
    func lastSeenFingerprint() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return lastSeen
    }

    /// SHA-256 of DER certificate data, uppercase hex pairs separated by colons —
    /// byte-identical to DeviceIdentity.fingerprint() on Android.
    static func fingerprint(of certificate: SecCertificate) -> String {
        let data = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

/// `CertificatePinning` conformance for Starscream 4.x.
final class AndroidBridgePinner: CertificatePinning, Sendable {

    func evaluateTrust(
        trust: SecTrust,
        domain: String?,
        completion: (PinningState) -> Void
    ) {
        let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []
        guard let leaf = chain.first else {
            completion(.failed(ConnectionTrust.TrustError.noCertificate.cfError))
            return
        }

        // The phone is reached by an IP that mDNS or STUN produced with a self-signed
        // certificate, so verify Basic X.509 structure/validity anchored to the leaf
        // itself rather than system CAs or hostname policy, then pin by SHA-256.
        SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
        SecTrustSetAnchorCertificates(trust, [leaf] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)

        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else {
            completion(.failed(error ?? ConnectionTrust.TrustError.evaluationFailed.cfError))
            return
        }

        let presented = ConnectionTrust.fingerprint(of: leaf)
        ConnectionTrust.shared.noteSeen(presented)

        guard let pinned = KeychainManager.loadFingerprint() else {
            // Nothing pinned yet: this is the first pairing. Accept the self-signed
            // certificate once; ConnectionManager cross-checks the fingerprint
            // reported in pair_ok before storing it permanently.
            completion(.success)
            return
        }

        if presented == pinned {
            completion(.success)
        } else {
            completion(.failed(ConnectionTrust.TrustError.fingerprintMismatch.cfError))
        }
    }
}

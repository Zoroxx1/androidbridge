import Foundation

/// Finds the phone on the local network.
///
/// Browses for `_androidbridge._tcp` and resolves the first service it sees to a
/// host/port pair — the fast lane: on the same WiFi (or when the Mac joins the
/// phone's hotspot) it resolves in well under two seconds, and it never requires
/// the user to type an address.
///
/// `NetServiceBrowser` / `NetService` are used because the spec names them; they
/// are deprecated from macOS 12 in favour of NWBrowser, but they remain fully
/// functional and are the only Bonjour API that hands back a ready-to-resolve
/// service record. Every call is isolated behind a small wrapper so replacing them
/// later touches one file.
///
/// Resolved literals are normalised: IPv6 link-local addresses are bracketed and
/// IPv4 is preferred when both are present, so the `wss://` URL that Connection
///Manager builds can never fail on formatting.
final class MdnsDiscovery: NSObject {

    static let serviceType = "_androidbridge._tcp"

    /// Called on the main queue with a resolved endpoint.
    var onResolved: ((String, Int) -> Void)?

    /// Called when browsing stops or a lookup fails; the caller retries on its ladder.
    var onFailed: (() -> Void)?

    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var resolved = false
    private var browsing = false

    override init() {
        super.init()
        browser.delegate = self
    }

    /// Starts browsing. Idempotent — a second call is ignored while running.
    func start() {
        guard !browsing else { return }
        browsing = true
        resolved = false
        services.removeAll()
        browser.searchForServices(ofType: Self.serviceType, inDomain: "local.")
    }

    /// Stops browsing and forgets every service found so far.
    func stop() {
        browsing = false
        browser.stop()
        services.forEach { $0.stop() }
        services.removeAll()
        resolved = false
    }

    /// Picks the most usable address from a resolved service.
    ///
    /// IPv4 wins when both families are present (it needs no bracketing and is
    /// what the phone's mDNS record advertises on a LAN); a link-local IPv6 is
    /// bracketed so `wss://[fe80::1]:8765` parses.
    private func deliver(host candidate: String, port: Int) {
        guard !resolved else { return }
        resolved = true
        // Stop browsing immediately once resolved so Bonjour does not keep scanning during Mirror/DeX.
        browsing = false
        browser.stop()
        // Forget resolved services so a later re-announcement of the same phone
        // is not discarded by the duplicate guard in didFind.
        services.removeAll()

        let host: String
        if candidate.contains(":") {
            host = candidate.hasPrefix("[") ? candidate : "[\(candidate)]"
        } else {
            host = candidate
        }
        onResolved?(host, port)
    }
}

extension MdnsDiscovery: NetServiceBrowserDelegate {

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        // The first answer wins; later duplicates (the phone re-announcing, or a
        // second phone on the network) are ignored so the link never flaps.
        guard !resolved, !services.contains(where: { $0.name == service.name }) else { return }
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 3.0)
    }

    /// Not a search failure for our purposes: keep browsing, the phone may simply
    /// not be up yet. The retry ladder in ConnectionManager covers the rest.
    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        guard !resolved else { return }
        onFailed?()
    }
}

extension MdnsDiscovery: NetServiceDelegate {

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard !resolved else { return }

        // Prefer IPv4, fall back to IPv6, so the socket URL is always well formed.
        let addresses = sender.addresses ?? []
        let ordered = addresses.sorted { lhs, rhs in
            Self.family(lhs) == AF_INET && Self.family(rhs) != AF_INET
        }

        for address in ordered {
            guard let host = Self.hostname(from: address) else { continue }
            deliver(host: host, port: sender.port)
            return
        }
        onFailed?()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard !resolved else { return }
        services.removeAll { $0.name == sender.name }
        sender.stop()
        onFailed?()
    }

    private static func family(_ address: Data) -> Int32 {
        var storage = sockaddr_storage()
        (address as NSData).getBytes(&storage, length: MemoryLayout<sockaddr_storage>.size)
        return Int32(storage.ss_family)
    }

    /// Reads the numeric host out of a raw sockaddr. No DNS round trip, no caching.
    private static func hostname(from address: Data) -> String? {
        var storage = sockaddr_storage()
        (address as NSData).getBytes(&storage, length: MemoryLayout<sockaddr_storage>.size)

        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = withUnsafePointer(to: storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketPointer in
                getnameinfo(
                    socketPointer,
                    socklen_t(address.count),
                    &host,
                    socklen_t(host.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
            }
        }
        guard result == 0 else { return nil }
        let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

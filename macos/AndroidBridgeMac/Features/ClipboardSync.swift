import AppKit
import Foundation

/// Bidirectional clipboard sync.
///
/// Outbound: NSPasteboard.changeCount is polled every 500 ms; any change is pushed
/// as {"type":"clipboard","content":"..."} (images as base64 PNG).
/// Inbound: frames from the phone are written to NSPasteboard.general.
///
/// The one-second debounce is what stops the two devices echoing the same value
/// back and forth forever — the loop the spec calls out explicitly.
///
/// The type is main-actor isolated because everything it touches (the pasteboard,
/// the socket) is; the 500 ms timer hops onto that actor instead of capturing
/// isolation from a background run loop.
@MainActor
final class ClipboardSync {

    static let shared = ClipboardSync()

    private let pasteboard = NSPasteboard.general
    private var timer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount

    /// Timestamp of the last frame we produced or consumed.
    private var lastTouchedAt: TimeInterval = 0
    private let echoWindow: TimeInterval = 1.0

    private init() {}

    /// Starts the 500 ms poll. Idempotent.
    func start() {
        guard timer == nil else { return }
        lastChangeCount = pasteboard.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count

        // Inside the echo window this change came from the phone: do not send it back.
        if Date().timeIntervalSince1970 - lastTouchedAt < echoWindow { return }

        // Images first: a copied screenshot is the common case worth getting right.
        if let image = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            let base64 = image.base64EncodedString()
            lastTouchedAt = Date().timeIntervalSince1970
            ConnectionManager.shared.send(
                type: .clipboard,
                fields: ["content": "base64:\(base64)", "mime": "image/png"]
            )
            return
        }

        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        lastTouchedAt = Date().timeIntervalSince1970
        ConnectionManager.shared.send(
            type: .clipboard,
            fields: ["content": text]
        )
    }

    /// Applies a clipboard frame that arrived from the phone.
    func receive(json: [String: Any]) {
        let content = Packet.string(json, "content")
        guard !content.isEmpty else { return }

        // Mark it ours so the poll above does not bounce it straight back.
        lastTouchedAt = Date().timeIntervalSince1970

        pasteboard.clearContents()

        if content.hasPrefix("base64:") {
            let encoded = String(content.dropFirst("base64:".count))
            guard let data = Data(base64Encoded: encoded) else { return }
            if let image = NSImage(data: data) {
                pasteboard.writeObjects([image])
                lastChangeCount = pasteboard.changeCount
                return
            }
            // Not a decodable image — fall through and treat it as text.
        }

        pasteboard.setString(content, forType: .string)
        lastChangeCount = pasteboard.changeCount
    }
}

import AppKit
import Foundation
import UserNotifications

/// File transfer — Mac side (notification-only progress, no floating panel).
@MainActor
final class FileTransfer: ObservableObject {

    static let shared = FileTransfer()

    @Published var activeName: String = ""
    @Published var fraction: Double = 0
    @Published var isTransferring = false
    @Published var direction: Direction = .receiving

    enum Direction {
        case receiving
        case sending
    }

    private var handle: FileHandle?
    private var targetURL: URL?
    private var tempURL: URL?
    private var written: UInt64 = 0
    private var expected: UInt64 = 0
    private var pendingOutboundURLs: [URL] = []

    private init() {}

    // ------------------------------------------------------------ inbound

    @MainActor
    func begin(json: [String: Any]) {
        let name = Packet.string(json, "name")
        let size = Packet.int64(json, "size")
        let destination = Packet.string(json, "destination")
        guard !name.isEmpty else { return }

        abort()

        let safeName = Self.sanitize(name)
        do {
            let directory = destination == "desktop"
                ? try Self.desktopDirectory()
                : try Self.downloadDirectory()
            let finalDesired = directory.appendingPathComponent(safeName)
            let partURL = directory.appendingPathComponent(".\(safeName).\(UUID().uuidString).part")
            FileManager.default.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            handle = try FileHandle(forWritingTo: partURL)
            targetURL = finalDesired
            tempURL = partURL
        } catch {
            NSLog("AndroidBridge: cannot open incoming file: \(error.localizedDescription)")
            return
        }

        written = 0
        expected = UInt64(max(size, 0))
        activeName = name
        fraction = 0
        direction = .receiving
        isTransferring = true
        notifyStart(filename: name)
    }

    @MainActor
    func append(_ data: Data) {
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            written += UInt64(data.count)
        } catch {
            NSLog("AndroidBridge: write failed: \(error.localizedDescription)")
            abort()
            return
        }

        if expected > 0 {
            fraction = min(Double(written) / Double(expected), 1)
        }
    }

    @MainActor
    func finish(json: [String: Any]) {
        guard let handle, let desiredURL = targetURL, let partURL = tempURL else { return }
        try? handle.close()
        self.handle = nil
        self.targetURL = nil
        self.tempURL = nil

        let finalURL = Self.nonCollidingURL(desiredURL)
        do {
            try FileManager.default.moveItem(at: partURL, to: finalURL)
        } catch {
            try? FileManager.default.removeItem(at: partURL)
            isTransferring = false
            NSLog("AndroidBridge: atomic move failed: \(error.localizedDescription)")
            return
        }

        isTransferring = false
        fraction = 1
        NSLog("AndroidBridge: received \(finalURL.lastPathComponent) (\(written) bytes)")
        notifySaved(filename: finalURL.lastPathComponent, path: finalURL.path)
        ConnectionManager.shared.recordActivity("File · \(finalURL.lastPathComponent)")
        DragReadyChip.shared.showLocalFiles([finalURL], near: NSEvent.mouseLocation)
        written = 0
        expected = 0
    }

    private func notifySending(filename: String) {
        let content = UNMutableNotificationContent()
        content.title = "Sending: \(filename)"
        content.body = "Transferring to Android..."
        let req = UNNotificationRequest(identifier: "file-send-\(filename)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func notifySent(filename: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["file-send-\(filename)"])
        let content = UNMutableNotificationContent()
        content.title = "✓ File sent"
        content.body = filename
        let req = UNNotificationRequest(identifier: "file-sent-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func notifyStart(filename: String) {
        let content = UNMutableNotificationContent()
        content.title = "Receiving: \(filename)"
        content.body = "Transferring from Android..."
        let request = UNNotificationRequest(
            identifier: "file-start-\(filename)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    private func notifySaved(filename: String, path: String) {
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: ["file-start-\(filename)"])
        let content = UNMutableNotificationContent()
        content.title = "✓ File saved — \(filename)"
        content.body = (path as NSString).abbreviatingWithTildeInPath
        content.categoryIdentifier = NotificationRouter.fileSavedCategoryID
        content.userInfo = ["bridge_file_path": path]
        let request = UNNotificationRequest(
            identifier: "file-saved-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    @MainActor
    func abort() {
        if let handle { try? handle.close() }
        if let part = tempURL { try? FileManager.default.removeItem(at: part) }
        handle = nil
        targetURL = nil
        tempURL = nil
        written = 0
        expected = 0
        isTransferring = false
    }

    // ------------------------------------------------------------- outbound

    @MainActor
    func send(urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingOutboundURLs.append(contentsOf: urls)
        if !isTransferring {
            sendNextQueued()
        }
    }

    @MainActor
    private func sendNextQueued() {
        guard !pendingOutboundURLs.isEmpty else { return }
        let next = pendingOutboundURLs.removeFirst()
        send(url: next)
    }

    @MainActor
    func send(url: URL) {
        guard !isTransferring else {
            pendingOutboundURLs.append(url)
            return
        }

        let totalBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            .map(Int64.init) ?? 0

        activeName = url.lastPathComponent
        fraction = 0
        direction = .sending
        isTransferring = true

        notifySending(filename: url.lastPathComponent)
        ConnectionManager.shared.send(
            type: .fileStart,
            fields: ["name": url.lastPathComponent, "size": totalBytes]
        )

        let chunkSize = 64 * 1024
        let connection = ConnectionManager.shared
        final class WeakTransferBox: @unchecked Sendable {
            weak var value: FileTransfer?
            init(_ value: FileTransfer?) { self.value = value }
        }
        let transferBox = WeakTransferBox(self)

        DispatchQueue.global(qos: .userInitiated).async {
            guard let fileHandle = try? FileHandle(forReadingFrom: url) else {
                Task { @MainActor in
                    transferBox.value?.abort()
                    transferBox.value?.sendNextQueued()
                }
                return
            }
            defer { try? fileHandle.close() }

            var sent: Int64 = 0
            while true {
                let chunk: Data
                if #available(macOS 10.15.4, *) {
                    guard let data = try? fileHandle.read(upToCount: chunkSize) else { break }
                    chunk = data
                } else {
                    chunk = fileHandle.readData(ofLength: chunkSize)
                }
                if chunk.isEmpty { break }

                let bytes = chunk
                Task { @MainActor in connection.send(data: bytes) }
                sent += Int64(chunk.count)

                let progress = sent
                Task { @MainActor in
                    guard let transfer = transferBox.value else { return }
                    transfer.fraction = totalBytes > 0
                        ? min(Double(progress) / Double(totalBytes), 1)
                        : 0
                }
            }

            let finalSize = sent
            let name = url.lastPathComponent
            Task { @MainActor in
                connection.send(
                    type: .fileEnd,
                    fields: ["name": name, "size": finalSize]
                )
                guard let transfer = transferBox.value else { return }
                transfer.isTransferring = false
                transfer.fraction = 1
                transfer.notifySent(filename: name)
                transfer.sendNextQueued()
            }
        }
    }

    /// Opens the system picker (supports multiple files) and sends them sequentially.
    @MainActor
    func pickAndSend() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            let chosen = panel.urls
            Task { @MainActor in self?.send(urls: chosen) }
        }
    }

    // ------------------------------------------------------------- plumbing

    private static func downloadDirectory() throws -> URL {
        let base = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("AndroidBridge", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        return directory
    }

    private static func desktopDirectory() throws -> URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    }

    private static func nonCollidingURL(_ desired: URL) -> URL {
        if !FileManager.default.fileExists(atPath: desired.path) { return desired }
        let dir = desired.deletingLastPathComponent()
        let ext = desired.pathExtension
        let base = desired.deletingPathExtension().lastPathComponent
        for n in 2...999 {
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            let cand = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: cand.path) { return cand }
        }
        return dir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(desired.lastPathComponent)")
    }

    private static func sanitize(_ name: String) -> String {
        let noNul = name.replacingOccurrences(of: "\0", with: "")
        let leaf = URL(fileURLWithPath: noNul).lastPathComponent
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespaces)
        if leaf.isEmpty || leaf == "." || leaf == ".." { return "file" }
        return String(leaf.prefix(120))
    }
}

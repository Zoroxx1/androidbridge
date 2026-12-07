import Foundation

/// Pure placement/modelling helpers for the phone-side drag bridge, kept out of the AppKit and
/// Android code so both sides of the protocol can be tested on Linux or with `swiftc`.
enum DragTargetPolicy {

    // MARK: - Phone-side overlay scope

    /// Displays a `DragOverlayHost` may attach to: the default display (drags started on the phone
    /// itself) plus the one display the active Mirror/DeX session drives.
    ///
    /// `activeCastDisplayId < 0` means the Mac has not told us yet → default display only, which is
    /// the old conservative behaviour. Anything outside this set is never attached, so no display
    /// churn, no stolen touches, and no SurfaceFlinger work outside an active cast.
    static func allowedOverlayDisplays(defaultDisplayId: Int, activeCastDisplayId: Int, discovered: [Int]) -> Set<Int> {
        var allowed: Set<Int> = [defaultDisplayId]
        if activeCastDisplayId > 0, discovered.contains(activeCastDisplayId) {
            allowed.insert(activeCastDisplayId)
        }
        return allowed
    }

    /// `capture_armed` may only be acknowledged when a host is attached on the requested display,
    /// the arm call itself succeeded, and the host is live in the window manager.
    static func shouldAcknowledgeCaptureArm(hostAttached: Bool, armSucceeded: Bool, displayMatchesRequest: Bool) -> Bool {
        hostAttached && armSucceeded && displayMatchesRequest
    }

    // MARK: - Drop payload completeness

    struct DropCompleteness: Equatable, Sendable {
        let totalUris: Int
        let describedUris: Int
        let urisWithIdentity: Int
        var isComplete: Bool { totalUris > 0 && totalUris == describedUris && totalUris == urisWithIdentity }
    }

    /// Every dropped URI must be described (name/size/mime) and carry a stable identity
    /// (`content://` URI or resolved local path) before the Mac is told the payload is ready.
    static func assessDrop(totalUris: Int, described: [(hasUri: Bool, hasLocalPath: Bool, name: String)]) -> DropCompleteness {
        let withIdentity = described.filter { $0.hasUri || $0.hasLocalPath }.count
        let nonEmptyNames = described.filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        return DropCompleteness(
            totalUris: totalUris,
            describedUris: min(described.count, nonEmptyNames),
            urisWithIdentity: withIdentity
        )
    }

    // MARK: - Item-indexed lazy transfer keys
    //
    // Mac-side promise keys must be (dragId, index) — never filename based — so two dropped files
    // with the same display name never collide and 70+ items stay independently addressable.

    static func promiseKey(dragId: String, index: Int) -> String {
        "\(dragId)#\(index)"
    }

    static func parsePromiseKey(_ key: String) -> (dragId: String, index: Int)? {
        guard let hash = key.lastIndex(of: "#") else { return nil }
        let dragId = String(key[..<hash])
        let indexPart = String(key[key.index(after: hash)...])
        guard !dragId.isEmpty, let index = Int(indexPart), index >= 0 else { return nil }
        return (dragId, index)
    }

    /// A 2.4 GHz / dual-radio / hotspot session can still hand 70+ files to Finder, but the Mac must
    /// not pre-stage them: transfers stay lazy and one item at a time. This gate only decides whether
    /// the *seamless* in-session drag (no chip) is allowed; the chip and Share fallback always work.
    static func shouldUseSeamlessDrag(isWireless: Bool, itemCount: Int, phoneDragActive: Bool) -> Bool {
        guard phoneDragActive else { return false }
        if !isWireless { return true }
        // Cap the number of live promises started in the same run loop tick so a 70-item drop does
        // not enqueue 70 concurrent Wi-Fi fetches.
        return itemCount <= 12
    }

    static func lazyBatchSize(itemCount: Int) -> Int {
        min(max(itemCount, 0), 12)
    }
}

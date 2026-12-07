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

    // MARK: - Phase 3A-R: Frozen count, exact-enumeration proof, and transfer shape

    enum CountSource: String, Equatable, Sendable {
        case header
        case clip
        case folderEnumeration = "folder_enumeration"
        case unknown
    }

    /// Larger positive count wins; ties prefer the more authoritative source (`header > clip`).
    /// `nil`, `0`, or negative values are treated as absent (never "assume complete").
    static func frozenCount(header: Int?, clip: Int?) -> (count: Int?, source: CountSource) {
        let h = header.flatMap { $0 > 0 ? $0 : nil }
        let c = clip.flatMap { $0 > 0 ? $0 : nil }
        switch (h, c) {
        case (let hv?, let cv?):
            return hv >= cv ? (hv, .header) : (cv, .clip)
        case (let hv?, nil):
            return (hv, .header)
        case (nil, let cv?):
            return (cv, .clip)
        case (nil, nil):
            return (nil, .unknown)
        }
    }

    /// Enumeration is only accepted when it can be *proven* to match the frozen count
    /// for a single parent folder (exact equality, hidden excluded consistently, <= cap).
    static func acceptsFolderEnumeration(
        frozenCount: Int?,
        enumeratedCount: Int,
        distinctParentFolders: Int,
        hiddenExcluded: Bool,
        cap: Int = 100_000
    ) -> Bool {
        guard let frozen = frozenCount, frozen > 0, frozen <= cap else { return false }
        guard distinctParentFolders == 1, hiddenExcluded else { return false }
        guard enumeratedCount > 0, enumeratedCount <= cap else { return false }
        return enumeratedCount == frozen
    }

    enum RefusalReason: String, Equatable, Sendable {
        case countUnknown = "count_unknown"
        case multiFolder = "multi_folder"
        case folderMismatch = "folder_mismatch"
        case tooMany = "too_many"
        case noItems = "no_items"
    }

    enum DropDecision: Equatable, Sendable {
        case ready(count: Int, source: CountSource)
        case readyFolder(count: Int)
        case refuse(RefusalReason)
    }

    /// Single ordered decision rule for Tier 1 (whole folder) + Tier 2 (provable drag).
    /// No `.partial` case: either the exact set ships or nothing ships.
    static func decideDrop(
        frozenCount: Int?,
        resolvedCount: Int,
        distinctParentFolders: Int,
        enumeratedCount: Int,
        hiddenExcluded: Bool,
        source: CountSource = .header,
        cap: Int = 100_000
    ) -> DropDecision {
        if resolvedCount <= 0 && enumeratedCount <= 0 {
            return .refuse(.noItems)
        }
        guard let frozen = frozenCount, frozen > 0 else {
            return .refuse(.countUnknown)
        }
        if distinctParentFolders > 1 {
            return .refuse(.multiFolder)
        }
        if frozen > cap || enumeratedCount > cap {
            return .refuse(.tooMany)
        }
        if !hiddenExcluded {
            return .refuse(.folderMismatch)
        }
        if enumeratedCount == frozen {
            return .readyFolder(count: enumeratedCount)
        }
        if resolvedCount == frozen {
            return .ready(count: resolvedCount, source: source)
        }
        return .refuse(.folderMismatch)
    }

    enum TransferShape: Equatable, Sendable {
        case perItem
        case singleDirectory
    }

    /// Above 500 items, drop as one directory promise so Finder never chokes on 3,000-100,000 promises.
    static func transferShape(itemCount: Int) -> TransferShape {
        itemCount > 500 ? .singleDirectory : .perItem
    }

    // MARK: - Bounded pre-staging batch plan (R5)

    struct BatchItem: Equatable, Sendable {
        let index: Int
        let sizeBytes: Int64
        let isDir: Bool
    }

    struct BatchPlan: Equatable, Sendable {
        let preStageIndices: [Int]
        let lazyIndices: [Int]
        let metadataOnlyIndices: [Int]
        let preStageTotalBytes: Int64
    }

    static func planBatch(
        items: [BatchItem],
        isWireless: Bool,
        maxWirelessBytes: Int64 = 8 * 1024 * 1024,
        maxUsbItemBytes: Int64 = 25 * 1024 * 1024
    ) -> BatchPlan {
        let maxCount = isWireless ? lazyBatchSize(itemCount: items.count) : min(items.count, 24)
        var preStage: [Int] = []
        var lazy: [Int] = []
        var metadataOnly: [Int] = []
        var totalBytes: Int64 = 0

        for item in items {
            if item.isDir || item.sizeBytes <= 0 {
                metadataOnly.append(item.index)
                continue
            }
            if isWireless {
                if preStage.count < maxCount && (totalBytes + item.sizeBytes) <= maxWirelessBytes {
                    preStage.append(item.index)
                    totalBytes += item.sizeBytes
                } else {
                    lazy.append(item.index)
                }
            } else {
                if preStage.count < maxCount && item.sizeBytes <= maxUsbItemBytes {
                    preStage.append(item.index)
                    totalBytes += item.sizeBytes
                } else {
                    lazy.append(item.index)
                }
            }
        }

        return BatchPlan(
            preStageIndices: preStage,
            lazyIndices: lazy,
            metadataOnlyIndices: metadataOnly,
            preStageTotalBytes: totalBytes
        )
    }
}

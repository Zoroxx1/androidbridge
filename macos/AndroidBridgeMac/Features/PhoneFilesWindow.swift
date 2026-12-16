import AppKit
import Foundation
import Quartz
import UniformTypeIdentifiers

/// Part 2 — Finder-style Phone Files window on macOS (Section 2.1–2.6).
///
/// - Sidebar: Internal Storage, Download, DCIM/Camera, Screenshots, Documents, Pictures, Movies, Music, + SD Card (if present).
/// - Main area: Grid (`NSCollectionView` with native rubber-band blue-box multi-select) + List (`NSTableView`), toggleable.
/// - Progressive disk-cached thumbnails (`TransferEngine.fetchThumbnail`).
/// - Clickable breadcrumb bar, debounced agent-side recursive search, sort by Name/Date/Size, refresh.
/// - Quick Look (`Space` key via `QLPreviewPanel` fetching to temp cache).
/// - Drag out (Phone → Mac): `NSFilePromiseProvider` per selected item (files + nested folders via `fetch_dir`).
/// - Drag in (Mac → Phone): drop Finder files/folders onto the grid/list or a specific folder row (with spring-loaded hover open),
///   showing a progress bar + Cancel button.
/// - Accessible from Menu Bar, Cast Controls strip, and `Cmd+Shift+P`.
@MainActor
final class PhoneFilesWindow: NSWindowController, NSWindowDelegate, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    static let shared = PhoneFilesWindow()

    private enum ViewMode: Int { case grid = 0, list = 1 }
    private enum SortMode: Int { case name = 0, date = 1, size = 2 }

    private struct SidebarEntry {
        let title: String
        let symbol: String
        let path: String
    }

    private static let lastPathKey = "phone_files_last_path"
    private static let gridItemID = NSUserInterfaceItemIdentifier("PhoneGridItem")

    private var sidebarEntries: [SidebarEntry] = [
        SidebarEntry(title: "Internal Storage", symbol: "internaldrive", path: "/sdcard"),
        SidebarEntry(title: "Download", symbol: "arrow.down.circle", path: "/sdcard/Download"),
        SidebarEntry(title: "Camera", symbol: "camera", path: "/sdcard/DCIM/Camera"),
        SidebarEntry(title: "Screenshots", symbol: "photo.on.rectangle", path: "/sdcard/Pictures/Screenshots"),
        SidebarEntry(title: "Documents", symbol: "doc.text", path: "/sdcard/Documents"),
        SidebarEntry(title: "Pictures", symbol: "photo", path: "/sdcard/Pictures"),
        SidebarEntry(title: "Movies", symbol: "film", path: "/sdcard/Movies"),
        SidebarEntry(title: "Music", symbol: "music.note", path: "/sdcard/Music"),
    ]

    private var currentPath: String = UserDefaults.standard.string(forKey: PhoneFilesWindow.lastPathKey) ?? "/sdcard/Download"
    private var viewMode: ViewMode = .grid
    private var sortMode: SortMode = .date
    private var items: [AgentFileItem] = []
    private var activeSearchId: Int32 = 0
    private var searchDebounceTimer: Timer?
    private var isSearching = false
    private var pendingRevealPath: String? = nil

    private let promiseDelegate = AgentPromiseDelegate()
    private var activePushProgress: Progress?
    private var quickLookURL: URL?
    private var springLoadTimer: Timer?
    private var springLoadTargetPath: String?
    private var stagedSelectionPaths: [String: URL] = [:]
    private var selectionStageGeneration: Int = 0

    // UI controls
    private let sidebarTable = NSTableView()
    private let breadcrumbStack = NSStackView()
    private let viewToggle: NSSegmentedControl = {
        let images = [
            NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "Grid View") ?? NSImage(),
            NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "List View") ?? NSImage(),
        ]
        return NSSegmentedControl(images: images, trackingMode: .selectOne, target: nil, action: nil)
    }()
    private let sortPopup = NSPopUpButton()
    private let searchField = NSSearchField()
    private let refreshBtn: NSButton = {
        let b = NSButton(title: "", target: nil, action: nil)
        b.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")
        b.imagePosition = .imageOnly
        return b
    }()

    private let gridScroll = NSScrollView()
    private let collectionView = PhoneGridCollectionView()
    private let listScroll = NSScrollView()
    private let listTable = PhoneListTableView()

    private let statusLabel = NSTextField(labelWithString: "Connecting to phone agent…")
    private let progressBar = NSProgressIndicator()
    private let cancelPushBtn = NSButton(title: "Cancel", target: nil, action: nil)

    private init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "AndroidBridge — Phone Files"
        win.titlebarAppearsTransparent = true

        super.init(window: win)
        win.delegate = self
        buildUI(in: win)
        AppVisibilityCoordinator.shared.configureStandardWindow(
            win,
            autosaveName: "ABPhoneFilesWindow",
            minSize: NSSize(width: 720, height: 480),
            initialSize: NSSize(width: 980, height: 640)
        )

        // FIX-RC2-3: Auto-refresh visible Phone Files window the instant TransferEngine authenticates.
        NotificationCenter.default.addObserver(
            forName: TransferEngine.connectionStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let connected = (note.userInfo?["connected"] as? Bool) ?? false
            Task { @MainActor in
                guard let self, connected, self.window?.isVisible == true, self.items.isEmpty else { return }
                self.loadDirectory(self.currentPath)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(initialPath: String? = nil) {
        TransferEngine.shared.start()
        if let p = initialPath, !p.isEmpty {
            currentPath = p
        }
        if let win = window {
            ABWindowRegistry.shared.add(win)
            ABAppearance.shared.apply(to: win)
            AppVisibilityCoordinator.shared.presentWindow(win)
        }
        loadDirectory(currentPath)
    }

    /// Opens Phone Files directly to the parent folder of `filePath` and highlights/selects that file.
    func reveal(filePath: String, inDirectory parentDir: String) {
        pendingRevealPath = filePath
        show(initialPath: parentDir)
    }

    func toggle() {
        if let win = window, win.isVisible && !win.isMiniaturized {
            clearSelectionStageCache()
            win.close()
        } else {
            show()
        }
    }

    func windowWillClose(_ notification: Notification) {
        clearSelectionStageCache()
    }

    private static func selectionStageRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.androidbridge.mac/DragStaging/PhoneFilesSelection", isDirectory: true)
    }

    private func clearSelectionStageCache() {
        selectionStageGeneration += 1
        stagedSelectionPaths.removeAll()
        try? FileManager.default.removeItem(at: Self.selectionStageRoot())
    }

    private func preStageSelectedItems(_ selected: [AgentFileItem]) {
        clearSelectionStageCache()
        let regular = selected.filter { !$0.isDir && $0.size > 0 }
        guard !regular.isEmpty, regular.count <= 10 else { return }
        let totalBytes = regular.reduce(Int64(0)) { $0 + $1.size }
        guard totalBytes <= 25 * 1024 * 1024 else { return }
        let gen = selectionStageGeneration
        let root = Self.selectionStageRoot()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: 0o700)])
        for (idx, item) in regular.enumerated() {
            let slotDir = root.appendingPathComponent("\(idx)", isDirectory: true)
            try? FileManager.default.createDirectory(at: slotDir, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: 0o700)])
            let safeName = URL(fileURLWithPath: item.name).lastPathComponent
            let dest = slotDir.appendingPathComponent(safeName.isEmpty ? "file_\(idx)" : safeName)
            let remotePath = item.path
            TransferEngine.shared.fetch(
                source: .path(remotePath),
                isDir: false,
                expectedSize: item.size,
                to: dest
            ) { [weak self] err in
                guard err == nil else { return }
                Task { @MainActor in
                    guard let self, self.selectionStageGeneration == gen else { return }
                    self.stagedSelectionPaths[remotePath] = dest
                }
            }
        }
    }

    // ------------------------------------------------------------- UI Layout

    private func buildUI(in win: NSWindow) {
        let root = NSView(frame: win.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 920, height: 600))
        root.autoresizingMask = [.width, .height]

        let headerTitle = NSTextField(labelWithString: "Phone Files")
        headerTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        headerTitle.textColor = .labelColor
        headerTitle.alignment = .center
        headerTitle.translatesAutoresizingMaskIntoConstraints = false

        // Top toolbar strip
        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false

        breadcrumbStack.orientation = .horizontal
        breadcrumbStack.spacing = 2
        breadcrumbStack.alignment = .centerY
        breadcrumbStack.translatesAutoresizingMaskIntoConstraints = false

        viewToggle.selectedSegment = 0
        viewToggle.segmentStyle = .rounded
        viewToggle.controlSize = .small
        viewToggle.target = self
        viewToggle.action = #selector(viewModeChanged)
        viewToggle.translatesAutoresizingMaskIntoConstraints = false

        sortPopup.addItems(withTitles: ["Sort: Name", "Sort: Date", "Sort: Size"])
        sortPopup.selectItem(at: 1)
        sortPopup.controlSize = .small
        sortPopup.target = self
        sortPopup.action = #selector(sortChanged)
        sortPopup.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = "Search phone…"
        searchField.controlSize = .small
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.sendsWholeSearchString = false
        searchField.sendsSearchStringImmediately = false
        searchField.translatesAutoresizingMaskIntoConstraints = false

        refreshBtn.bezelStyle = .rounded
        refreshBtn.controlSize = .small
        refreshBtn.toolTip = "Refresh"
        refreshBtn.target = self
        refreshBtn.action = #selector(refreshTapped)
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(breadcrumbStack)
        topBar.addSubview(viewToggle)
        topBar.addSubview(sortPopup)
        topBar.addSubview(searchField)
        topBar.addSubview(refreshBtn)

        // Sidebar (translucent NSVisualEffectView(material: .sidebar) — the one allowed Finder sidebar blur)
        let sideCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sidebar"))
        sideCol.resizingMask = .autoresizingMask
        sidebarTable.addTableColumn(sideCol)
        sidebarTable.headerView = nil
        sidebarTable.rowHeight = 28
        sidebarTable.style = .sourceList
        sidebarTable.backgroundColor = .clear
        sidebarTable.focusRingType = .none
        sidebarTable.dataSource = self
        sidebarTable.delegate = self

        let sideScroll = NSScrollView()
        sideScroll.documentView = sidebarTable
        sideScroll.hasVerticalScroller = true
        sideScroll.drawsBackground = false
        sideScroll.backgroundColor = .clear
        sideScroll.focusRingType = .none
        sideScroll.translatesAutoresizingMaskIntoConstraints = false

        let vev = NSVisualEffectView()
        vev.material = .sidebar
        vev.blendingMode = .behindWindow
        vev.state = .followsWindowActiveState
        vev.translatesAutoresizingMaskIntoConstraints = false
        vev.addSubview(sideScroll)
        NSLayoutConstraint.activate([
            sideScroll.topAnchor.constraint(equalTo: vev.topAnchor),
            sideScroll.bottomAnchor.constraint(equalTo: vev.bottomAnchor),
            sideScroll.leadingAnchor.constraint(equalTo: vev.leadingAnchor),
            sideScroll.trailingAnchor.constraint(equalTo: vev.trailingAnchor),
        ])
        let sidebarContainer: NSView = vev

        // Grid (NSCollectionView with native rubber-band selection)
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 112, height: 118)
        layout.minimumInteritemSpacing = 10
        layout.minimumLineSpacing = 12
        layout.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.focusRingType = .none
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(PhoneGridCell.self, forItemWithIdentifier: Self.gridItemID)
        collectionView.registerForDraggedTypes([.fileURL])
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: true)
        collectionView.onDoubleClickIndex = { [weak self] idx in
            self?.openItem(at: idx)
        }
        collectionView.onSpacePressed = { [weak self] in
            self?.triggerQuickLook()
        }

        gridScroll.documentView = collectionView
        gridScroll.hasVerticalScroller = true
        gridScroll.drawsBackground = false
        gridScroll.backgroundColor = .clear
        gridScroll.wantsLayer = true
        gridScroll.layer?.backgroundColor = NSColor.white.withAlphaComponent(CGFloat(ABSurface.content(ABAppearance.shared.effectiveTransparency))).cgColor
        gridScroll.focusRingType = .none
        gridScroll.translatesAutoresizingMaskIntoConstraints = false

        // List (NSTableView)
        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = "Name"
        nameCol.width = 360
        let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        sizeCol.title = "Size"
        sizeCol.width = 90
        let dateCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("date"))
        dateCol.title = "Modified"
        dateCol.width = 160
        listTable.addTableColumn(nameCol)
        listTable.addTableColumn(sizeCol)
        listTable.addTableColumn(dateCol)
        listTable.rowHeight = 26
        listTable.allowsMultipleSelection = true
        listTable.usesAlternatingRowBackgroundColors = false
        listTable.backgroundColor = .clear
        listTable.focusRingType = .none
        listTable.dataSource = self
        listTable.delegate = self
        listTable.target = self
        listTable.doubleAction = #selector(listDoubleClicked)
        listTable.registerForDraggedTypes([.fileURL])
        listTable.setDraggingSourceOperationMask(.copy, forLocal: false)
        listTable.setDraggingSourceOperationMask(.copy, forLocal: true)
        listTable.onSpacePressed = { [weak self] in
            self?.triggerQuickLook()
        }

        listScroll.documentView = listTable
        listScroll.hasVerticalScroller = true
        listScroll.drawsBackground = false
        listScroll.backgroundColor = .clear
        listScroll.wantsLayer = true
        listScroll.layer?.backgroundColor = NSColor.white.withAlphaComponent(CGFloat(ABSurface.content(ABAppearance.shared.effectiveTransparency))).cgColor
        listScroll.focusRingType = .none
        listScroll.isHidden = true
        listScroll.translatesAutoresizingMaskIntoConstraints = false

        // Bottom status + push progress bar
        let bottomBar = NSView()
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        progressBar.style = .bar
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.isIndeterminate = false
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        cancelPushBtn.bezelStyle = .rounded
        cancelPushBtn.controlSize = .mini
        cancelPushBtn.isHidden = true
        cancelPushBtn.target = self
        cancelPushBtn.action = #selector(cancelPushTapped)
        cancelPushBtn.translatesAutoresizingMaskIntoConstraints = false

        bottomBar.addSubview(statusLabel)
        bottomBar.addSubview(progressBar)
        bottomBar.addSubview(cancelPushBtn)

        root.addSubview(headerTitle)
        root.addSubview(topBar)
        root.addSubview(sidebarContainer)
        root.addSubview(gridScroll)
        root.addSubview(listScroll)
        root.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            headerTitle.topAnchor.constraint(equalTo: root.topAnchor, constant: 9),
            headerTitle.centerXAnchor.constraint(equalTo: root.centerXAnchor),

            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 34),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 40),

            breadcrumbStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 12),
            breadcrumbStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            breadcrumbStack.trailingAnchor.constraint(lessThanOrEqualTo: viewToggle.leadingAnchor, constant: -10),

            refreshBtn.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -10),
            refreshBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            searchField.trailingAnchor.constraint(equalTo: refreshBtn.leadingAnchor, constant: -8),
            searchField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            searchField.widthAnchor.constraint(equalToConstant: 170),

            sortPopup.trailingAnchor.constraint(equalTo: searchField.leadingAnchor, constant: -8),
            sortPopup.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            viewToggle.trailingAnchor.constraint(equalTo: sortPopup.leadingAnchor, constant: -8),
            viewToggle.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            sidebarContainer.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            sidebarContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebarContainer.widthAnchor.constraint(equalToConstant: 175),
            sidebarContainer.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            gridScroll.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            gridScroll.leadingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            gridScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            gridScroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            listScroll.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            listScroll.leadingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            listScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            listScroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            bottomBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 28),

            statusLabel.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 12),
            statusLabel.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),

            cancelPushBtn.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -10),
            cancelPushBtn.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),

            progressBar.trailingAnchor.constraint(equalTo: cancelPushBtn.leadingAnchor, constant: -8),
            progressBar.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),
            progressBar.widthAnchor.constraint(equalToConstant: 150),
        ])

        LiquidGlassAppKit.applyGlassWindowRoot(to: win, contentView: root)
        ABWindowRegistry.shared.add(win) { [weak self] in
            self?.applySurfaceColors()
        }
    }

    private func applySurfaceColors() {
        let alpha = CGFloat(ABAppearance.shared.effectiveGlassIntensity == .solid ? 0.0 : ABSurface.content(ABAppearance.shared.effectiveTransparency))
        gridScroll.layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
        listScroll.layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
    }

    // ------------------------------------------------------------- Directory & Search

    private func loadDirectory(_ path: String) {
        if activeSearchId != 0 {
            TransferEngine.shared.cancel(requestId: activeSearchId)
            activeSearchId = 0
        }
        isSearching = false
        currentPath = path
        UserDefaults.standard.set(path, forKey: Self.lastPathKey)
        rebuildBreadcrumbs()
        statusLabel.stringValue = "Loading \(path)…"

        TransferEngine.shared.list(path: path) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let (fetched, roots, _)):
                    self.mergeExternalRoots(roots)
                    self.items = self.sorted(fetched)
                    self.reloadContentViews()
                    if let targetPath = self.pendingRevealPath {
                        self.pendingRevealPath = nil
                        let targetName = URL(fileURLWithPath: targetPath).lastPathComponent
                        if let idx = self.items.firstIndex(where: { $0.path == targetPath || $0.name == targetName }) {
                            let ip = IndexPath(item: idx, section: 0)
                            self.collectionView.selectionIndexPaths = [ip]
                            self.collectionView.scrollToItems(at: [ip], scrollPosition: .centeredVertically)
                            self.listTable.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
                            self.listTable.scrollRowToVisible(idx)
                            self.preStageSelectedItems([self.items[idx]])
                            self.statusLabel.stringValue = "Located \(self.items[idx].name) · Drag out to Mac or press Space to preview"
                            return
                        }
                    }
                    let laneTag = TransferEngine.shared.activeTransportLane.rawValue
                    self.statusLabel.stringValue = "\(self.items.count) items · \(laneTag) · Drag out to Mac or drop files here"
                case .failure(let err):
                    self.statusLabel.stringValue = "Agent offline (\(err.localizedDescription)) — check Wi-Fi or ADB connection"
                }
            }
        }
    }

    private func mergeExternalRoots(_ roots: [AgentStorageRoot]) {
        var changed = false
        for r in roots where !r.path.contains("emulated") && !sidebarEntries.contains(where: { $0.path == r.path }) {
            sidebarEntries.append(SidebarEntry(title: r.label, symbol: "sdcard", path: r.path))
            changed = true
        }
        if changed {
            sidebarTable.reloadData()
        }
    }

    private func sorted(_ list: [AgentFileItem]) -> [AgentFileItem] {
        list.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            switch sortMode {
            case .name: return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .date: return a.mtime > b.mtime
            case .size: return a.size > b.size
            }
        }
    }

    private func reloadContentViews() {
        collectionView.reloadData()
        listTable.reloadData()
    }

    private func rebuildBreadcrumbs() {
        for v in breadcrumbStack.arrangedSubviews {
            breadcrumbStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let comps = currentPath.split(separator: "/").map(String.init)
        var running = ""
        for (idx, part) in comps.enumerated() {
            running += "/\(part)"
            let targetPath = running
            if idx > 0 {
                let sep = NSTextField(labelWithString: "›")
                sep.font = .systemFont(ofSize: 11)
                sep.textColor = .tertiaryLabelColor
                breadcrumbStack.addArrangedSubview(sep)
            }
            let btn = NSButton(title: part, target: self, action: #selector(breadcrumbClicked(_:)))
            btn.isBordered = false
            btn.focusRingType = .none
            btn.font = .systemFont(ofSize: 11.5, weight: idx == comps.count - 1 ? .semibold : .regular)
            btn.toolTip = targetPath
            breadcrumbStack.addArrangedSubview(btn)
        }
    }

    @objc private func breadcrumbClicked(_ sender: NSButton) {
        if let path = sender.toolTip, !path.isEmpty {
            loadDirectory(path)
        }
    }

    @objc private func viewModeChanged() {
        viewMode = ViewMode(rawValue: viewToggle.selectedSegment) ?? .grid
        gridScroll.isHidden = (viewMode != .grid)
        listScroll.isHidden = (viewMode != .list)
    }

    @objc private func sortChanged() {
        sortMode = SortMode(rawValue: sortPopup.indexOfSelectedItem) ?? .date
        items = sorted(items)
        reloadContentViews()
    }

    @objc private func refreshTapped() {
        loadDirectory(currentPath)
    }

    @objc private func searchChanged() {
        searchDebounceTimer?.invalidate()
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            if isSearching { loadDirectory(currentPath) }
            return
        }
        searchDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.runAgentSearch(query: q)
            }
        }
    }

    private func runAgentSearch(query: String) {
        if activeSearchId != 0 {
            TransferEngine.shared.cancel(requestId: activeSearchId)
        }
        isSearching = true
        items = []
        reloadContentViews()
        statusLabel.stringValue = "Searching phone for \"\(query)\"…"

        activeSearchId = TransferEngine.shared.search(
            query: query,
            root: "/sdcard",
            onBatch: { [weak self] batch in
                Task { @MainActor in
                    guard let self, self.isSearching else { return }
                    self.items.append(contentsOf: batch)
                    self.items = self.sorted(self.items)
                    self.reloadContentViews()
                    self.statusLabel.stringValue = "Found \(self.items.count) matches for \"\(query)\"…"
                }
            },
            onDone: { [weak self] in
                Task { @MainActor in
                    guard let self, self.isSearching else { return }
                    self.activeSearchId = 0
                    self.statusLabel.stringValue = "\(self.items.count) search results for \"\(query)\""
                }
            }
        )
    }

    private func openItem(at index: Int) {
        guard index >= 0, index < items.count else { return }
        let item = items[index]
        if item.isDir {
            loadDirectory(item.path)
        } else {
            triggerQuickLook(for: item)
        }
    }

    @objc private func listDoubleClicked() {
        openItem(at: listTable.clickedRow)
    }

    // ------------------------------------------------------------- Quick Look (Space)

    private func selectedItemForQuickLook() -> AgentFileItem? {
        if viewMode == .grid {
            if let first = collectionView.selectionIndexPaths.first, first.item < items.count {
                return items[first.item]
            }
        } else {
            let row = listTable.selectedRow
            if row >= 0, row < items.count { return items[row] }
        }
        return nil
    }

    private func triggerQuickLook(for explicit: AgentFileItem? = nil) {
        guard let item = explicit ?? selectedItemForQuickLook(), !item.isDir else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.androidbridge.mac/QuickLook", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: 0o700)])
        let dest = dir.appendingPathComponent(item.name)
        statusLabel.stringValue = "Fetching \(item.name) for Quick Look…"

        TransferEngine.shared.fetch(
            source: .path(item.path),
            isDir: false,
            expectedSize: item.size,
            to: dest
        ) { [weak self] err in
            Task { @MainActor in
                guard let self else { return }
                if let err {
                    self.statusLabel.stringValue = "Quick Look failed: \(err.localizedDescription)"
                    return
                }
                self.quickLookURL = dest
                self.statusLabel.stringValue = "Previewing \(item.name)"
                if let panel = QLPreviewPanel.shared() {
                    panel.dataSource = self
                    panel.delegate = self
                    panel.reloadData()
                    panel.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        quickLookURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        quickLookURL as NSURL?
    }

    // ------------------------------------------------------------- Mac -> Phone Push

    private func pushDroppedURLs(_ urls: [URL], into destFolder: String) {
        guard !urls.isEmpty else { return }
        progressBar.doubleValue = 0
        progressBar.isHidden = false
        cancelPushBtn.isHidden = false
        statusLabel.stringValue = "Pushing \(urls.count) item(s) to \(destFolder)…"

        let group = DispatchGroup()
        final class ErrorBox: @unchecked Sendable {
            private let lock = NSLock()
            private var err: Error?
            func set(_ e: Error) { lock.lock(); err = e; lock.unlock() }
            func get() -> Error? { lock.lock(); defer { lock.unlock() }; return err }
        }
        let errBox = ErrorBox()
        for url in urls {
            group.enter()
            let prog = TransferEngine.shared.push(
                localURL: url,
                toRemoteDir: destFolder,
                onProgress: { [weak self] frac in
                    Task { @MainActor in
                        self?.progressBar.doubleValue = frac * 100.0
                    }
                },
                completion: { err in
                    if let err { errBox.set(err) }
                    group.leave()
                }
            )
            activePushProgress = prog
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.progressBar.isHidden = true
            self.cancelPushBtn.isHidden = true
            self.activePushProgress = nil
            if let err = errBox.get() {
                self.statusLabel.stringValue = "Push failed: \(err.localizedDescription)"
            } else {
                self.statusLabel.stringValue = "✓ Sent \(urls.count) item(s) to phone"
                if destFolder == self.currentPath {
                    self.loadDirectory(self.currentPath)
                }
            }
        }
    }

    @objc private func cancelPushTapped() {
        activePushProgress?.cancel()
        statusLabel.stringValue = "Push cancelled"
        progressBar.isHidden = true
        cancelPushBtn.isHidden = true
    }

    fileprivate static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }

    fileprivate static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df
    }()
}

// MARK: - Grid (NSCollectionViewDataSource & Delegate + Drag Out / In)

extension PhoneFilesWindow: NSCollectionViewDataSource, NSCollectionViewDelegate {

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        guard let cell = collectionView.makeItem(withIdentifier: Self.gridItemID, for: indexPath) as? PhoneGridCell else {
            return NSCollectionViewItem()
        }
        let item = items[indexPath.item]
        cell.configure(item: item)
        if !item.isDir && (item.mime.hasPrefix("image/") || item.mime.hasPrefix("video/")) {
            let expectedPath = item.path
            struct ImageBox: @unchecked Sendable { let image: NSImage }
            TransferEngine.shared.fetchThumbnail(path: item.path, mtime: item.mtime, size: 160) { img in
                guard let img else { return }
                let box = ImageBox(image: img)
                Task { @MainActor in
                    cell.applyThumbnail(box.image, expectedPath: expectedPath)
                }
            }
        }
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        let selected = collectionView.selectionIndexPaths.compactMap { $0.item < items.count ? items[$0.item] : nil }
        preStageSelectedItems(selected)
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        let selected = collectionView.selectionIndexPaths.compactMap { $0.item < items.count ? items[$0.item] : nil }
        preStageSelectedItems(selected)
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        guard indexPath.item < items.count else { return nil }
        let item = items[indexPath.item]
        if let staged = stagedSelectionPaths[item.path], FileManager.default.fileExists(atPath: staged.path) {
            return staged as NSURL
        }
        let uti: String = item.isDir
            ? UTType.folder.identifier
            : (UTType(mimeType: item.mime)?.identifier ?? UTType.data.identifier)
        let provider = NSFilePromiseProvider(fileType: uti, delegate: promiseDelegate)
        provider.userInfo = item
        return provider
    }

    private func scheduleSpringLoadIfFolder(_ path: String?) {
        guard let path else {
            springLoadTimer?.invalidate()
            springLoadTimer = nil
            springLoadTargetPath = nil
            return
        }
        if springLoadTargetPath == path { return }
        springLoadTimer?.invalidate()
        springLoadTargetPath = path
        springLoadTimer = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.springLoadTargetPath == path else { return }
                self.springLoadTargetPath = nil
                self.loadDirectory(path)
            }
        }
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        validateDrop draggingInfo: any NSDraggingInfo,
        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>
    ) -> NSDragOperation {
        guard draggingInfo.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            scheduleSpringLoadIfFolder(nil)
            return []
        }
        let idx = proposedDropIndexPath.pointee.item
        if proposedDropOperation.pointee == .on, idx >= 0, idx < items.count, items[idx].isDir {
            scheduleSpringLoadIfFolder(items[idx].path)
        } else {
            scheduleSpringLoadIfFolder(nil)
        }
        return .copy
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        acceptDrop draggingInfo: any NSDraggingInfo,
        indexPath: IndexPath,
        dropOperation: NSCollectionView.DropOperation
    ) -> Bool {
        scheduleSpringLoadIfFolder(nil)
        guard let urls = draggingInfo.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        var dest = currentPath
        if dropOperation == .on, indexPath.item < items.count, items[indexPath.item].isDir {
            dest = items[indexPath.item].path
        }
        pushDroppedURLs(urls, into: dest)
        return true
    }
}

// MARK: - Sidebar & List (NSTableViewDataSource & Delegate + Drag Out / In)

extension PhoneFilesWindow: NSTableViewDataSource, NSTableViewDelegate {

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === sidebarTable ? sidebarEntries.count : items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === sidebarTable {
            let entry = sidebarEntries[row]
            let id = NSUserInterfaceItemIdentifier("SidebarCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? {
                let c = NSTableCellView()
                c.identifier = id
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                let tf = NSTextField(labelWithString: "")
                tf.font = .systemFont(ofSize: 12)
                tf.translatesAutoresizingMaskIntoConstraints = false
                c.addSubview(iv)
                c.addSubview(tf)
                c.imageView = iv
                c.textField = tf
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 6),
                    iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 16),
                    iv.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                    tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                    tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                ])
                return c
            }()
            cell.imageView?.image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: entry.title)
            cell.textField?.stringValue = entry.title
            return cell
        }

        let item = items[row]
        let colId = tableColumn?.identifier.rawValue ?? "name"
        let cellId = NSUserInterfaceItemIdentifier("List_\(colId)")
        let cell = (tableView.makeView(withIdentifier: cellId, owner: nil) as? NSTableCellView) ?? {
            let c = NSTableCellView()
            c.identifier = cellId
            let tf = NSTextField(labelWithString: "")
            tf.font = .systemFont(ofSize: 12)
            tf.lineBreakMode = .byTruncatingMiddle
            tf.translatesAutoresizingMaskIntoConstraints = false
            if colId == "name" {
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                c.addSubview(iv)
                c.addSubview(tf)
                c.imageView = iv
                c.textField = tf
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 4),
                    iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 18),
                    iv.heightAnchor.constraint(equalToConstant: 18),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                    tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                    tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                ])
            } else {
                tf.textColor = .secondaryLabelColor
                c.addSubview(tf)
                c.textField = tf
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 4),
                    tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                    tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                ])
            }
            return c
        }()

        switch colId {
        case "name":
            cell.textField?.stringValue = item.name
            let uti = item.isDir ? UTType.folder : (UTType(mimeType: item.mime) ?? .data)
            cell.imageView?.image = NSWorkspace.shared.icon(for: uti)
        case "size":
            cell.textField?.stringValue = item.isDir ? "—" : Self.formatSize(item.size)
        default:
            let d = Date(timeIntervalSince1970: Double(item.mtime) / 1000.0)
            cell.textField?.stringValue = Self.dateFormatter.string(from: d)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if let tv = notification.object as? NSTableView, tv === listTable {
            let selected = listTable.selectedRowIndexes.compactMap { $0 < items.count ? items[$0] : nil }
            preStageSelectedItems(selected)
            return
        }
        guard (notification.object as? NSTableView) === sidebarTable else { return }
        let row = sidebarTable.selectedRow
        guard row >= 0, row < sidebarEntries.count else { return }
        loadDirectory(sidebarEntries[row].path)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard tableView === listTable, row < items.count else { return nil }
        let item = items[row]
        if let staged = stagedSelectionPaths[item.path], FileManager.default.fileExists(atPath: staged.path) {
            return staged as NSURL
        }
        let uti: String = item.isDir
            ? UTType.folder.identifier
            : (UTType(mimeType: item.mime)?.identifier ?? UTType.data.identifier)
        let provider = NSFilePromiseProvider(fileType: uti, delegate: promiseDelegate)
        provider.userInfo = item
        return provider
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard tableView === listTable,
              info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            scheduleSpringLoadIfFolder(nil)
            return []
        }
        if dropOperation == .on, row >= 0, row < items.count, items[row].isDir {
            scheduleSpringLoadIfFolder(items[row].path)
        } else {
            scheduleSpringLoadIfFolder(nil)
        }
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        scheduleSpringLoadIfFolder(nil)
        guard tableView === listTable,
              let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        var dest = currentPath
        if dropOperation == .on, row >= 0, row < items.count, items[row].isDir {
            dest = items[row].path
        }
        pushDroppedURLs(urls, into: dest)
        return true
    }
}

// MARK: - Grid Cell & Keyboard Helpers

private final class PhoneGridCell: NSCollectionViewItem {
    private let thumbView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private var currentPath: String = ""

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 112, height: 118))
        v.wantsLayer = true
        v.layer?.cornerRadius = 8

        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 6
        thumbView.layer?.masksToBounds = true
        thumbView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = .systemFont(ofSize: 11)
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 2
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        v.addSubview(thumbView)
        v.addSubview(nameLabel)

        NSLayoutConstraint.activate([
            thumbView.topAnchor.constraint(equalTo: v.topAnchor, constant: 6),
            thumbView.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            thumbView.widthAnchor.constraint(equalToConstant: 74),
            thumbView.heightAnchor.constraint(equalToConstant: 74),

            nameLabel.topAnchor.constraint(equalTo: thumbView.bottomAnchor, constant: 4),
            nameLabel.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 4),
            nameLabel.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -4),
        ])
        view = v
    }

    override var isSelected: Bool {
        didSet {
            view.layer?.backgroundColor = isSelected
                ? NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor
                : NSColor.clear.cgColor
        }
    }

    func configure(item: AgentFileItem) {
        currentPath = item.path
        nameLabel.stringValue = item.name
        let uti = item.isDir ? UTType.folder : (UTType(mimeType: item.mime) ?? .data)
        thumbView.image = NSWorkspace.shared.icon(for: uti)
    }

    func applyThumbnail(_ image: NSImage, expectedPath: String) {
        guard currentPath == expectedPath else { return }
        thumbView.image = image
    }
}

private final class PhoneGridCollectionView: NSCollectionView {
    var onDoubleClickIndex: ((Int) -> Void)?
    var onSpacePressed: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2 {
            let pt = convert(event.locationInWindow, from: nil)
            if let ip = indexPathForItem(at: pt) {
                onDoubleClickIndex?(ip.item)
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 { // Space -> Quick Look
            onSpacePressed?()
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class PhoneListTableView: NSTableView {
    var onSpacePressed: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 {
            onSpacePressed?()
        } else {
            super.keyDown(with: event)
        }
    }
}

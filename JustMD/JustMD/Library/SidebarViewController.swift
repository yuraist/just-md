import AppKit

/// One file or folder on disk. Nodes are reused across reloads (looked up by
/// path), so expansion and selection survive disk changes.
@MainActor
final class FileNode: NSObject {
    let url: URL
    let isDirectory: Bool
    let isRoot: Bool
    weak var parent: FileNode?
    /// nil until the folder is first listed.
    var children: [FileNode]?
    var modified: Date

    init(url: URL, isDirectory: Bool, isRoot: Bool = false, parent: FileNode? = nil, modified: Date = .distantPast) {
        self.url = url.standardizedFileURL
        self.isDirectory = isDirectory
        self.isRoot = isRoot
        self.parent = parent
        self.modified = modified
    }

    var name: String { LibraryListing.displayName(for: url, isDirectory: isDirectory) }
    var isMarkdown: Bool { !isDirectory && LibraryListing.isMarkdown(url) }
}

@MainActor
protocol SidebarViewControllerDelegate: AnyObject {
    /// A note was chosen in the sidebar.
    func sidebar(_ sidebar: SidebarViewController, didSelectNoteAt url: URL)
    /// Files at these URLs are about to move or go to the Trash.
    func sidebar(_ sidebar: SidebarViewController, willRemoveItemsAt urls: [URL])
}

/// The folder sidebar, design B: one library folder at a time (switched with
/// the picker), its subfolders as section headers and folder rows, and every
/// note as a two-line row with its title, date and a preview. Everything
/// mirrors disk: new notes, journal entries and folders, rename, move (drag
/// and drop, also from Finder), Show in Finder and Move to Trash.
@MainActor
final class SidebarViewController: NSViewController {

    weak var delegate: SidebarViewControllerDelegate?

    let library: LibraryStore
    let defaults: UserDefaults
    let metadataCache: NoteMetadataCache

    /// Tests pin the theme, the system accent and the clock.
    var themeOverride: Theme? { didSet { if isViewLoaded { applyTheme() } } }
    var systemAccentOverride: SidebarColor? { didSet { if isViewLoaded { applyTheme() } } }
    var now: () -> Date = { Date() }
    var calendar: Calendar = .current
    var locale: Locale = .current

    let style: SidebarStyle
    let outlineView = SidebarOutlineView()
    let picker: LibraryPickerControl
    let plusButton: PlusButton
    private let backgroundView: SidebarBackgroundView
    private let scrollView = NSScrollView()
    private let emptyView = NSStackView()
    private let emptyIllustration: EmptyIllustrationView
    private let emptyTitle = NSTextField(labelWithString: "No folders yet")
    private let emptyBody = NSTextField(wrappingLabelWithString: "Open a folder to see its notes here, just as they are on disk.")
    private let emptyCaption = NSTextField(labelWithString: "or drop a folder here · ⇧⌘O")
    private let emptyButton = NSButton(title: "Open Folder…", target: nil, action: nil)
    private let emptyRootView = NSStackView()
    private let emptyRootTitle = NSTextField(labelWithString: "No notes yet")
    private let emptyRootButton = NSButton(title: "New Note", target: nil, action: nil)

    private var nodes: [String: FileNode] = [:]
    private(set) var activeRoot: FileNode?
    private var presentedCache: [String: [FileNode]] = [:]
    private var journalCache: [String: Bool] = [:]
    private var suppressSelectionCallback = false
    private var restoringExpansion = false
    /// The note shown in this window, kept selected.
    private(set) var currentURL: URL?

    private var renamingNode: FileNode?
    private var renameCancelled = false
    private var renameReturnsToEditor = false
    private var warningView: RenameWarningView?
    private var pendingDropFolder: URL?
    private var draggedNodes: [FileNode] = []

    static let showAllKey = "com.justmd.sidebar.showAllFiles"
    static let sortKey = "com.justmd.sidebar.sort"
    static let activeRootKey = "com.justmd.sidebar.activeRoot"
    static let collapsedSectionsKey = "com.justmd.sidebar.collapsedSections"
    static let expandedFoldersKey = "com.justmd.sidebar.expandedFolders"
    private static let columnID = NSUserInterfaceItemIdentifier("name")

    init(library: LibraryStore = .shared, defaults: UserDefaults = .standard, metadataCache: NoteMetadataCache = .shared) {
        self.library = library
        self.defaults = defaults
        self.metadataCache = metadataCache
        let placeholder = SidebarPalette.make(theme: BuiltinThemes.all.first ?? Theme(
            id: "builtin.white", name: "White", isBuiltin: true,
            light: Palette(background: "#FFFFFF", text: "#1A1A1A", accent: "#0066CC", secondary: "#999999",
                           codeBackground: "#F5F5F5", selection: "#B3D4FC")),
            isDarkAppearance: false, systemAccent: SidebarColor(hex: "#0066CC"))
        style = SidebarStyle(palette: placeholder)
        picker = LibraryPickerControl(style: style)
        plusButton = PlusButton(style: style)
        backgroundView = SidebarBackgroundView(style: style)
        emptyIllustration = EmptyIllustrationView(style: style)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private var showAllFiles: Bool {
        get { defaults.bool(forKey: Self.showAllKey) }
        set { defaults.set(newValue, forKey: Self.showAllKey); reloadAll() }
    }

    /// Date Modified unless the user picked another order.
    var sort: LibraryListing.Sort {
        get { LibraryListing.Sort(rawValue: defaults.string(forKey: Self.sortKey) ?? "") ?? .modified }
        set { defaults.set(newValue.rawValue, forKey: Self.sortKey); reloadAll() }
    }

    private var collapsedSections: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.collapsedSectionsKey) ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: Self.collapsedSectionsKey) }
    }

    private var expandedFolders: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.expandedFoldersKey) ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: Self.expandedFoldersKey) }
    }

    // MARK: View

    override func loadView() {
        let container = backgroundView
        container.frame = NSRect(x: 0, y: 0, width: 310, height: 700)
        container.onAppearanceChange = { [weak self] in self?.applyTheme() }
        container.onDropFolders = { [weak self] urls in self?.addRoots(urls) ?? false }

        let column = NSTableColumn(identifier: Self.columnID)
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .plain
        outlineView.backgroundColor = .clear
        outlineView.selectionHighlightStyle = .regular
        outlineView.intercellSpacing = NSSize(width: 0, height: SidebarStyle.rowGap)
        outlineView.indentationPerLevel = SidebarStyle.indentPerLevel
        outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outlineView.floatsGroupRows = false
        outlineView.usesAutomaticRowHeights = false
        outlineView.autoresizesOutlineColumn = false
        outlineView.allowsMultipleSelection = false
        outlineView.focusRingType = .none
        outlineView.draggingDestinationFeedbackStyle = .regular
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.action = #selector(clicked(_:))
        outlineView.doubleAction = #selector(doubleClicked(_:))
        outlineView.registerForDraggedTypes([.fileURL])
        outlineView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outlineView.setDraggingSourceOperationMask(.copy, forLocal: false)
        outlineView.kindForRow = { [weak self] row in
            guard let self, let node = self.outlineView.item(atRow: row) as? FileNode else { return nil }
            return self.kind(of: node)
        }
        outlineView.onRename = { [weak self] in self?.renameClicked(nil) }
        outlineView.onTrash = { [weak self] in self?.moveToTrash(nil) }
        let menu = NSMenu()
        menu.delegate = self
        outlineView.menu = menu
        outlineView.setAccessibilityLabel("Notes")

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollView)

        picker.onClick = { [weak self] control in self?.showPickerMenu(from: control) }
        plusButton.onClick = { [weak self] button in self?.showNewMenu(from: button) }
        container.addSubview(picker)
        container.addSubview(plusButton)

        // Empty state: no folders yet (artboard D, "Empty").
        emptyTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        emptyBody.font = .systemFont(ofSize: 13)
        emptyBody.alignment = .center
        emptyBody.preferredMaxLayoutWidth = 220
        emptyCaption.font = .systemFont(ofSize: 12)
        emptyButton.bezelStyle = .push
        emptyButton.keyEquivalent = ""
        emptyButton.target = self
        emptyButton.action = #selector(addFolder(_:))
        emptyView.orientation = .vertical
        emptyView.alignment = .centerX
        emptyView.spacing = 10
        for view in [emptyIllustration, emptyTitle, emptyBody, emptyButton, emptyCaption] as [NSView] {
            emptyView.addArrangedSubview(view)
        }
        emptyView.setCustomSpacing(16, after: emptyBody)
        emptyView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyView)

        // Empty state: a library folder with no notes.
        emptyRootTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        emptyRootButton.isBordered = false
        emptyRootButton.target = self
        emptyRootButton.action = #selector(newNote(_:))
        emptyRootView.orientation = .vertical
        emptyRootView.alignment = .centerX
        emptyRootView.spacing = 6
        emptyRootView.addArrangedSubview(emptyRootTitle)
        emptyRootView.addArrangedSubview(emptyRootButton)
        emptyRootView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyRootView)

        NSLayoutConstraint.activate([
            plusButton.topAnchor.constraint(equalTo: container.topAnchor, constant: SidebarStyle.titleBarHeight),
            plusButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            plusButton.widthAnchor.constraint(equalToConstant: 28),
            plusButton.heightAnchor.constraint(equalToConstant: 28),
            picker.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            picker.centerYAnchor.constraint(equalTo: plusButton.centerYAnchor),
            picker.trailingAnchor.constraint(lessThanOrEqualTo: plusButton.leadingAnchor, constant: -8),
            scrollView.topAnchor.constraint(equalTo: plusButton.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: SidebarStyle.horizontalInset),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -SidebarStyle.horizontalInset - 1),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            emptyView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            emptyView.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 28),
            emptyView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            emptyBody.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            emptyRootView.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyRootView.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor, constant: -40),
        ])
        view = container
        outlineView.nextKeyView = picker
        picker.nextKeyView = plusButton

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(rootsDidChange), name: LibraryStore.rootsDidChangeNotification, object: library)
        center.addObserver(self, selector: #selector(contentsDidChange(_:)), name: LibraryStore.contentsDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(metadataDidLoad(_:)), name: NoteMetadataCache.didLoadNotification, object: nil)
        center.addObserver(self, selector: #selector(themeMayHaveChanged), name: PreferencesStore.didChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(itemDidExpand(_:)), name: NSOutlineView.itemDidExpandNotification, object: outlineView)
        center.addObserver(self, selector: #selector(itemDidCollapse(_:)), name: NSOutlineView.itemDidCollapseNotification, object: outlineView)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(themeMayHaveChanged),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        applyTheme(force: true)
        rebuildRoots()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        applyTheme()
    }

    // MARK: Theme

    @objc private func themeMayHaveChanged() { applyTheme() }

    private func currentTheme() -> Theme {
        if let themeOverride { return themeOverride }
        let id = PreferencesStore.shared.themeId
        return ThemeStore().loadAll().first(where: { $0.id == id }) ?? BuiltinThemes.all.first ?? themeOverride!
    }

    /// Recomputes the palette from the theme and appearance; redraws if it changed.
    func applyTheme(force: Bool = false) {
        let base = view.superview?.effectiveAppearance ?? NSApp?.effectiveAppearance ?? NSAppearance(named: .aqua)!
        let isDark = base.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var accent = systemAccentOverride
        if accent == nil {
            base.performAsCurrentDrawingAppearance {
                accent = SidebarColor(NSColor.controlAccentColor)
            }
        }
        let workspace = NSWorkspace.shared
        let increase = workspace.accessibilityDisplayShouldIncreaseContrast
        style.reduceMotion = workspace.accessibilityDisplayShouldReduceMotion
        let palette = SidebarPalette.make(theme: currentTheme(), isDarkAppearance: isDark,
                                          systemAccent: accent ?? SidebarColor(hex: "#0066CC"), increaseContrast: increase)
        guard force || palette != style.palette || increase != style.increaseContrast else { return }
        style.palette = palette
        style.increaseContrast = increase
        view.appearance = NSAppearance(named: palette.isDark ? .darkAqua : .aqua)
        emptyTitle.textColor = palette.titleText.nsColor
        emptyBody.textColor = palette.emptyBodyText.nsColor
        emptyCaption.textColor = palette.emptyBodyText.nsColor
        emptyButton.bezelColor = palette.accent.nsColor
        emptyRootTitle.textColor = palette.secondaryText.nsColor
        emptyRootButton.attributedTitle = NSAttributedString(string: "New Note", attributes: [
            .foregroundColor: palette.accent.ensuringContrast(SidebarPalette.minimumContrast, on: palette.background).nsColor,
            .font: NSFont.systemFont(ofSize: 13),
        ])
        for view in [backgroundView, picker, plusButton, emptyIllustration] as [NSView] { view.needsDisplay = true }
        if !nodes.isEmpty { reloadPresentation() }
    }

    // MARK: Model

    private func rootNode(for url: URL) -> FileNode {
        let path = url.standardizedFileURL.path
        if let existing = nodes[path], existing.isRoot { return existing }
        let node = FileNode(url: url, isDirectory: true, isRoot: true)
        nodes[node.url.path] = node
        return node
    }

    private func rebuildRoots() {
        let saved = defaults.string(forKey: Self.activeRootKey)
        let roots = library.roots
        let chosen = roots.first { $0.standardizedFileURL.path == saved } ?? roots.first
        activeRoot = chosen.map(rootNode(for:))
        updateHeader()
        reloadPresentation()
        selectCurrent(scroll: true)
    }

    /// Shows another library folder.
    func setActiveRoot(_ url: URL) {
        defaults.set(url.standardizedFileURL.path, forKey: Self.activeRootKey)
        rebuildRoots()
    }

    private func updateHeader() {
        picker.title = activeRoot?.url.lastPathComponent ?? ""
        let hasRoots = !library.roots.isEmpty
        emptyView.isHidden = hasRoots
        scrollView.isHidden = !hasRoots
        picker.isHidden = !hasRoots
        plusButton.isHidden = !hasRoots
    }

    private func children(of node: FileNode) -> [FileNode] {
        if let children = node.children { return children }
        return loadChildren(of: node)
    }

    @discardableResult
    private func loadChildren(of node: FileNode) -> [FileNode] {
        let entries = LibraryListing.entries(in: node.url, showAllFiles: showAllFiles, sort: .name)
        let children = entries.map { entry -> FileNode in
            let path = entry.url.standardizedFileURL.path
            if let existing = nodes[path], existing.isDirectory == entry.isDirectory, !existing.isRoot {
                existing.parent = node
                existing.modified = entry.modified
                return existing
            }
            let child = FileNode(url: entry.url, isDirectory: entry.isDirectory, parent: node, modified: entry.modified)
            nodes[path] = child
            return child
        }
        node.children = children
        return children
    }

    /// The listing of a folder for `SidebarModel`.
    private func list(_ url: URL) -> [LibraryListing.Entry] {
        guard let node = nodes[url.standardizedFileURL.path], node.isDirectory else { return [] }
        return children(of: node).map { LibraryListing.Entry(url: $0.url, isDirectory: $0.isDirectory, modified: $0.modified) }
    }

    /// Depth below the active root: 1 for its direct children.
    func depth(of node: FileNode) -> Int {
        guard let root = activeRoot else { return 0 }
        return node.url.pathComponents.count - root.url.pathComponents.count
    }

    func kind(of node: FileNode) -> SidebarModel.Kind {
        SidebarModel.kind(isDirectory: node.isDirectory, url: node.url, depth: depth(of: node))
    }

    /// The level-1 folder above (or at) `node`.
    private func section(of node: FileNode) -> FileNode? {
        var current = node
        while let parent = current.parent, !parent.isRoot { current = parent }
        return current.parent?.isRoot == true && current.isDirectory ? current : nil
    }

    private func isJournal(_ section: FileNode) -> Bool {
        if let cached = journalCache[section.url.path] { return cached }
        let result = SidebarModel.journalLayout(of: section.url, list: list) != nil
        journalCache[section.url.path] = result
        return result
    }

    /// The rows under `node` (nil: the active root), as design B presents them.
    func presentedChildren(of node: FileNode?) -> [FileNode] {
        guard let node = node ?? activeRoot, node.isDirectory else { return [] }
        if let cached = presentedCache[node.url.path] { return cached }
        let inJournal = section(of: node).map(isJournal) ?? false
        let entries = SidebarModel.children(of: node.url, depth: node.isRoot ? 0 : depth(of: node),
                                            list: list, sort: sort, inJournal: inJournal)
        let result = entries.compactMap { nodes[$0.url.standardizedFileURL.path] }
        presentedCache[node.url.path] = result
        return result
    }

    private func reloadAll() {
        for node in nodes.values where node.children != nil { loadChildren(of: node) }
        reloadPresentation()
    }

    /// Rebuilds every row from the cached listings, keeping expansion and
    /// the selection.
    func reloadPresentation() {
        presentedCache.removeAll()
        journalCache.removeAll()
        removeWarning()
        suppressSelectionCallback = true
        outlineView.reloadData()
        restoreExpansion()
        suppressSelectionCallback = false
        selectCurrent(scroll: false)
        emptyRootView.isHidden = activeRoot == nil || !presentedChildren(of: nil).isEmpty
    }

    private func restoreExpansion() {
        restoringExpansion = true
        defer { restoringExpansion = false }
        let collapsed = collapsedSections
        let expanded = expandedFolders
        var row = 0
        while row < outlineView.numberOfRows {
            if let node = outlineView.item(atRow: row) as? FileNode, node.isDirectory, !outlineView.isItemExpanded(node) {
                let isSection = kind(of: node) == .section
                if isSection ? !collapsed.contains(node.url.path) : expanded.contains(node.url.path) {
                    outlineView.expandItem(node)
                }
            }
            row += 1
        }
    }

    @objc private func itemDidExpand(_ note: Notification) {
        guard let node = note.userInfo?["NSObject"] as? FileNode else { return }
        if kind(of: node) == .section { reloadRow(of: node) }
        guard !restoringExpansion else { return }
        if kind(of: node) == .section { collapsedSections.remove(node.url.path) } else { expandedFolders.insert(node.url.path) }
    }

    @objc private func itemDidCollapse(_ note: Notification) {
        guard let node = note.userInfo?["NSObject"] as? FileNode else { return }
        if kind(of: node) == .section { reloadRow(of: node) }
        guard !restoringExpansion else { return }
        if kind(of: node) == .section { collapsedSections.insert(node.url.path) } else { expandedFolders.remove(node.url.path) }
    }

    private func reloadRow(of node: FileNode) {
        let row = outlineView.row(forItem: node)
        guard row >= 0, node !== renamingNode else { return }
        outlineView.reloadData(forRowIndexes: [row], columnIndexes: [0])
    }

    @objc private func rootsDidChange() {
        rebuildRoots()
    }

    @objc private func contentsDidChange(_ note: Notification) {
        let paths = (note.userInfo?["paths"] as? [String]) ?? []
        var touched: Set<FileNode> = []
        for raw in paths {
            var path = URL(fileURLWithPath: raw).standardizedFileURL.path
            // Walk up to the nearest folder we have listed.
            while true {
                if let node = nodes[path], node.isDirectory, node.children != nil {
                    touched.insert(node)
                    break
                }
                let parent = (path as NSString).deletingLastPathComponent
                if parent == path || parent.isEmpty { break }
                path = parent
            }
        }
        guard !touched.isEmpty, renamingNode == nil else { return }
        for node in touched { loadChildren(of: node) }
        reloadPresentation()
    }

    @objc private func metadataDidLoad(_ note: Notification) {
        guard let url = note.object as? URL, let node = nodes[url.standardizedFileURL.path] else { return }
        reloadRow(of: node)
    }

    /// Re-lists `folder` and its listed ancestors right away (FSEvents
    /// follows a moment later).
    private func refresh(_ folder: URL) {
        var path = folder.standardizedFileURL.path
        while true {
            if let node = nodes[path], node.children != nil || node.isRoot { loadChildren(of: node) }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path || parent.isEmpty || nodes[parent] == nil { break }
            path = parent
        }
        reloadPresentation()
    }

    private var selectedNode: FileNode? {
        let row = outlineView.selectedRow
        return row >= 0 ? outlineView.item(atRow: row) as? FileNode : nil
    }

    /// The node right-clicked, else the selected one.
    private var targetNode: FileNode? {
        let row = outlineView.clickedRow
        if row >= 0 { return outlineView.item(atRow: row) as? FileNode }
        return selectedNode
    }

    /// Folder new items go into: the clicked/selected folder, the folder of
    /// the clicked/selected file, or the active library folder.
    private var targetFolder: URL? {
        if let node = targetNode {
            return node.isDirectory ? node.url : node.url.deletingLastPathComponent()
        }
        if let currentURL, let root = activeRoot, AttachmentImporter.isInside(currentURL, folder: root.url) {
            return currentURL.deletingLastPathComponent()
        }
        return activeRoot?.url ?? library.roots.first
    }

    // MARK: Selection

    /// Selects `url` (switching library folder and expanding its folders)
    /// without opening it again.
    func reveal(_ url: URL?) {
        currentURL = url?.standardizedFileURL
        guard isViewLoaded else { return }
        if let url = currentURL, let root = library.root(containing: url),
           root.standardizedFileURL.path != activeRoot?.url.path {
            setActiveRoot(root)
            return
        }
        selectCurrent(scroll: true)
    }

    private func selectCurrent(scroll: Bool) {
        suppressSelectionCallback = true
        defer { suppressSelectionCallback = false }
        guard let url = currentURL, let root = activeRoot, AttachmentImporter.isInside(url, folder: root.url) else {
            outlineView.deselectAll(nil)
            return
        }
        var node = root
        var chain: [FileNode] = []
        for component in url.pathComponents.dropFirst(root.url.pathComponents.count) {
            guard let next = children(of: node).first(where: { $0.url.lastPathComponent == component }) else { break }
            chain.append(next)
            node = next
        }
        for ancestor in chain.dropLast() where outlineView.row(forItem: ancestor) >= 0 {
            outlineView.expandItem(ancestor)
        }
        let row = outlineView.row(forItem: node)
        if row >= 0, node.url.path == url.path {
            outlineView.selectRowIndexes([row], byExtendingSelection: false)
            if scroll { outlineView.scrollRowToVisible(row) }
        } else {
            outlineView.deselectAll(nil)
        }
    }

    @objc private func clicked(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? FileNode, kind(of: node) == .section else { return }
        toggle(node)
    }

    private func toggle(_ node: FileNode) {
        let target: NSOutlineView = style.reduceMotion ? outlineView : outlineView.animator()
        if outlineView.isItemExpanded(node) { target.collapseItem(node) } else { target.expandItem(node) }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard let node = outlineView.item(atRow: outlineView.clickedRow) as? FileNode else { return }
        if node.isDirectory {
            if kind(of: node) != .section { toggle(node) }
        } else if !node.isMarkdown {
            NSWorkspace.shared.open(node.url)
        }
    }

    // MARK: Menus

    private func item(_ title: String, _ action: Selector, _ key: String = "",
                      _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        item.target = self
        return item
    }

    private func addNewItems(to menu: NSMenu) {
        menu.addItem(item("New Note", #selector(newNote(_:)), "n", [.command, .option]))
        menu.addItem(item("New Journal Entry", #selector(newJournalEntry(_:)), "j", [.command, .option]))
        menu.addItem(item("New Folder", #selector(newFolder(_:)), "n", [.command, .shift]))
    }

    private func showNewMenu(from button: NSView) {
        let menu = NSMenu()
        addNewItems(to: menu)
        menu.addItem(.separator())
        menu.addItem(item("Open Folder…", #selector(addFolder(_:)), "o", [.command, .shift]))
        // New items go into the active folder, not the row last clicked.
        outlineView.deselectAll(nil)
        selectCurrent(scroll: false)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    private func showPickerMenu(from control: NSView) {
        let menu = NSMenu()
        for root in library.roots {
            let entry = item(root.lastPathComponent, #selector(chooseRoot(_:)))
            entry.representedObject = root
            entry.state = root.standardizedFileURL.path == activeRoot?.url.path ? .on : .off
            entry.toolTip = root.path
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(item("Open Folder…", #selector(addFolder(_:)), "o", [.command, .shift]))
        if let name = activeRoot?.url.lastPathComponent {
            menu.addItem(item("Remove “\(name)” from Sidebar", #selector(removeFromSidebar(_:))))
            menu.addItem(item("Show “\(name)” in Finder", #selector(showRootInFinder(_:))))
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: control.bounds.height + 6), in: control)
    }

    @objc private func chooseRoot(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        setActiveRoot(url)
    }

    // MARK: Actions

    @objc func addFolder(_ sender: Any?) {
        library.chooseFolder(from: view.window) { [weak self] url in
            guard let self, let url else { return }
            self.setActiveRoot(url)
        }
    }

    private func addRoots(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        for url in urls { library.add(url) }
        if let last = urls.last { setActiveRoot(last) }
        return true
    }

    @objc func newNote(_ sender: Any?) {
        guard let folder = targetFolder else { addFolder(sender); return }
        let url = AttachmentImporter.uniqueURL(in: folder, name: "Untitled.md")
        create(url, contents: "") { [weak self] in
            self?.renameReturnsToEditor = true
            self?.beginRenaming(url)
        }
    }

    @objc func newJournalEntry(_ sender: Any?) {
        guard let folder = targetFolder else { addFolder(sender); return }
        let root = library.root(containing: folder) ?? activeRoot?.url
        let date = now()
        let url = LibraryListing.journalEntryURL(for: date, root: root, fallback: folder, calendar: calendar)
        if FileManager.default.fileExists(atPath: url.path) {
            delegate?.sidebar(self, didSelectNoteAt: url)
            return
        }
        let heading = LibraryListing.journalEntry(for: date, calendar: calendar).heading
        create(url, contents: "# \(heading)\n\n", completion: nil)
    }

    @objc func newFolder(_ sender: Any?) {
        guard let parent = targetFolder else { addFolder(sender); return }
        let url = AttachmentImporter.uniqueURL(in: parent, name: "New Folder")
        do {
            FolderAccess.shared.activateGrant(for: parent)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            refresh(parent)
            if let node = nodes[url.standardizedFileURL.path] { revealNode(node) }
            renameReturnsToEditor = false
            beginRenaming(url)
        } catch {
            present(error)
        }
    }

    private func create(_ url: URL, contents: String, completion: (() -> Void)?) {
        do {
            let folder = url.deletingLastPathComponent()
            if let root = library.root(containing: folder) { FolderAccess.shared.activateGrant(for: root) }
            FolderAccess.shared.activateGrant(for: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            refresh(folder)
            delegate?.sidebar(self, didSelectNoteAt: url)
            completion?()
        } catch {
            present(error)
        }
    }

    /// Expands the folders above `node` so its row exists.
    private func revealNode(_ node: FileNode) {
        var chain: [FileNode] = []
        var current = node.parent
        while let c = current, !c.isRoot { chain.insert(c, at: 0); current = c.parent }
        for ancestor in chain where outlineView.row(forItem: ancestor) >= 0 { outlineView.expandItem(ancestor) }
    }

    @objc private func renameClicked(_ sender: Any?) {
        guard let node = targetNode, !node.isRoot else { return }
        renameReturnsToEditor = false
        beginRenaming(node.url)
    }

    @objc private func showInFinder(_ sender: Any?) {
        guard let node = targetNode ?? activeRoot else { return }
        NSWorkspace.shared.activateFileViewerSelecting([node.url])
    }

    @objc private func showRootInFinder(_ sender: Any?) {
        guard let root = activeRoot else { return }
        NSWorkspace.shared.activateFileViewerSelecting([root.url])
    }

    @objc func moveToTrash(_ sender: Any?) {
        guard let node = targetNode, !node.isRoot else { return }
        delegate?.sidebar(self, willRemoveItemsAt: [node.url])
        do {
            try FileOperations.trash(node.url)
            refresh(node.url.deletingLastPathComponent())
        } catch {
            present(error)
        }
    }

    @objc private func removeFromSidebar(_ sender: Any?) {
        guard let root = activeRoot else { return }
        defaults.removeObject(forKey: Self.activeRootKey)
        library.remove(root.url)
    }

    @objc private func toggleShowAllFiles(_ sender: Any?) { showAllFiles.toggle() }
    @objc private func sortByName(_ sender: Any?) { sort = .name }
    @objc private func sortByDate(_ sender: Any?) { sort = .modified }

    private func present(_ error: Error) {
        if let window = view.window {
            NSAlert(error: error).beginSheetModal(for: window)
        } else {
            NSAlert(error: error).runModal()
        }
    }

    // MARK: Rename

    private func beginRenaming(_ url: URL) {
        guard let node = nodes[url.standardizedFileURL.path], !node.isRoot else { return }
        revealNode(node)
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        outlineView.scrollRowToVisible(row)
        guard let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView,
              let field = cell.textField else { return }
        renamingNode = node
        renameCancelled = false
        let name = node.url.lastPathComponent
        field.stringValue = node.isDirectory ? name : (name as NSString).deletingPathExtension
        field.font = .systemFont(ofSize: 13, weight: node.isDirectory ? .regular : .semibold)
        field.textColor = style.palette.titleText.nsColor
        (cell as? NoteCellView)?.isRenaming = true
        field.isEditable = true
        field.isSelectable = true
        field.delegate = self
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func collisionMessage(for node: FileNode, title: String) -> String? {
        guard let name = LibraryListing.fileName(forRenaming: node.url, to: title),
              name != node.url.lastPathComponent else { return nil }
        let destination = node.url.deletingLastPathComponent().appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: destination.path),
              destination.path.lowercased() != node.url.path.lowercased() else { return nil }
        let folder = SidebarModel.folderDisplayName(node.url.deletingLastPathComponent())
        let shown = (title.trimmingCharacters(in: .whitespaces) as NSString).deletingPathExtension
        return node.isDirectory
            ? "A folder named “\(shown)” already exists in \(folder)."
            : "A note named “\(shown)” already exists in \(folder)."
    }

    private func showWarning(_ message: String, below node: FileNode) {
        removeWarning()
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        let rect = outlineView.rect(ofRow: row)
        let warning = RenameWarningView(style: style, message: message)
        warning.label.preferredMaxLayoutWidth = rect.width - 24
        let height = ceil(warning.label.intrinsicContentSize.height) + 16
        warning.frame = NSRect(x: rect.minX, y: rect.maxY + 4, width: rect.width, height: height)
        outlineView.addSubview(warning)
        warningView = warning
        NSAccessibility.post(element: warning, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func removeWarning() {
        warningView?.removeFromSuperview()
        warningView = nil
    }

    private func finishRenaming(_ field: NSTextField) {
        field.isEditable = false
        field.isSelectable = false
        if let cell = field.superview as? NoteCellView { cell.isRenaming = false }
        removeWarning()
        let node = renamingNode
        renamingNode = nil
        if let node { reloadRow(of: node) }
    }

    fileprivate func commitRename(of node: FileNode, to title: String) {
        guard let name = LibraryListing.fileName(forRenaming: node.url, to: title),
              name != node.url.lastPathComponent else { return }
        let destination = node.url.deletingLastPathComponent().appendingPathComponent(name)
        do {
            let wasCurrent = currentURL.map { AttachmentImporter.isInside($0, folder: node.url) } ?? false
            try FileOperations.move(node.url, to: destination)
            if wasCurrent, let current = currentURL {
                let suffix = current.path.dropFirst(node.url.path.count)
                currentURL = URL(fileURLWithPath: destination.path + suffix)
            }
            refresh(node.url.deletingLastPathComponent())
        } catch {
            present(error)
        }
    }

    // MARK: Drag image

    private func dragImage(for node: FileNode) -> NSImage {
        let title = (node.isMarkdown ? metadataCache.metadata(for: node.url, modified: node.modified)?.title : nil) ?? node.name
        let card = NSSize(width: 220, height: 30)
        let margin: CGFloat = 14
        let size = NSSize(width: card.width + margin * 2, height: card.height + margin * 2)
        let tilt = !style.reduceMotion
        return NSImage(size: size, flipped: false) { _ in
            NSGraphicsContext.saveGraphicsState()
            if tilt {
                let transform = NSAffineTransform()
                transform.translateX(by: size.width / 2, yBy: size.height / 2)
                transform.rotate(byDegrees: 2)
                transform.translateX(by: -size.width / 2, yBy: -size.height / 2)
                transform.concat()
            }
            let rect = NSRect(x: margin, y: margin, width: card.width, height: card.height)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.2)
            shadow.shadowOffset = NSSize(width: 0, height: -6)
            shadow.shadowBlurRadius = 10
            shadow.set()
            NSColor.white.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            NSShadow().set()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(white: 0.1, alpha: 1),
            ]
            let text = title as NSString
            let textSize = text.size(withAttributes: attributes)
            text.draw(with: NSRect(x: rect.minX + 10, y: rect.midY - textSize.height / 2 + 3,
                                   width: rect.width - 20, height: textSize.height),
                      options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin], attributes: attributes)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
    }
}

// MARK: - Data source

extension SidebarViewController: NSOutlineViewDataSource {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        presentedChildren(of: item as? FileNode).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        presentedChildren(of: item as? FileNode)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileNode)?.isDirectory ?? false
    }

    // Drag out (to other folders, Finder, or the editor to link a file).
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? FileNode, !node.isRoot else { return nil }
        return node.url as NSURL
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        draggedNodes = draggedItems.compactMap { $0 as? FileNode }
        for node in draggedNodes {
            let row = outlineView.row(forItem: node)
            if row >= 0 { outlineView.rowView(atRow: row, makeIfNecessary: false)?.alphaValue = 0.4 }
        }
        let nodes = draggedNodes
        session.enumerateDraggingItems(options: [], for: outlineView, classes: [NSURL.self], searchOptions: [:]) { item, index, _ in
            guard index < nodes.count else { return }
            let image = self.dragImage(for: nodes[index])
            let origin = item.draggingFrame.origin
            item.setDraggingFrame(NSRect(x: origin.x - 6, y: origin.y - 8, width: image.size.width, height: image.size.height),
                                  contents: image)
        }
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        draggedNodes = []
        outlineView.enumerateAvailableRowViews { rowView, _ in rowView.alphaValue = 1 }
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let root = activeRoot else { return [] }
        var destination: FileNode
        if let node = item as? FileNode, !node.isDirectory {
            // Onto a note: its folder. Highlight the nearest row shown for it.
            guard let parent = node.parent else { return [] }
            destination = parent
            var shown: FileNode? = parent
            while let candidate = shown, !candidate.isRoot, outlineView.row(forItem: candidate) < 0 {
                shown = candidate.parent
            }
            outlineView.setDropItem((shown?.isRoot ?? true) ? nil : shown, dropChildIndex: NSOutlineViewDropOnItemIndex)
        } else if let node = item as? FileNode {
            destination = node
            if index != NSOutlineViewDropOnItemIndex {
                outlineView.setDropItem(node, dropChildIndex: NSOutlineViewDropOnItemIndex)
            }
        } else {
            destination = root
            outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        }
        let urls = draggedURLs(info)
        guard !urls.isEmpty else { return [] }
        // No dropping a folder into itself.
        if urls.contains(where: { AttachmentImporter.isInside(destination.url, folder: $0) }) { return [] }
        pendingDropFolder = destination.url
        let local = urls.allSatisfy { library.root(containing: $0) != nil }
        if local, !NSEvent.modifierFlags.contains(.option) { return .move }
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        guard let folder = pendingDropFolder ?? (item as? FileNode)?.url ?? activeRoot?.url else { return false }
        pendingDropFolder = nil
        let urls = draggedURLs(info)
        let move = info.draggingSourceOperationMask.contains(.move)
            && urls.allSatisfy { library.root(containing: $0) != nil }
            && !NSEvent.modifierFlags.contains(.option)
        var changed = false
        for url in urls where url.deletingLastPathComponent().standardizedFileURL.path != folder.standardizedFileURL.path || !move {
            let destination = AttachmentImporter.uniqueURL(in: folder, name: url.lastPathComponent)
            do {
                if move {
                    let wasCurrent = currentURL.map { AttachmentImporter.isInside($0, folder: url) } ?? false
                    try FileOperations.move(url, to: destination)
                    if wasCurrent, let current = currentURL {
                        currentURL = URL(fileURLWithPath: destination.path + current.path.dropFirst(url.path.count))
                    }
                    refresh(url.deletingLastPathComponent())
                } else {
                    try FileOperations.copy(url, to: destination)
                }
                changed = true
            } catch {
                present(error)
            }
        }
        refresh(folder)
        return changed
    }

    private func draggedURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}

// MARK: - Delegate

extension SidebarViewController: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        guard let node = item as? FileNode else { return false }
        return kind(of: node) == .section
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let node = item as? FileNode else { return SidebarStyle.rowHeightNote }
        return SidebarStyle.height(for: kind(of: node))
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let row = SidebarRowView(style: style)
        if let node = item as? FileNode { row.kind = kind(of: node) }
        return row
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? FileNode else { return false }
        return kind(of: node) != .section
    }

    /// Arrow keys skip section headers.
    func outlineView(_ outlineView: NSOutlineView,
                     selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        guard let row = proposed.first, proposed.count == 1,
              let node = outlineView.item(atRow: row) as? FileNode, kind(of: node) == .section else { return proposed }
        let forward = row > outlineView.selectedRow
        var candidate = row
        while candidate >= 0, candidate < outlineView.numberOfRows {
            if let other = outlineView.item(atRow: candidate) as? FileNode, kind(of: other) != .section {
                return [candidate]
            }
            candidate += forward ? 1 : -1
        }
        return outlineView.selectedRowIndexes
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode else { return nil }
        switch kind(of: node) {
        case .section:
            let cell = (outlineView.makeView(withIdentifier: SectionHeaderCellView.id, owner: self) as? SectionHeaderCellView)
                ?? SectionHeaderCellView(style: style)
            cell.configure(label: SidebarModel.sectionLabel(for: node.url, list: list, locale: locale),
                           count: SidebarModel.sectionCount(for: node.url, list: list),
                           expanded: outlineView.isItemExpanded(node))
            cell.toolTip = node.url.path
            return cell
        case .folder:
            let cell = (outlineView.makeView(withIdentifier: FolderCellView.id, owner: self) as? FolderCellView)
                ?? FolderCellView(style: style)
            cell.configure(name: SidebarModel.folderDisplayName(node.url, locale: locale),
                           count: SidebarModel.noteCount(in: node.url, list: list), symbol: "folder", isFile: false)
            cell.toolTip = node.url.path
            return cell
        case .file:
            let cell = (outlineView.makeView(withIdentifier: FolderCellView.id, owner: self) as? FolderCellView)
                ?? FolderCellView(style: style)
            let symbol: String
            switch MediaKind.of(pathExtension: node.url.pathExtension) {
            case .image: symbol = "photo"
            case .video: symbol = "film"
            case .audio: symbol = "waveform"
            case .pdf: symbol = "doc.richtext"
            case .other: symbol = "doc"
            }
            cell.configure(name: node.name, count: nil, symbol: symbol, isFile: true)
            cell.toolTip = node.url.path
            return cell
        case .note:
            let cell = (outlineView.makeView(withIdentifier: NoteCellView.id, owner: self) as? NoteCellView)
                ?? NoteCellView(style: style)
            let metadata = metadataCache.metadata(for: node.url, modified: node.modified)
            let date = metadata.map { NoteMetadata.dateLabel(for: $0.date, now: now(), calendar: calendar, locale: locale) } ?? ""
            let ext = node.url.pathExtension.lowercased() == "txt" ? "" : node.url.pathExtension
            cell.isRenaming = false
            cell.titleField.isEditable = false
            cell.configure(title: metadata?.title ?? node.name, date: date, preview: metadata?.preview ?? "", extensionBadge: ext)
            cell.toolTip = node.url.path
            return cell
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelectionCallback, let node = selectedNode, node.isMarkdown else { return }
        guard node.url.path != currentURL?.path else { return }
        delegate?.sidebar(self, didSelectNoteAt: node.url)
    }
}

// MARK: - Rename field

extension SidebarViewController: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            renameCancelled = true
            view.window?.makeFirstResponder(outlineView)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let node = renamingNode else { return }
        let title = field.stringValue
        if !renameCancelled, let message = collisionMessage(for: node, title: title) {
            // Keep the field open with the warning under it.
            showWarning(message, below: node)
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field, self.renamingNode === node else { return }
                self.view.window?.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
            return
        }
        let cancelled = renameCancelled
        renameCancelled = false
        finishRenaming(field)
        if !cancelled { commitRename(of: node, to: title) }
        // Back to writing after naming a fresh note.
        if renameReturnsToEditor, let editor = view.window?.contentViewController.flatMap(Self.firstTextView(in:)) {
            view.window?.makeFirstResponder(editor)
        } else {
            view.window?.makeFirstResponder(outlineView)
        }
        renameReturnsToEditor = false
    }

    private static func firstTextView(in controller: NSViewController) -> NSTextView? {
        var stack: [NSView] = [controller.view]
        while let view = stack.popLast() {
            if let text = view as? MarkdownTextView { return text }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
}

// MARK: - Context menu

extension SidebarViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let node = outlineView.clickedRow >= 0 ? outlineView.item(atRow: outlineView.clickedRow) as? FileNode : nil
        addNewItems(to: menu)
        if let node {
            menu.addItem(.separator())
            menu.addItem(item("Rename", #selector(renameClicked(_:)), "\r", []))
            menu.addItem(item("Show in Finder", #selector(showInFinder(_:))))
            menu.addItem(item("Move to Trash", #selector(moveToTrash(_:)), "\u{8}", [.command]))
        }
        menu.addItem(.separator())
        let byName = item("Sort by Name", #selector(sortByName(_:)))
        byName.state = sort == .name ? .on : .off
        menu.addItem(byName)
        let byDate = item("Sort by Date Modified", #selector(sortByDate(_:)))
        byDate.state = sort == .modified ? .on : .off
        menu.addItem(byDate)
        let all = item("Show All Files", #selector(toggleShowAllFiles(_:)))
        all.state = showAllFiles ? .on : .off
        menu.addItem(all)
        menu.addItem(.separator())
        menu.addItem(item("Open Folder…", #selector(addFolder(_:)), "o", [.command, .shift]))
        if let name = activeRoot?.url.lastPathComponent {
            menu.addItem(item("Remove “\(name)” from Sidebar", #selector(removeFromSidebar(_:))))
        }
    }
}

/// Coordinated file operations, so an open note follows its file when it is
/// renamed or moved (NSDocument is a file presenter).
@MainActor
enum FileOperations {
    static func move(_ source: URL, to destination: URL) throws {
        FolderAccess.shared.activateGrant(for: source.deletingLastPathComponent())
        FolderAccess.shared.activateGrant(for: destination.deletingLastPathComponent())
        var coordinationError: NSError?
        var moveError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: source, options: .forMoving,
                               writingItemAt: destination, options: .forReplacing,
                               error: &coordinationError) { from, to in
            do {
                coordinator.item(at: from, willMoveTo: to)
                try FileManager.default.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
            } catch {
                moveError = error
            }
        }
        if let error = coordinationError ?? moveError.map({ $0 as NSError }) { throw error }
    }

    static func copy(_ source: URL, to destination: URL) throws {
        FolderAccess.shared.activateGrant(for: destination.deletingLastPathComponent())
        try FileManager.default.copyItem(at: source, to: destination)
    }

    static func trash(_ url: URL) throws {
        FolderAccess.shared.activateGrant(for: url.deletingLastPathComponent())
        var coordinationError: NSError?
        var trashError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forDeleting,
                                                         error: &coordinationError) { target in
            do {
                try FileManager.default.trashItem(at: target, resultingItemURL: nil)
            } catch {
                trashError = error
            }
        }
        if let error = coordinationError ?? trashError.map({ $0 as NSError }) { throw error }
    }
}

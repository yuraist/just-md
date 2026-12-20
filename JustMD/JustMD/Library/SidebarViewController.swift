import AppKit

/// One file or folder in the sidebar tree. Nodes are reused across reloads
/// (looked up by path), so expansion and selection survive disk changes.
@MainActor
final class FileNode: NSObject {
    let url: URL
    let isDirectory: Bool
    let isRoot: Bool
    weak var parent: FileNode?
    /// nil until the folder is first expanded.
    var children: [FileNode]?

    init(url: URL, isDirectory: Bool, isRoot: Bool = false, parent: FileNode? = nil) {
        self.url = url.standardizedFileURL
        self.isDirectory = isDirectory
        self.isRoot = isRoot
        self.parent = parent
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

/// The folder sidebar: library folders and everything inside them, exactly
/// as on disk. Supports new notes, journal entries and folders, rename,
/// move (drag and drop, also from Finder), Show in Finder and Move to Trash.
@MainActor
final class SidebarViewController: NSViewController {

    weak var delegate: SidebarViewControllerDelegate?

    private let outlineView = NSOutlineView()
    private let scrollView = NSScrollView()
    private let emptyView = NSStackView()
    private var roots: [FileNode] = []
    private var nodes: [String: FileNode] = [:]
    private var suppressSelectionCallback = false
    /// The note shown in this window, kept selected.
    private var currentURL: URL?

    private static let showAllKey = "com.justmd.sidebar.showAllFiles"
    private static let sortKey = "com.justmd.sidebar.sort"
    private static let columnID = NSUserInterfaceItemIdentifier("name")
    private static let cellID = NSUserInterfaceItemIdentifier("FileCell")

    private var showAllFiles: Bool {
        get { UserDefaults.standard.bool(forKey: Self.showAllKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.showAllKey); reloadAll() }
    }

    private var sort: LibraryListing.Sort {
        get { LibraryListing.Sort(rawValue: UserDefaults.standard.string(forKey: Self.sortKey) ?? "") ?? .name }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.sortKey); reloadAll() }
    }

    // MARK: View

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 600))

        let column = NSTableColumn(identifier: Self.columnID)
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.rowSizeStyle = .default
        outlineView.floatsGroupRows = false
        outlineView.indentationPerLevel = 12
        outlineView.autoresizesOutlineColumn = false
        outlineView.allowsMultipleSelection = false
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.doubleAction = #selector(doubleClicked(_:))
        outlineView.autosaveName = "com.justmd.sidebar.outline"
        outlineView.autosaveExpandedItems = true
        outlineView.registerForDraggedTypes([.fileURL])
        outlineView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outlineView.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        outlineView.menu = menu
        outlineView.setAccessibilityLabel("Files")

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollView)

        // Empty state: no folders yet.
        let title = NSTextField(labelWithString: "No folders yet")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .secondaryLabelColor
        let body = NSTextField(wrappingLabelWithString: "Open a folder to see its notes here, just as they are on disk.")
        body.font = .systemFont(ofSize: 12)
        body.textColor = .tertiaryLabelColor
        body.alignment = .center
        let open = NSButton(title: "Open Folder…", target: self, action: #selector(addFolder(_:)))
        open.bezelStyle = .rounded
        emptyView.orientation = .vertical
        emptyView.alignment = .centerX
        emptyView.spacing = 8
        emptyView.addArrangedSubview(title)
        emptyView.addArrangedSubview(body)
        emptyView.addArrangedSubview(open)
        emptyView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyView)

        // Bottom bar.
        let newButton = NSPopUpButton(frame: .zero, pullsDown: true)
        newButton.isBordered = false
        newButton.translatesAutoresizingMaskIntoConstraints = false
        let newMenu = newButton.menu ?? NSMenu()
        let plus = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        plus.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New")
        newMenu.addItem(plus)
        newMenu.addItem(withTitle: "New Note", action: #selector(newNote(_:)), keyEquivalent: "").target = self
        newMenu.addItem(withTitle: "New Journal Entry", action: #selector(newJournalEntry(_:)), keyEquivalent: "").target = self
        newMenu.addItem(withTitle: "New Folder", action: #selector(newFolder(_:)), keyEquivalent: "").target = self
        newMenu.addItem(.separator())
        newMenu.addItem(withTitle: "Open Folder…", action: #selector(addFolder(_:)), keyEquivalent: "").target = self
        newButton.menu = newMenu
        (newButton.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        newButton.toolTip = "New note, journal entry or folder"
        container.addSubview(newButton)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: newButton.topAnchor, constant: -4),
            newButton.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            newButton.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
            newButton.widthAnchor.constraint(equalToConstant: 36),
            emptyView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            emptyView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            emptyView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
        ])
        view = container

        NotificationCenter.default.addObserver(self, selector: #selector(rootsDidChange),
                                               name: LibraryStore.rootsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(contentsDidChange(_:)),
                                               name: LibraryStore.contentsDidChangeNotification, object: nil)
        rebuildRoots()
    }

    // MARK: Model

    private func rebuildRoots() {
        let urls = LibraryStore.shared.roots
        roots = urls.map { url in
            if let existing = nodes[url.standardizedFileURL.path], existing.isRoot { return existing }
            let node = FileNode(url: url, isDirectory: true, isRoot: true)
            nodes[node.url.path] = node
            return node
        }
        emptyView.isHidden = !roots.isEmpty
        scrollView.isHidden = roots.isEmpty
        outlineView.reloadData()
        // Roots start expanded the first time they appear.
        for root in roots where root.children == nil {
            outlineView.expandItem(root)
        }
        reveal(currentURL)
    }

    private func children(of node: FileNode) -> [FileNode] {
        if let children = node.children { return children }
        return loadChildren(of: node)
    }

    @discardableResult
    private func loadChildren(of node: FileNode) -> [FileNode] {
        let entries = LibraryListing.entries(in: node.url, showAllFiles: showAllFiles, sort: sort)
        let children = entries.map { entry -> FileNode in
            let path = entry.url.standardizedFileURL.path
            if let existing = nodes[path], existing.isDirectory == entry.isDirectory, !existing.isRoot {
                existing.parent = node
                return existing
            }
            let child = FileNode(url: entry.url, isDirectory: entry.isDirectory, parent: node)
            nodes[path] = child
            return child
        }
        node.children = children
        return children
    }

    private func reloadAll() {
        for node in nodes.values where node.children != nil { loadChildren(of: node) }
        outlineView.reloadData()
        reveal(currentURL)
    }

    @objc private func rootsDidChange() {
        rebuildRoots()
    }

    @objc private func contentsDidChange(_ note: Notification) {
        let paths = (note.userInfo?["paths"] as? [String]) ?? []
        var touched: [FileNode] = []
        for raw in paths {
            var path = URL(fileURLWithPath: raw).standardizedFileURL.path
            // Walk up to the nearest folder we have listed.
            while true {
                if let node = nodes[path], node.isDirectory, node.children != nil {
                    touched.append(node)
                    break
                }
                let parent = (path as NSString).deletingLastPathComponent
                if parent == path || parent.isEmpty { break }
                path = parent
            }
        }
        guard !touched.isEmpty else { return }
        let selected = selectedNode?.url
        suppressSelectionCallback = true
        for node in Set(touched) {
            loadChildren(of: node)
            outlineView.reloadItem(node, reloadChildren: true)
        }
        if let selected, let node = nodes[selected.path] {
            let row = outlineView.row(forItem: node)
            if row >= 0 { outlineView.selectRowIndexes([row], byExtendingSelection: false) }
        }
        suppressSelectionCallback = false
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
    /// the clicked/selected file, or the first library folder.
    private var targetFolder: URL? {
        if let node = targetNode {
            return node.isDirectory ? node.url : node.url.deletingLastPathComponent()
        }
        if let currentURL, LibraryStore.shared.root(containing: currentURL) != nil {
            return currentURL.deletingLastPathComponent()
        }
        return LibraryStore.shared.roots.first
    }

    // MARK: Selection

    /// Selects `url` (expanding its folders) without opening it again.
    func reveal(_ url: URL?) {
        currentURL = url?.standardizedFileURL
        guard isViewLoaded else { return }
        suppressSelectionCallback = true
        defer { suppressSelectionCallback = false }
        guard let url = currentURL, let root = roots.first(where: { AttachmentImporter.isInside(url, folder: $0.url) }) else {
            outlineView.deselectAll(nil)
            return
        }
        // Expand each folder on the way down.
        var node = root
        let remaining = url.pathComponents.dropFirst(root.url.pathComponents.count)
        for component in remaining {
            outlineView.expandItem(node)
            guard let next = children(of: node).first(where: { $0.url.lastPathComponent == component }) else { break }
            node = next
        }
        let row = outlineView.row(forItem: node)
        if row >= 0 {
            outlineView.selectRowIndexes([row], byExtendingSelection: false)
            outlineView.scrollRowToVisible(row)
        }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard let node = outlineView.item(atRow: outlineView.clickedRow) as? FileNode else { return }
        if node.isDirectory {
            if outlineView.isItemExpanded(node) { outlineView.collapseItem(node) } else { outlineView.expandItem(node) }
        } else if !node.isMarkdown {
            NSWorkspace.shared.open(node.url)
        }
    }

    // MARK: Actions

    @objc func addFolder(_ sender: Any?) {
        LibraryStore.shared.chooseFolder(from: view.window) { [weak self] url in
            guard let self, let url else { return }
            if let node = self.nodes[url.standardizedFileURL.path] { self.outlineView.expandItem(node) }
        }
    }

    @objc func newNote(_ sender: Any?) {
        guard let folder = targetFolder else { addFolder(sender); return }
        let url = AttachmentImporter.uniqueURL(in: folder, name: "Untitled.md")
        create(url, contents: "") { [weak self] in
            self?.beginRenaming(url)
        }
    }

    @objc func newJournalEntry(_ sender: Any?) {
        guard let folder = targetFolder else { addFolder(sender); return }
        let entry = LibraryListing.journalEntry(for: Date())
        let url = folder.appendingPathComponent(entry.fileName)
        if FileManager.default.fileExists(atPath: url.path) {
            delegate?.sidebar(self, didSelectNoteAt: url)
            return
        }
        create(url, contents: "# \(entry.heading)\n\n", completion: nil)
    }

    @objc func newFolder(_ sender: Any?) {
        guard let parent = targetFolder else { addFolder(sender); return }
        let url = AttachmentImporter.uniqueURL(in: parent, name: "New Folder")
        do {
            FolderAccess.shared.activateGrant(for: parent)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            refresh(parent)
            beginRenaming(url)
        } catch {
            present(error)
        }
    }

    private func create(_ url: URL, contents: String, completion: (() -> Void)?) {
        do {
            FolderAccess.shared.activateGrant(for: url.deletingLastPathComponent())
            try contents.write(to: url, atomically: true, encoding: .utf8)
            refresh(url.deletingLastPathComponent())
            delegate?.sidebar(self, didSelectNoteAt: url)
            completion?()
        } catch {
            present(error)
        }
    }

    /// Re-lists `folder` right away (FSEvents follows a moment later).
    private func refresh(_ folder: URL) {
        guard let node = nodes[folder.standardizedFileURL.path] else { return }
        loadChildren(of: node)
        suppressSelectionCallback = true
        outlineView.reloadItem(node, reloadChildren: true)
        outlineView.expandItem(node)
        suppressSelectionCallback = false
        reveal(currentURL)
    }

    private func beginRenaming(_ url: URL) {
        guard let node = nodes[url.standardizedFileURL.path] else { return }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        outlineView.scrollRowToVisible(row)
        if let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
           let field = cell.textField {
            field.isEditable = true
            view.window?.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }
    }

    @objc private func renameClicked(_ sender: Any?) {
        guard let node = targetNode, !node.isRoot else { return }
        beginRenaming(node.url)
    }

    @objc private func showInFinder(_ sender: Any?) {
        guard let node = targetNode else { return }
        NSWorkspace.shared.activateFileViewerSelecting([node.url])
    }

    @objc private func moveToTrash(_ sender: Any?) {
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
        guard let node = targetNode, node.isRoot else { return }
        LibraryStore.shared.remove(node.url)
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

    // MARK: Rename commit

    fileprivate func commitRename(of node: FileNode, to title: String) {
        guard let name = LibraryListing.fileName(forRenaming: node.url, to: title),
              name != node.url.lastPathComponent else { return }
        let destination = node.url.deletingLastPathComponent().appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: destination.path)
                || destination.path.lowercased() == node.url.path.lowercased() else {
            NSSound.beep()
            return
        }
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
}

// MARK: - Data source

extension SidebarViewController: NSOutlineViewDataSource {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? FileNode else { return roots.count }
        return node.isDirectory ? children(of: node).count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? FileNode else { return roots[index] }
        return children(of: node)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileNode)?.isDirectory ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, persistentObjectForItem item: Any?) -> Any? {
        (item as? FileNode)?.url.path
    }

    func outlineView(_ outlineView: NSOutlineView, itemForPersistentObject object: Any) -> Any? {
        guard let path = object as? String else { return nil }
        if let node = nodes[path] { return node }
        // Load the folders on the way so the node exists.
        guard let root = roots.first(where: { AttachmentImporter.isInside(URL(fileURLWithPath: path), folder: $0.url) })
        else { return nil }
        var node = root
        for component in URL(fileURLWithPath: path).pathComponents.dropFirst(root.url.pathComponents.count) {
            guard let next = children(of: node).first(where: { $0.url.lastPathComponent == component }) else { return nil }
            node = next
        }
        return node
    }

    // Drag out (to other folders, Finder, or the editor to link a file).
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? FileNode, !node.isRoot else { return nil }
        return node.url as NSURL
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard var target = item as? FileNode else { return [] }
        if !target.isDirectory {
            guard let parent = target.parent else { return [] }
            target = parent
            outlineView.setDropItem(parent, dropChildIndex: NSOutlineViewDropOnItemIndex)
        } else if index != NSOutlineViewDropOnItemIndex {
            outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        }
        let urls = draggedURLs(info)
        guard !urls.isEmpty else { return [] }
        // No dropping a folder into itself.
        if urls.contains(where: { AttachmentImporter.isInside(target.url, folder: $0) }) { return [] }
        let local = urls.allSatisfy { LibraryStore.shared.root(containing: $0) != nil }
        if local, !NSEvent.modifierFlags.contains(.option) { return .move }
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        guard let target = item as? FileNode, target.isDirectory else { return false }
        let urls = draggedURLs(info)
        let move = info.draggingSourceOperationMask.contains(.move)
            && urls.allSatisfy { LibraryStore.shared.root(containing: $0) != nil }
            && !NSEvent.modifierFlags.contains(.option)
        var changed = false
        for url in urls where url.deletingLastPathComponent().standardizedFileURL.path != target.url.path || !move {
            let destination = AttachmentImporter.uniqueURL(in: target.url, name: url.lastPathComponent)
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
        refresh(target.url)
        return changed
    }

    private func draggedURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}

// MARK: - Delegate

extension SidebarViewController: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode else { return nil }
        let cell = (outlineView.makeView(withIdentifier: Self.cellID, owner: self) as? NSTableCellView) ?? makeCell()
        cell.textField?.stringValue = node.name
        cell.textField?.isEditable = false
        cell.textField?.delegate = self
        cell.textField?.textColor = (node.isDirectory || node.isMarkdown) ? .labelColor : .secondaryLabelColor
        cell.textField?.font = node.isRoot ? .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold) : .systemFont(ofSize: NSFont.systemFontSize)
        let symbol: String
        if node.isRoot { symbol = "books.vertical" }
        else if node.isDirectory { symbol = "folder" }
        else if node.isMarkdown { symbol = "doc.text" }
        else {
            switch MediaKind.of(pathExtension: node.url.pathExtension) {
            case .image: symbol = "photo"
            case .video: symbol = "film"
            case .audio: symbol = "waveform"
            case .pdf: symbol = "doc.richtext"
            case .other: symbol = "doc"
            }
        }
        cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        cell.imageView?.contentTintColor = node.isDirectory ? .controlAccentColor : .secondaryLabelColor
        cell.toolTip = node.url.path
        return cell
    }

    private func makeCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.cellID
        let image = NSImageView()
        image.translatesAutoresizingMaskIntoConstraints = false
        image.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let text = NSTextField(labelWithString: "")
        text.translatesAutoresizingMaskIntoConstraints = false
        text.lineBreakMode = .byTruncatingMiddle
        text.cell?.usesSingleLineMode = true
        text.focusRingType = .none
        cell.addSubview(image)
        cell.addSubview(text)
        cell.imageView = image
        cell.textField = text
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 18),
            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelectionCallback, let node = selectedNode, node.isMarkdown else { return }
        guard node.url.path != currentURL?.path else { return }
        delegate?.sidebar(self, didSelectNoteAt: node.url)
    }
}

// MARK: - Rename field

extension SidebarViewController: NSTextFieldDelegate {
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        field.isEditable = false
        let row = outlineView.row(for: field)
        guard row >= 0, let node = outlineView.item(atRow: row) as? FileNode else { return }
        let title = field.stringValue
        field.stringValue = node.name
        commitRename(of: node, to: title)
        // Back to writing after naming a fresh note.
        if let editor = view.window?.contentViewController.flatMap(Self.firstTextView(in:)) {
            view.window?.makeFirstResponder(editor)
        }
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
        func add(_ title: String, _ action: Selector) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        let node = outlineView.clickedRow >= 0 ? outlineView.item(atRow: outlineView.clickedRow) as? FileNode : nil
        add("New Note", #selector(newNote(_:)))
        add("New Journal Entry", #selector(newJournalEntry(_:)))
        add("New Folder", #selector(newFolder(_:)))
        if let node {
            menu.addItem(.separator())
            if !node.isRoot { add("Rename", #selector(renameClicked(_:))) }
            add("Show in Finder", #selector(showInFinder(_:)))
            if node.isRoot {
                add("Remove from Sidebar", #selector(removeFromSidebar(_:)))
            } else {
                add("Move to Trash", #selector(moveToTrash(_:)))
            }
        }
        menu.addItem(.separator())
        let byName = NSMenuItem(title: "Sort by Name", action: #selector(sortByName(_:)), keyEquivalent: "")
        byName.target = self
        byName.state = sort == .name ? .on : .off
        menu.addItem(byName)
        let byDate = NSMenuItem(title: "Sort by Date Modified", action: #selector(sortByDate(_:)), keyEquivalent: "")
        byDate.target = self
        byDate.state = sort == .modified ? .on : .off
        menu.addItem(byDate)
        let all = NSMenuItem(title: "Show All Files", action: #selector(toggleShowAllFiles(_:)), keyEquivalent: "")
        all.target = self
        all.state = showAllFiles ? .on : .off
        menu.addItem(all)
        menu.addItem(.separator())
        add("Open Folder…", #selector(addFolder(_:)))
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

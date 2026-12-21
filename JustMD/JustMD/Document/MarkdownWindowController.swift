import AppKit

/// A writing window: the folder sidebar on the left and the note on the
/// right. Choosing another note in the sidebar swaps the document shown in
/// this window (the previous one is saved and closed), so browsing a folder
/// doesn't pile up windows. A window can also show no note yet (after Open
/// Folder…), with the sidebar ready to pick one.
final class MarkdownWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {

    private static let readToggleID = NSToolbarItem.Identifier("com.justmd.readToggle")
    private static let sidebarVisibleKey = "com.justmd.sidebarVisible"

    /// Top-left of the most recently placed document window; each new window
    /// cascades from it instead of landing exactly on top of the last one.
    private static var nextCascadePoint = NSPoint.zero

    /// Windows without a document have no owner to keep them alive.
    private static var openControllers: Set<MarkdownWindowController> = []

    private let splitViewController = NSSplitViewController()
    private let sidebar = SidebarViewController()
    private var sidebarItem: NSSplitViewItem!
    private var contentItem: NSSplitViewItem!

    /// The editor of the note shown, if any.
    private(set) var documentViewController: DocumentViewController?

    convenience init(document: MarkdownDocument) {
        self.init(markdownDocument: document)
    }

    init(markdownDocument document: MarkdownDocument?) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .visible
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 480, height: 320)
        window.center()
        Self.nextCascadePoint = window.cascadeTopLeft(from: Self.nextCascadePoint)
        super.init(window: window)
        window.delegate = self

        sidebar.delegate = self
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 240
        sidebarItem.maximumThickness = 420
        sidebarItem.canCollapse = true
        sidebarItem.isCollapsed = UserDefaults.standard.object(forKey: Self.sidebarVisibleKey) as? Bool == false
        splitViewController.addSplitViewItem(sidebarItem)

        let placeholder = EmptyNoteViewController()
        contentItem = NSSplitViewItem(viewController: placeholder)
        contentItem.minimumThickness = 320
        splitViewController.addSplitViewItem(contentItem)
        let hasSavedWidth = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames com.justmd.split") != nil
        splitViewController.splitView.autosaveName = "com.justmd.split"
        self.contentViewController = splitViewController
        if !hasSavedWidth {
            // Design B: 310 pt by default; the autosave keeps the user's width after that.
            splitViewController.splitView.layoutSubtreeIfNeeded()
            splitViewController.splitView.setPosition(310, ofDividerAt: 0)
        }

        let toolbar = NSToolbar(identifier: "com.justmd.document-toolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        if let document {
            install(document)
        } else {
            window.title = "JustMD"
        }
        Self.openControllers.insert(self)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(readModeDidChange(_:)),
            name: DocumentViewController.readModeDidChangeNotification,
            object: nil
        )
        // Adding or removing a library folder changes the subtitle (and,
        // for a note that joins a library, the title).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(libraryRootsDidChange(_:)),
            name: LibraryStore.rootsDidChangeNotification,
            object: nil
        )
    }

    @objc private func libraryRootsDidChange(_ note: Notification) {
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// A window with only the sidebar, for browsing a folder.
    @discardableResult
    static func showLibraryWindow() -> MarkdownWindowController {
        let controller = MarkdownWindowController(markdownDocument: nil)
        controller.showWindow(nil)
        return controller
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        // A document on screen is what the Welcome window exists to produce;
        // keep it from lingering behind the editor.
        if let welcome = WelcomeWindowController.shared.window, welcome.isVisible {
            welcome.orderOut(nil)
        }
    }

    override func windowTitle(forDocumentDisplayName displayName: String) -> String {
        (displayName as NSString).deletingPathExtension
    }

    func windowWillClose(_ notification: Notification) {
        UserDefaults.standard.set(!sidebarItem.isCollapsed, forKey: Self.sidebarVisibleKey)
        if let url = (document as? NSDocument)?.fileURL { NoteMetadataCache.shared.setLive(nil, for: url) }
        Self.openControllers.remove(self)
    }

    // MARK: - Title

    /// The note's title (its first heading) while it is being edited.
    private var liveTitle: String?

    override func synchronizeWindowTitleWithDocumentName() {
        super.synchronizeWindowTitleWithDocumentName()
        updateTitle()
    }

    /// Title: the note's title. Subtitle: its folder inside the library,
    /// e.g. "Journal/2026/12" (none at the top level or outside the library).
    private func updateTitle() {
        guard let window, let document = document as? MarkdownDocument else { return }
        let parts = Self.titleParts(for: document.fileURL, text: document.text, liveTitle: liveTitle,
                                    library: LibraryStore.shared)
        window.title = parts.title.isEmpty ? (document.displayName as NSString).deletingPathExtension : parts.title
        window.subtitle = parts.subtitle
    }

    static func titleParts(for url: URL?, text: String, liveTitle: String?, library: LibraryStore) -> (title: String, subtitle: String) {
        guard let url else { return ("", "") }
        guard let root = library.root(containing: url) else {
            return (LibraryListing.displayName(for: url, isDirectory: false), "")
        }
        let title = liveTitle ?? NoteMetadata.parse(text, url: url, modified: Date()).title
        let folder = url.deletingLastPathComponent().standardizedFileURL.pathComponents
        let rootComponents = root.standardizedFileURL.pathComponents
        let relative = folder.dropFirst(rootComponents.count).joined(separator: "/")
        return (title, relative)
    }

    /// The open note's text changed (debounced): refresh its row and the title.
    func noteTextDidChange(_ controller: DocumentViewController) {
        guard controller === documentViewController, let url = controller.document.fileURL else {
            updateTitle()
            return
        }
        let metadata = NoteMetadata.parse(controller.document.text, url: url, modified: Date())
        NoteMetadataCache.shared.setLive(metadata, for: url)
        liveTitle = metadata.title
        updateTitle()
    }

    // MARK: - Showing a note

    private func install(_ document: MarkdownDocument) {
        let controller = DocumentViewController(document: document)
        _ = controller.view
        documentViewController = controller
        let item = NSSplitViewItem(viewController: controller)
        item.minimumThickness = 320
        splitViewController.removeSplitViewItem(contentItem)
        splitViewController.addSplitViewItem(item)
        contentItem = item
        sidebar.reveal(document.fileURL)
        window?.makeFirstResponder(controller.textView)
        updateToolbar()
    }

    /// Shows the note at `url` in this window, unless another window already
    /// has it open (then that window comes forward).
    func openNote(at url: URL) {
        let controller = NSDocumentController.shared
        if let existing = controller.document(for: url) {
            if existing === document { return }
            if let other = existing.windowControllers.first(where: { $0 !== self }) {
                other.showWindow(nil)
                sidebar.reveal((document as? NSDocument)?.fileURL)
                return
            }
        }
        controller.openDocument(withContentsOf: url, display: false) { [weak self] document, _, error in
            guard let self else { return }
            if let error {
                self.presentError(error)
                return
            }
            guard let markdown = document as? MarkdownDocument else { return }
            self.switchTo(markdown)
        }
    }

    private func switchTo(_ newDocument: MarkdownDocument) {
        if let other = newDocument.windowControllers.first(where: { $0 !== self }) {
            other.showWindow(nil)
            return
        }
        let old = document as? MarkdownDocument
        if let url = old?.fileURL { NoteMetadataCache.shared.setLive(nil, for: url) }
        liveTitle = nil
        old?.removeWindowController(self)
        newDocument.addWindowController(self)
        install(newDocument)
        synchronizeWindowTitleWithDocumentName()
        if let old, old.windowControllers.isEmpty {
            Self.closeDetached(old)
        }
    }

    /// Saves (autosave in place) and closes a note no window shows anymore.
    /// An untitled note with text gets its own window instead of vanishing.
    private static func closeDetached(_ document: MarkdownDocument) {
        if document.fileURL == nil {
            if document.text.isEmpty {
                document.close()
            } else {
                document.makeWindowControllers()
                document.showWindows()
            }
            return
        }
        if document.hasUnautosavedChanges || document.isDocumentEdited {
            document.autosave(withImplicitCancellability: false) { _ in
                document.close()
            }
        } else {
            document.close()
        }
    }

    // MARK: - Sidebar

    @objc func toggleLibrarySidebar(_ sender: Any?) {
        sidebarItem.animator().isCollapsed.toggle()
    }

    @objc func newNoteInLibrary(_ sender: Any?) {
        if sidebarItem.isCollapsed { sidebarItem.isCollapsed = false }
        sidebar.newNote(sender)
    }

    @objc func newJournalEntry(_ sender: Any?) {
        if sidebarItem.isCollapsed { sidebarItem.isCollapsed = false }
        sidebar.newJournalEntry(sender)
    }

    @objc func newFolderInLibrary(_ sender: Any?) {
        if sidebarItem.isCollapsed { sidebarItem.isCollapsed = false }
        sidebar.newFolder(sender)
    }

    @objc func openFolderInSidebar(_ sender: Any?) {
        if sidebarItem.isCollapsed { sidebarItem.isCollapsed = false }
        sidebar.addFolder(sender)
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, Self.readToggleID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard itemIdentifier == Self.readToggleID else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.isBordered = true
        item.action = #selector(DocumentViewController.toggleReadMode(_:))
        item.target = nil
        configure(item, isReadMode: false)
        return item
    }

    @objc private func readModeDidChange(_ note: Notification) {
        guard let vc = note.object as? DocumentViewController, vc === documentViewController else { return }
        updateToolbar()
    }

    private func updateToolbar() {
        guard let item = window?.toolbar?.items.first(where: { $0.itemIdentifier == Self.readToggleID }) else { return }
        configure(item, isReadMode: documentViewController?.isReadMode ?? false)
    }

    private func configure(_ item: NSToolbarItem, isReadMode: Bool) {
        item.label = isReadMode ? "Edit" : "Read"
        item.toolTip = isReadMode ? "Back to editing (⇧⌘E)" : "Reading mode (⇧⌘E)"
        item.image = NSImage(
            systemSymbolName: isReadMode ? "pencil" : "book",
            accessibilityDescription: item.label
        )
    }
}

extension MarkdownWindowController: SidebarViewControllerDelegate {
    func sidebar(_ sidebar: SidebarViewController, didSelectNoteAt url: URL) {
        openNote(at: url)
    }

    func sidebar(_ sidebar: SidebarViewController, willRemoveItemsAt urls: [URL]) {
        // Close notes that are about to go to the Trash.
        for document in NSDocumentController.shared.documents {
            guard let fileURL = document.fileURL,
                  urls.contains(where: { AttachmentImporter.isInside(fileURL, folder: $0) }) else { continue }
            if document === self.document {
                document.removeWindowController(self)
                showEmptyState()
                synchronizeWindowTitleWithDocumentName()
            }
            document.close()
        }
    }

    private func showEmptyState() {
        documentViewController = nil
        let item = NSSplitViewItem(viewController: EmptyNoteViewController())
        splitViewController.removeSplitViewItem(contentItem)
        splitViewController.addSplitViewItem(item)
        contentItem = item
        window?.title = "JustMD"
        window?.subtitle = ""
    }
}

extension MarkdownWindowController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleLibrarySidebar(_:)) {
            menuItem.title = sidebarItem.isCollapsed ? "Show Sidebar" : "Hide Sidebar"
        }
        return true
    }
}

/// Shown in a window that has no note open yet.
final class EmptyNoteViewController: NSViewController {
    override func loadView() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        let label = NSTextField(labelWithString: "Choose a note in the sidebar, or create one with the + button.")
        label.textColor = .tertiaryLabelColor
        label.font = .systemFont(ofSize: 14)
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        self.view = view
    }
}

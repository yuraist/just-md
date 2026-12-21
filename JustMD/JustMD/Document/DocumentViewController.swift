import AppKit

@MainActor
final class DocumentViewController: NSViewController {
    let document: MarkdownDocument
    private let storage = MarkdownTextStorage()
    private let parser = MarkdownParser()
    private(set) var textView: MarkdownTextView?
    private var scrollView: NSScrollView?

    /// Renders the document for printing.
    private lazy var readRenderer = MarkdownReadRenderer(codeHighlighter: readCodeHighlighter)
    private let readCodeHighlighter = CodeBlockHighlighter()

    init(document: MarkdownDocument) {
        self.document = document
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var appearanceObservation: NSKeyValueObservation?

    deinit {
        NotificationCenter.default.removeObserver(self)
        // NSKeyValueObservation auto-invalidates on deallocation; no manual
        // invalidate() call here because Swift 6 treats the deinit as
        // nonisolated and can't touch main-actor properties.
    }

    override func loadView() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true

        let highlighter = SyntaxHighlighter(parser: parser)
        highlighter.codeHighlighter = CodeBlockHighlighter()
        storage.highlighter = highlighter
        storage.highlightContext = makeContext()

        let textView = MarkdownTextView(storage: storage)
        textView.documentURLProvider = { [weak document] in document?.fileURL }
        textView.blockRenderer.context = storage.highlightContext
        if let folder = document.fileURL?.deletingLastPathComponent() {
            FolderAccess.shared.activateGrant(for: folder)
        }
        textView.frame = scroll.contentView.bounds
        textView.minSize = NSSize(width: 0, height: scroll.contentView.bounds.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        scroll.documentView = textView

        // Load document text into storage. Apply highlighting synchronously so
        // the file renders fully styled on first paint — the 200ms debounce
        // would otherwise cause a visible blank flash on open.
        if !document.text.isEmpty {
            storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: document.text)
            storage.applyHighlightingNow()
        }

        // Forward storage edits back to document.text + change count.
        storage.delegate = self

        self.textView = textView
        self.scrollView = scroll
        self.view = scroll

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(preferencesDidChange),
            name: PreferencesStore.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(documentDidReload(_:)),
            name: MarkdownDocument.didReloadNotification,
            object: document
        )
        // Re-render when the effective appearance flips (system dark-mode toggle
        // or user-chosen "Follow System"). KVO is the simplest path because
        // `viewDidChangeEffectiveAppearance` is declared on `NSView`, not on
        // `NSViewController`.
        appearanceObservation = textView.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                self?.rebuildContext()
            }
        }
        // Reading width is a horizontal inset that depends on the window width.
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(contentFrameDidChange),
            name: NSView.frameDidChangeNotification,
            object: scroll.contentView
        )

        rebuildContext()
        updateStatistics()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateStatistics()
    }

    // MARK: - Word count

    private var statisticsWork: DispatchWorkItem?

    fileprivate func scheduleStatisticsUpdate() {
        statisticsWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.updateStatistics() }
        statisticsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Tells the window the note changed, so the sidebar row and the window
    /// title follow the first heading without waiting for a save.
    private func updateStatistics() {
        guard let controller = view.window?.windowController as? MarkdownWindowController else { return }
        controller.noteTextDidChange(self)
    }

    @objc private func contentFrameDidChange() {
        applyReadingWidth()
    }

    /// Centers the text column: the "Reading width" preference caps the line
    /// length, and any extra window width becomes symmetric side margins.
    private func applyReadingWidth() {
        guard let scrollView else { return }
        let available = scrollView.contentView.bounds.width
        let target = CGFloat(PreferencesStore.shared.readingWidth)
        let side = max(Self.minimumSideInset, ((available - target) / 2).rounded(.down))
        if let view = textView, view.textContainerInset.width != side {
            view.textContainerInset = NSSize(width: side, height: Self.topInset)
        }
    }

    static let minimumSideInset: CGFloat = 40
    static let topInset: CGFloat = 32

    @objc private func preferencesDidChange() {
        rebuildContext()
    }

    @objc private func documentDidReload(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let newText = self.document.text
            let currentLen = self.storage.length
            // Direct storage replacement: bypasses the text view's
            // shouldChangeText/didChangeText, so nothing lands on the undo
            // stack and the document stays clean after the reload.
            self.storage.replaceCharacters(
                in: NSRange(location: 0, length: currentLen),
                with: newText
            )
            self.storage.applyHighlightingNow()
            // A reload is not undoable and must not leave stale undo entries
            // that would re-apply pre-reload text.
            self.document.undoManager?.removeAllActions()
        }
    }

    /// The document rendered for display-only use (printing).
    func renderedDocument(context: HighlightContext) -> NSAttributedString {
        let folder = document.fileURL?.deletingLastPathComponent()
        if let folder {
            // Sibling images need the folder's security scope open before
            // NSImage(contentsOf:) can read them.
            FolderAccess.shared.activateGrant(for: folder)
        }
        return readRenderer.render(document.text, context: context, baseURL: folder)
    }

    // MARK: - Printing

    /// A text view laid out at `pageWidth` for `NSPrintOperation`, in a
    /// print-safe palette (dark text on white regardless of the theme).
    func makePrintView(pageWidth: CGFloat) -> NSView {
        let prefs = PreferencesStore.shared
        let size = CGFloat(prefs.fontSize)
        let context = HighlightContext(
            baseFont: PreferencesStore.nsFont(family: prefs.fontFamily, size: size),
            textColor: .black,
            secondaryColor: NSColor(white: 0.45, alpha: 1),
            accentColor: NSColor(srgbRed: 0, green: 0.3, blue: 0.7, alpha: 1),
            codeFont: PreferencesStore.nsFont(family: .mono, size: max(10, size * 0.92)),
            codeBackground: NSColor(white: 0.94, alpha: 1),
            lineHeightMultiple: CGFloat(prefs.lineHeight)
        )
        let printStorage = NSTextStorage()
        let layoutManager = MarkdownLayoutManager()
        printStorage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: pageWidth, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: pageWidth, height: 10), textContainer: container)
        view.isEditable = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.maxSize = NSSize(width: pageWidth, height: CGFloat.greatestFiniteMagnitude)
        printStorage.setAttributedString(renderedDocument(context: context))
        layoutManager.ensureLayout(for: container)
        view.sizeToFit()
        return view
    }

    private func rebuildContext() {
        let prefs = PreferencesStore.shared
        let themeStore = ThemeStore()
        let theme = themeStore.loadAll().first(where: { $0.id == prefs.themeId })
            ?? BuiltinThemes.all.first
            ?? BuiltinThemes.all.first!
        let palette = activePalette(for: theme)

        let size = CGFloat(prefs.fontSize)
        let baseFont = PreferencesStore.nsFont(family: prefs.fontFamily, size: size)
        let codeFont = PreferencesStore.nsFont(family: .mono, size: max(10, size * 0.92))

        storage.highlightContext = HighlightContext(
            baseFont: baseFont,
            textColor: NSColor.fromHex(palette.text) ?? .labelColor,
            secondaryColor: NSColor.fromHex(palette.secondary) ?? .secondaryLabelColor,
            accentColor: NSColor.fromHex(palette.accent) ?? .controlAccentColor,
            codeFont: codeFont,
            codeBackground: NSColor.fromHex(palette.codeBackground) ?? NSColor(white: 0.95, alpha: 1),
            lineHeightMultiple: CGFloat(prefs.lineHeight)
        )
        if let bg = NSColor.fromHex(palette.background) {
            textView?.backgroundColor = bg
            scrollView?.backgroundColor = bg
        }
        if let accent = NSColor.fromHex(palette.accent) {
            let linkAttributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: accent,
                .underlineStyle: 0
            ]
            textView?.linkTextAttributes = linkAttributes
        }
        if let selection = NSColor.fromHex(palette.selection) {
            textView?.selectedTextAttributes = [
                .backgroundColor: selection
            ]
        }
        if let accent = NSColor.fromHex(palette.accent) {
            textView?.insertionPointColor = accent
        }
        textView?.blockRenderer.context = storage.highlightContext
        applyReadingWidth()
        storage.applyHighlightingNow()
        textView?.refreshRenderedBlocks()
    }

    private func activePalette(for theme: Theme) -> Palette {
        if theme.id == "builtin.followSystem" {
            let match = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            let isDark = match == .darkAqua
            return isDark ? (theme.dark ?? theme.light) : theme.light
        }
        return theme.light
    }

    private func makeContext() -> HighlightContext {
        return HighlightContext(
            baseFont: NSFont.systemFont(ofSize: 16),
            textColor: .labelColor,
            secondaryColor: .secondaryLabelColor,
            accentColor: .controlAccentColor,
            codeFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            codeBackground: NSColor(white: 0.95, alpha: 1)
        )
    }
}

extension DocumentViewController: NSTextStorageDelegate {
    nonisolated func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        let snapshot = textStorage.string
        // The delegate is invoked on the main thread inside processEditing.
        MainActor.assumeIsolated {
            self.document.text = snapshot
            self.scheduleStatisticsUpdate()
            // Change counting is left to the document's undo manager (the text
            // view registers every edit there, so ⌘Z back to the saved state
            // reads as clean). An explicit changeDone here would make every
            // undo/redo *increase* the change count.
        }
    }
}

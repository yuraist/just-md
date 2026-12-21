import AppKit

@MainActor
final class MarkdownTextView: NSTextView {

    private(set) var markerVisibility: MarkerVisibilityController?
    /// The note's file, for resolving and importing media. Set by the owner.
    var documentURLProvider: (() -> URL?)? {
        didSet { blockRenderer.documentURLProvider = documentURLProvider }
    }
    private(set) var blockRenderer = InlineBlockRenderer()
    private var checkboxTrackingArea: NSTrackingArea?
    private var isShowingCheckboxCursor = false

    convenience init(storage: MarkdownTextStorage) {
        let layoutManager = MarkdownLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        layoutManager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)

        // Bear-style marker hiding. Glyph generation must stay on the main
        // thread for the delegate, so background layout is disabled — fine for
        // an editor that restyles incrementally anyway.
        let visibility = MarkerVisibilityController()
        visibility.layoutManager = layoutManager
        layoutManager.delegate = visibility
        layoutManager.backgroundLayoutEnabled = false
        layoutManager.visibility = visibility
        self.markerVisibility = visibility
        layoutManager.blockRenderer = blockRenderer
        NotificationCenter.default.addObserver(
            self, selector: #selector(mediaDidLoad(_:)),
            name: MediaCache.didLoadNotification, object: nil
        )

        self.isRichText = false
        // Edit → Find (⌘F) shows the inline find bar; without it NSTextView
        // falls back to the legacy floating find panel.
        self.usesFindBar = true
        self.isIncrementalSearchingEnabled = true
        self.allowsUndo = true
        self.isAutomaticLinkDetectionEnabled = false
        self.isAutomaticSpellingCorrectionEnabled = false
        self.isAutomaticQuoteSubstitutionEnabled = false
        self.isAutomaticDashSubstitutionEnabled = false
        self.isAutomaticTextReplacementEnabled = false
        self.isAutomaticDataDetectionEnabled = false
        self.isContinuousSpellCheckingEnabled = false
        self.textContainerInset = NSSize(width: 40, height: 32)
    }

    @objc private func mediaDidLoad(_ note: Notification) {
        (layoutManager as? MarkdownLayoutManager)?.invalidateRenderedBlocks(kind: .image)
    }

    /// Re-measures embeds (after a folder grant or a theme change).
    func refreshRenderedBlocks() {
        (layoutManager as? MarkdownLayoutManager)?.invalidateRenderedBlocks()
        needsDisplay = true
    }

    // MARK: - Caret

    // With a line height multiple, NSTextView sizes the caret to the whole
    // line fragment, so it towers over the text (and over a heading).
    // Draw it the height of the font at the caret, standing on the baseline.
    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        super.drawInsertionPoint(in: fittedInsertionPointRect(rect), color: color, turnedOn: flag)
    }

    /// `rect` (the system's caret rect) cut to the caret font's ascender and
    /// descender, on the caret line's baseline.
    func fittedInsertionPointRect(_ rect: NSRect) -> NSRect {
        let font = (typingAttributes[.font] as? NSFont) ?? self.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let ascent = font.ascender
        let height = ceil(ascent - font.descender)
        guard height < rect.height, let baseline = caretBaseline() else { return rect }
        var fitted = rect
        fitted.size.height = height
        fitted.origin.y = (baseline - ascent).rounded(.down)
        // Stay inside the line the system picked.
        fitted.origin.y = min(max(fitted.origin.y, rect.minY), rect.maxY - height)
        return fitted
    }

    /// The baseline of the caret's line, in view coordinates.
    private func caretBaseline() -> CGFloat? {
        guard let layoutManager, let storage = textStorage, selectedRange().length == 0 else { return nil }
        let index = selectedRange().location
        let origin = textContainerOrigin
        let text = storage.string as NSString
        // After a final newline the caret sits on the extra line fragment.
        if index == storage.length, storage.length == 0 || text.character(at: storage.length - 1) == 0x0A {
            let extra = layoutManager.extraLineFragmentRect
            guard !extra.isEmpty else { return nil }
            let font = (typingAttributes[.font] as? NSFont) ?? self.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
            return origin.y + extra.maxY + font.descender
        }
        let charIndex = min(index, storage.length - 1)
        let glyph = layoutManager.glyphIndexForCharacter(at: charIndex)
        guard glyph < layoutManager.numberOfGlyphs else { return nil }
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let location = layoutManager.location(forGlyphAt: glyph)
        return origin.y + fragment.minY + location.y
    }

    // MARK: - Structural editing

    /// Applies `edit` through the undo stack.
    @discardableResult
    func apply(_ edit: TextEdit) -> Bool {
        guard let storage = textStorage,
              NSMaxRange(edit.range) <= storage.length,
              shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return false }
        storage.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        let length = storage.length
        let selection = NSRange(location: min(edit.selection.location, length),
                                length: min(edit.selection.length, length - min(edit.selection.location, length)))
        setSelectedRange(selection)
        scrollRangeToVisible(selection)
        return true
    }

    private var hasMarkedTextInProgress: Bool { hasMarkedText() }

    override func insertNewline(_ sender: Any?) {
        if !hasMarkedTextInProgress,
           let edit = MarkdownEditing.newline(in: string as NSString, selection: selectedRange()) {
            apply(edit)
            return
        }
        super.insertNewline(sender)
    }

    override func insertTab(_ sender: Any?) {
        if !hasMarkedTextInProgress,
           let edit = MarkdownEditing.indent(in: string as NSString, selection: selectedRange(), outdent: false) {
            apply(edit)
            return
        }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if !hasMarkedTextInProgress,
           let edit = MarkdownEditing.indent(in: string as NSString, selection: selectedRange(), outdent: true) {
            apply(edit)
            return
        }
        super.insertBacktab(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        if !hasMarkedTextInProgress,
           let edit = MarkdownEditing.backspace(in: string as NSString, selection: selectedRange()) {
            apply(edit)
            return
        }
        super.deleteBackward(sender)
    }

    // MARK: - Format menu actions

    private func toggleBlock(_ style: MarkdownEditing.BlockStyle) {
        apply(MarkdownEditing.toggle(style, in: string as NSString, selection: selectedRange()))
    }

    @objc func formatHeading(_ sender: NSMenuItem) { toggleBlock(.heading(max(1, min(6, sender.tag)))) }
    @objc func formatBulletList(_ sender: Any?) { toggleBlock(.bulletList) }
    @objc func formatNumberedList(_ sender: Any?) { toggleBlock(.numberedList) }
    @objc func formatTaskList(_ sender: Any?) { toggleBlock(.taskList) }
    @objc func formatQuote(_ sender: Any?) { toggleBlock(.quote) }

    @objc func formatStrikethrough(_ sender: Any?) {
        apply(MarkdownEditing.wrap(in: string as NSString, selection: selectedRange(), open: "~~", close: "~~"))
    }
    @objc func formatHighlight(_ sender: Any?) {
        apply(MarkdownEditing.wrap(in: string as NSString, selection: selectedRange(), open: "==", close: "=="))
    }
    @objc func formatInlineCode(_ sender: Any?) {
        apply(MarkdownEditing.wrap(in: string as NSString, selection: selectedRange(), open: "`", close: "`"))
    }
    @objc func formatLink(_ sender: Any?) {
        let pasted = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = pasted.flatMap { s -> String? in
            guard let u = URL(string: s), let scheme = u.scheme, ["http", "https", "mailto"].contains(scheme) else { return nil }
            return s
        }
        apply(MarkdownEditing.link(in: string as NSString, selection: selectedRange(), url: url))
    }
    @objc func insertTable(_ sender: Any?) {
        apply(MarkdownEditing.table(in: string as NSString, selection: selectedRange()))
    }
    @objc func insertHorizontalRule(_ sender: Any?) {
        let ns = string as NSString
        let selection = selectedRange()
        let before = selection.location > 0 && ns.character(at: selection.location - 1) != 0x0A ? "\n\n" : ""
        let text = before + "---\n\n"
        apply(TextEdit(range: selection, replacement: text,
                       selection: NSRange(location: selection.location + (text as NSString).length, length: 0)))
    }
    @objc func insertCodeBlock(_ sender: Any?) {
        let ns = string as NSString
        let selection = selectedRange()
        let inner = ns.substring(with: selection)
        let before = selection.location > 0 && ns.character(at: selection.location - 1) != 0x0A ? "\n" : ""
        let text = before + "```\n" + inner + (inner.hasSuffix("\n") || inner.isEmpty ? "" : "\n") + "```\n"
        let caret = selection.location + (before as NSString).length + 3
        apply(TextEdit(range: selection, replacement: text, selection: NSRange(location: caret, length: 0)))
    }

    /// Format → Insert Image or File…: pick files and add them like a drop.
    @objc func insertMediaFile(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Insert"
        panel.message = "Choose images, videos or other files to add to this note."
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let self else { return }
                self.insertFiles(panel.urls, at: self.selectedRange())
            }
        }
    }

    // MARK: - Media: drop and paste

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self],
                                           options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty {
            let point = convert(sender.draggingLocation, from: nil)
            let index = characterIndexForInsertion(at: point)
            window?.makeFirstResponder(self)
            insertFiles(urls, at: NSRange(location: index, length: 0))
            return true
        }
        if let (data, ext) = AttachmentImporter.imageData(from: pasteboard),
           pasteboard.string(forType: .string) == nil {
            let point = convert(sender.draggingLocation, from: nil)
            insertImageData(data, ext: ext, at: NSRange(location: characterIndexForInsertion(at: point), length: 0))
            return true
        }
        return super.performDragOperation(sender)
    }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        let files = (pasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty {
            insertFiles(files, at: selectedRange())
            return
        }
        if pasteboard.string(forType: .string) == nil,
           let (data, ext) = AttachmentImporter.imageData(from: pasteboard) {
            insertImageData(data, ext: ext, at: selectedRange())
            return
        }
        // A URL pasted over selected text makes it a link.
        let selection = selectedRange()
        if selection.length > 0, let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.contains(" "), !text.contains("\n"),
           let url = URL(string: text), let scheme = url.scheme, ["http", "https", "mailto"].contains(scheme) {
            apply(MarkdownEditing.link(in: string as NSString, selection: selection, url: text))
            return
        }
        pasteAsPlainText(sender)
    }

    private func insertFiles(_ urls: [URL], at range: NSRange) {
        performImport(at: range) {
            try AttachmentImporter.importFiles(urls, for: self.documentURLProvider?())
        }
    }

    private func insertImageData(_ data: Data, ext: String, at range: NSRange) {
        performImport(at: range) {
            [try AttachmentImporter.importImageData(data, ext: ext, for: self.documentURLProvider?())]
        }
    }

    /// Runs an import; asks for the note's folder once if the sandbox blocks
    /// the write, then retries. Each embed goes on its own line.
    private func performImport(at range: NSRange, attempt: Int = 0, _ work: @escaping () throws -> [String]) {
        do {
            let snippets = try work()
            guard !snippets.isEmpty else { return }
            let ns = string as NSString
            let safe = NSRange(location: min(range.location, ns.length), length: 0)
            let text = MarkdownEditing.embedBlock(snippets, in: ns, at: safe.location)
            apply(TextEdit(range: safe, replacement: text,
                           selection: NSRange(location: safe.location + (text as NSString).length, length: 0)))
        } catch AttachmentImporter.ImportError.noAccess(let folder) where attempt == 0 {
            FolderAccess.shared.requestGrant(
                for: folder, from: window,
                message: "Allow JustMD to save images and files next to this note."
            ) { [weak self] granted in
                guard granted, let self else { return }
                self.performImport(at: range, attempt: 1, work)
            }
        } catch {
            if let window {
                NSAlert(error: error).beginSheetModal(for: window)
            } else {
                NSAlert(error: error).runModal()
            }
        }
    }

    // MARK: - Hidden task prefixes

    /// The caret never rests inside a task item's hidden ` [x]`: it skips to
    /// the text (moving right) or in front of the checkbox (moving left).
    private func snapped(_ ranges: [NSValue]) -> [NSValue] {
        guard ranges.count == 1, let range = ranges.first?.rangeValue, range.length == 0,
              let storage = textStorage, storage.length > 0 else { return ranges }
        let loc = range.location
        var hidden = NSRange(location: NSNotFound, length: 0)
        for probe in [loc, loc - 1] where probe >= 0 && probe < storage.length {
            var effective = NSRange(location: 0, length: 0)
            if storage.attribute(MarkdownAttribute.alwaysHidden, at: probe, effectiveRange: &effective) as? Bool == true {
                hidden = effective
                break
            }
        }
        guard hidden.location != NSNotFound, loc >= hidden.location, loc <= NSMaxRange(hidden) else { return ranges }
        let old = selectedRange().location
        let ns = storage.string as NSString
        var target: Int
        if loc < old {
            target = max(0, hidden.location - 1)
        } else {
            target = NSMaxRange(hidden)
            if target < ns.length, ns.character(at: target) == 0x20 { target += 1 }
        }
        return [NSValue(range: NSRange(location: target, length: 0))]
    }

    // MARK: - Typing attributes

    // NSTextView snapshots typing attributes from the caret's left neighbor at
    // selection-change time. With our restyle pass running asynchronously (one
    // runloop pass after the edit), that snapshot is routinely STALE — it was
    // taken before the neighbor got its heading/bold/code styling, so every
    // character typed in a heading would start out base-sized and only pop to
    // the right size on the next pass. Re-read the neighbor's live attributes
    // at insertion time instead, then strip what must not leak into new text:
    // bookkeeping attributes, the dimmed marker color, links, and span-edge
    // styles (code background, strikethrough) once the caret has left the span.
    override var typingAttributes: [NSAttributedString.Key: Any] {
        get {
            var attrs = super.typingAttributes
            guard let storage = textStorage as? MarkdownTextStorage,
                  let context = storage.highlightContext else { return attrs }

            let caret = selectedRange().location
            if caret > 0, caret <= storage.length {
                let live = storage.attributes(at: caret - 1, effectiveRange: nil)
                attrs[.font] = live[.font]
                attrs[.foregroundColor] = live[.foregroundColor]
                attrs[.backgroundColor] = live[.backgroundColor]
                attrs[.strikethroughStyle] = live[.strikethroughStyle]
                attrs[.paragraphStyle] = live[.paragraphStyle]
            }

            attrs.removeValue(forKey: MarkdownAttribute.marker)
            attrs.removeValue(forKey: MarkdownAttribute.headingHash)
            attrs.removeValue(forKey: MarkdownAttribute.codeLanguage)
            attrs.removeValue(forKey: .link)
            if let color = attrs[.foregroundColor] as? NSColor, color == context.secondaryColor {
                attrs[.foregroundColor] = context.textColor
            }
            // Span-edge rule: keep the code background / strikethrough only
            // while the caret is strictly inside the span (the character at
            // the caret carries the attribute too).
            if attrs[.backgroundColor] != nil {
                let insideCode = caret < storage.length
                    && storage.attribute(.backgroundColor, at: caret, effectiveRange: nil) != nil
                if !insideCode {
                    attrs.removeValue(forKey: .backgroundColor)
                    attrs[.font] = context.baseFont
                }
            }
            if attrs[.strikethroughStyle] != nil {
                let insideStrike = caret < storage.length
                    && storage.attribute(.strikethroughStyle, at: caret, effectiveRange: nil) != nil
                if !insideStrike {
                    attrs.removeValue(forKey: .strikethroughStyle)
                }
            }
            if attrs[.font] == nil { attrs[.font] = context.baseFont }
            if attrs[.foregroundColor] == nil { attrs[.foregroundColor] = context.textColor }
            return attrs
        }
        set {
            super.typingAttributes = newValue
        }
    }

    // MARK: - Selection → marker visibility

    override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting: Bool
    ) {
        let ranges = snapped(ranges)
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if let storage = textStorage, let first = ranges.first?.rangeValue {
            markerVisibility?.updateActiveRange(for: first, in: storage)
        }
    }

    // MARK: - Task checkboxes

    // Clicking a rendered ☑/□ toggles the task state in the source. On the
    // active paragraph the raw `- [x]` shows instead, and clicks fall through
    // to normal caret placement for editing.
    override func mouseDown(with event: NSEvent) {
        if handleCheckboxClick(event) { return }
        if handleRenderedBlockClick(event) { return }
        super.mouseDown(with: event)
    }

    /// The rendered block (image, embed, table) under `viewPoint`, if any.
    func renderedBlock(at viewPoint: NSPoint) -> (block: RenderedBlock, range: NSRange, frame: CGRect)? {
        guard let lm = layoutManager as? MarkdownLayoutManager, let container = textContainer,
              let storage = textStorage, storage.length > 0 else { return nil }
        let point = NSPoint(x: viewPoint.x - textContainerOrigin.x, y: viewPoint.y - textContainerOrigin.y)
        let glyph = lm.glyphIndex(for: point, in: container)
        guard glyph < lm.numberOfGlyphs else { return nil }
        let charIndex = lm.characterIndexForGlyph(at: glyph)
        guard let (block, range) = lm.renderedBlock(at: charIndex) else { return nil }
        let line = lm.renderedBlockRect(for: range)
        guard line.contains(point) else { return nil }
        let frame = blockRenderer.embedFrame(for: block, lineRect: line, padding: container.lineFragmentPadding)
        return (block, range, frame)
    }

    /// Click on a rendered block: double-click opens an embedded file, a
    /// locked image asks for the folder, otherwise the caret moves into the
    /// block's source to edit it.
    private func handleRenderedBlockClick(_ event: NSEvent) -> Bool {
        guard let hit = renderedBlock(at: convert(event.locationInWindow, from: nil)) else { return false }
        if hit.block.kind == .image, let url = blockRenderer.url(for: hit.block) {
            if case .failed(.noAccess)? = blockRenderer.state(for: hit.block) {
                FolderAccess.shared.requestGrant(for: url.deletingLastPathComponent(), from: window) { [weak self] granted in
                    guard granted else { return }
                    MediaCache.shared.resetFailures()
                    self?.refreshRenderedBlocks()
                }
                return true
            }
            if event.clickCount >= 2 {
                if url.isFileURL { FolderAccess.shared.activateGrant(for: url.deletingLastPathComponent()) }
                NSWorkspace.shared.open(url)
                return true
            }
            setSelectedRange(NSRange(location: NSMaxRange(hit.range), length: 0))
            return true
        }
        // Table: put the caret in the first header cell.
        let ns = string as NSString
        var caret = hit.range.location
        while caret < NSMaxRange(hit.range), [0x7C, 0x20].contains(ns.character(at: caret)) { caret += 1 }
        setSelectedRange(NSRange(location: caret, length: 0))
        return true
    }

    private func handleCheckboxClick(_ event: NSEvent) -> Bool {
        guard let dashIndex = checkboxDashIndex(at: convert(event.locationInWindow, from: nil)) else {
            return false
        }
        return toggleTaskCheckbox(atDash: dashIndex)
    }

    /// Character index of the checkbox (the task item's dash) under `point`
    /// (view coordinates), or nil when the point isn't on a rendered checkbox.
    func checkboxDashIndex(at viewPoint: NSPoint) -> Int? {
        guard let lm = layoutManager, let container = textContainer,
              let storage = textStorage, storage.length > 0 else { return nil }
        let containerPoint = NSPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )
        var fraction: CGFloat = 0
        let charIndex = lm.characterIndex(
            for: containerPoint,
            in: container,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        guard charIndex < storage.length,
              storage.attribute(MarkdownAttribute.taskCheckbox, at: charIndex, effectiveRange: nil) != nil
        else { return nil }
        // characterIndex(for:) returns the *nearest* character; require the
        // click to actually land on the checkbox glyph.
        let glyphIndex = lm.glyphIndexForCharacter(at: charIndex)
        let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: container)
            .insetBy(dx: -3, dy: -3)
        guard glyphRect.contains(containerPoint) else { return nil }
        return charIndex
    }

    /// Flips `[ ]` ↔ `[x]` for the task item whose dash is at `dashIndex`.
    /// Routed through the undo stack; the caret stays where it is.
    @discardableResult
    func toggleTaskCheckbox(atDash dashIndex: Int) -> Bool {
        guard let storage = textStorage else { return false }
        let ns = storage.string as NSString
        guard dashIndex < ns.length else { return false }
        let line = ns.paragraphRange(for: NSRange(location: dashIndex, length: 0))
        var bracket = dashIndex + 1
        while bracket < NSMaxRange(line), ns.character(at: bracket) != 0x5B { bracket += 1 }  // [
        let stateIndex = bracket + 1
        guard stateIndex + 1 < NSMaxRange(line),
              ns.character(at: stateIndex + 1) == 0x5D else { return false }  // ]
        let current = ns.character(at: stateIndex)
        let replacement = (current == 0x78 || current == 0x58) ? " " : "x"  // x / X
        let range = NSRange(location: stateIndex, length: 1)
        guard shouldChangeText(in: range, replacementString: replacement) else { return false }
        storage.replaceCharacters(in: range, with: replacement)
        didChangeText()
        return true
    }

    // MARK: - Cursor feedback

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = checkboxTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        checkboxTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let overCheckbox = checkboxDashIndex(at: convert(event.locationInWindow, from: nil)) != nil
        if overCheckbox {
            if !isShowingCheckboxCursor {
                isShowingCheckboxCursor = true
                NSCursor.pointingHand.set()
            }
            return  // keep the hand; don't let the I-beam machinery run
        }
        if isShowingCheckboxCursor {
            isShowingCheckboxCursor = false
            NSCursor.iBeam.set()
        }
        super.mouseMoved(with: event)
    }

    // MARK: - Link handling

    // NSTextView opens links on plain click by default. Markdown authors more
    // commonly want the caret to land inside the link text to edit it and
    // open the URL only on Cmd+click — matching Bear, iA Writer, and Typora.
    override func clicked(onLink link: Any, at charIndex: Int) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let url: URL?
        if let u = link as? URL {
            url = u
        } else if let s = link as? String {
            url = URL(string: s)
        } else {
            url = nil
        }
        if modifiers.contains(.command), let url {
            NSWorkspace.shared.open(url)
        } else {
            // Plain click: move caret into the clicked position rather than
            // navigating. Call super so default accessibility behaviour is
            // preserved if the user has some other modifier held.
            setSelectedRange(NSRange(location: charIndex, length: 0))
        }
    }

    // MARK: - Formatting (Cmd+B / Cmd+I)

    // NSTextView does not expose `toggleBold(_:)` / `toggleItalic(_:)` as
    // Swift-visible methods, so we implement them as @objc first-responder
    // actions with the matching selectors. The menu targets these via
    // `#selector(NSText.toggleBold(_:))`, which resolves to the same selector
    // name at runtime.
    @objc func toggleBold(_ sender: Any?) {
        applyFormatter(delimiter: .bold)
    }

    @objc func toggleItalic(_ sender: Any?) {
        applyFormatter(delimiter: .italic)
    }

    private func applyFormatter(delimiter: MarkdownFormatter.Delimiter) {
        guard let ts = textStorage else { return }
        let oldString = string
        let oldSelection = selectedRange()
        let result = MarkdownFormatter.wrap(source: oldString,
                                            selection: oldSelection,
                                            delimiter: delimiter)

        // Compute the minimal edit by finding common prefix and suffix — preserves
        // undo granularity and avoids re-rendering the entire document.
        let oldNS = oldString as NSString
        let newNS = result.newString as NSString

        var prefixLen = 0
        let maxPrefix = min(oldNS.length, newNS.length)
        while prefixLen < maxPrefix
            && oldNS.character(at: prefixLen) == newNS.character(at: prefixLen) {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < maxPrefix - prefixLen
            && oldNS.character(at: oldNS.length - 1 - suffixLen)
                == newNS.character(at: newNS.length - 1 - suffixLen) {
            suffixLen += 1
        }
        let editRange = NSRange(location: prefixLen,
                                length: oldNS.length - prefixLen - suffixLen)
        let replacement = newNS.substring(with: NSRange(location: prefixLen,
                                                        length: newNS.length - prefixLen - suffixLen))

        // Route through shouldChangeText/didChangeText so the edit lands on the
        // undo stack — direct storage mutation would make Cmd+Z skip it.
        guard shouldChangeText(in: editRange, replacementString: replacement) else { return }
        ts.replaceCharacters(in: editRange, with: replacement)
        didChangeText()
        setSelectedRange(result.newSelection)
    }
}

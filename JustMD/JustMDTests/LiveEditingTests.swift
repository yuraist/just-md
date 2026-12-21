import Testing
import AppKit
@testable import JustMD

@Suite("Markdown editing")
struct MarkdownEditingTests {
    private func newline(_ text: String, at caret: Int) -> (String, Int)? {
        let ns = text as NSString
        guard let edit = MarkdownEditing.newline(in: ns, selection: NSRange(location: caret, length: 0)) else { return nil }
        return (ns.replacingCharacters(in: edit.range, with: edit.replacement), edit.selection.location)
    }

    @Test("Return continues bullets, numbers, tasks and quotes")
    func continuesLists() throws {
        #expect(try #require(newline("- one", at: 5)).0 == "- one\n- ")
        #expect(try #require(newline("* one", at: 5)).0 == "* one\n* ")
        #expect(try #require(newline("1. one", at: 6)).0 == "1. one\n2. ")
        #expect(try #require(newline("9) one", at: 6)).0 == "9) one\n10) ")
        #expect(try #require(newline("- [x] done", at: 10)).0 == "- [x] done\n- [ ] ")
        #expect(try #require(newline("  - nested", at: 10)).0 == "  - nested\n  - ")
        #expect(try #require(newline("> quote", at: 7)).0 == "> quote\n> ")
        let (text, caret) = try #require(newline("- one", at: 5))
        #expect(caret == (text as NSString).length)
    }

    @Test("Return in the middle of an item splits it")
    func splitsItem() throws {
        #expect(try #require(newline("- onetwo", at: 5)).0 == "- one\n- two")
    }

    @Test("Return on an empty item ends the list or outdents it")
    func emptyItemEndsList() throws {
        #expect(try #require(newline("- one\n- ", at: 8)).0 == "- one\n")
        #expect(try #require(newline("- [ ] a\n- [ ] ", at: 14)).0 == "- [ ] a\n")
        #expect(try #require(newline("- a\n  - ", at: 8)).0 == "- a\n- ")
    }

    @Test("embeds become their own paragraph")
    func embedBlock() {
        let img = ["![a](assets/a.png)"]
        func insert(_ text: String, at loc: Int) -> String {
            let ns = text as NSString
            return ns.replacingCharacters(in: NSRange(location: loc, length: 0),
                                          with: MarkdownEditing.embedBlock(img, in: ns, at: loc))
        }
        #expect(insert("", at: 0) == "![a](assets/a.png)\n")
        #expect(insert("Intro:\n", at: 7) == "Intro:\n\n![a](assets/a.png)\n")
        #expect(insert("Intro:\n\n", at: 8) == "Intro:\n\n![a](assets/a.png)\n")
        #expect(insert("Intro: more", at: 6) == "Intro:\n\n![a](assets/a.png)\n\n more")
    }

    @Test("Return outside lists falls back to a plain newline")
    func plainParagraph() {
        #expect(newline("Hello", at: 5) == nil)
        #expect(newline("---", at: 3) == nil)
        #expect(newline("-not a list", at: 3) == nil)
    }

    @Test("Tab nests a list item under the previous one; Shift-Tab undoes it")
    func indentsItems() throws {
        let text = "- a\n- b" as NSString
        let tab = try #require(MarkdownEditing.indent(in: text, selection: NSRange(location: 7, length: 0), outdent: false))
        let indented = text.replacingCharacters(in: tab.range, with: tab.replacement)
        #expect(indented == "- a\n  - b")
        #expect(tab.selection.location == 9)
        let back = try #require(MarkdownEditing.indent(in: indented as NSString, selection: tab.selection, outdent: true))
        #expect((indented as NSString).replacingCharacters(in: back.range, with: back.replacement) == "- a\n- b")

        let ordered = "1. a\n2. b" as NSString
        let tab2 = try #require(MarkdownEditing.indent(in: ordered, selection: NSRange(location: 9, length: 0), outdent: false))
        #expect(ordered.replacingCharacters(in: tab2.range, with: tab2.replacement) == "1. a\n   2. b")
        #expect(MarkdownEditing.indent(in: "plain" as NSString, selection: NSRange(location: 2, length: 0), outdent: false) == nil)
    }

    @Test("Backspace at the start of an item's text removes the marker")
    func backspaceRemovesMarker() throws {
        let text = "- [ ] task" as NSString
        let edit = try #require(MarkdownEditing.backspace(in: text, selection: NSRange(location: 6, length: 0)))
        #expect(text.replacingCharacters(in: edit.range, with: edit.replacement) == "task")
        #expect(MarkdownEditing.backspace(in: text, selection: NSRange(location: 8, length: 0)) == nil)
        let nested = "  - b" as NSString
        let e2 = try #require(MarkdownEditing.backspace(in: nested, selection: NSRange(location: 4, length: 0)))
        #expect(nested.replacingCharacters(in: e2.range, with: e2.replacement) == "  b")
    }

    @Test("Block toggles add and remove line prefixes")
    func toggles() {
        func apply(_ style: MarkdownEditing.BlockStyle, _ text: String, _ selection: NSRange) -> String {
            let edit = MarkdownEditing.toggle(style, in: text as NSString, selection: selection)
            return (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        }
        #expect(apply(.heading(2), "Title", NSRange(location: 0, length: 0)) == "## Title")
        #expect(apply(.heading(2), "## Title", NSRange(location: 3, length: 0)) == "Title")
        #expect(apply(.heading(1), "## Title", NSRange(location: 3, length: 0)) == "# Title")
        #expect(apply(.taskList, "a\nb", NSRange(location: 0, length: 3)) == "- [ ] a\n- [ ] b")
        #expect(apply(.numberedList, "a\nb", NSRange(location: 0, length: 3)) == "1. a\n2. b")
        #expect(apply(.bulletList, "- a\n- b", NSRange(location: 0, length: 7)) == "a\nb")
        #expect(apply(.quote, "a", NSRange(location: 0, length: 0)) == "> a")
        #expect(apply(.bulletList, "1. a", NSRange(location: 0, length: 0)) == "- a")
    }

    @Test("Wraps toggle inline markers and links take a pasted URL")
    func wraps() {
        let text = "a word" as NSString
        let wrap = MarkdownEditing.wrap(in: text, selection: NSRange(location: 2, length: 4), open: "==", close: "==")
        let wrapped = text.replacingCharacters(in: wrap.range, with: wrap.replacement)
        #expect(wrapped == "a ==word==")
        let unwrap = MarkdownEditing.wrap(in: wrapped as NSString, selection: wrap.selection, open: "==", close: "==")
        #expect((wrapped as NSString).replacingCharacters(in: unwrap.range, with: unwrap.replacement) == "a word")
        let link = MarkdownEditing.link(in: text, selection: NSRange(location: 2, length: 4), url: "https://x.y")
        #expect(text.replacingCharacters(in: link.range, with: link.replacement) == "a [word](https://x.y)")
    }
}

@Suite("Markdown extras")
struct MarkdownExtrasTests {
    @Test("front matter is found and blanked without changing length")
    func frontMatter() throws {
        let source = "---\ntitle: Hi\n---\n\n# Body\n"
        let range = try #require(FrontMatter.range(in: source))
        #expect(range == NSRange(location: 0, length: 17))
        let blanked = FrontMatter.blanked(source)
        #expect((blanked as NSString).length == (source as NSString).length)
        #expect(blanked.hasSuffix("# Body\n"))
        #expect(FrontMatter.range(in: "---\n\nText") == nil)
        #expect(FrontMatter.range(in: "# No front matter") == nil)
        // The parser no longer sees a setext heading or a rule there.
        let blocks = MarkdownParser().parse(source).blocks
        #expect(blocks.count == 1)
        if case .heading(let level, _, _) = blocks.first { #expect(level == 1) } else { Issue.record("expected heading") }
    }

    @Test("==highlights== are found outside code")
    func highlights() {
        let text = "a ==b c== `==no==` ==d==" as NSString
        let matches = HighlightMarks.matches(in: text, range: NSRange(location: 0, length: text.length))
        #expect(matches.map { text.substring(with: $0.content) } == ["b c", "d"])
        #expect(HighlightMarks.matches(in: "== a==" as NSString, range: NSRange(location: 0, length: 6)).isEmpty)
    }

    @Test("footnote references")
    func footnotes() {
        let text = "x[^1] and [^note]." as NSString
        let refs = FootnoteMarks.references(in: text, range: NSRange(location: 0, length: text.length))
        #expect(refs.map { text.substring(with: $0) } == ["[^1]", "[^note]"])
    }

    @Test("word count ignores syntax and link targets")
    func statistics() {
        let stats = TextStatistics(markdown: "---\ntitle: x\n---\n# Hello world\n\n- [ ] one [link](https://a.b/c)\n")
        #expect(stats.words == 4)
        #expect(stats.summary == "4 words · 1 min read")
        #expect(TextStatistics(markdown: "").summary == "")
    }
}

@Suite("Attachments")
struct AttachmentImporterTests {
    @Test("relative paths are encoded and climb out of folders")
    func relativePaths() {
        let folder = URL(fileURLWithPath: "/Notes/Journal")
        #expect(AttachmentImporter.relativePath(from: folder, to: URL(fileURLWithPath: "/Notes/Journal/assets/My Pic (1).png"))
                == "assets/My%20Pic%20%281%29.png")
        #expect(AttachmentImporter.relativePath(from: folder, to: URL(fileURLWithPath: "/Notes/img.png")) == "../img.png")
        #expect(AttachmentImporter.isInside(URL(fileURLWithPath: "/Notes/Journal/a.md"), folder: URL(fileURLWithPath: "/Notes")))
        #expect(!AttachmentImporter.isInside(URL(fileURLWithPath: "/NotesX/a.md"), folder: URL(fileURLWithPath: "/Notes")))
    }

    @Test("unique names count up like Finder")
    func uniqueNames() {
        let folder = URL(fileURLWithPath: "/tmp/x")
        let taken: Set<String> = ["/tmp/x/a.png", "/tmp/x/a 2.png"]
        let url = AttachmentImporter.uniqueURL(in: folder, name: "a.png") { taken.contains($0.path) }
        #expect(url.lastPathComponent == "a 3.png")
    }

    @Test("media embeds, other files link")
    func snippets() {
        #expect(AttachmentImporter.markdown(forRelativePath: "assets/a.png", fileName: "a.png") == "![a](assets/a.png)")
        #expect(AttachmentImporter.markdown(forRelativePath: "assets/v.mov", fileName: "v.mov") == "![v](assets/v.mov)")
        #expect(AttachmentImporter.markdown(forRelativePath: "assets/d.zip", fileName: "d.zip") == "[d.zip](assets/d.zip)")
    }

    @Test("dropped files are copied into assets and linked relatively")
    @MainActor
    func importCopiesFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("justmd-import-\(UUID().uuidString)")
        let notes = root.appendingPathComponent("notes")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let picture = outside.appendingPathComponent("photo one.png")
        try Data([0x89]).write(to: picture)
        let inside = notes.appendingPathComponent("already.png")
        try Data([0x89]).write(to: inside)
        let doc = notes.appendingPathComponent("Note.md")

        let snippets = try AttachmentImporter.importFiles([picture, inside], for: doc)
        #expect(snippets == ["![photo one](assets/photo%20one.png)", "![already](already.png)"])
        #expect(FileManager.default.fileExists(atPath: notes.appendingPathComponent("assets/photo one.png").path))
        #expect(throws: AttachmentImporter.ImportError.self) {
            try AttachmentImporter.importFiles([picture], for: nil)
        }
    }

    @Test("links resolve against the note's folder")
    func resolve() {
        let base = URL(fileURLWithPath: "/Notes/Journal/")
        #expect(InlineBlockRenderer.resolve("assets/a%20b.png", baseURL: base)?.path == "/Notes/Journal/assets/a b.png")
        #expect(InlineBlockRenderer.resolve("assets/a b.png", baseURL: base)?.path == "/Notes/Journal/assets/a b.png")
        #expect(InlineBlockRenderer.resolve("https://x.y/a.png", baseURL: base)?.absoluteString == "https://x.y/a.png")
        #expect(InlineBlockRenderer.resolve("/abs/a.png", baseURL: base)?.path == "/abs/a.png")
    }
}

@Suite("Library listing")
struct LibraryListingTests {
    @Test("folders first, natural order, notes only by default")
    @MainActor
    func listing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("justmd-lib-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Zeta"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        for name in ["note 10.md", "note 2.md", "pic.png", ".hidden.md"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        let names = LibraryListing.entries(in: root, showAllFiles: false, sort: .name).map(\.url.lastPathComponent)
        #expect(names == ["alpha", "Zeta", "note 2.md", "note 10.md"])
        let all = LibraryListing.entries(in: root, showAllFiles: true, sort: .name).map(\.url.lastPathComponent)
        #expect(all.contains("pic.png"))
        #expect(!all.contains(".hidden.md"))
    }

    @Test("rename keeps the extension and journal names use the date")
    func names() {
        let note = URL(fileURLWithPath: "/n/Untitled.md")
        #expect(LibraryListing.fileName(forRenaming: note, to: "Trip to Lisbon") == "Trip to Lisbon.md")
        #expect(LibraryListing.fileName(forRenaming: note, to: "a/b") == "a-b.md")
        #expect(LibraryListing.fileName(forRenaming: note, to: "notes.markdown") == "notes.markdown")
        #expect(LibraryListing.fileName(forRenaming: note, to: "  ") == nil)
        #expect(LibraryListing.displayName(for: note, isDirectory: false) == "Untitled")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 1_797_724_800) // 2026-12-20
        #expect(LibraryListing.journalEntry(for: date, calendar: calendar).fileName == "2026-12-20.md")
    }
}

@Suite("Live editor")
@MainActor
struct LiveEditorTests {
    private func makeEditor(_ text: String) -> (MarkdownTextView, MarkdownTextStorage) {
        let storage = MarkdownTextStorage()
        storage.highlighter = SyntaxHighlighter(parser: MarkdownParser())
        storage.highlightContext = HighlightContext(
            baseFont: .systemFont(ofSize: 16), textColor: .labelColor, secondaryColor: .secondaryLabelColor,
            accentColor: .controlAccentColor, codeFont: .monospacedSystemFont(ofSize: 14, weight: .regular),
            codeBackground: NSColor(white: 0.95, alpha: 1))
        let tv = MarkdownTextView(storage: storage)
        tv.frame = NSRect(x: 0, y: 0, width: 600, height: 800)
        tv.string = text
        storage.applyHighlightingNow()
        return (tv, storage)
    }

    @Test("Return in the editor continues a task list")
    func returnContinuesList() {
        let (tv, _) = makeEditor("- [x] one")
        tv.setSelectedRange(NSRange(location: 9, length: 0))
        tv.insertNewline(nil)
        #expect(tv.string == "- [x] one\n- [ ] ")
        tv.insertNewline(nil)
        #expect(tv.string == "- [x] one\n")
    }

    @Test("tables and image-only paragraphs become rendered blocks")
    func renderedBlocks() throws {
        let (_, storage) = makeEditor("Intro\n\n| a | b |\n| - | - |\n| 1 | 2 |\n\n![Alt](pic.png)\n\nText ![x](y.png) inline\n")
        let ns = storage.string as NSString
        let tableStart = ns.range(of: "| a").location
        let table = try #require(storage.attribute(MarkdownAttribute.renderedBlock, at: tableStart, effectiveRange: nil) as? RenderedBlock)
        #expect(table.kind == .table)
        #expect(table.source == "| a | b |\n| - | - |\n| 1 | 2 |")
        let image = try #require(storage.attribute(MarkdownAttribute.renderedBlock, at: ns.range(of: "![Alt]").location,
                                                   effectiveRange: nil) as? RenderedBlock)
        #expect(image.kind == .image)
        #expect(image.source == "pic.png")
        #expect(image.alt == "Alt")
        // An image inside a sentence stays text.
        #expect(storage.attribute(MarkdownAttribute.renderedBlock, at: ns.range(of: "![x]").location, effectiveRange: nil) == nil)
    }

    @Test("the caret in any table row reveals the whole table")
    func activeRangeCoversTable() {
        let (_, storage) = makeEditor("| a | b |\n| - | - |\n| 1 | 2 |\n\nAfter")
        let row = (storage.string as NSString).range(of: "| 1").location
        let active = MarkerVisibility.activeRange(for: NSRange(location: row + 2, length: 0), in: storage)
        #expect(active.location == 0)
        #expect(NSMaxRange(active) >= (storage.string as NSString).range(of: "\n\nAfter").location)
    }

    @Test("task boxes stay hidden on the active line and the caret skips them")
    func taskPrefixHidden() {
        let (tv, storage) = makeEditor("- [ ] task")
        let hidden = MarkerVisibility.hiddenRanges(in: NSRange(location: 0, length: storage.length),
                                                   attributed: storage, activeRange: NSRange(location: 0, length: storage.length))
        #expect(hidden.contains { NSLocationInRange(2, $0) })
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(tv.selectedRange().location == 6)
        tv.setSelectedRange(NSRange(location: 4, length: 0))
        #expect(tv.selectedRange().location == 0)
    }
}

@Suite("Rendered document tasks")
@MainActor
struct RenderedTaskTests {
    @Test("checkboxes in the rendered document link to their source line")
    func taskLinks() throws {
        let context = HighlightContext(
            baseFont: .systemFont(ofSize: 16), textColor: .labelColor, secondaryColor: .secondaryLabelColor,
            accentColor: .controlAccentColor, codeFont: .monospacedSystemFont(ofSize: 14, weight: .regular),
            codeBackground: .white)
        let rendered = MarkdownReadRenderer().render("Intro\n\n- [ ] a\n- [x] b\n", context: context)
        var lines: [Int] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let line = MarkdownReadRenderer.taskLine(fromLink: value) { lines.append(line) }
        }
        #expect(lines == [3, 4])
    }
}

import AppKit
import Testing
@testable import JustMD

@Suite("Sidebar model", .serialized)
@MainActor
struct SidebarModelTests {

    @Test("fixture maps to artboard B: root notes, sections, folder rows")
    func mapping() throws {
        let fixture = try SidebarFixture()
        defer { fixture.cleanUp() }
        // A note directly in the root comes before the first section.
        try "# Inbox\n\nLoose thoughts.\n".write(to: fixture.url("Inbox.md"), atomically: true, encoding: .utf8)
        let sidebar = fixture.makeSidebar()
        let window = fixture.host(sidebar)
        defer { window.close() }
        let rows = SidebarFixture.rows(of: sidebar)
        let expected: [(SidebarModel.Kind, String)] = [
            (.note, "Inbox"),
            (.section, "JOURNAL · DECEMBER"),
            (.note, "Monday, December 21"),
            (.note, "Sunday, December 20"),
            (.note, "Saturday, December 19"),
            (.folder, "November"),
            (.section, "ARTICLES"),
            (.note, "Why I write by hand"),
            (.note, "Packing for Lisbon"),
            (.folder, "drafts"),
        ]
        #expect(rows.map(\.kind) == expected.map(\.0))
        #expect(rows.map(\.text) == expected.map(\.1))
    }

    @Test("journal-like folders flatten the newest month; older months are collapsed folder rows with counts")
    func journalFlattening() throws {
        let fixture = try SidebarFixture()
        defer { fixture.cleanUp() }
        let fm = FileManager.default
        // An older year too.
        try fm.createDirectory(at: fixture.url("Journal/2025/12"), withIntermediateDirectories: true)
        try "Old.\n".write(to: fixture.url("Journal/2025/12/2025-12-31.md"), atomically: true, encoding: .utf8)
        let list: SidebarModel.Lister = { url in
            LibraryListing.entries(in: url, showAllFiles: false, sort: .name)
        }
        let layout = try #require(SidebarModel.journalLayout(of: fixture.url("Journal"), list: list, locale: SidebarFixture.locale))
        #expect(layout.currentMonth.lastPathComponent == "12")
        #expect(layout.currentMonth.deletingLastPathComponent().lastPathComponent == "2026")
        #expect(layout.monthName == "December")
        #expect(layout.olderFolders.map(\.url.lastPathComponent) == ["11", "2025"])
        #expect(SidebarModel.sectionCount(for: fixture.url("Journal"), list: list) == 3)
        #expect(SidebarModel.noteCount(in: fixture.url("Journal/2026/11"), list: list) == 24)
        #expect(SidebarModel.journalLayout(of: fixture.url("Articles"), list: list) == nil)

        let sidebar = fixture.makeSidebar()
        let window = fixture.host(sidebar)
        defer { window.close() }
        let outline = sidebar.outlineView
        let november = try #require((0..<outline.numberOfRows).first { row in
            (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? FolderCellView)?.nameField.stringValue == "November"
        })
        let cell = try #require(outline.view(atColumn: 0, row: november, makeIfNecessary: true) as? FolderCellView)
        #expect(cell.countField.stringValue == "24")
        #expect(!outline.isItemExpanded(outline.item(atRow: november)))
        let header = try #require(outline.view(atColumn: 0, row: 0, makeIfNecessary: true) as? SectionHeaderCellView)
        #expect(header.countField.stringValue == "3")
    }

    @Test("month folders show month names; the URL is unchanged")
    func monthNames() {
        let month = URL(fileURLWithPath: "/notes/Journal/2026/12", isDirectory: true)
        #expect(SidebarModel.folderDisplayName(month, locale: SidebarFixture.locale) == "December")
        #expect(month.lastPathComponent == "12")
        #expect(SidebarModel.folderDisplayName(URL(fileURLWithPath: "/notes/Projects/12"), locale: SidebarFixture.locale) == "12")
        #expect(SidebarModel.folderDisplayName(URL(fileURLWithPath: "/notes/2026/13"), locale: SidebarFixture.locale) == "13")
    }

    @Test("sorting: date modified by default, journal entries by the date in their name, folders before notes in order")
    func sorting() throws {
        let fixture = try SidebarFixture()
        defer { fixture.cleanUp() }
        let sidebar = fixture.makeSidebar()
        #expect(sidebar.sort == .modified)
        let list: SidebarModel.Lister = { url in LibraryListing.entries(in: url, showAllFiles: false, sort: .name) }
        let articles = SidebarModel.children(of: fixture.url("Articles"), depth: 1, list: list, sort: .modified)
        #expect(articles.map(\.url.lastPathComponent) == ["Why I write by hand.md", "Packing for Lisbon.md", "drafts"])
        let byName = SidebarModel.children(of: fixture.url("Articles"), depth: 1, list: list, sort: .name)
        #expect(byName.map(\.url.lastPathComponent) == ["Packing for Lisbon.md", "Why I write by hand.md", "drafts"])
        // Journal entries ignore the sort setting.
        let journal = SidebarModel.children(of: fixture.url("Journal"), depth: 1, list: list, sort: .name)
        #expect(journal.prefix(3).map(\.url.lastPathComponent) == ["2026-12-21.md", "2026-12-20.md", "2026-12-19.md"])
        // Folders: year and month folders newest first, others by name.
        let entries = ["b", "a 10", "a 2", "2025", "2026"].map {
            LibraryListing.Entry(url: URL(fileURLWithPath: "/x/\($0)", isDirectory: true), isDirectory: true, modified: .distantPast)
        }
        #expect(SidebarModel.ordered(entries, sort: .name, journal: false).map(\.url.lastPathComponent)
                == ["2026", "2025", "a 2", "a 10", "b"])
    }

    @Test("the active library folder is saved, falls back to the first, and follows reveal")
    func activeRoot() throws {
        let fixture = try SidebarFixture(extraRoots: ["Second"])
        defer { fixture.cleanUp() }
        let second = fixture.folder.appendingPathComponent("Second", isDirectory: true)
        let sidebar = fixture.makeSidebar()
        _ = sidebar.view
        #expect(sidebar.activeRoot?.url.lastPathComponent == "Writing")
        sidebar.setActiveRoot(second)
        #expect(fixture.defaults.string(forKey: SidebarViewController.activeRootKey) == second.standardizedFileURL.path)
        #expect(sidebar.picker.title == "Second")

        // A new sidebar restores it.
        let restored = fixture.makeSidebar()
        _ = restored.view
        #expect(restored.activeRoot?.url.lastPathComponent == "Second")

        // Revealing a note in another library folder switches to it.
        restored.reveal(fixture.journalEntry)
        #expect(restored.activeRoot?.url.lastPathComponent == "Writing")
        #expect(restored.outlineView.selectedRow >= 0)

        // A saved folder that is no longer in the library: the first one.
        fixture.defaults.set("/nowhere", forKey: SidebarViewController.activeRootKey)
        let fallback = fixture.makeSidebar()
        _ = fallback.view
        #expect(fallback.activeRoot?.url.lastPathComponent == "Writing")
    }

    @Test("New Journal Entry goes to Journal/yyyy/MM when the library has a Journal folder")
    func journalEntryPlacement() throws {
        let fixture = try SidebarFixture()
        defer { fixture.cleanUp() }
        let date = SidebarFixture.date(2027, 1, 2)
        let url = LibraryListing.journalEntryURL(for: date, root: fixture.root, fallback: fixture.url("Articles"),
                                                 calendar: SidebarFixture.calendar)
        #expect(url.path.hasSuffix("Writing/Journal/2027/01/2027-01-02.md"))
        let other = fixture.folder.appendingPathComponent("Plain", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let fallback = LibraryListing.journalEntryURL(for: date, root: other, fallback: other, calendar: SidebarFixture.calendar)
        #expect(fallback.path.hasSuffix("Plain/2027-01-02.md"))
    }

    @Test("window title is the note title; the subtitle its folder inside the library")
    func windowTitle() throws {
        let fixture = try SidebarFixture()
        defer { fixture.cleanUp() }
        let text = try String(contentsOf: fixture.journalEntry, encoding: .utf8)
        let parts = MarkdownWindowController.titleParts(for: fixture.journalEntry, text: text, liveTitle: nil, library: fixture.library)
        #expect(parts.title == "Monday, December 21")
        #expect(parts.subtitle == "Journal/2026/12")
        let top = fixture.url("Top.md")
        #expect(MarkdownWindowController.titleParts(for: top, text: "# Top level", liveTitle: nil, library: fixture.library).subtitle == "")
        let outside = URL(fileURLWithPath: "/tmp/elsewhere/Loose note.md")
        let loose = MarkdownWindowController.titleParts(for: outside, text: "# Heading", liveTitle: nil, library: fixture.library)
        #expect(loose.title == "Loose note")
        #expect(loose.subtitle == "")
    }

    @Test("a live edit of the open note retitles its row")
    func liveTitle() throws {
        let fixture = try SidebarFixture()
        defer { fixture.cleanUp() }
        let sidebar = fixture.makeSidebar()
        let window = fixture.host(sidebar)
        defer { window.close() }
        let cache = sidebar.metadataCache
        let metadata = NoteMetadata.parse("# A new title\n\nTyped just now.", url: fixture.journalEntry,
                                          modified: SidebarFixture.now, calendar: SidebarFixture.calendar)
        cache.setLive(metadata, for: fixture.journalEntry)
        let row = sidebar.outlineView.selectedRow
        let cell = try #require(sidebar.outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? NoteCellView)
        #expect(cell.titleField.stringValue == "A new title")
        cache.setLive(nil, for: fixture.journalEntry)
    }
}

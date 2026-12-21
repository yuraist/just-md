import AppKit
@testable import JustMD

/// A library matching artboard B of the design mockup, in a temp folder,
/// with "now" frozen at 2026-12-21 09:00.
@MainActor
struct SidebarFixture {
    let folder: URL
    let root: URL
    let defaults: UserDefaults
    let suiteName: String
    let library: LibraryStore

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    static let locale = Locale(identifier: "en_US")

    static func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 9) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    static let now = date(2026, 12, 21, 9)

    /// - Parameter extraRoots: more library folders, created empty.
    init(extraRoots: [String] = []) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-fixture-\(UUID().uuidString)")
        let root = folder.appendingPathComponent("Writing", isDirectory: true)
        self.folder = folder
        self.root = root
        let fm = FileManager.default
        func write(_ path: String, _ text: String, modified: Date? = nil) throws {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            if let modified { try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        }
        try write("Journal/2026/12/2026-12-21.md", """
        # Monday, December 21

        Woke up before the alarm again. The street was still dark, and the radiator made that ticking sound it only makes in December.

        The best part of the day was the hour after lunch, when the list of small fixes finally turned into one clear thing to build.
        """)
        try write("Journal/2026/12/2026-12-20.md", "# Sunday, December 20\n\nSpent the morning on the editor, chasing the small things that kept catching my eye.\n")
        try write("Journal/2026/12/2026-12-19.md", "# Saturday, December 19\n\nDentist moved, no long run this week. Maybe Thursday if the rain stops.\n")
        for day in 1...24 {
            let name = String(format: "2026-11-%02d", day)
            try write("Journal/2026/11/\(name).md", "Notes for the day.\n")
        }
        try write("Articles/Why I write by hand.md",
                  "# Why I write by hand\n\nFor years I believed speed was the point of a writing tool.\n",
                  modified: Self.date(2026, 12, 18, 15))
        try write("Articles/Packing for Lisbon.md",
                  "# Packing for Lisbon\n\nThree days, one bag. The plan for the long weekend.\n",
                  modified: Self.date(2026, 12, 12, 15))
        for index in 1...5 {
            try write("Articles/drafts/Draft \(index).md", "# Draft \(index)\n\nIdea.\n", modified: Self.date(2026, 10, index))
        }
        var roots = [root.path]
        for name in extraRoots {
            let url = folder.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try "# Note in \(name)\n\nBody.\n".write(to: url.appendingPathComponent("Note in \(name).md"),
                                                    atomically: true, encoding: .utf8)
            roots.append(url.standardizedFileURL.path)
        }
        let suiteName = "com.justmd.tests.sidebar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(roots, forKey: "com.justmd.libraryRoots")
        self.suiteName = suiteName
        self.defaults = defaults
        library = LibraryStore(defaults: defaults)
    }

    var journalEntry: URL { root.appendingPathComponent("Journal/2026/12/2026-12-21.md") }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    /// A sidebar on this library with a synchronous metadata cache.
    func makeSidebar(theme: Theme? = nil, accent: SidebarColor? = nil) -> SidebarViewController {
        let cache = NoteMetadataCache()
        cache.loadsSynchronously = true
        cache.calendar = Self.calendar
        let sidebar = SidebarViewController(library: library, defaults: defaults, metadataCache: cache)
        sidebar.now = { Self.now }
        sidebar.calendar = Self.calendar
        sidebar.locale = Self.locale
        sidebar.themeOverride = theme ?? BuiltinThemes.all.first { $0.id == "builtin.white" }
        sidebar.systemAccentOverride = accent ?? SidebarColor(hex: "#007AFF")
        return sidebar
    }

    /// Hosts the sidebar in an offscreen window at 310 × 700 pt.
    func host(_ sidebar: SidebarViewController, dark: Bool = false) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 310, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 310, height: 700))
        window.contentView = content
        sidebar.view.frame = content.bounds
        sidebar.view.autoresizingMask = [.width, .height]
        content.addSubview(sidebar.view)
        sidebar.applyTheme(force: true)
        sidebar.reveal(journalEntry)
        content.layoutSubtreeIfNeeded()
        sidebar.outlineView.sizeLastColumnToFit()
        sidebar.outlineView.layoutSubtreeIfNeeded()
        return window
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
        UserDefaults().removePersistentDomain(forName: suiteName)
    }

    /// What each row shows, for assertions: kind and main text.
    static func rows(of sidebar: SidebarViewController) -> [(kind: SidebarModel.Kind, text: String)] {
        let outline = sidebar.outlineView
        return (0..<outline.numberOfRows).compactMap { row in
            guard let node = outline.item(atRow: row) as? FileNode else { return nil }
            let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true)
            let text: String
            switch cell {
            case let note as NoteCellView: text = note.titleField.stringValue
            case let folder as FolderCellView: text = folder.nameField.stringValue
            case let section as SectionHeaderCellView: text = section.labelField.stringValue
            default: text = node.name
            }
            return (sidebar.kind(of: node), text)
        }
    }
}

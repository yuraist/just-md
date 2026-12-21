import Foundation

/// How design B presents the folders on disk (spec §3). The tree stays the
/// real one; this only decides what each level is drawn as and in which
/// order, and flattens the newest month of a journal folder under its
/// section header.
nonisolated enum SidebarModel {

    /// What a row is drawn as.
    enum Kind: Equatable {
        /// A folder directly inside the library root.
        case section
        /// A folder two or more levels down.
        case folder
        case note
        /// A non-markdown file (with Show All Files on).
        case file
    }

    typealias Entry = LibraryListing.Entry
    /// Lists a folder (already filtered for Show All Files).
    typealias Lister = (URL) -> [Entry]

    static func kind(isDirectory: Bool, url: URL, depth: Int) -> Kind {
        if isDirectory { return depth <= 1 ? .section : .folder }
        return LibraryListing.isMarkdown(url) ? .note : .file
    }

    // MARK: Names

    static func isYearFolder(_ name: String) -> Bool {
        name.count == 4 && name.allSatisfy(\.isASCII) && Int(name) != nil
    }

    /// `01`–`12` directly inside a four-digit folder.
    static func monthNumber(of url: URL) -> Int? {
        let name = url.lastPathComponent
        guard name.count == 2, let month = Int(name), (1...12).contains(month),
              isYearFolder(url.deletingLastPathComponent().lastPathComponent) else { return nil }
        return month
    }

    static func monthName(_ month: Int, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        let symbols = formatter.standaloneMonthSymbols ?? formatter.monthSymbols ?? []
        guard symbols.indices.contains(month - 1) else { return String(format: "%02d", month) }
        return symbols[month - 1].capitalized(with: locale)
    }

    /// The name a folder row shows: month folders as month names.
    static func folderDisplayName(_ url: URL, locale: Locale = .current) -> String {
        if let month = monthNumber(of: url) { return monthName(month, locale: locale) }
        return url.lastPathComponent
    }

    // MARK: Journal folders

    struct JournalLayout: Equatable {
        /// The newest month folder, whose entries are listed directly
        /// under the section header.
        var currentMonth: URL
        /// Month name for the header label.
        var monthName: String
        /// Rows after the flattened entries: the older months of the newest
        /// year, then the older years.
        var olderFolders: [Entry]
    }

    /// A level-1 folder that holds only year folders, the newest of which has
    /// month folders, is presented as a journal.
    static func journalLayout(of folder: URL, list: Lister, locale: Locale = .current) -> JournalLayout? {
        let entries = list(folder)
        let folders = entries.filter(\.isDirectory)
        // Only year folders (other files, e.g. a stray .DS_Store, are hidden).
        guard !folders.isEmpty, !entries.contains(where: { !$0.isDirectory && LibraryListing.isMarkdown($0.url) }),
              folders.allSatisfy({ isYearFolder($0.url.lastPathComponent) }) else { return nil }
        let years = folders.sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
        guard let newestYear = years.first else { return nil }
        let months = list(newestYear.url).filter { $0.isDirectory && monthNumber(of: $0.url) != nil }
            .sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
        guard let newestMonth = months.first, let number = monthNumber(of: newestMonth.url) else { return nil }
        return JournalLayout(currentMonth: newestMonth.url,
                             monthName: monthName(number, locale: locale),
                             olderFolders: Array(months.dropFirst()) + Array(years.dropFirst()))
    }

    // MARK: Children

    /// What a folder shows beneath it. `depth` is the folder's depth below
    /// the library root (0 for the root itself).
    static func children(of folder: URL, depth: Int, list: Lister,
                         sort: LibraryListing.Sort, inJournal: Bool = false) -> [Entry] {
        if depth == 1, let journal = journalLayout(of: folder, list: list) {
            let entries = ordered(list(journal.currentMonth), sort: sort, journal: true)
                .filter { !$0.isDirectory }
            let currentFolders = ordered(list(journal.currentMonth), sort: sort, journal: true).filter(\.isDirectory)
            return entries + currentFolders + journal.olderFolders
        }
        // Notes (and files) come first, then the folders: in the root before
        // the sections, and inside a section before its folder rows, as in
        // artboard B.
        let entries = ordered(list(folder), sort: sort, journal: inJournal)
        var folders = entries.filter(\.isDirectory)
        if depth == 0 {
            // Journal sections lead, as in artboard B; the rest keep their order.
            let journals = folders.filter { journalLayout(of: $0.url, list: list) != nil }
            folders = journals + folders.filter { entry in !journals.contains(entry) }
        }
        return entries.filter { !$0.isDirectory } + folders
    }

    /// Folders first. Year and month folders newest first, other folders by
    /// name; notes by the sort setting, or by the date in their name inside
    /// a journal.
    static func ordered(_ entries: [Entry], sort: LibraryListing.Sort, journal: Bool) -> [Entry] {
        entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let an = a.url.lastPathComponent, bn = b.url.lastPathComponent
            if a.isDirectory {
                let aDated = isYearFolder(an) || monthNumber(of: a.url) != nil
                let bDated = isYearFolder(bn) || monthNumber(of: b.url) != nil
                if aDated && bDated { return an > bn }
                if aDated != bDated { return aDated }
                return an.localizedStandardCompare(bn) == .orderedAscending
            }
            if journal {
                let ad = NoteMetadata.journalDate(fromFileName: an)
                let bd = NoteMetadata.journalDate(fromFileName: bn)
                switch (ad, bd) {
                case let (x?, y?) where x != y: return x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: break
                }
            }
            if sort == .modified, a.modified != b.modified { return a.modified > b.modified }
            return an.localizedStandardCompare(bn) == .orderedAscending
        }
    }

    /// Notes directly inside a folder (not recursive).
    static func noteCount(in folder: URL, list: Lister) -> Int {
        list(folder).filter { !$0.isDirectory && LibraryListing.isMarkdown($0.url) }.count
    }

    /// Header text of a section: the folder name, or `Journal · December`.
    static func sectionLabel(for folder: URL, list: Lister, locale: Locale = .current) -> String {
        let name = folder.lastPathComponent
        if let journal = journalLayout(of: folder, list: list, locale: locale) {
            return "\(name) · \(journal.monthName)"
        }
        return name
    }

    /// Count on a section header: the notes listed directly in it.
    static func sectionCount(for folder: URL, list: Lister) -> Int {
        if let journal = journalLayout(of: folder, list: list) {
            return noteCount(in: journal.currentMonth, list: list)
        }
        return noteCount(in: folder, list: list)
    }
}

nonisolated extension LibraryListing {
    /// Where New Journal Entry puts today's entry: `Journal/yyyy/MM/` when
    /// the library has a top-level `Journal` folder, else `fallback`.
    static func journalEntryURL(for date: Date, root: URL?, fallback: URL,
                                calendar: Calendar = .current,
                                fileManager: FileManager = .default) -> URL {
        let entry = journalEntry(for: date, calendar: calendar)
        if let root {
            let candidates = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            if let journal = candidates.first(where: {
                $0.lastPathComponent.caseInsensitiveCompare("Journal") == .orderedSame
                    && ((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
            }) {
                let year = String(format: "%04d", calendar.component(.year, from: date))
                let month = String(format: "%02d", calendar.component(.month, from: date))
                return journal.appendingPathComponent(year, isDirectory: true)
                    .appendingPathComponent(month, isDirectory: true)
                    .appendingPathComponent(entry.fileName)
            }
        }
        return fallback.appendingPathComponent(entry.fileName)
    }
}

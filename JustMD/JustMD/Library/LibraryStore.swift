import AppKit
import CoreServices

/// The folders shown in the sidebar. Each is a real folder on disk; the
/// sidebar lists exactly what is inside it and follows changes made anywhere
/// (Finder, other apps, sync) through FSEvents. Folder access survives
/// relaunches as a security-scoped bookmark (shared with `FolderAccess`), so
/// notes, images and assets inside a library folder need no further prompts.
@MainActor
final class LibraryStore {
    static let shared = LibraryStore()

    /// Posted when folders are added or removed.
    nonisolated static let rootsDidChangeNotification = Notification.Name("com.justmd.library.rootsDidChange")
    /// Posted when something changed on disk; `userInfo["paths"]` lists the
    /// changed directories.
    nonisolated static let contentsDidChangeNotification = Notification.Name("com.justmd.library.contentsDidChange")

    private let defaults: UserDefaults
    private let key = "com.justmd.libraryRoots"
    private(set) var roots: [URL] = []
    private var stream: FSEventStreamRef?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let paths = defaults.stringArray(forKey: key) ?? []
        roots = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        for root in roots { FolderAccess.shared.activateGrant(for: root) }
        restartWatching()
    }

    // MARK: Roots

    func add(_ folder: URL) {
        let folder = folder.standardizedFileURL
        guard !roots.contains(where: { $0.path == folder.path }) else { return }
        FolderAccess.shared.store(grantFor: folder)
        roots.append(folder)
        save()
    }

    func remove(_ folder: URL) {
        roots.removeAll { $0.path == folder.standardizedFileURL.path }
        save()
    }

    /// The library folder containing `url`, if any.
    func root(containing url: URL) -> URL? {
        roots.first { AttachmentImporter.isInside(url, folder: $0) }
    }

    /// Asks for a folder to add (Open Folder…).
    func chooseFolder(from window: NSWindow?, completion: @escaping @MainActor (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a folder of notes. JustMD shows its files and subfolders in the sidebar."
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { completion(nil); return }
                LibraryStore.shared.add(url)
                completion(url)
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func save() {
        defaults.set(roots.map(\.path), forKey: key)
        restartWatching()
        NotificationCenter.default.post(name: Self.rootsDidChangeNotification, object: self)
    }

    // MARK: Watching

    private func restartWatching() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        guard !roots.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, _, count, paths, _, _ in
            let array = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let changed = Array(array.prefix(count))
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: LibraryStore.contentsDidChangeNotification,
                    object: nil,
                    userInfo: ["paths": changed]
                )
            }
        }
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            roots.map(\.path) as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.3,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        ) else { return }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(stream)
        self.stream = stream
    }
}

/// What a folder shows in the sidebar: subfolders and notes, sorted like
/// Finder (folders first, then natural name order, or newest first).
nonisolated enum LibraryListing {
    enum Sort: String { case name, modified }

    struct Entry: Equatable {
        var url: URL
        var isDirectory: Bool
        var modified: Date
    }

    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "txt", "text"]

    static func isMarkdown(_ url: URL) -> Bool {
        markdownExtensions.contains(url.pathExtension.lowercased())
    }

    static func entries(in folder: URL, showAllFiles: Bool, sort: Sort,
                        fileManager: FileManager = .default) -> [Entry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .isPackageKey, .isHiddenKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [] }
        var entries: [Entry] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isDirectory = (values?.isDirectory ?? false) && !(values?.isPackage ?? false)
            guard isDirectory || showAllFiles || isMarkdown(url) else { continue }
            entries.append(Entry(url: url, isDirectory: isDirectory,
                                 modified: values?.contentModificationDate ?? .distantPast))
        }
        return sorted(entries, by: sort)
    }

    static func sorted(_ entries: [Entry], by sort: Sort) -> [Entry] {
        entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            switch sort {
            case .modified where !a.isDirectory:
                if a.modified != b.modified { return a.modified > b.modified }
                fallthrough
            default:
                return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
            }
        }
    }

    /// Name shown in the sidebar: notes without their `.md` extension.
    static func displayName(for url: URL, isDirectory: Bool) -> String {
        if !isDirectory, isMarkdown(url), url.pathExtension.lowercased() != "txt" {
            return url.deletingPathExtension().lastPathComponent
        }
        return url.lastPathComponent
    }

    /// File name for a renamed note: keeps the extension when the user typed
    /// a bare title, strips path separators.
    static func fileName(forRenaming original: URL, to title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return nil }
        let ext = original.pathExtension
        let isDirectory = original.hasDirectoryPath
        if isDirectory || ext.isEmpty { return trimmed }
        if (trimmed as NSString).pathExtension.lowercased() == ext.lowercased() { return trimmed }
        if isMarkdown(original), !(trimmed as NSString).pathExtension.isEmpty,
           isMarkdown(URL(fileURLWithPath: trimmed)) {
            return trimmed
        }
        return trimmed + "." + ext
    }

    /// `2026-12-20.md`-style name for a journal entry, and its heading.
    static func journalEntry(for date: Date, calendar: Calendar = .current) -> (fileName: String, heading: String) {
        let file = DateFormatter()
        file.calendar = calendar
        file.timeZone = calendar.timeZone
        file.locale = Locale(identifier: "en_US_POSIX")
        file.dateFormat = "yyyy-MM-dd"
        let title = DateFormatter()
        title.calendar = calendar
        title.timeZone = calendar.timeZone
        title.dateStyle = .full
        title.timeStyle = .none
        return (file.string(from: date) + ".md", title.string(from: date))
    }
}

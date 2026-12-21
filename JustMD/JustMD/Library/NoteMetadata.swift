import Foundation

/// What a note row shows: the title (first heading), a one-line preview of
/// the body and the date the row is labeled with.
nonisolated struct NoteMetadata: Equatable, Sendable {
    var title: String
    var preview: String
    var date: Date

    /// Only this much of a file is read to build its row.
    static let readLimit = 8 * 1024

    // MARK: Parsing

    /// Builds the metadata from a note's text. `modified` is used as the date
    /// unless the file name is a journal date (`2026-12-21.md`).
    static func parse(_ text: String, url: URL, modified: Date, calendar: Calendar = .current) -> NoteMetadata {
        let lines = dropFrontMatter(text.components(separatedBy: .newlines))

        // Classify each line once: skipped (code, comments, rules, images),
        // a heading, or body text.
        enum Line { case skip, heading(Int, String), body(String) }
        var classified: [Line] = []
        var inFence = false
        var inComment = false
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if inFence {
                if line.hasPrefix("```") || line.hasPrefix("~~~") { inFence = false }
                classified.append(.skip); continue
            }
            if inComment {
                if line.contains("-->") { inComment = false }
                classified.append(.skip); continue
            }
            if line.isEmpty { classified.append(.skip); continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") { inFence = true; classified.append(.skip); continue }
            if line.hasPrefix("<!--") {
                if !line.contains("-->") { inComment = true }
                classified.append(.skip); continue
            }
            if let level = headingLevel(line) {
                classified.append(.heading(level, stripInline(String(line.drop(while: { $0 == "#" })))))
                continue
            }
            if isRule(line) || isImageOnly(line) { classified.append(.skip); continue }
            classified.append(.body(collapse(stripInline(stripBlockMarkers(line)))))
        }

        // Title: the first #–### heading. Preview: the first body line after it.
        var title: String?
        var previewStart = 0
        for (index, line) in classified.enumerated() {
            if case let .heading(level, text) = line, level <= 3, !text.isEmpty {
                title = text
                previewStart = index + 1
                break
            }
        }
        var preview = ""
        for line in classified[previewStart...] {
            if case let .body(text) = line, !text.isEmpty { preview = text; break }
        }

        let journalDate = Self.journalDate(fromFileName: url.lastPathComponent, calendar: calendar)
        let fallback: String
        if let journalDate {
            fallback = longDate(journalDate, calendar: calendar)
        } else {
            fallback = LibraryListing.displayName(for: url, isDirectory: false)
        }
        return NoteMetadata(title: title ?? fallback, preview: preview, date: journalDate ?? modified)
    }

    /// Reads at most `readLimit` bytes of the file. Call off the main thread.
    static func load(url: URL, modified: Date, calendar: Calendar = .current) -> NoteMetadata? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: readLimit)) ?? Data()
        // A cut in the middle of a UTF-8 sequence: drop the partial bytes.
        var text = String(data: data, encoding: .utf8)
        var trimmed = data
        while text == nil, !trimmed.isEmpty, data.count - trimmed.count < 4 {
            trimmed.removeLast()
            text = String(data: trimmed, encoding: .utf8)
        }
        return parse(text ?? String(decoding: data, as: UTF8.self), url: url, modified: modified, calendar: calendar)
    }

    // MARK: Dates

    /// The date in a `yyyy-MM-dd…` file name.
    static func journalDate(fromFileName name: String, calendar: Calendar = .current) -> Date? {
        let base = (name as NSString).deletingPathExtension
        guard base.count >= 10 else { return nil }
        let prefix = base.prefix(10)
        let parts = prefix.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        // Only plain dates ("2026-12-21") or a date followed by a separator.
        if base.count > 10 {
            let next = base[base.index(base.startIndex, offsetBy: 10)]
            guard next == " " || next == "_" || next == "-" else { return nil }
        }
        return calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))
    }

    /// "Monday, December 21": a journal entry's title when it has no heading.
    static func longDate(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMd")
        return formatter.string(from: date)
    }

    /// "Today", "Yesterday", "Sat", "Dec 18" or "Dec 18, 2025".
    static func dateLabel(for date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let day = calendar.startOfDay(for: date)
        let today = calendar.startOfDay(for: now)
        let days = calendar.dateComponents([.day], from: day, to: today).day ?? 0
        if days == 0 { return "Today" }
        if days == 1 { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        if days > 1, days <= 6 {
            formatter.setLocalizedDateFormatFromTemplate("EEE")
        } else if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            formatter.setLocalizedDateFormatFromTemplate("MMMd")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("yMMMd")
        }
        return formatter.string(from: date)
    }

    // MARK: Markdown helpers

    private static func dropFrontMatter(_ lines: [String]) -> [String] {
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" else { return lines }
        for index in lines.indices.dropFirst() {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line == "---" || line == "..." { return Array(lines[(index + 1)...]) }
        }
        return lines
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = line.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        return hashes
    }

    private static func isRule(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func isImageOnly(_ line: String) -> Bool {
        let pattern = #"^(!\[[^\]]*\]\([^)]*\)\s*)+$"#
        if line.range(of: pattern, options: .regularExpression) != nil { return true }
        return line.lowercased().hasPrefix("<img") || line.lowercased().hasPrefix("<video") || line.lowercased().hasPrefix("<audio")
    }

    /// Removes list, task and quote markers at the start of a line.
    static func stripBlockMarkers(_ line: String) -> String {
        var s = Substring(line)
        var changed = true
        while changed {
            changed = false
            let trimmed = s.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix(">") {
                s = trimmed.dropFirst()
                changed = true
                continue
            }
            if let first = trimmed.first, "-*+".contains(first), trimmed.dropFirst().first == " " {
                s = trimmed.dropFirst(2)
                changed = true
            } else {
                let digits = trimmed.prefix(while: { $0.isNumber })
                if !digits.isEmpty, digits.count <= 9 {
                    let after = trimmed.dropFirst(digits.count)
                    if let mark = after.first, mark == "." || mark == ")", after.dropFirst().first == " " {
                        s = after.dropFirst(2)
                        changed = true
                    }
                }
            }
            let rest = s.drop(while: { $0 == " " })
            for box in ["[ ] ", "[x] ", "[X] "] where rest.hasPrefix(box) {
                s = rest.dropFirst(box.count)
                changed = true
            }
        }
        return String(s)
    }

    /// Strips inline markdown: emphasis, code, links and images.
    static func stripInline(_ text: String) -> String {
        var s = text
        // Images: keep their alt text out of the preview entirely.
        s = s.replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#, with: "", options: .regularExpression)
        // Links: [text](url) and [text][ref] → text.
        s = s.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[([^\]]*)\]\[[^\]]*\]"#, with: "$1", options: .regularExpression)
        // Autolinks <https://…>.
        s = s.replacingOccurrences(of: #"<(https?://[^>]+)>"#, with: "$1", options: .regularExpression)
        // Inline HTML tags.
        s = s.replacingOccurrences(of: #"</?[A-Za-z][^>]*>"#, with: "", options: .regularExpression)
        // Emphasis, strike-through and code markers.
        s = s.replacingOccurrences(of: #"(\*\*|__|~~|`)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?<![\p{L}\p{N}])[*_]|[*_](?![\p{L}\p{N}])"#, with: "", options: .regularExpression)
        // Trailing closing hashes of an ATX heading.
        s = s.replacingOccurrences(of: #"\s+#+\s*$"#, with: "", options: .regularExpression)
        return collapse(s)
    }

    static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// Note metadata for the sidebar, read off the main thread and cached by
/// path and modification date.
@MainActor
final class NoteMetadataCache {
    static let shared = NoteMetadataCache()

    private struct Key: Hashable {
        var path: String
        var modified: Date
    }

    private var entries: [String: (modified: Date, metadata: NoteMetadata)] = [:]
    private var pending: Set<Key> = []
    /// Live metadata of notes being edited, by path; wins over the disk copy.
    private var live: [String: NoteMetadata] = [:]
    private let queue = DispatchQueue(label: "com.justmd.noteMetadata", qos: .userInitiated, attributes: .concurrent)

    /// Tests read synchronously to render a complete sidebar in one pass.
    var loadsSynchronously = false
    var calendar: Calendar = .current

    /// Posted on the main thread when metadata for a note has loaded or
    /// changed; `object` is the note's standardized URL.
    nonisolated static let didLoadNotification = Notification.Name("com.justmd.noteMetadata.didLoad")

    /// The cached metadata, or nil while it loads (a load is started).
    func metadata(for url: URL, modified: Date) -> NoteMetadata? {
        let path = url.standardizedFileURL.path
        if let live = live[path] { return live }
        if let entry = entries[path], entry.modified == modified { return entry.metadata }
        let key = Key(path: path, modified: modified)
        if loadsSynchronously {
            let metadata = NoteMetadata.load(url: url, modified: modified, calendar: calendar)
                ?? NoteMetadata.parse("", url: url, modified: modified, calendar: calendar)
            entries[path] = (modified, metadata)
            return metadata
        }
        guard !pending.contains(key) else { return entries[path]?.metadata }
        pending.insert(key)
        let calendar = self.calendar
        queue.async { [weak self] in
            let metadata = NoteMetadata.load(url: url, modified: modified, calendar: calendar)
                ?? NoteMetadata.parse("", url: url, modified: modified, calendar: calendar)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pending.remove(key)
                    self.entries[path] = (modified, metadata)
                    NotificationCenter.default.post(name: Self.didLoadNotification, object: url.standardizedFileURL)
                }
            }
        }
        // Show the previous metadata (if any) until the new one is read.
        return entries[path]?.metadata
    }

    /// The open note's metadata, recomputed from its unsaved text.
    func setLive(_ metadata: NoteMetadata?, for url: URL) {
        let path = url.standardizedFileURL.path
        guard live[path] != metadata else { return }
        live[path] = metadata
        NotificationCenter.default.post(name: Self.didLoadNotification, object: url.standardizedFileURL)
    }
}

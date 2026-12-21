import Foundation
import Testing
@testable import JustMD

@Suite("Note metadata")
struct NoteMetadataTests {

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }

    static let locale = Locale(identifier: "en_US")

    static func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    private func parse(_ text: String, name: String = "Note.md") -> NoteMetadata {
        NoteMetadata.parse(text, url: URL(fileURLWithPath: "/tmp/notes/\(name)"),
                           modified: Self.date(2026, 12, 1), calendar: Self.calendar)
    }

    @Test("title comes from the first #, ## or ### heading, inline markdown stripped")
    func titleFromHeading() {
        #expect(parse("# **Why** I _write_\n\nBody").title == "Why I write")
        #expect(parse("Intro line\n\n## Second level\n").title == "Second level")
        #expect(parse("### Third `level`\n").title == "Third level")
        #expect(parse("# [Linked](https://example.com) title #\n").title == "Linked title")
        // #### is not a title.
        #expect(parse("#### Deep\n\nText").title == "Note")
    }

    @Test("no heading: the display name, or the long date for a journal file")
    func titleFallback() {
        #expect(parse("Just text.", name: "Groceries.md").title == "Groceries")
        let journal = NoteMetadata.parse("Just text.", url: URL(fileURLWithPath: "/tmp/2026-12-21.md"),
                                         modified: Self.date(2026, 1, 1), calendar: Self.calendar)
        let expected = NoteMetadata.longDate(Self.date(2026, 12, 21), calendar: Self.calendar, locale: Self.locale)
        #expect(expected == "Monday, December 21")
        // The app formats with the user's locale; compare the en_US form here.
        #expect(NoteMetadata.longDate(journal.date, calendar: Self.calendar, locale: Self.locale) == "Monday, December 21")
        #expect(Self.calendar.isDate(journal.date, inSameDayAs: Self.date(2026, 12, 21)))
    }

    @Test("front matter is skipped for the title and the preview")
    func frontMatter() {
        let text = "---\ntitle: Not this\ntags: [a]\n---\n# Real title\n\nFirst body line.\n"
        let metadata = parse(text)
        #expect(metadata.title == "Real title")
        #expect(metadata.preview == "First body line.")
        let noHeading = parse("---\nk: v\n---\nOnly body.\n", name: "Plain.md")
        #expect(noHeading.title == "Plain")
        #expect(noHeading.preview == "Only body.")
    }

    @Test("preview skips images, comments, rules, code and headings; strips markers and collapses whitespace")
    func previewRules() {
        let text = """
        # Title

        ![photo](assets/a.png)
        <!-- a comment
        over two lines -->
        ---
        ```swift
        let code = 1
        ```
        ## Subheading
        -   [ ]   Buy   **milk**   and  [bread](x.md)
        """
        #expect(parse(text).preview == "Buy milk and bread")
        #expect(parse("# T\n\n> Quoted *line*\n").preview == "Quoted line")
        #expect(parse("# T\n\n1. First item\n").preview == "First item")
        #expect(parse("# T\n\n* star item\n").preview == "star item")
        #expect(parse("# T\n").preview == "")
    }

    @Test("only the first 8 KB is read")
    func readLimit() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("metadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let late = folder.appendingPathComponent("Late heading.md")
        try (String(repeating: "word ", count: 2000) + "\n\n# Hidden title\n").write(to: late, atomically: true, encoding: .utf8)
        let metadata = try #require(NoteMetadata.load(url: late, modified: Date(), calendar: Self.calendar))
        #expect(metadata.title == "Late heading")
        let early = folder.appendingPathComponent("Early.md")
        try ("# Found\n\nBody\n" + String(repeating: "x", count: 20_000)).write(to: early, atomically: true, encoding: .utf8)
        #expect(NoteMetadata.load(url: early, modified: Date(), calendar: Self.calendar)?.title == "Found")
    }

    @Test("date labels: Today, Yesterday, weekday, this year, earlier years")
    func dateLabels() {
        let now = Self.date(2026, 12, 21, 9)
        func label(_ date: Date) -> String {
            NoteMetadata.dateLabel(for: date, now: now, calendar: Self.calendar, locale: Self.locale)
        }
        #expect(label(Self.date(2026, 12, 21, 23)) == "Today")
        #expect(label(Self.date(2026, 12, 20, 1)) == "Yesterday")
        #expect(label(Self.date(2026, 12, 19)) == "Sat")
        #expect(label(Self.date(2026, 12, 15)) == "Tue")
        #expect(label(Self.date(2026, 12, 14)) == "Dec 14")
        #expect(label(Self.date(2026, 1, 3)) == "Jan 3")
        #expect(label(Self.date(2025, 12, 18)) == "Dec 18, 2025")
    }

    @Test("journal dates come from the file name")
    func journalDates() {
        #expect(NoteMetadata.journalDate(fromFileName: "2026-12-21.md", calendar: Self.calendar) == Self.date(2026, 12, 21))
        #expect(NoteMetadata.journalDate(fromFileName: "2026-12-21 Trip.md", calendar: Self.calendar) == Self.date(2026, 12, 21))
        #expect(NoteMetadata.journalDate(fromFileName: "2026-13-01.md", calendar: Self.calendar) == nil)
        #expect(NoteMetadata.journalDate(fromFileName: "Notes 2026.md", calendar: Self.calendar) == nil)
        let metadata = NoteMetadata.parse("# T", url: URL(fileURLWithPath: "/x/2026-12-19.md"),
                                          modified: Self.date(2020, 1, 1), calendar: Self.calendar)
        #expect(metadata.date == Self.date(2026, 12, 19))
    }
}

import AppKit

/// YAML front matter (`---` … `---` at the very top of a file), common in
/// journals and static-site articles. cmark would read it as a rule plus a
/// setext heading, so the parsers see it blanked out (same UTF-16 length, so
/// every range stays valid) and the editor styles it as metadata.
nonisolated enum FrontMatter {
    /// The front matter block, including its closing fence line (without the
    /// final newline), or nil.
    static func range(in source: String) -> NSRange? {
        let ns = source as NSString
        guard ns.length >= 7, source.hasPrefix("---") else { return nil }
        let firstLine = ns.lineRange(for: NSRange(location: 0, length: 0))
        let first = ns.substring(with: firstLine).trimmingCharacters(in: .whitespacesAndNewlines)
        guard first == "---", NSMaxRange(firstLine) < ns.length else { return nil }
        var loc = NSMaxRange(firstLine)
        while loc < ns.length {
            let line = ns.lineRange(for: NSRange(location: loc, length: 0))
            let text = ns.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
            if text == "---" || text == "..." {
                var end = NSMaxRange(line)
                while end > loc, [0x0A, 0x0D].contains(ns.character(at: end - 1)) { end -= 1 }
                return NSRange(location: 0, length: end)
            }
            loc = NSMaxRange(line)
        }
        return nil
    }

    /// `source` with the front matter's characters replaced by spaces.
    static func blanked(_ source: String) -> String {
        guard let range = range(in: source) else { return source }
        let ns = source as NSString
        var units = Array(ns.substring(with: range).utf16)
        for i in units.indices where units[i] != 0x0A && units[i] != 0x0D {
            units[i] = 0x20
        }
        return String(utf16CodeUnits: units, count: units.count) + ns.substring(from: NSMaxRange(range))
    }
}

/// `==highlighted==` text (Bear, iA Writer, Obsidian). Not part of GFM, so it
/// is found with a small scanner over a block's text.
nonisolated enum HighlightMarks {
    struct Match: Equatable {
        var range: NSRange          // whole `==text==`
        var content: NSRange        // `text`
    }

    static func matches(in text: NSString, range: NSRange) -> [Match] {
        var result: [Match] = []
        var i = range.location
        let end = NSMaxRange(range)
        var inCode = false
        while i + 1 < end {
            let c = text.character(at: i)
            if c == 0x60 { inCode.toggle(); i += 1; continue }           // `
            guard !inCode, c == 0x3D, text.character(at: i + 1) == 0x3D else { i += 1; continue }  // ==
            let start = i
            var j = i + 2
            guard j < end, !isSpace(text.character(at: j)), text.character(at: j) != 0x3D else { i += 2; continue }
            var found = false
            while j + 1 < end {
                let d = text.character(at: j)
                if d == 0x0A { break }
                if d == 0x3D, text.character(at: j + 1) == 0x3D, !isSpace(text.character(at: j - 1)) {
                    found = true
                    break
                }
                j += 1
            }
            if found {
                result.append(Match(
                    range: NSRange(location: start, length: j + 2 - start),
                    content: NSRange(location: start + 2, length: j - start - 2)
                ))
                i = j + 2
            } else {
                i += 2
            }
        }
        return result
    }

    private static func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A }
}

/// Footnote references (`[^1]`) and definitions (`[^1]: …`).
nonisolated enum FootnoteMarks {
    static func references(in text: NSString, range: NSRange) -> [NSRange] {
        var result: [NSRange] = []
        var i = range.location
        let end = NSMaxRange(range)
        while i + 2 < end {
            guard text.character(at: i) == 0x5B, text.character(at: i + 1) == 0x5E else { i += 1; continue }  // [^
            var j = i + 2
            while j < end, text.character(at: j) != 0x5D, text.character(at: j) != 0x20, text.character(at: j) != 0x0A { j += 1 }
            if j < end, text.character(at: j) == 0x5D, j > i + 2 {
                result.append(NSRange(location: i, length: j + 1 - i))
                i = j + 1
            } else {
                i += 2
            }
        }
        return result
    }
}

/// A block the editor draws in place of its source while the caret is
/// elsewhere: an image (or other embedded file) or a table.
nonisolated final class RenderedBlock: NSObject, @unchecked Sendable {
    enum Kind: Int { case image, table }

    let kind: Kind
    /// Image: the link destination as written. Table: the table's Markdown.
    let source: String
    let alt: String

    init(kind: Kind, source: String, alt: String = "") {
        self.kind = kind
        self.source = source
        self.alt = alt
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? RenderedBlock else { return false }
        return other.kind == kind && other.source == source && other.alt == alt
    }

    override var hash: Int { source.hashValue ^ kind.rawValue }
}

/// File types the editor embeds (`![](file)`) and that drops insert as embeds.
nonisolated enum MediaKind: Equatable {
    case image, video, audio, pdf, other

    static func of(pathExtension ext: String) -> MediaKind {
        switch ext.lowercased() {
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "tif", "tiff", "bmp", "webp", "svg", "avif":
            return .image
        case "mov", "mp4", "m4v", "avi", "mkv", "webm":
            return .video
        case "mp3", "m4a", "wav", "aiff", "aif", "aac", "flac", "ogg", "caf":
            return .audio
        case "pdf":
            return .pdf
        default:
            return .other
        }
    }
}

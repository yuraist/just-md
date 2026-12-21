import Foundation

/// A single text replacement plus the selection to set afterwards.
nonisolated struct TextEdit: Equatable, Sendable {
    var range: NSRange
    var replacement: String
    var selection: NSRange
}

/// The structural prefix of a Markdown line: indentation, then a list marker
/// (`-`, `*`, `+`, `1.`, `1)`), an optional task box (`[ ]`/`[x]`), or a
/// blockquote marker (`>`).
nonisolated struct LinePrefix: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case bullet(Character)
        case ordered(Int, Character)   // number, delimiter (`.` or `)`)
        case quote
    }

    var indent: String
    var kind: Kind
    /// Whether the item carries a task box, and its state.
    var task: Bool?
    /// Length (UTF-16) of the whole prefix including the trailing space(s).
    var length: Int
    /// Offset (UTF-16) of the list marker character inside the line.
    var markerOffset: Int { (indent as NSString).length }

    /// The prefix a new line continuing this item starts with.
    var continuation: String {
        switch kind {
        case .bullet(let c):
            return indent + String(c) + " " + (task != nil ? "[ ] " : "")
        case .ordered(let n, let d):
            return indent + "\(n + 1)" + String(d) + " " + (task != nil ? "[ ] " : "")
        case .quote:
            return indent + "> "
        }
    }

    /// Width (UTF-16) of the marker plus its following spaces, excluding any
    /// task box: where a nested item's marker must start.
    var contentColumn: Int {
        switch kind {
        case .bullet: return markerOffset + 2
        case .ordered(let n, _): return markerOffset + "\(n)".count + 2
        case .quote: return markerOffset + 2
        }
    }
}

/// Pure editing helpers for structural Markdown editing: list continuation on
/// Return, indenting list items with Tab, removing a list marker with
/// Backspace, and line-prefix toggles for the Format menu. Each returns the
/// edit to apply (or nil to fall back to the text view's default behavior).
nonisolated enum MarkdownEditing {

    // MARK: Prefix parsing

    static func prefix(ofLine line: String) -> LinePrefix? {
        let chars = Array(line.utf16)
        var i = 0
        while i < chars.count, chars[i] == 0x20 || chars[i] == 0x09 { i += 1 }
        let indent = String(utf16CodeUnits: chars, count: i)
        guard i < chars.count else { return nil }
        let c = chars[i]
        var kind: LinePrefix.Kind
        var j = i
        if c == 0x2D || c == 0x2A || c == 0x2B {           // - * +
            kind = .bullet(Character(UnicodeScalar(c)!))
            j = i + 1
        } else if c == 0x3E {                               // >
            kind = .quote
            j = i + 1
            if j < chars.count, chars[j] == 0x20 { j += 1 }
            return LinePrefix(indent: indent, kind: kind, task: nil, length: j)
        } else if c >= 0x30 && c <= 0x39 {
            var k = i
            var number = 0
            while k < chars.count, chars[k] >= 0x30, chars[k] <= 0x39, k - i < 9 {
                number = number * 10 + Int(chars[k] - 0x30)
                k += 1
            }
            guard k < chars.count, chars[k] == 0x2E || chars[k] == 0x29 else { return nil }  // . )
            kind = .ordered(number, Character(UnicodeScalar(chars[k])!))
            j = k + 1
        } else {
            return nil
        }
        // A list marker needs a following space (or end of line: an empty item).
        if j < chars.count {
            guard chars[j] == 0x20 || chars[j] == 0x09 else { return nil }
            j += 1
        }
        // A bullet `-` followed by more dashes is a thematic break, not a list.
        if c == 0x2D || c == 0x2A {
            let rest = chars[i...].filter { $0 != 0x20 && $0 != 0x09 }
            if rest.count >= 3, rest.allSatisfy({ $0 == c }) { return nil }
        }
        var task: Bool?
        if j + 2 < chars.count, chars[j] == 0x5B, chars[j + 2] == 0x5D,      // [ ]
           [0x20, 0x78, 0x58].contains(chars[j + 1]) {
            let after = j + 3
            if after == chars.count || chars[after] == 0x20 {
                task = chars[j + 1] != 0x20
                j = min(chars.count, after + 1)
            }
        }
        return LinePrefix(indent: indent, kind: kind, task: task, length: j)
    }

    /// The line containing `location`, without its line terminator.
    static func lineRange(in text: NSString, at location: Int) -> NSRange {
        var start = 0, end = 0, contentsEnd = 0
        text.getLineStart(&start, end: &end, contentsEnd: &contentsEnd,
                          for: NSRange(location: min(location, text.length), length: 0))
        return NSRange(location: start, length: contentsEnd - start)
    }

    // MARK: Embeds

    /// Text that inserts `snippets` (image or file links) at `location` as a
    /// block of their own: blank lines separate them from surrounding text, so
    /// an image is an image-only paragraph and renders inline.
    static func embedBlock(_ snippets: [String], in text: NSString, at location: Int) -> String {
        let loc = min(max(0, location), text.length)
        var block = snippets.joined(separator: "\n\n")
        if loc > 0 {
            if text.character(at: loc - 1) != 0x0A {
                block = "\n\n" + block                  // mid-line: end the paragraph
            } else if loc > 1, text.character(at: loc - 2) != 0x0A {
                block = "\n" + block                     // line start right under text
            }
        }
        let atLineEnd = loc >= text.length || text.character(at: loc) == 0x0A
        block += atLineEnd ? "\n" : "\n\n"
        return block
    }

    // MARK: Return

    /// Return inside a list item or quote: continue the structure on the new
    /// line. Return on an empty item ends the list (the marker is removed).
    static func newline(in text: NSString, selection: NSRange) -> TextEdit? {
        let line = lineRange(in: text, at: selection.location)
        guard NSMaxRange(selection) <= NSMaxRange(line) else { return nil }
        let lineString = text.substring(with: line)
        guard let prefix = prefix(ofLine: lineString) else { return nil }
        // Caret inside the marker itself: plain newline.
        guard selection.location >= line.location + prefix.length else { return nil }

        let content = (lineString as NSString).substring(from: prefix.length)
        if content.trimmingCharacters(in: .whitespaces).isEmpty {
            // Empty item: outdent a nested item, otherwise end the list.
            if !prefix.indent.isEmpty, prefix.kind != .quote {
                let indentLength = (prefix.indent as NSString).length
                let drop = min(indentLength, indentStep(for: prefix, in: text, line: line))
                let edit = NSRange(location: line.location, length: drop)
                return TextEdit(range: edit, replacement: "",
                                selection: NSRange(location: selection.location - drop, length: 0))
            }
            let edit = NSRange(location: line.location, length: line.length)
            return TextEdit(range: edit, replacement: "",
                            selection: NSRange(location: line.location, length: 0))
        }
        let insertion = "\n" + prefix.continuation
        return TextEdit(range: selection, replacement: insertion,
                        selection: NSRange(location: selection.location + (insertion as NSString).length, length: 0))
    }

    // MARK: Tab / Shift-Tab

    /// Tab on a list item nests it under the previous item; Shift-Tab moves it
    /// back out. Works on every line the selection touches.
    static func indent(in text: NSString, selection: NSRange, outdent: Bool) -> TextEdit? {
        let first = lineRange(in: text, at: selection.location)
        guard let firstPrefix = prefix(ofLine: text.substring(with: first)),
              firstPrefix.kind != .quote else { return nil }
        let step = indentStep(for: firstPrefix, in: text, line: first)

        let lastLoc = selection.length > 0 ? NSMaxRange(selection) - 1 : selection.location
        let last = lineRange(in: text, at: max(selection.location, lastLoc))
        let block = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        let lines = text.substring(with: block).components(separatedBy: "\n")
        var out: [String] = []
        var caretShift = 0
        for (index, line) in lines.enumerated() {
            var string = line
            if prefix(ofLine: string) != nil {
                if outdent {
                    let leading = string.prefix(while: { $0 == " " || $0 == "\t" })
                    let remove = min(leading.count, step)
                    if remove == 0 && index == 0 { return nil }
                    string.removeFirst(remove)
                    if index == 0 { caretShift = -remove }
                } else {
                    string = String(repeating: " ", count: step) + string
                    if index == 0 { caretShift = step }
                }
            }
            out.append(string)
        }
        let result = out.joined(separator: "\n")
        let newSelection: NSRange
        if selection.length == 0 {
            newSelection = NSRange(location: max(first.location, selection.location + caretShift), length: 0)
        } else {
            newSelection = NSRange(location: block.location, length: (result as NSString).length)
        }
        return TextEdit(range: block, replacement: result, selection: newSelection)
    }

    /// Spaces a nested item is indented by: the content column of the nearest
    /// list item above with a smaller indent (so `1. ` nests by 3, `- ` by 2).
    static func indentStep(for prefix: LinePrefix, in text: NSString, line: NSRange) -> Int {
        var loc = line.location
        while loc > 0 {
            let previous = lineRange(in: text, at: loc - 1)
            let string = text.substring(with: previous)
            if let p = Self.prefix(ofLine: string), p.kind != .quote {
                if p.markerOffset < prefix.markerOffset || previous.location == 0 || p.markerOffset == prefix.markerOffset {
                    return max(2, p.contentColumn - p.markerOffset)
                }
            } else if !string.trimmingCharacters(in: .whitespaces).isEmpty && !string.hasPrefix(" ") {
                break
            }
            loc = previous.location
        }
        return max(2, prefix.contentColumn - prefix.markerOffset)
    }

    // MARK: Backspace

    /// Backspace at the start of an item's text removes the marker (keeping
    /// the text) instead of deleting one hidden character at a time.
    static func backspace(in text: NSString, selection: NSRange) -> TextEdit? {
        guard selection.length == 0 else { return nil }
        let line = lineRange(in: text, at: selection.location)
        guard let prefix = prefix(ofLine: text.substring(with: line)) else { return nil }
        let contentStart = line.location + prefix.length
        guard selection.location == contentStart, prefix.length > 0 else { return nil }
        // Keep the indentation; drop the marker (and task box).
        let markerStart = line.location + prefix.markerOffset
        let range = NSRange(location: markerStart, length: contentStart - markerStart)
        return TextEdit(range: range, replacement: "", selection: NSRange(location: markerStart, length: 0))
    }

    // MARK: Line prefix toggles (Format menu)

    enum BlockStyle: Equatable, Sendable {
        case heading(Int)
        case bulletList
        case numberedList
        case taskList
        case quote
    }

    /// Applies (or removes, when every line already has it) a block style to
    /// every line the selection touches.
    static func toggle(_ style: BlockStyle, in text: NSString, selection: NSRange) -> TextEdit {
        let first = lineRange(in: text, at: selection.location)
        let lastLoc = selection.length > 0 ? NSMaxRange(selection) - 1 : selection.location
        let last = lineRange(in: text, at: max(selection.location, lastLoc))
        let block = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        let lines = text.substring(with: block).components(separatedBy: "\n")

        func stripped(_ line: String) -> (indent: String, body: String) {
            var body = line
            let indent = String(body.prefix(while: { $0 == " " || $0 == "\t" }))
            body.removeFirst(indent.count)
            if let p = prefix(ofLine: line) {
                body = (line as NSString).substring(from: p.length)
            }
            let hashes = body.prefix(while: { $0 == "#" })
            if !hashes.isEmpty, hashes.count <= 6,
               body.dropFirst(hashes.count).first == " " || body.count == hashes.count {
                body = String(body.dropFirst(hashes.count).drop(while: { $0 == " " }))
            }
            return (indent, body)
        }

        func has(_ line: String) -> Bool {
            let p = prefix(ofLine: line)
            switch style {
            case .heading(let level):
                let trimmed = line.drop(while: { $0 == " " })
                return trimmed.hasPrefix(String(repeating: "#", count: level) + " ")
                    && !trimmed.hasPrefix(String(repeating: "#", count: level + 1))
            case .bulletList:
                if case .bullet = p?.kind, p?.task == nil { return true }
                return false
            case .numberedList:
                if case .ordered = p?.kind { return p?.task == nil }
                return false
            case .taskList:
                return p?.task != nil
            case .quote:
                return p?.kind == .quote
            }
        }

        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let remove = !nonEmpty.isEmpty && nonEmpty.allSatisfy(has)
        var number = 1
        var out: [String] = []
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty && lines.count > 1 {
                out.append(line)
                continue
            }
            let (indent, body) = stripped(line)
            if remove {
                out.append(indent + body)
                continue
            }
            switch style {
            case .heading(let level): out.append(String(repeating: "#", count: level) + " " + body)
            case .bulletList: out.append(indent + "- " + body)
            case .numberedList: out.append(indent + "\(number). " + body); number += 1
            case .taskList: out.append(indent + "- [ ] " + body)
            case .quote: out.append(indent + "> " + body)
            }
        }
        let replacement = out.joined(separator: "\n")
        let newLength = (replacement as NSString).length
        let selectionOut: NSRange
        if selection.length == 0 {
            // Keep the caret at the end of the (single) line.
            selectionOut = NSRange(location: block.location + newLength, length: 0)
        } else {
            selectionOut = NSRange(location: block.location, length: newLength)
        }
        return TextEdit(range: block, replacement: replacement, selection: selectionOut)
    }

    // MARK: Inline wraps

    /// Wraps the selection in `open`/`close` (or unwraps it when already
    /// wrapped). With an empty selection, inserts the pair and puts the caret
    /// between them.
    static func wrap(in text: NSString, selection: NSRange, open: String, close: String) -> TextEdit {
        let o = (open as NSString).length
        let c = (close as NSString).length
        if selection.location >= o, NSMaxRange(selection) + c <= text.length,
           text.substring(with: NSRange(location: selection.location - o, length: o)) == open,
           text.substring(with: NSRange(location: NSMaxRange(selection), length: c)) == close {
            let range = NSRange(location: selection.location - o, length: selection.length + o + c)
            return TextEdit(range: range, replacement: text.substring(with: selection),
                            selection: NSRange(location: selection.location - o, length: selection.length))
        }
        let inner = text.substring(with: selection)
        return TextEdit(range: selection, replacement: open + inner + close,
                        selection: NSRange(location: selection.location + o, length: selection.length))
    }

    /// `[selection](url)`, with the caret (or `url` placeholder) selected.
    static func link(in text: NSString, selection: NSRange, url: String?) -> TextEdit {
        let label = text.substring(with: selection)
        let target = url ?? "https://"
        let replacement = "[\(label)](\(target))"
        let labelLength = (label as NSString).length
        let selectionOut: NSRange
        if label.isEmpty {
            selectionOut = NSRange(location: selection.location + 1, length: 0)
        } else if url == nil {
            selectionOut = NSRange(location: selection.location + labelLength + 3, length: (target as NSString).length)
        } else {
            selectionOut = NSRange(location: selection.location + (replacement as NSString).length, length: 0)
        }
        return TextEdit(range: selection, replacement: replacement, selection: selectionOut)
    }

    /// A blank table skeleton inserted on its own lines.
    static func table(in text: NSString, selection: NSRange, columns: Int = 3, rows: Int = 2) -> TextEdit {
        let header = "| " + (1...columns).map { "Column \($0)" }.joined(separator: " | ") + " |"
        let rule = "|" + String(repeating: " --- |", count: columns)
        let row = "|" + String(repeating: "     |", count: columns)
        var body = ([header, rule] + Array(repeating: row, count: rows)).joined(separator: "\n")
        let before = selection.location > 0 && text.character(at: selection.location - 1) != 0x0A ? "\n\n" : ""
        let after = NSMaxRange(selection) < text.length && text.character(at: NSMaxRange(selection)) == 0x0A ? "\n" : "\n\n"
        body = before + body + after
        let start = selection.location + (before as NSString).length + 2
        return TextEdit(range: selection, replacement: body,
                        selection: NSRange(location: start, length: ("Column 1" as NSString).length))
    }
}

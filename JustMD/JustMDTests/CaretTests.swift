import AppKit
import Testing
@testable import JustMD

/// With a tall line height the caret is as tall as the text, not the line.
@Suite("Caret size")
@MainActor
struct CaretTests {
    private func makeView(_ text: String) -> MarkdownTextView {
        let storage = MarkdownTextStorage()
        storage.highlighter = SyntaxHighlighter(parser: MarkdownParser())
        storage.highlightContext = HighlightContext(
            baseFont: .systemFont(ofSize: 18), textColor: .labelColor, secondaryColor: .secondaryLabelColor,
            accentColor: .controlAccentColor, codeFont: .monospacedSystemFont(ofSize: 15, weight: .regular),
            codeBackground: .white, lineHeightMultiple: 1.75)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
        storage.applyHighlightingNow()
        let view = MarkdownTextView(storage: storage)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.layoutManager?.ensureLayout(for: view.textContainer!)
        return view
    }

    /// The system's caret rect: the whole line fragment at the caret.
    private func lineRect(in view: MarkdownTextView, at index: Int) -> NSRect {
        let layoutManager = view.layoutManager!
        let glyph = layoutManager.glyphIndexForCharacter(at: index)
        var rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        rect.origin.x += view.textContainerOrigin.x
        rect.origin.y += view.textContainerOrigin.y
        rect.size.width = 1
        return rect
    }

    @Test("body text: the caret spans the font, not the 1.75× line, and sits on the baseline")
    func bodyCaret() throws {
        let view = makeView("First paragraph of body text.\n\nSecond one.\n")
        view.setSelectedRange(NSRange(location: 5, length: 0))
        let line = lineRect(in: view, at: 5)
        let fitted = view.fittedInsertionPointRect(line)
        let font = try #require(view.typingAttributes[.font] as? NSFont)
        #expect(fitted.height == ceil(font.ascender - font.descender))
        #expect(fitted.height < line.height * 0.8)
        // Inside the line, at its bottom part where the glyphs are.
        #expect(fitted.minY >= line.minY)
        #expect(fitted.maxY <= line.maxY)
        let layoutManager = try #require(view.layoutManager)
        let glyph = layoutManager.glyphIndexForCharacter(at: 5)
        let baseline = line.minY + layoutManager.location(forGlyphAt: glyph).y
        #expect(abs(fitted.minY - (baseline - font.ascender)) <= 1)
    }

    @Test("a heading gets a taller caret than body text")
    func headingCaret() throws {
        let view = makeView("# Monday, December 21\n\nBody.\n")
        view.setSelectedRange(NSRange(location: 8, length: 0))
        let heading = view.fittedInsertionPointRect(lineRect(in: view, at: 8))
        view.setSelectedRange(NSRange(location: 25, length: 0))
        let body = view.fittedInsertionPointRect(lineRect(in: view, at: 25))
        #expect(heading.height > body.height)
    }

    @Test("an empty last line keeps a text-height caret")
    func emptyLastLine() throws {
        let view = makeView("Body.\n")
        view.setSelectedRange(NSRange(location: 6, length: 0))
        let extra = try #require(view.layoutManager?.extraLineFragmentRect)
        var line = extra
        line.origin.y += view.textContainerOrigin.y
        let fitted = view.fittedInsertionPointRect(line)
        let font = try #require(view.typingAttributes[.font] as? NSFont)
        if line.height > ceil(font.ascender - font.descender) {
            #expect(fitted.height == ceil(font.ascender - font.descender))
            #expect(fitted.maxY <= line.maxY)
        }
    }
}

import AppKit

/// Layout manager that draws the chrome attribute-based styling can't: the
/// horizontal-rule line standing in for hidden `---` characters and the
/// accent bar alongside blockquotes.
nonisolated final class MarkdownLayoutManager: NSLayoutManager {

    weak var visibility: MarkerVisibilityController?

    /// Draws the editor's rendered blocks (images, tables). Main-thread only;
    /// background layout is off for this layout manager.
    nonisolated(unsafe) var blockRenderer: InlineBlockRenderer?

    /// Range and block under the rendered-block attribute at `index`, when it
    /// is currently drawn (outside the active paragraph).
    func renderedBlock(at index: Int) -> (block: RenderedBlock, range: NSRange)? {
        guard let storage = textStorage, index >= 0, index < storage.length else { return nil }
        var full = NSRange(location: 0, length: 0)
        guard let block = storage.attribute(MarkdownAttribute.renderedBlock, at: index,
                                            longestEffectiveRange: &full,
                                            in: NSRange(location: 0, length: storage.length)) as? RenderedBlock
        else { return nil }
        if let active = visibility?.activeRange, NSIntersectionRange(full, active).length > 0 { return nil }
        return (block, full)
    }

    /// Line fragment rect (container coordinates) reserved for a rendered block.
    func renderedBlockRect(for range: NSRange) -> CGRect {
        // Anchor on the first line's newline: leading `.null` glyphs report
        // the previous line's fragment.
        guard let storage = textStorage, storage.length > 0 else { return .zero }
        let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: range.location, length: 0))
        let anchor = min(max(paragraph.location, NSMaxRange(paragraph) - 1), storage.length - 1)
        let glyph = glyphIndexForCharacter(at: anchor)
        guard glyph < numberOfGlyphs else { return .zero }
        return lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
    }

    /// Re-measures every rendered image block (after an image loads).
    func invalidateRenderedBlocks(kind: RenderedBlock.Kind? = nil) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let all = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(MarkdownAttribute.renderedBlock, in: all, options: []) { value, range, _ in
            guard let block = value as? RenderedBlock, kind == nil || block.kind == kind else { return }
            invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
            invalidateDisplay(forCharacterRange: range)
        }
    }

    // Inline code and ==highlights== get rounded backgrounds instead of
    // TextKit's hard-edged rectangles. Selection highlighting passes through.
    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>, count rectCount: Int,
                                          forCharacterRange charRange: NSRange, color: NSColor) {
        guard let storage = textStorage, charRange.location < storage.length,
              let own = storage.attribute(.backgroundColor, at: charRange.location, effectiveRange: nil) as? NSColor,
              own == color else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        // The rects span the whole line height (including the extra line
        // spacing above the glyphs); hug the text instead.
        let font = storage.attribute(.font, at: charRange.location, effectiveRange: nil) as? NSFont
        let textHeight = font.map { ceil($0.ascender - $0.descender) + 4 } ?? 20
        color.setFill()
        for i in 0..<rectCount {
            var rect = rectArray[i]
            if rect.height > textHeight {
                rect.origin.y = rect.maxY - textHeight - 1
                rect.size.height = textHeight
            }
            rect = rect.insetBy(dx: -2, dy: 0)
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        }
    }

    /// Line-fragment rect of a line whose visible characters are all hidden
    /// (HR dashes, table alignment row). Anchored on the trailing newline's
    /// glyph — newlines are never hidden and always belong to their own line,
    /// while `boundingRect(forGlyphRange:)` drifts to the line above when the
    /// leading glyphs are `.null`.
    func hiddenLineRect(forCharacterRange range: NSRange) -> CGRect? {
        guard let storage = textStorage, storage.length > 0 else { return nil }
        let anchorChar = min(NSMaxRange(range), storage.length - 1)
        let glyph = glyphIndexForCharacter(at: anchorChar)
        guard glyph < numberOfGlyphs else { return nil }
        return lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
    }

    /// Union of the line-fragment rects that contain *visible* glyphs of the
    /// range. `boundingRect(forGlyphRange:)` mis-reports ranges whose leading
    /// glyphs are `.null` (hidden markers) — it lands on the line above.
    func visibleLineFragmentUnion(forCharacterRange range: NSRange) -> CGRect {
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var union = CGRect.null
        var g = glyphs.location
        while g < NSMaxRange(glyphs), g < numberOfGlyphs {
            guard propertyForGlyph(at: g) != .null else { g += 1; continue }
            var lineRange = NSRange(location: 0, length: 0)
            let rect = lineFragmentUsedRect(forGlyphAt: g, effectiveRange: &lineRange)
            union = union.union(rect)
            g = max(NSMaxRange(lineRange), g + 1)
        }
        return union
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        guard let storage = textStorage, storage.length > 0,
              let container = textContainers.first else {
            super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
            return
        }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let context = (storage as? MarkdownTextStorage)?.highlightContext
        let secondary = context?.secondaryColor ?? .secondaryLabelColor
        let active = visibility?.activeRange ?? NSRange(location: 0, length: 0)
        let padding = container.lineFragmentPadding
        let whole = NSRange(location: 0, length: storage.length)

        // Code panels go under everything else, selection included.
        var drawnPanels = Set<Int>()
        storage.enumerateAttribute(MarkdownAttribute.codeBlock, in: charRange, options: []) { value, range, _ in
            guard value as? Bool == true else { return }
            var full = range
            _ = storage.attribute(MarkdownAttribute.codeBlock, at: range.location, longestEffectiveRange: &full, in: whole)
            guard drawnPanels.insert(full.location).inserted else { return }
            let glyphs = glyphRange(forCharacterRange: full, actualCharacterRange: nil)
            var panel = CGRect.null
            enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, _, _ in
                panel = panel.union(rect)
            }
            guard !panel.isNull else { return }
            let frame = CGRect(x: origin.x + padding, y: panel.minY + origin.y,
                               width: container.size.width - padding * 2, height: panel.height)
            (context?.codeBackground ?? NSColor(white: 0.95, alpha: 1)).setFill()
            NSBezierPath(roundedRect: frame, xRadius: 8, yRadius: 8).fill()
        }

        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)

        // Rendered blocks (images, tables) in their reserved line fragments.
        if let renderer = blockRenderer {
            var seen = Set<Int>()
            storage.enumerateAttribute(MarkdownAttribute.renderedBlock, in: charRange, options: []) { value, range, _ in
                guard value is RenderedBlock else { return }
                guard let (block, full) = renderedBlock(at: range.location),
                      seen.insert(full.location).inserted else { return }
                let rect = renderedBlockRect(for: full).offsetBy(dx: origin.x, dy: origin.y)
                MainActor.assumeIsolated {
                    renderer.draw(block, in: rect, padding: padding)
                }
            }
        }

        // Front matter: a hairline under the metadata block.
        if charRange.location == 0, let front = FrontMatter.range(in: storage.string),
           NSIntersectionRange(front, active).length == 0 {
            let glyphs = glyphRange(forCharacterRange: front, actualCharacterRange: nil)
            var rect = CGRect.null
            enumerateLineFragments(forGlyphRange: glyphs) { r, _, _, _, _ in rect = rect.union(r) }
            if !rect.isNull {
                let y = (rect.maxY + origin.y).rounded() + 0.5
                secondary.withAlphaComponent(0.25).setFill()
                NSRect(x: origin.x + padding, y: y, width: container.size.width - padding * 2, height: 1).fill()
            }
        }

        // Horizontal rule where the raw `---` is hidden. When the paragraph is
        // active the dimmed dashes show instead, so skip drawing.
        storage.enumerateAttribute(MarkdownAttribute.thematicBreak, in: charRange, options: []) { value, range, _ in
            guard value as? Bool == true,
                  NSIntersectionRange(range, active).length == 0,
                  let rect = hiddenLineRect(forCharacterRange: range) else { return }
            let y = (rect.midY + origin.y).rounded() + 0.5
            let line = NSRect(
                x: origin.x + padding,
                y: y,
                width: container.size.width - padding * 2,
                height: 1
            )
            secondary.withAlphaComponent(0.35).setFill()
            line.fill()
        }

        // Blockquote accent bar. The rect comes from the visible line
        // fragments only — with the leading `>` glyphs hidden, boundingRect
        // would report the blank line above the quote.
        storage.enumerateAttribute(MarkdownAttribute.blockQuote, in: charRange, options: []) { value, range, _ in
            guard value as? Bool == true else { return }
            let rect = visibleLineFragmentUnion(forCharacterRange: range)
            guard !rect.isNull, rect.height > 0 else { return }
            let bar = NSRect(
                x: origin.x + padding + 2,
                y: rect.minY + origin.y + 1,
                width: 3,
                height: max(0, rect.height - 2)
            )
            secondary.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}

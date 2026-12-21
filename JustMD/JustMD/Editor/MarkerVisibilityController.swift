import AppKit
import CoreText

/// Pure logic for deciding which marker characters are hidden, separated from
/// the layout-manager plumbing so it can be unit-tested.
nonisolated enum MarkerVisibility {
    /// Returns the sub-ranges of `span` that must be hidden from layout:
    /// characters tagged `MarkdownAttribute.marker` that fall outside
    /// `activeRange` (the caret's paragraph, where markers stay visible).
    static func hiddenRanges(
        in span: NSRange,
        attributed: NSAttributedString,
        activeRange: NSRange
    ) -> [NSRange] {
        let start = max(0, span.location)
        let end = min(NSMaxRange(span), attributed.length)
        guard end > start else { return [] }
        let limit = NSRange(location: start, length: end - start)

        var result: [NSRange] = []
        attributed.enumerateAttribute(MarkdownAttribute.marker, in: limit, options: []) { value, range, _ in
            guard value as? Bool == true else { return }
            if NSIntersectionRange(range, activeRange).length == 0 {
                result.append(range)
                return
            }
            // Partial overlap with the active paragraph: hide only the parts
            // outside it.
            if range.location < activeRange.location {
                let len = min(NSMaxRange(range), activeRange.location) - range.location
                result.append(NSRange(location: range.location, length: len))
            }
            if NSMaxRange(range) > NSMaxRange(activeRange) {
                let s = max(range.location, NSMaxRange(activeRange))
                result.append(NSRange(location: s, length: NSMaxRange(range) - s))
            }
        }
        var always: [NSRange] = []
        attributed.enumerateAttribute(MarkdownAttribute.alwaysHidden, in: limit, options: []) { value, range, _ in
            if value as? Bool == true { always.append(range) }
        }
        guard !always.isEmpty else { return result }
        return merge(result + always)
    }

    /// Sorted, non-overlapping union of `ranges`.
    static func merge(_ ranges: [NSRange]) -> [NSRange] {
        let sorted = ranges.sorted { $0.location < $1.location }
        var out: [NSRange] = []
        for r in sorted {
            if let last = out.last, r.location <= NSMaxRange(last) {
                out[out.count - 1] = NSUnionRange(last, r)
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// The paragraph range that stays revealed for `selection`: the caret's
    /// paragraphs, widened to whole rendered blocks (a table reveals all of
    /// its rows at once, never one row of source inside a drawn grid).
    static func activeRange(for selection: NSRange, in storage: NSAttributedString) -> NSRange {
        let ns = storage.string as NSString
        var range = ns.paragraphRange(for: selection)
        guard storage.length > 0 else { return range }
        for probe in [range.location, max(range.location, NSMaxRange(range) - 1)] where probe < storage.length {
            var effective = NSRange(location: 0, length: 0)
            if storage.attribute(MarkdownAttribute.renderedBlock, at: probe,
                                 longestEffectiveRange: &effective,
                                 in: NSRange(location: 0, length: storage.length)) != nil {
                range = NSUnionRange(range, ns.paragraphRange(for: effective))
            }
        }
        return range
    }
}

/// Hides markdown syntax markers (`#`, `**`, backticks, link URLs, code
/// fences…) from layout on every paragraph except the active one — the
/// Bear-style "reveal on caret" behaviour. The characters always stay in the
/// text storage, so files round-trip raw markdown; hiding happens at glyph
/// generation by assigning the `.null` glyph property, which removes the
/// glyph from layout and display entirely.
///
/// This replaces the earlier `setGlyphs`-override attempt that produced
/// garbled glyphs: the delegate hook is the documented customization point,
/// and we re-submit the *original* glyphs with only the properties changed.
///
/// `nonisolated` like the rest of the TextKit stack (background layout is
/// disabled; everything runs on the main thread in practice).
nonisolated final class MarkerVisibilityController: NSObject {

    weak var layoutManager: NSLayoutManager?

    /// Paragraph-extended range around the caret/selection where markers stay
    /// visible (dimmed). Everything outside hides its markers.
    private(set) var activeRange = NSRange(location: 0, length: 0)

    /// Recomputes the active paragraph range for a selection and invalidates
    /// glyphs for the paragraphs that flipped state.
    func updateActiveRange(for selection: NSRange, in storage: NSTextStorage) {
        let ns = storage.string as NSString
        let clamped = NSRange(
            location: min(max(0, selection.location), ns.length),
            length: min(selection.length, ns.length - min(max(0, selection.location), ns.length))
        )
        let newActive = MarkerVisibility.activeRange(for: clamped, in: storage)
        guard newActive != activeRange else { return }
        let oldActive = activeRange
        activeRange = newActive
        invalidate(oldActive)
        invalidate(newActive)
        // Revealing or hiding a rendered block (table, image, code fence)
        // changes line heights, so everything below it moves: redraw the
        // visible area, not only the two paragraphs.
        for container in layoutManager?.textContainers ?? [] {
            if let view = container.textView { view.setNeedsDisplay(view.visibleRect) }
        }
    }

    /// Regenerates glyphs for `range` so hidden/visible state is recomputed.
    func invalidate(_ range: NSRange) {
        guard let lm = layoutManager, range.length > 0 else { return }
        let storageLength = lm.textStorage?.length ?? 0
        let start = min(range.location, storageLength)
        let length = min(range.length, storageLength - start)
        guard length > 0 else { return }
        let safe = NSRange(location: start, length: length)
        lm.invalidateGlyphs(forCharacterRange: safe, changeInLength: 0, actualCharacterRange: nil)
        lm.invalidateLayout(forCharacterRange: safe, actualCharacterRange: nil)
        lm.invalidateDisplay(forCharacterRange: safe)
    }
}

extension MarkerVisibilityController: NSLayoutManagerDelegate {

    nonisolated static let hiddenProperty = NSLayoutManager.GlyphProperty.null

    private static let bulletChar: unichar = 0x2022      // •
    private static let checkedChar: unichar = 0x2611     // ☑
    private static let uncheckedChar: unichar = 0x25A1   // □

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
        characterIndexes charIndexes: UnsafePointer<Int>,
        font aFont: NSFont,
        forGlyphRange glyphRange: NSRange
    ) -> Int {
        guard glyphRange.length > 0, let storage = layoutManager.textStorage else { return 0 }

        let count = glyphRange.length
        let firstChar = charIndexes[0]
        let lastChar = charIndexes[count - 1]
        let span = NSRange(location: firstChar, length: lastChar - firstChar + 1)
        let hidden = MarkerVisibility.hiddenRanges(in: span, attributed: storage, activeRange: activeRange)
        let substitutions = substitutionMap(in: span, storage: storage)
        guard !hidden.isEmpty || !substitutions.isEmpty else { return 0 }  // 0 → default

        var newGlyphs = Array(UnsafeBufferPointer(start: glyphs, count: count))
        var newProps = [NSLayoutManager.GlyphProperty](repeating: [], count: count)
        var rangeCursor = 0
        for i in 0..<count {
            newProps[i] = props[i]
            let charIndex = charIndexes[i]
            while rangeCursor < hidden.count && NSMaxRange(hidden[rangeCursor]) <= charIndex {
                rangeCursor += 1
            }
            if rangeCursor < hidden.count && NSLocationInRange(charIndex, hidden[rangeCursor]) {
                newProps[i] = Self.hiddenProperty
            } else if let replacement = substitutions[charIndex],
                      let glyph = glyphID(for: replacement, in: aFont) {
                newGlyphs[i] = glyph
            }
        }
        newGlyphs.withUnsafeBufferPointer { glyphBuffer in
            newProps.withUnsafeBufferPointer { propBuffer in
                layoutManager.setGlyphs(
                    glyphBuffer.baseAddress!,
                    properties: propBuffer.baseAddress!,
                    characterIndexes: charIndexes,
                    font: aFont,
                    forGlyphRange: glyphRange
                )
            }
        }
        return count
    }

    // MARK: Line heights

    /// Rendered blocks and hidden code fences get their own line heights: a
    /// table's first row grows to the drawn grid and its other rows collapse;
    /// an image line takes the picture's height; a hidden fence shrinks to a
    /// sliver of panel padding.
    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard glyphRange.length > 0, let storage = layoutManager.textStorage, storage.length > 0 else { return false }
        let chars = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        guard chars.location < storage.length else { return false }
        // The glyph range skips leading `.null` glyphs: a fully hidden line
        // arrives as just its newline. Classify the line by its paragraph.
        let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: chars.location, length: 0))
        let first = paragraph.location
        if NSIntersectionRange(paragraph, activeRange).length > 0 { return false }

        var height: CGFloat?
        var full = NSRange(location: 0, length: 0)
        if let block = storage.attribute(MarkdownAttribute.renderedBlock, at: first,
                                         longestEffectiveRange: &full,
                                         in: NSRange(location: 0, length: storage.length)) as? RenderedBlock {
            if NSIntersectionRange(full, activeRange).length > 0 { return false }
            if first == full.location {
                let width = textContainer.size.width - textContainer.lineFragmentPadding * 2
                height = MainActor.assumeIsolated {
                    (layoutManager as? MarkdownLayoutManager)?.blockRenderer?.height(for: block, width: width)
                }
            } else {
                height = 0
            }
        } else if storage.attribute(MarkdownAttribute.codeFence, at: first, effectiveRange: nil) as? Bool == true {
            height = 6
        }
        guard let height else { return false }
        lineFragmentRect.pointee.size.height = height
        lineFragmentUsedRect.pointee.size.height = height
        lineFragmentUsedRect.pointee.origin.y = lineFragmentRect.pointee.origin.y
        baselineOffset.pointee = min(baselineOffset.pointee, height)
        return true
    }

    /// Characters in `span` (outside the active paragraph) whose glyph should
    /// be swapped for a presentation glyph: list dashes → •, task brackets →
    /// ☑/□. The characters themselves never change.
    private func substitutionMap(in span: NSRange, storage: NSTextStorage) -> [Int: unichar] {
        var map: [Int: unichar] = [:]
        let limit = NSRange(
            location: max(0, span.location),
            length: min(NSMaxRange(span), storage.length) - max(0, span.location)
        )
        guard limit.length > 0 else { return map }
        storage.enumerateAttribute(MarkdownAttribute.listBullet, in: limit, options: []) { value, range, _ in
            // Bullets and checkboxes are widgets: they stay drawn while the
            // caret is on their line, like in Bear.
            guard value as? Bool == true else { return }
            for i in range.location..<NSMaxRange(range) { map[i] = Self.bulletChar }
        }
        storage.enumerateAttribute(MarkdownAttribute.taskCheckbox, in: limit, options: []) { value, range, _ in
            guard let checked = value as? Bool else { return }
            let replacement = checked ? Self.checkedChar : Self.uncheckedChar
            for i in range.location..<NSMaxRange(range) { map[i] = replacement }
        }
        return map
    }

    /// Glyph ID lookup with a per-font cache; returns nil when the font lacks
    /// the character (the raw markdown char stays visible then).
    nonisolated(unsafe) private static var glyphCache: [String: CGGlyph] = [:]
    private func glyphID(for char: unichar, in font: NSFont) -> CGGlyph? {
        let key = "\(font.fontName)#\(char)"
        if let cached = Self.glyphCache[key] { return cached == 0 ? nil : cached }
        var chars = [char]
        var ids: [CGGlyph] = [0]
        let found = CTFontGetGlyphsForCharacters(font as CTFont, &chars, &ids, 1)
        Self.glyphCache[key] = found ? ids[0] : 0
        return found ? ids[0] : nil
    }
}

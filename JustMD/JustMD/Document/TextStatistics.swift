import Foundation

/// Word count and reading time for the window subtitle. Markdown syntax
/// (`#`, `-`, `>`, `*`, link targets) doesn't count as words.
nonisolated struct TextStatistics: Equatable {
    var words: Int
    var characters: Int

    init(markdown: String) {
        var text = markdown
        if let front = FrontMatter.range(in: text) {
            text = (text as NSString).replacingCharacters(in: front, with: "")
        }
        // Link and image targets: keep the label, drop `(url)`.
        text = text.replacingOccurrences(of: #"\]\([^)]*\)"#, with: "]", options: .regularExpression)
        var count = 0
        var chars = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, _, _, _ in
            guard let word, word.contains(where: { $0.isLetter || $0.isNumber }) else { return }
            count += 1
            chars += word.count
        }
        words = count
        characters = chars
    }

    /// Minutes at ~230 words per minute, at least 1 for any text.
    var readingMinutes: Int { words == 0 ? 0 : max(1, Int((Double(words) / 230).rounded())) }

    var summary: String {
        guard words > 0 else { return "" }
        let wordText = words == 1 ? "1 word" : "\(words.formatted()) words"
        return "\(wordText) · \(readingMinutes) min read"
    }
}

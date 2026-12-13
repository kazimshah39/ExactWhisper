import Foundation

/// One tokenization and key policy for validation and replacement.
/// Keys fold case in a fixed locale but keep accents and punctuation. Whitespace within a line
/// is flexible; phrase corrections cannot match across a line break unless it is in the trigger.
struct DictionaryPhrase: Hashable {
    enum Token: Hashable {
        case word(String), symbol(Character), space, lineBreak

        var isWord: Bool {
            if case .word = self { return true }
            return false
        }

        var normalizedLength: Int {
            if case .word(let word) = self { return word.count }
            return 1
        }
    }

    private struct Span {
        let token: Token
        let range: Range<String.Index>
    }

    let tokens: [Token]

    init(_ text: String) { tokens = Self.spans(in: text).map(\.token) }

    /// Run longer literals first and let later rules see the result.
    /// Run each rule at most once: never loop a chain or match a rule's own output.
    static func replace(in text: String, corrections: [DictionaryCorrection]) -> String {
        guard !text.isEmpty, !corrections.isEmpty else { return text }
        // Measure the same text that we match: a run of horizontal spaces counts as one.
        // Otherwise padding a short trigger can make it beat a longer matching phrase.
        let ordered = corrections.map { rule in
            let trigger = DictionaryPhrase(rule.from).tokens
            return (rule: rule, trigger: trigger, length: trigger.reduce(0) { $0 + $1.normalizedLength })
        }.sorted { lhs, rhs in
            if lhs.length != rhs.length { return lhs.length > rhs.length }
            return lhs.rule.from.utf8.lexicographicallyPrecedes(rhs.rule.from.utf8)
        }
        var result = text
        var source = spans(in: text)
        var tokens = Set(source.map(\.token))
        var protected: [Range<String.Index>]?
        // Bound matching work and output growth. If a limit is reached, keep the last complete result.
        var remainingWork = 8_000_000
        let byteLimit = text.utf8.count + 1_048_576
        for entry in ordered {
            let rule = entry.rule
            let trigger = entry.trigger
            guard !trigger.isEmpty, trigger.count <= source.count, trigger.allSatisfy(tokens.contains) else { continue }
            let replacement = DictionaryPhrase(rule.to).tokens
            let embedded: [Int] = replacement.count > trigger.count
                ? (0...(replacement.count - trigger.count)).filter { replacement.dropFirst($0).starts(with: trigger) }
                : []
            if rule.isLearned && protected == nil { protected = protectedRanges(in: result) }
            switch replace(rule: rule, trigger: trigger, replacement: replacement, embedded: embedded,
                           in: result, source: source, protected: rule.isLearned ? protected ?? [] : [],
                           byteLimit: byteLimit, budget: &remainingWork) {
            case .changed(let next):
                result = next
                remainingWork -= next.utf8.count
                guard remainingWork > 0 else { return result }
                source = spans(in: next)
                tokens = Set(source.map(\.token))
                protected = nil
            case .unchanged: continue
            case .limitReached: return result
            }
        }
        return result
    }

    private enum Rewrite { case changed(String), unchanged, limitReached }

    private static func replace(rule: DictionaryCorrection, trigger: [Token], replacement: [Token], embedded: [Int],
                                in text: String, source: [Span], protected: [Range<String.Index>],
                                byteLimit: Int, budget: inout Int) -> Rewrite {
        var output = String()
        var cursor = text.startIndex
        var index = 0
        var protectedIndex = 0
        var byteCount = text.utf8.count
        let isWordRule = trigger.contains(where: \.isWord)
        func matches(_ pattern: [Token], at start: Int) -> Bool {
            guard start >= 0, start + pattern.count <= source.count else { return false }
            for (offset, token) in pattern.enumerated() {
                guard budget > 0 else { return false }
                budget -= 1
                if source[start + offset].token != token { return false }
            }
            return true
        }
        while index <= source.count - trigger.count {
            guard budget > 0 else { return .limitReached }
            let end = index + trigger.count
            let touchesWord = (index > 0 && source[index - 1].token.isWord) ||
                (end < source.count && source[end].token.isWord)
            guard !(isWordRule && touchesWord), matches(trigger, at: index) else { index += 1; continue }
            let lower = source[index].range.lowerBound
            let upper = source[end - 1].range.upperBound
            while protectedIndex < protected.count && protected[protectedIndex].upperBound <= lower {
                protectedIndex += 1
            }
            if protectedIndex < protected.count && protected[protectedIndex].lowerBound < upper {
                index += 1
                continue
            }
            // Do not expand spelling that is already correct (GitHub.com → GitHub.com.com).
            if embedded.contains(where: { matches(replacement, at: index - $0) }) {
                index += 1
                continue
            }
            guard budget > 0 else { return .limitReached }
            index += trigger.count
            let original = text[lower..<upper]
            guard !original.utf8.elementsEqual(rule.to.utf8) else { continue }
            byteCount += rule.to.utf8.count - original.utf8.count
            guard byteCount <= byteLimit else { return .limitReached }
            output += text[cursor..<lower]
            output += rule.to
            cursor = upper
        }
        guard budget > 0 else { return .limitReached }
        guard cursor != text.startIndex else { return .unchanged }
        output += text[cursor...]
        return .changed(output)
    }

    private static let proseOpening = Set("([{\"'“‘«‹¿¡")
    private static let proseClosing = Set(")]}\"'”’»›.,!?;:…")
    private static let identifierMarks = Set("/\\@._-:#%+=?&~‐‑")
    private static let quotedText = try! NSRegularExpression(
        pattern: #"\"[^\"\r\n]*\"|“[^”\r\n]*”|(?<!\w)'[^'\r\n]*'(?!\w)|‘[^’\r\n]*’"#
    )

    /// Learned text is prose, not an instruction to rename part of a filename,
    /// address, or other identifier. Prefer skipping a mixed token to guessing
    /// its format. Manual and imported literal replacements still work as before.
    private static func protectedRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var escapedSpace = false
        for chunk in text.split(whereSeparator: \.isWhitespace) {
            let body = chunk.drop(while: proseOpening.contains)
            let end = body.lastIndex(where: { !proseClosing.contains($0) })
                .map { body.index(after: $0) } ?? body.startIndex
            let value = body[..<end]
            if escapedSpace || value.contains(where: identifierMarks.contains) {
                ranges.append(chunk.startIndex..<chunk.endIndex)
            }
            // A shell-style escaped space can connect a path to another chunk.
            escapedSpace = value.reversed().prefix(while: { $0 == "\\" }).count % 2 != 0 &&
                chunk.endIndex < text.endIndex && !text[chunk.endIndex].isNewline
        }
        guard !ranges.isEmpty else { return [] }
        // Preserve a quoted filename or path with spaces, not just its dotted or
        // slash-delimited chunk. Ordinary quoted prose stays replaceable.
        var rangeIndex = 0
        var quotedIdentifiers: [Range<String.Index>] = []
        quotedText.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            guard let match, let quoted = Range(match.range, in: text) else { return }
            while rangeIndex < ranges.count && ranges[rangeIndex].upperBound <= quoted.lowerBound { rangeIndex += 1 }
            if rangeIndex == ranges.count { stop.pointee = true }
            else if ranges[rangeIndex].lowerBound < quoted.upperBound { quotedIdentifiers.append(quoted) }
        }
        guard !quotedIdentifiers.isEmpty else { return ranges }
        ranges += quotedIdentifiers
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound < last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private static func spans(in text: String) -> [Span] {
        var spans: [Span] = []
        var start = text.startIndex
        while start < text.endIndex {
            let character = text[start]
            var end = text.index(after: start)
            let token: Token
            if isWord(character) {
                while end < text.endIndex, isWord(text[end]) { text.formIndex(after: &end) }
                let key = text[start..<end].folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                token = .word(key)
            } else if character.isNewline {
                token = .lineBreak
            } else if character.isWhitespace {
                while end < text.endIndex, text[end].isWhitespace, !text[end].isNewline { text.formIndex(after: &end) }
                token = .space
            } else {
                token = .symbol(character)
            }
            spans.append(Span(token: token, range: start..<end))
            start = end
        }
        return spans
    }

    private static func isWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }
}

/// Clean changes whitespace, not words or punctuation. Keep line breaks, skip any smart
/// quote/case rewriting, and preserve French spacing before double punctuation.
func cleanDictationSpacing(_ text: String, language: String?) -> String {
    let french = language?.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased() == "fr"
    let closePunctuation: Set<Character> = french ? [",", ".", ")", "]", "}"] : [",", ".", "!", "?", ";", ":", ")", "]", "}"]
    let openPunctuation: Set<Character> = ["(", "[", "{"]
    var result = String()
    var previous: Character?
    var spacing: Character?
    var lineBreaks = String()
    for character in text {
        if character.isNewline {
            if previous != nil { lineBreaks.append(character) }
            spacing = nil
        } else if character.isWhitespace {
            // Preserve nonbreaking spaces (e.g. French typography and grouped numbers).
            if spacing == nil || character == "\u{00A0}" || character == "\u{202F}" {
                spacing = character == "\u{00A0}" || character == "\u{202F}" ? character : " "
            }
        } else {
            if !lineBreaks.isEmpty {
                result += lineBreaks
                lineBreaks.removeAll(keepingCapacity: true)
            } else if let previous, let spacing,
                      !closePunctuation.contains(character), !openPunctuation.contains(previous) {
                result.append(spacing)
            }
            result.append(character)
            spacing = nil
            previous = character
        }
    }
    return result
}

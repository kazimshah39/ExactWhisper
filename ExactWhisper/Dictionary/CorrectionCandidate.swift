import Foundation

struct CorrectionReview: Equatable, Identifiable {
    let rule: DictionaryCorrection
    let scopedRule: DictionaryCorrection?
    /// Flags an ambiguous edit that needs review in every learning mode.
    let requiresReview: Bool

    var id: String { (scopedRule ?? rule).from }
    var preferredRule: DictionaryCorrection { scopedRule ?? rule }

    var canSaveAutomatically: Bool {
        guard !requiresReview, scopedRule == nil, rule.from.count + rule.to.count <= 42 else { return false }
        return [rule.from, rule.to].allSatisfy { $0.count >= 3 && !$0.contains(where: \.isWhitespace) } &&
            CorrectionCandidate.hasAutomaticSpellingEvidence(from: rule.from, to: rule.to)
    }
}

/// Proposes a rule, not a finding that dictation was wrong. The caller supplies
/// only the verified dictation span and is responsible for tracking edits and Undo.
enum CorrectionCandidate {
    private static let maximumSpanBytes = 16_384
    private static let openingPunctuation = Set("([{\"'“‘«‹¿¡")
    private static let closingPunctuation = Set(")]}\"'”’»›.,!?;:…")
    private static let comparisonLocale = Locale(identifier: "en_US_POSIX")
    // Exact, common English letter names or sound-alikes, not a phonetic word matcher.
    private static let spokenLetters: [String: String] = [
        "ay": "a", "bee": "b", "be": "b", "cee": "c", "see": "c", "sea": "c", "dee": "d",
        "ee": "e", "ef": "f", "eff": "f", "gee": "g", "aitch": "h", "eye": "i", "jay": "j",
        "kay": "k", "el": "l", "ell": "l", "em": "m", "en": "n", "oh": "o", "pee": "p",
        "pea": "p", "cue": "q", "queue": "q", "are": "r", "ar": "r", "ess": "s", "tee": "t",
        "tea": "t", "you": "u", "vee": "v", "ex": "x", "why": "y", "zee": "z", "zed": "z"
    ]
    // Even an adjacent swap can change meaning (quite → quiet, marital → martial).
    // Only recognize known typo pairs or unusually strong structural evidence.
    private static let lowercaseTypos: [String: String] = [
        "adn": "and", "hte": "the", "teh": "the", "freind": "friend", "recieve": "receive",
        "beleive": "believe", "thier": "their", "exmaple": "example", "langauge": "language",
        "acommodate": "accommodate", "adress": "address", "definately": "definitely", "defintely": "definitely",
        "mesage": "message", "mispelled": "misspelled", "occured": "occurred", "seperate": "separate",
        "speling": "spelling", "sucess": "success", "tommorow": "tomorrow"
    ]
    private static let sensitiveLabels: Set<String> = [
        "password", "passcode", "passphrase", "credential", "credentials", "secret"
    ]
    private static let sensitiveLabelPairs: Set<String> = [
        "api key", "api token", "access token", "auth token", "private key", "recovery code", "verification code"
    ]
    private static let compactSensitiveLabels = Set(sensitiveLabelPairs.map { $0.replacingOccurrences(of: " ", with: "") })

    enum Rejection: String {
        case unchanged, tooLong, notOneShortWordReplacement, surroundingOrSeparateChanges
        case onlyApostropheStyle, notConfident, invalidRule, ruleWouldChangeOtherText
    }

    static func detect(original: String, edited: String,
                       onReject: (Rejection) -> Void = { _ in }) -> DictionaryCorrection? {
        guard let review = evaluate(original: original, edited: edited, onReject: onReject) else { return nil }
        return review.scopedRule ?? review.rule
    }

    static func evaluate(original: String, edited: String,
                         onReject: (Rejection) -> Void = { _ in }) -> CorrectionReview? {
        guard original != edited else { onReject(.unchanged); return nil }
        guard original.utf8.count <= maximumSpanBytes, edited.utf8.count <= maximumSpanBytes else {
            onReject(.tooLong)
            return nil
        }

        // A user may remove the sentence mark while fixing the last word. Compare
        // the spelling with the mark restored; no saved rule should remove it.
        var strictRejection: Rejection = .notConfident
        if let strict = evaluateSpan(original: original, edited: edited, removedSentenceMark: false,
                                     onReject: { strictRejection = $0 }) { return strict }
        if let mark = original.last, ".?!".contains(mark), edited.last?.isLetter == true,
           let reviewed = evaluateSpan(original: original, edited: edited + String(mark),
                                                     removedSentenceMark: true, onReject: { _ in }) {
            return reviewed
        }
        onReject(strictRejection)
        return nil
    }

    private static func evaluateSpan(original: String, edited: String, removedSentenceMark: Bool,
                                     onReject: (Rejection) -> Void) -> CorrectionReview? {
        let before = tokens(in: original)
        let after = tokens(in: edited)
        // Trim equal whole tokens, never a common substring of a changed word.
        let prefix = zip(before, after).prefix(while: { $0.0 == $0.1 }).count
        let suffix = zip(before.dropFirst(prefix).reversed(), after.dropFirst(prefix).reversed())
            .prefix(while: { $0.0 == $0.1 }).count
        let removed = before[prefix..<(before.count - suffix)]
        let inserted = after[prefix..<(after.count - suffix)]
        guard let from = phrase(in: original, words: removed), let to = phrase(in: edited, words: inserted) else {
            onReject(.notOneShortWordReplacement)
            return nil
        }
        guard original[..<from.startIndex].utf8.elementsEqual(edited[..<to.startIndex].utf8),
              original[from.endIndex...].utf8.elementsEqual(edited[to.endIndex...].utf8),
              Set(removed).isDisjoint(with: inserted) else {
            onReject(.surroundingOrSeparateChanges)
            return nil
        }
        guard removed.map(plainApostrophes) != inserted.map(plainApostrophes) else {
            onReject(.onlyApostropheStyle)
            return nil
        }
        let nearNumber = hasNumericNeighbor(removed, in: before) || hasNumericNeighbor(inserted, in: after)
        let isSpokenLetter = !nearNumber && removed.count == 1 && inserted.count == 1 && to.utf8.count == 1 &&
            spokenLetters[from.lowercased()] == to.lowercased()
        let plausible = isPlausibleReplacement(removed, with: inserted, nearNumber: nearNumber)
        let isShortSpelling = (!plausible || removedSentenceMark) && !nearNumber &&
            removed.count == 1 && inserted.count == 1 && isSingleInteriorLetterDeletion(from: from, to: to)
        let requiresContext = removedSentenceMark || isShortSpelling
        guard !isNearSensitiveLabel(removed, in: before), !isNearSensitiveLabel(inserted, in: after),
              !removedSentenceMark || (isShortSpelling && original[from.endIndex...].count == 1),
              isSpokenLetter || isShortSpelling || plausible else {
            onReject(.notConfident)
            return nil
        }
        guard let rule = try? DictionaryValidation.correction(.init(from: String(from), to: String(to))) else {
            onReject(.invalidRule)
            return nil
        }

        let scopedRule = (isSpokenLetter || requiresContext) ? contextualRule(
            original: original, edited: edited, before: before, after: after, word: prefix,
            preferMoreContext: requiresContext
        ) : nil
        // An ambiguous spelling edit needs a phrase. Never fall back to a rule
        // that changes another occurrence or guesses a global spelling preference.
        guard scopedRule != nil || (!requiresContext && exactlyApplies(rule, to: original, yielding: edited)) else {
            onReject(.ruleWouldChangeOtherText)
            return nil
        }
        // Capitalization and edit distance suggest candidates, not whether the user
        // corrected a spelling or meant a different name (even in a sentence).
        let mayBeNameChange = removed.count == 1 && inserted.count == 1 &&
            (from.contains(where: \.isUppercase) || to.contains(where: \.isUppercase)) &&
            spelling(from) != spelling(to) && !hasAutomaticSpellingEvidence(from: rule.from, to: rule.to)
        return .init(rule: rule, scopedRule: scopedRule,
                     requiresReview: isSpokenLetter || requiresContext || mayBeNameChange)
    }

    private static func isSingleInteriorLetterDeletion(from: Substring, to: Substring) -> Bool {
        let old = Array(from.utf8), new = Array(to.utf8)
        guard (3...12).contains(old.count), old.count == new.count + 1,
              old.allSatisfy({ (97...122).contains($0) }), new.allSatisfy({ (97...122).contains($0) }) else { return false }
        let shared = zip(old, new).prefix(while: { $0.0 == $0.1 }).count
        return shared > 0 && shared < new.count && old.dropFirst(shared + 1).elementsEqual(new.dropFirst(shared))
    }

    private static func contextualRule(original: String, edited: String, before: [Substring], after: [Substring],
                                       word: Int, preferMoreContext: Bool) -> DictionaryCorrection? {
        let pairs = [(0, 1), (1, 0)]
        let triples = [(1, 1), (0, 2), (2, 0)]
        // Don't skip punctuation or cross a line break.
        for (left, right) in preferMoreContext ? triples + pairs : pairs + triples {
            let start = word - left
            let end = word + right
            guard before.indices.contains(start), before.indices.contains(end),
                  let from = phrase(in: original, words: before[start...end]),
                  let to = phrase(in: edited, words: after[start...end]),
                  let rule = try? DictionaryValidation.correction(.init(from: String(from), to: String(to))),
                  exactlyApplies(rule, to: original, yielding: edited) else { continue }
            return rule
        }
        return nil
    }

    private static func exactlyApplies(_ rule: DictionaryCorrection, to original: String, yielding edited: String) -> Bool {
        // Check both policies: accepting the suggestion must reproduce the edit,
        // without relaxing the existing check for other occurrences in the source.
        let learned = DictionaryCorrection(from: rule.from, to: rule.to, source: .approvedLearned)
        return DictionaryPhrase.replace(in: original, corrections: [rule]).utf8.elementsEqual(edited.utf8) &&
            DictionaryPhrase.replace(in: original, corrections: [learned]).utf8.elementsEqual(edited.utf8)
    }

    private static func tokens(in text: String) -> [Substring] {
        var result: [Substring] = []
        for chunk in text.split(whereSeparator: \.isWhitespace) {
            // Peel only outer prose punctuation. Keep domains, addresses, paths, and
            // identifiers intact so a word inside one can't become a dictionary rule.
            let body = chunk.drop(while: openingPunctuation.contains)
            let end = body.lastIndex(where: { !closingPunctuation.contains($0) })
                .map { body.index(after: $0) } ?? body.startIndex
            if chunk.startIndex < body.startIndex { result.append(chunk[..<body.startIndex]) }
            if body.startIndex < end { result.append(body[..<end]) }
            if end < chunk.endIndex { result.append(chunk[end...]) }
        }
        return result
    }

    private static func phrase(in text: String, words: ArraySlice<Substring>) -> Substring? {
        guard (1...3).contains(words.count), let first = words.first, let last = words.last else { return nil }
        let phrase = text[first.startIndex..<last.endIndex]
        guard phrase.count <= 60, !phrase.contains(where: \.isNewline), words.allSatisfy(isWord) else { return nil }
        return phrase
    }

    private static func isWord(_ token: Substring) -> Bool {
        // Internal apostrophes occur in French and Turkish. Other punctuation and
        // numbers make a token ineligible, even when only its letters changed.
        token.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "'" || $0 == "’" })
            .allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isLetter) } &&
            !token.unicodeScalars.contains { $0.properties.generalCategory == .format }
    }

    private static func plainApostrophes(_ word: Substring) -> String {
        word.replacingOccurrences(of: "’", with: "'")
    }

    private static func spelling(_ word: Substring) -> String {
        plainApostrophes(word).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: comparisonLocale)
            .replacingOccurrences(of: "ı", with: "i")
    }

    private static func hasNumericNeighbor(_ words: ArraySlice<Substring>, in tokens: [Substring]) -> Bool {
        let neighbors = [words.startIndex - 1, words.endIndex]
        return neighbors.contains { tokens.indices.contains($0) && tokens[$0].first?.isNumber == true }
    }

    private static func isNearSensitiveLabel(_ words: ArraySlice<Substring>, in tokens: [Substring]) -> Bool {
        let vicinity = tokens[max(0, words.startIndex - 6)..<min(tokens.count, words.endIndex + 6)]
            .flatMap { $0.lowercased().split { !$0.isLetter && !$0.isNumber } }
        return vicinity.contains { sensitiveLabels.contains(String($0)) || compactSensitiveLabels.contains(String($0)) } ||
            zip(vicinity, vicinity.dropFirst()).contains { sensitiveLabelPairs.contains("\($0.0) \($0.1)") }
    }

    private static func isPlausibleReplacement(_ removed: ArraySlice<Substring>, with inserted: ArraySlice<Substring>,
                                               nearNumber: Bool) -> Bool {
        // Fold only to decide whether to suggest; keep the real spelling for the rule.
        let oldWords = removed.map(spelling)
        let newWords = inserted.map(spelling)
        let old = oldWords.joined()
        let new = newWords.joined()
        if old == new { return true }

        // A shared middle word can separate two changes even if its case or accents changed.
        guard !nearNumber, Set(oldWords.dropFirst().dropLast()).isDisjoint(with: newWords),
              Set(newWords.dropFirst().dropLast()).isDisjoint(with: oldWords) else { return false }
        return looksLikeName(inserted, old: old, new: new) ||
            (removed.count == 1 && inserted.count == 1 && looksLikeKnownTypo(from: String(removed[removed.startIndex]),
                                                                            to: String(inserted[inserted.startIndex])))
    }

    fileprivate static func hasAutomaticSpellingEvidence(from: String, to: String) -> Bool {
        // Allow casing-only fixes for stylized names such as github → GitHub,
        // but not changes to the spelling of a name, even if one letter differs.
        (from.caseInsensitiveCompare(to) == .orderedSame && to.dropFirst().contains(where: \.isUppercase)) ||
            looksLikeKnownTypo(from: from, to: to)
    }

    private static func looksLikeKnownTypo(from: String, to: String) -> Bool {
        let lowerFrom = from.lowercased(), lowerTo = to.lowercased()
        if from == lowerFrom && to == lowerTo { return looksLikeLowercaseTypo(from: from[...], to: to[...]) }
        // A leading capital may simply start the sentence. Require the same casing
        // pattern and a known misspelling; don't generalize a structural guess.
        return from.first?.isUppercase == true && to.first?.isUppercase == true &&
            from.dropFirst() == lowerFrom.dropFirst() && to.dropFirst() == lowerTo.dropFirst() &&
            lowercaseTypos[lowerFrom] == lowerTo
    }

    private static func looksLikeLowercaseTypo(from old: Substring, to new: Substring) -> Bool {
        if lowercaseTypos[String(old)] == String(new) { return true }

        // An extra third copy inside a lowercase word is stronger evidence than
        // a single inserted, deleted or substituted letter (lunch → brunch).
        let before = Array(old.utf8)
        let after = Array(new.utf8)
        guard after.count >= 5, before.count == after.count + 1,
              before.allSatisfy({ (97...122).contains($0) }), after.allSatisfy({ (97...122).contains($0) }) else { return false }
        let prefix = zip(before, after).prefix(while: { $0.0 == $0.1 }).count
        guard prefix >= 3, prefix < after.count,
              before[prefix] == before[prefix - 1], before[prefix] == before[prefix - 2],
              before[prefix] != before[prefix - 3] else { return false }
        return before.dropFirst(prefix + 1).elementsEqual(after.dropFirst(prefix))
    }

    private static func looksLikeName(_ words: ArraySlice<Substring>, old: String, new: String) -> Bool {
        let hasInternalCapital: (Substring) -> Bool = { $0.dropFirst().contains(where: \.isUppercase) }
        guard words.allSatisfy({ word in
            word.count > 1 && (word.first?.isUppercase == true || hasInternalCapital(word))
        }) else { return false }

        let difference = new.difference(from: old)
        let shared = old.count - difference.removals.count
        guard shared >= 2, shared * 2 >= max(old.count, new.count) else { return false }
        if words.contains(where: hasInternalCapital) { return true } // SwiftUI, PloverCRM, or an acronym

        // A leading capital and a small spelling change are enough to suggest
        // explicit review, not enough to infer a correction.
        return difference.count <= (min(old.count, new.count) >= 8 ? 4 : 2)
    }
}

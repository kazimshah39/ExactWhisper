import Foundation

struct DictionaryCorrection: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable { case autoLearned, approvedLearned }

    let from: String
    let to: String
    let source: Source?

    init(from: String, to: String, source: Source? = nil) {
        self.from = from
        self.to = to
        self.source = source
    }

    private enum CodingKeys: String, CodingKey { case from, to, source, approvedLearned }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        from = try fields.decode(String.self, forKey: .from)
        to = try fields.decode(String.self, forKey: .to)
        let savedSource = try fields.decodeIfPresent(Source.self, forKey: .source)
        let approved = try fields.decodeIfPresent(Bool.self, forKey: .approvedLearned) ?? false
        source = savedSource ?? (approved ? .approvedLearned : nil)
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(from, forKey: .from)
        try fields.encode(to, forKey: .to)
        // Keep the existing source value readable on rollback. Older builds ignore the new key.
        switch source {
        case .autoLearned: try fields.encode(Source.autoLearned, forKey: .source)
        case .approvedLearned: try fields.encode(true, forKey: .approvedLearned)
        case nil: break
        }
    }

    var isAutoLearned: Bool { source == .autoLearned }
    var isLearned: Bool { source != nil }
}

struct DictionaryLibrary: Codable, Equatable, Sendable {
    private(set) var corrections: [DictionaryCorrection] = []

    init() {}

    private enum CodingKeys: String, CodingKey { case corrections, words, packs }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        corrections = try fields.decode([DictionaryCorrection].self, forKey: .corrections)
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(corrections, forKey: .corrections)
        // Empty placeholders let an older build open settings after rollback.
        _ = fields.nestedUnkeyedContainer(forKey: .words)
        _ = fields.nestedUnkeyedContainer(forKey: .packs)
    }

    // Leave room below the host's Settings.json read limit for shortcuts and connections.
    private static let maximumStorageBytes = 2 * 1_048_576

    func apply(to text: String, language: String? = nil, format: DictationFormat, useDictionary: Bool) -> String {
        let corrected = useDictionary ? DictionaryPhrase.replace(in: text, corrections: corrections) : text
        return format == .raw ? corrected : cleanDictationSpacing(corrected, language: language)
    }

    @discardableResult
    mutating func saveCorrection(from: String, to: String, editing previous: DictionaryCorrection? = nil,
                                 source: DictionaryCorrection.Source? = nil) throws -> DictionaryCorrection {
        let keepsExistingIdentity = previous.map { $0.from == $0.to } ?? false
        let correction = try DictionaryValidation.correction(
            .init(from: from, to: to, source: previous?.source ?? source), allowIdentity: keepsExistingIdentity)
        let key = DictionaryPhrase(correction.from)
        var candidate = corrections
        if let previous {
            guard let index = candidate.firstIndex(of: previous) else { throw DictionaryError.missingCorrection }
            candidate.remove(at: index)
            guard !candidate.contains(where: { DictionaryPhrase($0.from) == key }) else {
                throw DictionaryError.duplicate("replacement for", correction.from)
            }
            candidate.insert(correction, at: index)
        } else {
            guard !candidate.contains(where: { DictionaryPhrase($0.from) == key }) else {
                throw DictionaryError.duplicate("replacement for", correction.from)
            }
            candidate.append(correction)
        }
        try replaceCorrections(with: candidate)
        return correction
    }

    mutating func removeCorrection(_ correction: DictionaryCorrection) { corrections.removeAll { $0 == correction } }

    func changedExistingVariants(_ document: DictionaryDocument) -> Int {
        var current: [DictionaryPhrase: String] = [:]
        for rule in corrections { current[DictionaryPhrase(rule.from)] = rule.to }
        return document.corrections.count { rule in
            current[DictionaryPhrase(rule.from)].map { $0 != rule.to } ?? false
        }
    }

    mutating func importDocument(_ document: DictionaryDocument, replacing: Bool = false) throws {
        if replacing { try replaceCorrections(with: document.corrections) }
        else {
            let triggers = Set(document.corrections.map { DictionaryPhrase($0.from) })
            let retained = corrections.filter { !triggers.contains(DictionaryPhrase($0.from)) }
            try replaceCorrections(with: retained + document.corrections)
        }
    }

    var exportDocument: DictionaryDocument { .init(corrections: corrections) }

    private mutating func replaceCorrections(with entries: [DictionaryCorrection]) throws {
        guard entries.count <= DictionaryValidation.maximumPersonalEntries else { throw DictionaryError.tooManyEntries }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        var candidate = self
        candidate.corrections = entries
        guard try encoder.encode(candidate).count <= Self.maximumStorageBytes else { throw DictionaryError.libraryTooLarge }
        self = candidate
    }
}

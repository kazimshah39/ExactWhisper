import Foundation

enum DictionaryError: LocalizedError, Equatable {
    case wrongFormat, unsupportedVersion(Int), tooLarge, libraryTooLarge, tooManyEntries
    case invalidField(String), unchangedCorrection, duplicate(String, String), missingCorrection

    var errorDescription: String? {
        switch self {
        case .wrongFormat: "Choose a valid dictionary JSON file."
        case .unsupportedVersion(let version): "ExactWhisper doesn’t support dictionary file version \(version)."
        case .tooLarge: "The dictionary file is too large (limit: 2 MiB)."
        case .libraryTooLarge: "Your dictionary is full. Remove some replacements and try again."
        case .tooManyEntries: "This dictionary has too many replacements."
        case .invalidField(let name): "\(name) must contain text and be at most \(DictionaryValidation.maximumFieldBytes) UTF-8 bytes."
        case .unchangedCorrection: "Enter different text for Wrong word and Correct word."
        case .duplicate(_, let entry): "“\(entry.prefix(80))” already has a replacement."
        case .missingCorrection: "This replacement changed or was deleted. Open it again to edit it."
        }
    }
}

enum DictionaryValidation {
    static let maximumPersonalEntries = 20_000
    static let maximumFieldBytes = 256

    static func field(_ input: String, name: String) throws -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= maximumFieldBytes,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            throw DictionaryError.invalidField(name)
        }
        return text
    }

    static func correction(_ input: DictionaryCorrection, allowIdentity: Bool = false) throws -> DictionaryCorrection {
        let from = try field(input.from, name: "Wrong word")
        let to = try field(input.to, name: "Correct word")
        guard allowIdentity || from != to else { throw DictionaryError.unchangedCorrection }
        return .init(from: from, to: to, source: input.source)
    }
}

/// Export the FluidVoice replacement shape. Older personal backups remain readable.
struct DictionaryDocument: Equatable, Identifiable, Sendable {
    let corrections: [DictionaryCorrection]
    var reassignedVariants = 0
    var ignoredWords = 0
    let id = UUID()

    static let maximumBytes = 2 * 1_048_576

    private struct KindProbe: Decodable {
        let hasKind: Bool
        private enum Key: String, CodingKey { case kind }

        init(from decoder: Decoder) throws {
            hasKind = try decoder.container(keyedBy: Key.self).contains(.kind)
        }
    }

    private struct Header: Decodable { let kind: String; let version: Int }
    private struct Legacy: Decodable {
        let words: [String]?
        let corrections: [DictionaryCorrection]
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw DictionaryError.tooLarge }
        let decoder = JSONDecoder()
        guard let shape = try? decoder.decode(KindProbe.self, from: data) else { throw DictionaryError.wrongFormat }
        if !shape.hasKind { return try FluidDictionary.decode(data) }
        guard let header = try? decoder.decode(Header.self, from: data), header.kind == LegacyIdentity.dictionaryKind else {
            throw DictionaryError.wrongFormat
        }
        guard header.version == 1 else { throw DictionaryError.unsupportedVersion(header.version) }
        guard let file = try? decoder.decode(Legacy.self, from: data) else { throw DictionaryError.wrongFormat }
        guard file.corrections.count <= DictionaryValidation.maximumPersonalEntries else { throw DictionaryError.tooManyEntries }
        var seen = Set<DictionaryPhrase>()
        let replacements = try file.corrections.map { entry in
            let rule = try DictionaryValidation.correction(.init(from: entry.from, to: entry.to), allowIdentity: true)
            guard seen.insert(DictionaryPhrase(rule.from)).inserted else { throw DictionaryError.duplicate("replacement for", rule.from) }
            return rule
        }
        return .init(corrections: replacements, ignoredWords: file.words?.count ?? 0)
    }

    static func read(from url: URL) throws -> Self {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw DictionaryError.wrongFormat }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        return try decode(reader.read(upToCount: maximumBytes + 1) ?? Data())
    }

    func encoded() throws -> Data { try FluidDictionary.encode(corrections) }
    func write(to url: URL) throws { try encoded().write(to: url, options: .atomic) }
}

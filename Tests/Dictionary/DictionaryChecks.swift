import Foundation

@main
struct DictionaryChecks {
    static func main() throws {
        try formatAndApproval()
        try orderedCorrectionsAndComparison()
        try normalizedPhrasePriority()
        try codexProductName()
        try boundedOutput()
        try legacySettings()
        try transfer()
        try fluidTransfer()
        if let sample = CommandLine.arguments.dropFirst().first { try verifySample(sample) }
        try librarySizeLimit()
        print("Dictionary checks passed: corrections, legacy settings, JSON round trips, and size limits.")
    }

    private static func formatAndApproval() throws {
        var library = DictionaryLibrary()
        let heard = "  model opt   , yes!  "
        let before = library
        let draft = DictionaryCorrection(from: "model opt", to: "ModelOpt")
        let pending = try DictionaryValidation.correction(draft)
        check(library == before, "Validating a review must not save a correction")
        check(library.apply(to: heard, format: .raw, useDictionary: true) == heard, "Drafts do not replace text")
        check(library.apply(to: heard, format: .clean, useDictionary: false) == "model opt, yes!", "Clean is independent")
        try library.saveCorrection(from: pending.from, to: pending.to)
        check(library.apply(to: heard, format: .raw, useDictionary: false) == heard, "Raw must preserve all original spacing")
        check(library.apply(to: heard, format: .raw, useDictionary: true) == "  ModelOpt   , yes!  ", "Raw with corrections only")
        check(library.apply(to: heard, format: .clean, useDictionary: true) == "ModelOpt, yes!", "Correct then clean")
        let approved = library
        expectError(.unchangedCorrection) { try library.saveCorrection(from: "same", to: "same") }
        expectError(.duplicate("replacement for", "MODEL  opt")) { try library.saveCorrection(from: "MODEL  opt", to: "wrong") }
        check(library == approved, "Invalid changes do not alter the library")
        try library.saveCorrection(from: pending.from, to: "ModelOpt Pro", editing: pending)
        expectError(.missingCorrection) { try library.saveCorrection(from: "other", to: "Different", editing: pending) }
        check(library.apply(to: "  Bonjour  !\n\nSalut . ", language: "fr-CA", format: .clean, useDictionary: false) == "Bonjour !\n\nSalut.", "French punctuation spacing and paragraphs")
        check(library.apply(to: "Il coûte 1\u{202F}234 €", language: "fr", format: .clean, useDictionary: false) == "Il coûte 1\u{202F}234 €", "Keep grouped numbers")
    }

    private static func orderedCorrectionsAndComparison() throws {
        var library = DictionaryLibrary()
        for pair in [("model", "engine"), ("model opt", "API"), ("API", "Service"), ("Service", "API"),
                     ("cafe\u{301}", "Bistro"), ("C++", "$1"), ("ışık", "Işık"), ("two words", "phrase")] {
            try library.saveCorrection(from: pair.0, to: pair.1)
        }
        let text = "model OPT, model; API Service modeler MODEL_OPT. CAFÉ / cafe. C++ and c--. ışık. two\t words / two\nwords"
        check(library.apply(to: text, format: .raw, useDictionary: true) ==
              "Service, engine; Service Service modeler MODEL_OPT. Bistro / cafe. $1 and c--. Işık. phrase / two\nwords",
              "Longer literals run first, then shorter ones once; preserve boundaries and accented distinctions")
        try library.saveCorrection(from: "I", to: "upper")
        let turkish = library.apply(to: "I i İ ı", language: "tr-TR", format: .raw, useDictionary: true)
        check(turkish == library.apply(to: "I i İ ı", language: "en-US", format: .raw, useDictionary: true),
              "Changing the shortcut locale cannot change trigger identity or conflict detection")
    }

    private static func normalizedPhrasePriority() throws {
        for spaces in [" ", "         ", "\t \u{00a0}\t", "\u{202f}"] {
            let short = DictionaryCorrection(from: "plover\(spaces)CRM", to: "PloverCRM")
            let long = DictionaryCorrection(from: "plover CRM notes", to: "Plover Notes")
            for rules in [[short, long], [long, short]] {
                var library = DictionaryLibrary()
                let file = try DictionaryDocument(corrections: rules).encoded()
                try library.importDocument(DictionaryDocument.decode(file))
                let input = "Try PLOVER\tnow; PLOVER\tCRM\u{00a0}notes. Then Plover CRM."
                check(library.apply(to: input, format: .raw, useDictionary: true) ==
                      "Try PLOVER\tnow; Plover Notes. Then PloverCRM.", "Flexible spaces must not change longest-phrase priority")
                check(library.apply(to: input, format: .raw, useDictionary: false) == input, "Dictionary off preserves the raw reply")
            }
        }
    }

    private static func codexProductName() throws {
        var library = DictionaryLibrary()
        // Load in reverse priority order to check that file order does not matter.
        for (from, to) in [("plovercrm", "PloverCRM"), ("flower", "plover"), ("plover CRM.", "PloverCRM"),
                           ("Plow CRM", "PloverCRM"), ("Flower CRM", "plovercrm"), ("flower c r m", "plovercrm"),
                           ("GitHub", "GitHub.com"), ("bar", "foo"), ("foo", "A"), ("--", "---")] {
            try library.saveCorrection(from: from, to: to)
        }
        for input in ["Install Flower CRM.", "Install Plow CRM.", "Install FLOWER\u{00A0}CRM.",
                      "Install flower c r m.", "Install PLOVERCRM.", "Install PloverCRM."] {
            check(library.apply(to: input, format: .raw, useDictionary: true) == "Install PloverCRM.", "Codex name: \(input)")
            check(library.apply(to: input, format: .raw, useDictionary: false) == input, "Dictionary-off leaves the raw reply")
        }
        check(library.apply(to: "  Install flower CRM   !", format: .clean, useDictionary: true) == "Install PloverCRM!",
              "Clean formatting runs after the ordered corrections")
        check(library.apply(to: "Install flower.crm and flowerCRMBackup.", format: .raw, useDictionary: true) ==
              "Install plover.crm and flowerCRMBackup.", "No fuzzy substitutions or matches inside longer names")
        check(library.apply(to: "GitHub, GitHub.com and -- / ---; bar foo", format: .raw, useDictionary: true) ==
              "GitHub.com, GitHub.com and --- / ---; A A", "Exact punctuation, no expansion of correct text; deterministic equal-length ties")
        check(library.apply(to: "Plover CRM.dev; Plover CRM.", format: .raw, useDictionary: true) ==
              "Plover CRM.dev; PloverCRM", "Punctuation in a trigger must not eat part of a dotted name")
    }

    private static func boundedOutput() throws {
        var library = DictionaryLibrary()
        try library.saveCorrection(from: "sample phrase", to: "q")
        try library.saveCorrection(from: "q", to: String(repeating: "z", count: 256))
        let text = "sample phrase " + String(repeating: "q ", count: 5_000)
        let result = library.apply(to: text, format: .raw, useDictionary: true)
        check(result == "q " + String(repeating: "q ", count: 5_000), "Keep completed rules but never return half of an oversized rewrite")
    }

    private static func legacySettings() throws {
        var source = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as! [String: Any]
        source["dictionary"] = ["words": ["Unused hint"], "corrections": [["from": "swift you eye", "to": "SwiftUI"]],
                                "packs": [["words": ["Retired term"], "enabled": true]], "enabledBuiltInPackIDs": [UUID().uuidString]]
        var shortcuts = source["shortcuts"] as! [[String: Any]]
        shortcuts[0]["packIDs"] = [UUID().uuidString]
        source["shortcuts"] = shortcuts
        let settings = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: source))
        check(settings.dictionary.apply(to: "swift you eye Retired term", format: .raw, useDictionary: true) == "SwiftUI Retired term", "Only a saved replacement can change text")
        check(settings.shortcuts[0].primary == .apple && settings.shortcuts[0].key == DictationShortcut.initial.key, "Retired keys do not change the workflow")
        let saved = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        check(!saved.contains("packIDs") && !saved.contains("enabledBuiltInPackIDs") && !saved.contains("Unused hint") && !saved.contains("Retired term"),
              "Retired settings are not saved")
        struct PreviousLibrary: Decodable {
            let words: [String]
            let corrections: [DictionaryCorrection]
            let packs: [String]
        }
        let rollback = try JSONDecoder().decode(PreviousLibrary.self, from: JSONEncoder().encode(settings.dictionary))
        check(rollback.words.isEmpty && rollback.packs.isEmpty && rollback.corrections == settings.dictionary.corrections,
              "The old app can still open the dictionary after rollback")
    }

    private static func transfer() throws {
        // Keep this historical fixture independent of the app's reader.
        let legacyKind = String(decoding: [115, 121, 108, 108, 97, 114, 111, 117, 116, 101], as: UTF8.self) + ".dictionary"
        let old = Data(#"{"kind":"\#(legacyKind)","version":1,"words":["Standalone"],"corrections":[{"from":"sample app","to":"SampleApp"}]}"#.utf8)
        let decoded = try DictionaryDocument.decode(old)
        check(decoded.ignoredWords == 1, "Standalone words are reported, not applied")
        var library = DictionaryLibrary()
        try library.importDocument(decoded)
        let data = try library.exportDocument.encoded()
        let roundTrip = try DictionaryDocument.decode(data)
        check(roundTrip.corrections == decoded.corrections, "Legacy replacements survive portable export")
        let encodedAgain = try library.exportDocument.encoded()
        check(data == encodedAgain, "Exports are stable")
        expectError(.wrongFormat) { try DictionaryDocument.decode(Data(#"{"kind":"exactwhisper.term-pack","version":1,"words":[],"corrections":[]}"#.utf8)) }
        expectError(.wrongFormat) { try DictionaryDocument.decode(Data(#"{"terms":["Rust"]}"#.utf8)) }
        expectError(.unsupportedVersion(2)) { try DictionaryDocument.decode(Data(#"{"kind":"\#(legacyKind)","version":2}"#.utf8)) }
        expectError(.tooLarge) { try DictionaryDocument.decode(Data(repeating: 32, count: DictionaryDocument.maximumBytes + 1)) }
    }

    private static func fluidTransfer() throws {
        let bytes = Data(#"{"replacements":[{"from":["acme cloud","ACME CLOUD","acme clout"],"to":"AcmeCloud"},{"from":"acme clout","to":"Acme CLI"}],"customWords":["SwiftUI",{"text":"Zig","weight":6}]}"#.utf8)
        let incoming = try DictionaryDocument.decode(bytes)
        check(incoming.reassignedVariants == 1 && incoming.ignoredWords == 2, "Report conflicts and standalone words")
        var library = DictionaryLibrary()
        try library.saveCorrection(from: "acme cloud", to: "Acme")
        try library.saveCorrection(from: "ak me", to: "Acme")
        check(library.changedExistingVariants(incoming) == 1, "Preview existing conflicts without importing")
        try library.importDocument(incoming)
        check(library.apply(to: "acme cloud and acme clout and ak me", format: .raw, useDictionary: true) == "AcmeCloud and Acme CLI and Acme", "Incoming conflicts take precedence; unaffected replacements remain")
        let original = library.corrections[0]
        let edited = try library.saveCorrection(from: "ok me", to: "Acme", editing: original)
        library.removeCorrection(edited)
        check(!library.corrections.contains(original) && !library.corrections.contains(edited), "Edit and delete work on one replacement")
        try library.importDocument(incoming, replacing: true)
        let roundTrip = try DictionaryDocument.decode(library.exportDocument.encoded())
        check(roundTrip.corrections == incoming.corrections, "Replace drops old entries and grouped export round trips")
    }

    private static func verifySample(_ path: String) throws {
        let original = try DictionaryDocument.read(from: URL(fileURLWithPath: path))
        var library = DictionaryLibrary()
        try library.importDocument(original)
        let reloaded = try JSONDecoder().decode(DictionaryLibrary.self, from: JSONEncoder().encode(library))
        let exported = try DictionaryDocument.decode(reloaded.exportDocument.encoded())
        check(reloaded == library && DictionaryReplacement.grouped(exported.corrections) == DictionaryReplacement.grouped(library.corrections), "The sample survives settings and grouped export")
        print("Sample import passed: \(DictionaryReplacement.grouped(library.corrections).count) groups, \(library.corrections.count) effective replacements, \(original.reassignedVariants) conflict keys.")
    }

    private static func librarySizeLimit() throws {
        var library = DictionaryLibrary()
        let large = String(repeating: "x", count: 240)
        let entries = (0..<9_000).map { DictionaryCorrection(from: "\($0) \(large)", to: large) }
        expectError(.libraryTooLarge) { try library.importDocument(.init(corrections: entries)) }
        check(library.corrections.isEmpty, "A library that would exceed the settings size limit must not be saved")
    }

    private static func expectError(_ expected: DictionaryError, _ attempt: () throws -> Any) {
        do { _ = try attempt(); preconditionFailure("Expected \(expected)") }
        catch { check(error as? DictionaryError == expected, "Expected \(expected), got \(error)") }
    }

    private static func check(_ pass: @autoclosure () -> Bool, _ message: String) {
        precondition(pass(), message)
    }
}

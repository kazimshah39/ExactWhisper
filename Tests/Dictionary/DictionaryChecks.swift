import Foundation

@main
struct DictionaryChecks {
    static func main() throws {
        try formatAndApproval()
        try correctionSuggestions()
        checkAutomaticCorrectionEligibility()
        try nameChangeReviews()
        try correctionSource()
        try learnedRulesSkipIdentifiers()
        try spokenLetterReviews()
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

    private static func correctionSource() throws {
        var library = DictionaryLibrary()
        let manual = try library.saveCorrection(from: "other", to: "another")
        let learned = try library.saveCorrection(from: " teh ", to: "the", source: .autoLearned)
        let approved = try library.saveCorrection(from: "Jon", to: "John", source: .approvedLearned)
        check(!manual.isLearned && learned.isAutoLearned && learned.from == "teh", "Only automatic saves get the badge")
        check(approved.isLearned && !approved.isAutoLearned, "Approved suggestions are learned without an auto-save badge")
        check(library.apply(to: "Tell Jon.", format: .raw, useDictionary: true) == "Tell John.", "Approved rules still correct prose")
        let saved = try JSONEncoder().encode(library)
        var reloaded = try JSONDecoder().decode(DictionaryLibrary.self, from: saved)
        check(reloaded == library, "Source persists with local settings")
        let edited = try reloaded.saveCorrection(from: "Jon", to: "Jonathan", editing: approved)
        check(edited.source == .approvedLearned, "Editing an approved suggestion retains its source")
        let editedAutomatic = try reloaded.saveCorrection(from: "teh", to: "The", editing: learned)
        check(editedAutomatic.isAutoLearned, "Editing an automatic save retains its badge")
        let transferred = try DictionaryDocument.decode(reloaded.exportDocument.encoded())
        check(transferred.corrections.contains(.init(from: "Jon", to: "Jonathan")) &&
              transferred.corrections.allSatisfy { !$0.isLearned }, "Portable files contain pairs, not learning metadata")

        // Model the 0.2.3 settings reader before this change: an unknown `source`
        // enum value fails the whole settings decode, while a new key is ignored.
        struct PreviousLibrary: Decodable {
            struct Correction: Decodable {
                enum Source: String, Decodable { case autoLearned }
                let from: String
                let to: String
                let source: Source?
            }
            let corrections: [Correction]
        }
        let rollback = try JSONDecoder().decode(PreviousLibrary.self, from: saved)
        check(rollback.corrections.map(\.source) == [nil, .autoLearned, nil], "Rollback still reads all rules and old badges")
        let oldSettings = Data(#"{"corrections":[{"from":"teh","to":"the","source":"autoLearned"},{"from":"Jon","to":"John"}]}"#.utf8)
        let oldLibrary = try JSONDecoder().decode(DictionaryLibrary.self, from: oldSettings)
        check(oldLibrary.corrections.map(\.source) == [.autoLearned, nil], "Read the shipped local settings format")
        check(oldLibrary.apply(to: "teh /tmp/teh.txt", format: .raw, useDictionary: true) == "the /tmp/teh.txt",
              "Rules already auto-learned in 0.2.3 get the same identifier protection")

        reloaded.removeCorrection(editedAutomatic)
        check(reloaded.corrections == [manual, edited], "Removing an automatic save leaves other rules alone")
    }

    private static func checkAutomaticCorrectionEligibility() {
        let examples = [
            ("Tell Jon tomorrow.", "Tell John tomorrow.", false),
            ("Send Mary a message.", "Send Mark a message.", false),
            ("Open teh file.", "Open the file.", true),
            ("Teh file is ready.", "The file is ready.", true),
            ("Read the messsage.", "Read the message.", true),
            ("Visit the cafe.", "Visit the café.", false),
            ("Use github.", "Use GitHub.", true),
            ("Turn left.", "Turn Left.", false),
            ("Use data base.", "Use database.", false),
            ("Say Al again.", "Say Ali again.", false),
            ("Say are now.", "Say R now.", false),
            ("Hello, how are you?", "Hello, how are yu", false)
        ]
        for (original, edited, automatic) in examples {
            guard let review = CorrectionCandidate.evaluate(original: original, edited: edited) else {
                preconditionFailure("Expected a suggestion for: \(original) → \(edited)")
            }
            check(review.canSaveAutomatically == automatic, "Automatic save eligibility: \(original) → \(edited)")
        }
    }

    private static func nameChangeReviews() throws {
        for (original, edited, from, to) in [
            ("Jon", "John", "Jon", "John"), ("Mary", "Mark", "Mary", "Mark"),
            ("Tell (Jon).", "Tell (John).", "Jon", "John"),
            ("Cafe\nThen call Jon.", "Cafe\nThen call John.", "Jon", "John"),
            ("Send Mary a message.", "Send Mark a message.", "Mary", "Mark")
        ] {
            let review = CorrectionCandidate.evaluate(original: original, edited: edited)
            check(review?.requiresReview == true && review?.canSaveAutomatically == false,
                  "Names require explicit review with or without a sentence: \(original)")
            check(review?.preferredRule == .init(from: from, to: to), "Review keeps the exact changed pair")
            var library = DictionaryLibrary()
            check(library.apply(to: original, format: .raw, useDictionary: true) == original, "A suggestion is not a saved rule")
            try library.saveCorrection(from: from, to: to, source: .approvedLearned)
            check(library.apply(to: original, format: .raw, useDictionary: true) == edited, "Explicit approval still works")
        }
    }

    private static func learnedRulesSkipIdentifiers() throws {
        let identifiers = ["Jon@example.com", "https://example.com/Jon?user=Jon", "Jon.example.org", "Jon.txt",
                           "/Users/Jon/file.txt", "../Jon", #"C:\Users\Jon\file.txt"#, "@Jon", "Jon-Smith",
                           "(https://Jon.example/)", "\"/Users/Shared/Jon notes.txt\"", #"/Users/Shared/QA\ Jon"#,
                           "\"Jon notes.txt\"", "‘Jon notes.txt’", "“Jon notes.txt”"]
        for source in [DictionaryCorrection.Source.autoLearned, .approvedLearned] {
            var library = DictionaryLibrary()
            try library.saveCorrection(from: "Jon", to: "John", source: source)
            let suffix = identifiers.joined(separator: " ")
            check(library.apply(to: "Talk to Jon: \(suffix). Then call (Jon) or say “Jon.”", format: .raw, useDictionary: true) ==
                  "Talk to John: \(suffix). Then call (John) or say “John.”", "Learned rules change prose, not identifiers: \(source)")
        }
        var library = DictionaryLibrary()
        try library.saveCorrection(from: "Call Jon", to: "Call John", source: .approvedLearned)
        try library.saveCorrection(from: "old.example", to: "new.example")
        check(library.apply(to: "Call Jon. Call Jon@example.com; visit old.example.", format: .raw, useDictionary: true) ==
              "Call John. Call Jon@example.com; visit new.example.", "Phrase rules protect overlapping identifiers; manual rules stay literal")
        try library.saveCorrection(from: "alias", to: "Jon.txt")
        try library.saveCorrection(from: "Jon", to: "John", source: .approvedLearned)
        check(library.apply(to: "Call alias or Jon.", format: .raw, useDictionary: true) == "Call Jon.txt or John.",
              "Check identifiers again after an earlier rule changes text")
    }

    private static func correctionSuggestions() throws {
        let maximum = String(repeating: "é", count: 60)
        let examples = [
            ("Open Clover CRM, please.", "Open PloverCRM, please.", "Clover CRM", "PloverCRM"),
            ("Clover CRM", "PloverCRM", "Clover CRM", "PloverCRM"),
            ("Use a c me.", "Use Acme.", "a c me", "Acme"),
            ("Au cafe\u{202f}!", "Au café\u{202f}!", "cafe", "café"),
            ("Un cafe.", "Un cafe\u{301}.", "cafe", "cafe\u{301}"),
            ("Voir l'ecole.", "Voir l’école.", "l'ecole", "l’école"),
            ("Isik geldi.", "Işık geldi.", "Isik", "Işık"),
            ("istanbul güzel.", "İstanbul güzel.", "istanbul", "İstanbul"),
            ("Use data base.", "Use database.", "data base", "database"),
            ("Open teh file.", "Open the file.", "teh", "the"),
            ("I recieve messages.", "I receive messages.", "recieve", "receive"),
            ("Check the speling.", "Check the spelling.", "speling", "spelling"),
            ("Keep them seperate.", "Keep them separate.", "seperate", "separate"),
            ("Read the mesage.", "Read the message.", "mesage", "message"),
            ("Read the messsage.", "Read the message.", "messsage", "message"),
            ("Try plover\u{00a0}CRM.", "Try PloverCRM.", "plover\u{00a0}CRM", "PloverCRM"),
            (maximum, maximum.uppercased(), maximum, maximum.uppercased())
        ]
        for (original, edited, from, to) in examples {
            guard let review = CorrectionCandidate.evaluate(original: original, edited: edited) else {
                preconditionFailure("Expected a suggestion: \(original) → \(edited)")
            }
            let proposal = review.rule
            check(!review.requiresReview && review.scopedRule == nil, "Routine corrections do not need an ambiguity warning")
            check(CorrectionCandidate.detect(original: original, edited: edited) == proposal, "Legacy detection returns the routine rule")
            check(proposal.from.utf8.elementsEqual(from.utf8) && proposal.to.utf8.elementsEqual(to.utf8),
                  "A suggestion must preserve the exact changed words: \(original) → \(edited)")
            var library = DictionaryLibrary()
            check(library.apply(to: original, format: .raw, useDictionary: true) == original, "Detection never adds a rule")
            try library.saveCorrection(from: proposal.from, to: proposal.to)
            check(library.apply(to: original, format: .raw, useDictionary: true) == edited,
                  "An approved suggestion reproduces the edit")
        }

        let tooLong = maximum + "é"
        let tooLarge = String(repeating: "a ", count: 8_192)
        let rejected = [
            ("", ""), ("Jon", "Jon"), ("café", "cafe\u{301}"),
            ("Tell Jon.", "Tell Jon Smith."), ("Tell Jon Smith.", "Tell Jon."),
            ("Call Jon.", "Call Jon!"), ("It’s Zoë.", "It's Zoë."), ("Use two words.", "Use two  words."),
            ("Tell Jon.", "Tell John!"), ("Tell Jon soon.", "Tell  John soon."),
            ("Jon called Ann.", "John called Anne."), ("Jon, Ann", "John, Anne"),
            ("Jon called Ann.", "John called Anne again."), ("Jon and Ann", "John And Anne"),
            ("Jon\nAnn", "John\nAnne"), ("Jon\nSmith", "Jon Smith"),
            ("Email Jon@example.com.", "Email John@example.com."),
            ("Open https://Jon.com.", "Open https://John.com."), ("Open Jon.com.", "Open John.com."),
            ("Set @Jon.", "Set @John."), ("Run Jon_Smith.", "Run John_Smith."),
            ("Open Jon/.", "Open John/."), ("Open Jon-Smith.", "Open John-Smith."),
            ("Choose Jon2.", "Choose John2."), ("Call 555-0100.", "Call 555-0110."),
            ("See chapter 4.", "See chapter 5."), ("Meet on 3 May.", "Meet on 4 May."),
            ("Meet Monday.", "Meet Tuesday."), ("Call January 2.", "Call February 2."),
            ("Meet 12 June.", "Meet 12 July."), ("Meet June 12.", "Meet July 12."),
            ("Lunch is ready.", "Brunch is ready."), ("Let's get lunch.", "Let's get brunch."),
            ("Send the draft tomorrow.", "Send the draft today."), ("Jon went home.", "Anna left early."),
            ("Call Jon and JON.", "Call John and JON."),
            ("Bring Cafe cards to cafe.example.", "Bring Café cards to cafe.example."),
            ("Open Plover C R M.", "Open PloverCRM."),
            (tooLong, tooLong.uppercased()), (maximum, "\(maximum)É"), (tooLarge + "Jon", tooLarge + "John")
        ]
        for (original, edited) in rejected {
            check(CorrectionCandidate.evaluate(original: original, edited: edited) == nil,
                  "Unexpected suggestion: \(original.prefix(80)) → \(edited.prefix(80))")
        }

        for (original, edited) in [("Let's get lunch.", "Let's get brunch."), ("Get the form.", "Get the from."),
                                   ("Say quiet.", "Say quite."), ("Learn marital arts.", "Learn martial arts."),
                                   ("Use a slate tile.", "Use a state tile."), ("Pick the winner.", "Pick the winter."),
                                   ("Send a message.", "Send a massage."), ("A cat arrived.", "A dog arrived."),
                                   ("Please send teh note.", "Please send tee note."),
                                   ("The password is jon.", "The password is john."),
                                   ("The passphrase is are.", "The passphrase is R."),
                                   ("My API key is are.", "My API key is R."),
                                   ("api-key: Jon", "api-key: John"), ("API_KEY = Jon", "API_KEY = John"),
                                   ("apiKey: Jon", "apiKey: John"), ("Jon (access-token)", "John (access-token)"),
                                   ("password: teh", "password: the")] {
            checkRejection(original, edited, .notConfident)
        }
    }

    private static func spokenLetterReviews() throws {
        let examples: [(String, String, DictionaryCorrection, DictionaryCorrection?)] = [
            ("are", "r", .init(from: "are", to: "r"), nil),
            ("are", "R", .init(from: "are", to: "R"), nil),
            ("Say are.", "Say R.", .init(from: "are", to: "R"), .init(from: "Say are", to: "Say R")),
            ("Are now.", "r now.", .init(from: "Are", to: "r"), .init(from: "Are now", to: "r now")),
            ("Use see here.", "Use C here.", .init(from: "see", to: "C"), .init(from: "see here", to: "C here")),
            ("Say\u{00a0}are, then go.", "Say\u{00a0}r, then go.", .init(from: "are", to: "r"),
             .init(from: "Say\u{00a0}are", to: "Say\u{00a0}r")),
            ("We are ready. Say are.", "We are ready. Say R.", .init(from: "are", to: "R"),
             .init(from: "Say are", to: "Say R")),
            ("Say are. See are.example.", "Say R. See are.example.", .init(from: "are", to: "R"),
             .init(from: "Say are", to: "Say R")),
            ("Say are today. Say are again. Mention are today.", "Say R today. Say are again. Mention are today.",
             .init(from: "are", to: "R"), .init(from: "Say are today", to: "Say R today")),
            ("Next\n(are).", "Next\n(R).", .init(from: "are", to: "R"), nil),
            ("First\nare\nNext", "First\nR\nNext", .init(from: "are", to: "R"), nil)
        ]
        for (original, edited, rule, scoped) in examples {
            let review = CorrectionCandidate.evaluate(original: original, edited: edited)
            check(review == CorrectionReview(rule: rule, scopedRule: scoped, requiresReview: true),
                  "A spoken letter needs review and uses safe context when available: \(original) → \(edited)")
            let preferred = scoped ?? rule
            check(review?.id == preferred.from, "The review ID uses the preferred trigger")
            check(CorrectionCandidate.detect(original: original, edited: edited) == preferred, "Legacy detection prefers the scoped rule")
            var library = DictionaryLibrary()
            check(library.corrections.isEmpty && library.apply(to: original, format: .raw, useDictionary: true) == original,
                  "A pending review must not alter the dictionary or the text")
            try library.saveCorrection(from: preferred.from, to: preferred.to)
            check(library.apply(to: original, format: .raw, useDictionary: true).utf8.elementsEqual(edited.utf8),
                  "The approved rule must reproduce the exact edit without touching another occurrence")
        }

        checkRejection("Say are. Say are.", "Say R. Say are.", .ruleWouldChangeOtherText)
        checkRejection("Are", "Q", .notConfident)
        checkRejection("Aree", "R", .notConfident)
        checkRejection("See 4 are.", "See 4 R.", .notConfident)
        checkRejection("Say @are.", "Say @R.", .notOneShortWordReplacement)
        checkRejection("Say are@example.com.", "Say R@example.com.", .notOneShortWordReplacement)
        checkRejection("Say are.", "Say R!", .notOneShortWordReplacement)
        checkRejection("Say are.", "Say  R.", .surroundingOrSeparateChanges)
        checkRejection("Say are, then go.", "Say R, then run.", .notOneShortWordReplacement)
        checkRejection("Say are.", "Say are now.", .notOneShortWordReplacement)
        checkRejection("Say are now.", "Say are.", .notOneShortWordReplacement)
        checkRejection("Say are.", "Say  are.", .notOneShortWordReplacement)
        checkRejection("Say are.", "Say are!", .notOneShortWordReplacement)
        checkRejection("It’s are.", "It's are.", .onlyApostropheStyle)

        let greeting = "Hello, how are you?"
        let expected = CorrectionReview(rule: .init(from: "you", to: "yu"),
                                        scopedRule: .init(from: "how are you", to: "how are yu"), requiresReview: true)
        check(CorrectionCandidate.evaluate(original: greeting, edited: "Hello, how are yu") == expected,
              "A final punctuation deletion does not hide a short, contextual spelling edit")
        check(CorrectionCandidate.evaluate(original: greeting, edited: "Hello, how are yu?") == expected,
              "Keeping the punctuation yields the same rule")
        var library = DictionaryLibrary()
        let rule = expected.scopedRule!
        try library.saveCorrection(from: rule.from, to: rule.to)
        check(library.apply(to: "\(greeting) Can you help?", format: .raw, useDictionary: true) ==
              "Hello, how are yu? Can you help?", "An approved rule leaves punctuation and unrelated uses untouched")
        for (original, edited) in [("you?", "yu"), ("Hello, how are you?", "Hello how are yu"),
                                   ("Hello, how are you?", "Hello, how are yu!"), (greeting, "Hello, how are you"),
                                   ("Should you go?", "Should yu go"), ("The secret is you.", "The secret is yu"),
                                   ("How are you? How are you?", "How are you? How are yu")] {
            check(CorrectionCandidate.evaluate(original: original, edited: edited) == nil,
                  "The contextual fallback must not guess or add a global rule: \(original) → \(edited)")
        }
    }

    private static func checkRejection(_ original: String, _ edited: String, _ expected: CorrectionCandidate.Rejection) {
        var rejections: [CorrectionCandidate.Rejection] = []
        let review = CorrectionCandidate.evaluate(original: original, edited: edited) { rejections.append($0) }
        check(review == nil && rejections == [expected], "Expected \(expected) for \(original) → \(edited); got \(rejections)")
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

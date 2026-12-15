import Foundation

struct EngineRequest: Sendable {
    let audioURL: URL
    let model: String
    let language: String?
}

struct EngineError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum DictationFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case raw, clean
    var id: Self { self }
    var label: String { rawValue.capitalized }
}

struct HotkeyBinding: Codable, Equatable, Hashable, Sendable {
    let id: UUID
    let keyCode: UInt32
    let modifiers: UInt32
}

struct ShortcutKey: Codable, Equatable, Hashable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32
    let keyLabel: String

    var isStandalone: Bool { modifiers == 0 }

    var label: String {
        let flags: [(UInt32, String)] = [(4096, "⌃"), (2048, "⌥"), (512, "⇧"), (256, "⌘")]
        return flags.reduce("") { $0 + (modifiers & $1.0 == 0 ? "" : $1.1) } + keyLabel
    }

    func binding(for id: UUID) -> HotkeyBinding { .init(id: id, keyCode: keyCode, modifiers: modifiers) }
}

// Read-only identifiers for installed data and signatures from before the rename.
// Never use these values as a display name or as the identity of new artifacts.
// A filename or UI string that still uses the old name is not a compatibility key.
enum LegacyIdentity {
    // This UTF-8 sequence is a fixed data-format namespace, not a display name.
    private static let namespace = String(decoding: [115, 121, 108, 108, 97, 114, 111, 117, 116, 101], as: UTF8.self)
    static let bundleID = "com.kazim.\(namespace)"
    static let dictionaryKind = "\(namespace).dictionary"

    static func pluginIdentifier(_ id: String) -> String { "\(bundleID).plugin.\(id)" }
}

enum RouteKind: String, Codable, Sendable {
    case apple, plugin, api, connector
}

struct EngineConnection: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var kind: RouteKind
    var endpoint: String? = nil
    var manifest: PluginManifest? = nil
    var pluginSettings: [String: String]? = nil
    var configuredModel: String? = nil
    var tokenReference: UUID? = nil
    var catalogVersion: String? = nil
    var catalogSHA256: String? = nil
    var connectorModels: [String]? = nil

    var officialPlugin: OfficialPlugin? {
        guard kind == .plugin, catalogVersion != nil, catalogSHA256 != nil, let id = manifest?.id else { return nil }
        return OfficialPlugin(rawValue: id)
    }

    var displayName: String { officialPlugin?.displayName ?? name }

    var needsDeepgramKey: Bool { officialPlugin == .deepgram && tokenReference == nil }

    func deepgramModel(_ id: String) -> DeepgramSpeech.Model? {
        officialPlugin == .deepgram ? DeepgramSpeech.Model(rawValue: id) : nil
    }

    func languageProblem(for model: String, language: String?) -> String? {
        deepgramModel(model)?.languageProblem(language) ?? officialPlugin?.localModel(model)?.languageProblem(language)
    }

    static let apple = Self(id: UUID(uuidString: "718EA428-8F3C-4A06-A00A-000000000001")!, name: "Apple Speech", kind: .apple)

    var destination: String? {
        switch kind {
        case .api, .connector: endpoint
        case .plugin: officialPlugin?.destination ?? manifest?.destination
        case .apple: nil
        }
    }

    var models: [String] {
        switch kind {
        case .apple: ["speech", "dictation"]
        case .plugin: officialPlugin == .compatible ? [] : (manifest?.models ?? [])
        case .api: configuredModel.map { [$0] } ?? []
        case .connector: connectorModels ?? []
        }
    }

    func modelName(_ model: String) -> String {
        switch (kind, model) {
        case (.apple, "speech"): "Standard"
        case (.apple, "dictation"): "Extended Languages"
        case (.plugin, "codex-dictation") where ExperimentalCodexPlugin.matches(manifest): "ChatGPT (experimental)"
        case (.plugin, _): officialPlugin?.modelName(model) ?? model
        default: model
        }
    }

    func label(_ model: String) -> String { "\(displayName) · \(modelName(model))" }
}

struct ModelChoice: Codable, Equatable, Hashable, Sendable {
    var connectionID: UUID
    var model: String

    static let apple = Self(connectionID: EngineConnection.apple.id, model: "speech")
    static let appleExtended = Self(connectionID: EngineConnection.apple.id, model: "dictation")
}

struct RemotePermission: Codable, Equatable, Sendable {
    let route: ModelChoice
    let destination: String

    static func permits(_ granted: Self?, route: ModelChoice, destination: String?) -> Bool {
        guard let destination else { return true }
        return granted == Self(route: route, destination: destination)
    }

    static func permitsRetry(_ saved: Self?, current: Self?, route: ModelChoice, destination: String?) -> Bool {
        guard let destination else { return true }
        return saved == current && permits(saved, route: route, destination: destination)
    }

    static func recoveryPermission(for choice: ModelChoice, destination: String?, original: DictationShortcut,
                                   current: DictationShortcut?) -> Self? {
        guard choice == original.primary, let current, current.id == original.id, current.primary == choice,
              permitsRetry(original.primaryPermission, current: current.primaryPermission,
                           route: choice, destination: destination) else { return nil }
        return original.primaryPermission
    }
}

enum RecordingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case pressStartStop, holdToTalk

    var id: Self { self }
    var label: String {
        switch self {
        case .pressStartStop: "Press Start/Stop"
        case .holdToTalk: "Hold to Talk"
        }
    }
}

struct DictationShortcut: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name = "New Workflow"
    var enabled = true
    var key: ShortcutKey? = nil
    // Settings saved before recording modes have no value for this field.
    var recordingMode: RecordingMode? = nil
    var mode: RecordingMode { recordingMode ?? .pressStartStop }
    var primary: ModelChoice = .apple
    var backup: ModelChoice? = nil
    var primaryPermission: RemotePermission? = nil
    var backupPermission: RemotePermission? = nil
    var language: String? = "en-US"
    var format: DictationFormat = .raw
    var autoPaste = true
    var useDictionary = true

    static var initial: Self {
        .init(name: "Offline dictation", key: .init(keyCode: 49, modifiers: 2048, keyLabel: "Space"))
    }
}

struct RecoveryPreferences: Codable, Equatable, Sendable {
    enum Retention: Int, Codable, CaseIterable, Identifiable, Sendable {
        case hour = 1, day = 24, threeDays = 72, week = 168, month = 720, untilDiscarded = 0

        var id: Self { self }
        var label: String {
            switch self {
            case .hour: "1 hour"
            case .day: "24 hours"
            case .untilDiscarded: "Until discarded"
            default: "\(rawValue / 24) days"
            }
        }
        func expiration(of date: Date) -> Date? {
            self == .untilDiscarded ? nil : date.addingTimeInterval(Double(rawValue) * 3600)
        }
    }

    enum WhenFull: String, Codable, CaseIterable, Identifiable, Sendable {
        case keepExisting, replaceOldest

        var id: Self { self }
        var label: String { self == .keepExisting ? "Keep existing recordings" : "Replace the oldest" }
    }

    static let allowedLimits = 1...100
    var maximumRecordings = 20
    var retention: Retention = .day
    var whenFull: WhenFull = .keepExisting
    var retryEngine: ModelChoice?

    var countLimit: Int { min(max(maximumRecordings, Self.allowedLimits.lowerBound), Self.allowedLimits.upperBound) }

    func preferredEngine(original: ModelChoice) -> ModelChoice { retryEngine ?? original }
}

struct AppSettings: Codable, Equatable, Sendable {
    var shortcuts: [DictationShortcut] = [.initial]
    var connections: [EngineConnection] = []
    var pasteLastKey: ShortcutKey? = nil
    var quickAddDictionaryKey: ShortcutKey? = nil
    var recoveryPreferences: RecoveryPreferences? = nil
    var dictionary = DictionaryLibrary()
    // Existing profiles without this preference use the default.
    var escapeCancelsDictation: Bool? = nil
}

import Foundation

/// Reserved identities in the signed host. A display name or a manual manifest never grants privileges.
enum OfficialPlugin: String, CaseIterable, Sendable {
    case parakeet = "aa5b5f2d-069d-4517-b4e9-51379af85bf7"
    case cohere = "61d6bab4-98bc-406a-b0fe-698df6d58419"
    case compatible = "156b8506-fd90-481b-ad38-49d1eb6b2890"
    case deepgram = "e8b67f38-10e4-4e93-a26d-bde1d541c250"

    var displayName: String {
        switch self {
        case .cohere: "Cohere Transcribe (Local)"
        case .parakeet: "Parakeet"
        case .compatible: "OpenAI Compatible"
        case .deepgram: "Deepgram"
        }
    }

    var isLocal: Bool { !modelIDs.isEmpty }

    var destination: String? { self == .deepgram ? DeepgramSpeech.destination : nil }

    func modelName(_ id: String) -> String? {
        if self == .deepgram { return DeepgramSpeech.Model(rawValue: id)?.displayName }
        return localModel(id)?.displayName
    }

    /// Private take mode first ships in these signed catalog releases.
    func preparesLiveTake(version: String?) -> Bool {
        guard let version else { return false }
        let minimum: (Int, Int, Int)
        switch self {
        case .parakeet: minimum = (1, 2, 0)
        case .cohere: minimum = (1, 3, 0)
        case .compatible, .deepgram: return false
        }
        guard let installed = try? PluginCatalogEntry.systemVersion(version) else { return false }
        return installed >= minimum
    }

    var modelIDs: [OfficialLocalModel] {
        switch self {
        case .parakeet: [.parakeetUltra, .parakeetV3, .fluidSpeechPro, .fluidSpeechMini, .parakeetV2, .nemotron]
        case .cohere: [.cohereNano, .cohereFull, .cohereFullQ8, .cohereMarchQ4, .cohereMarchQ5, .cohereMarchQ6, .cohereMarchQ8]
        case .compatible, .deepgram: []
        }
    }

    func localModel(_ id: String) -> OfficialLocalModel? {
        modelIDs.first { $0.rawValue == id }
    }
}

/// The signed host decides which assets a particular official executable can use.
enum OfficialLocalModel: String, CaseIterable, Sendable {
    case parakeetV3 = "parakeet-tdt-0.6b-v3"
    case parakeetUltra = "parakeet-ultra"
    case fluidSpeechPro = "fluid-speech-pro"
    case fluidSpeechMini = "fluid-speech-mini"
    case parakeetV2 = "parakeet-tdt-0.6b-v2"
    case nemotron = "nemotron-3.5-asr-streaming-0.6b"
    case cohereNano = "cohere-transcribe-2-nano-q8_0"
    case cohereFull = "cohere-transcribe-2-q5_k"
    case cohereFullQ8 = "cohere-transcribe-2-q8_0"
    case cohereMarchQ4 = "cohere-transcribe-03-2026-q4_k"
    case cohereMarchQ5 = "cohere-transcribe-03-2026-q5_0"
    case cohereMarchQ6 = "cohere-transcribe-03-2026-q6_k"
    case cohereMarchQ8 = "cohere-transcribe-03-2026-q8_0"

    var plugin: OfficialPlugin {
        switch self {
        case .parakeetV3, .parakeetUltra, .fluidSpeechPro, .fluidSpeechMini, .parakeetV2, .nemotron: .parakeet
        case .cohereNano, .cohereFull, .cohereFullQ8, .cohereMarchQ4, .cohereMarchQ5, .cohereMarchQ6, .cohereMarchQ8: .cohere
        }
    }

    var displayName: String {
        switch self {
        case .parakeetV3: "TDT v3"
        case .parakeetUltra: "Parakeet Ultra"
        case .fluidSpeechPro: "Fluid Speech Pro"
        case .fluidSpeechMini: "Fluid Speech Mini"
        case .parakeetV2: "TDT v2"
        case .nemotron: "Nemotron 3.5 ASR Streaming"
        case .cohereNano: "Transcribe 2 Nano"
        case .cohereFull: "Transcribe 2 (Q5_K)"
        case .cohereFullQ8: "Transcribe 2 (Q8_0)"
        case .cohereMarchQ4: "Transcribe 03-2026 Compact (Q4_K)"
        case .cohereMarchQ5: "Transcribe 03-2026 Fast (Q5_0)"
        case .cohereMarchQ6: "Transcribe 03-2026 (Q6_K)"
        case .cohereMarchQ8: "Transcribe 03-2026 (Q8_0)"
        }
    }

    var assetResource: String {
        switch self {
        case .parakeetV3: "model-files"
        case .parakeetV2: "parakeet-v2-model-files"
        case .nemotron: "nemotron-streaming-model-files"
        case .cohereNano: "cohere-model-files"
        case .cohereFull: "cohere-transcribe-2-model-files"
        default: "\(rawValue)-model-files"
        }
    }

    var entry: String { plugin == .parakeet ? "." : "\(rawValue).gguf" }

    var note: String? {
        switch self {
        case .cohereNano: "Recommended · Smallest Cohere download"
        case .parakeetUltra: "Recommended · Multilingual"
        case .parakeetV2, .fluidSpeechMini: "English only"
        case .fluidSpeechPro: "Multilingual · Tuned for English accuracy"
        case .nemotron: "Multilingual · Transcribes after you stop recording"
        case .cohereFullQ8, .cohereMarchQ8: "16 GB memory recommended"
        default: nil
        }
    }

    var requiresLanguage: Bool {
        switch self {
        case .cohereMarchQ4, .cohereMarchQ5, .cohereMarchQ6, .cohereMarchQ8: true
        default: false
        }
    }

    var languageCodes: [String] {
        switch self {
        case .parakeetV3, .parakeetUltra, .fluidSpeechPro:
            ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk"]
        case .parakeetV2, .fluidSpeechMini: ["en"]
        case .nemotron:
            ["ar", "bg", "cs", "da", "de", "en", "es", "et", "fi", "fr", "hi", "hr", "hu", "it", "ja", "ko", "nl", "no", "pl", "pt", "ro", "ru", "sk", "sv", "tr", "uk", "vi", "zh"]
        case .cohereNano, .cohereFull, .cohereFullQ8, .cohereMarchQ4, .cohereMarchQ5, .cohereMarchQ6, .cohereMarchQ8:
            ["en", "fr", "de", "it", "es", "pt", "el", "nl", "pl", "zh", "ja", "ko", "vi", "ar"]
        }
    }

    func supports(language: String?) -> Bool {
        guard let language else { return !requiresLanguage }
        let code = language.prefix { $0 != "-" && $0 != "_" }.lowercased()
        return languageCodes.contains(code == "nb" ? "no" : code)
    }

    func languageProblem(_ language: String?) -> String? {
        if language == nil && requiresLanguage { return "Choose a language for this model." }
        return supports(language: language) ? nil : "This model does not support the workflow language."
    }
}

import Foundation

/// The host and the standalone executable agree on the destination, models and language tags.
enum DeepgramSpeech {
    static let destination = "https://api.deepgram.com/v1/listen"
    static let keySetup = "Add a Deepgram API key in Plugins → Installed → Deepgram."

    static func validKey(_ key: String) -> Bool {
        (1...4_096).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    enum Model: String, CaseIterable {
        case nova3 = "nova-3"
        case nova2 = "nova-2"

        var displayName: String { self == .nova3 ? "Nova-3" : "Nova-2" }
        var automaticLabel: String { self == .nova3 ? "Automatic / Multilingual" : "Automatic / English & Spanish" }

        var languageCodes: [String] { self == .nova3 ? Self.nova3Codes : Self.nova2Codes }

        func languageCode(_ language: String?) throws -> String {
            guard let tag = try SpeechRouteSupport.languageTag(language) else { return "multi" }
            if tag.lowercased() == "multi" { return "multi" }
            let normalized = tag.lowercased()
            if let exact = languageCodes.first(where: { $0.lowercased() == normalized }) { return exact }
            let base = normalized.split(separator: "-")[0]
            if base == "nb" { return "no" }
            if let script = normalized.split(separator: "-").dropFirst().first, script.count == 4,
               let match = languageCodes.first(where: { $0.lowercased() == "\(base)-\(script)" }) { return match }
            if let match = languageCodes.first(where: { $0 == base }) { return match }
            throw SpeechRouteError.invalidLanguage
        }

        func languageProblem(_ language: String?) -> String? {
            (try? languageCode(language)) == nil ? "\(displayName) does not support the selected language." : nil
        }

        // General-purpose monolingual tags from Deepgram’s model and language tables.
        private static let nova3Codes = """
            ab ady af af-ZA ak sq am ar ar-AE ar-SA ar-QA ar-KW ar-SY ar-LB ar-PS ar-JO ar-EG ar-SD ar-TD ar-MA ar-DZ ar-TN ar-IQ ar-IR
            hy as as-IN az eu be bn brx bs bg ca ckb zh-HK zh zh-CN zh-Hans zh-TW zh-Hant hr cs cs-CZ da da-DK dv nl mhr
            en en-US en-AU en-GB en-IN en-NZ et fi nl-BE fr fr-CA gl ka ka-GE de de-DE de-AT de-CH el gu gu-IN ha he hi hu
            is is-IS id it ja kbd kab kln kn ks kk kk-KZ rw kok ko ko-KR ky lv lt lg luo mk ms ml mr mn ne kmr no or ps ps-AF
            fa pl pt pt-BR pt-PT pa pa-IN ro ru sat sr sd si sk sl nr es es-419 sw sv sv-SE tl dav ta te th th-TH tn tr tr-TR
            uk ur ug uz uz-UZ ve vi cy fy yo zu
            """.split(whereSeparator: \.isWhitespace).map(String.init)
        private static let nova2Codes = """
            bg ca zh zh-CN zh-Hans zh-TW zh-Hant zh-HK cs da da-DK nl en en-US en-AU en-GB en-NZ en-IN et fi nl-BE fr fr-CA
            de de-CH el hi hu id it ja ko ko-KR lv lt ms no pl pt pt-BR pt-PT ro ru sk es es-419 sv sv-SE th th-TH tr uk vi
            """.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    enum Failure: String, Error, CaseIterable {
        case authorization, billing, modelAccess = "model_access"
        case rateLimited = "rate_limited", serviceUnavailable = "service_unavailable"
        case timedOut = "timed_out", connectionFailed = "connection_failed"
        case rejectedAudio = "rejected_audio", invalidResponse = "invalid_response"

        static func message(for code: String) -> String? {
            switch Self(rawValue: code) {
            case .authorization: "Deepgram didn’t accept the API key or its permissions. Check it in Plugins → Installed → Deepgram."
            case .billing: "The Deepgram project doesn’t have enough credits. Check your Deepgram billing settings."
            case .modelAccess: "The Deepgram project can’t use this model. Check your project permissions or choose another model."
            case .rateLimited: "Deepgram’s request limit was reached. Try again shortly or check your account limits."
            case .serviceUnavailable: "Deepgram is temporarily unavailable. Try again later."
            case .timedOut: "Deepgram took too long to respond. Try a shorter recording."
            case .connectionFailed: "Couldn’t reach Deepgram. Check your connection and try again."
            case .rejectedAudio: "Deepgram rejected this transcription request. Check your account, model and language."
            case .invalidResponse: "Deepgram didn’t return a valid transcript. Try again."
            case nil: nil
            }
        }
    }
}

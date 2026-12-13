import CoreML
import FluidAudio
import Foundation

extension ParakeetPlugin {
    enum Model: String, Decodable {
        case v3 = "parakeet-tdt-0.6b-v3"
        case v2 = "parakeet-tdt-0.6b-v2"
        case ultra = "parakeet-ultra"
        case fluidSpeechPro = "fluid-speech-pro"
        case fluidSpeechMini = "fluid-speech-mini"
        case nemotron = "nemotron-3.5-asr-streaming-0.6b"

        private static let europeanLanguages: Set<String> = [
            "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it",
            "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
        ]

        private static let nemotronLocales: [String: [String]] = [
            "ar": ["ar-AR"], "bg": ["bg-BG"], "cs": ["cs-CZ"], "da": ["da-DK"], "de": ["de-DE"],
            "en": ["en-US", "en-GB"], "es": ["es-US", "es-ES"], "et": ["et-EE"], "fi": ["fi-FI"],
            "fr": ["fr-FR", "fr-CA"], "hi": ["hi-IN"], "hr": ["hr-HR"], "hu": ["hu-HU"], "it": ["it-IT"],
            "ja": ["ja-JP"], "ko": ["ko-KR"], "nl": ["nl-NL"], "no": ["nb-NO"], "pl": ["pl-PL"],
            "pt": ["pt-BR", "pt-PT"], "ro": ["ro-RO"], "ru": ["ru-RU"], "sk": ["sk-SK"], "sv": ["sv-SE"],
            "tr": ["tr-TR"], "uk": ["uk-UA"], "vi": ["vi-VN"], "zh": ["zh-CN"],
        ]

        enum Hint {
            case automatic
            case script(Language)
            case locale(String)

            var script: Language? {
                if case .script(let language) = self { return language }
                return nil
            }

            var locale: String? {
                if case .locale(let language) = self { return language }
                return nil
            }
        }

        func languageHint(_ tag: String?) throws -> Hint {
            guard let tag, tag.lowercased() != "auto" else { return .automatic }
            let normalizedTag = tag.replacingOccurrences(of: "_", with: "-")
            let base = normalizedTag.lowercased().split(separator: "-", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            switch self {
            case .v2, .fluidSpeechMini:
                guard base == "en" else { throw Failure.unsupportedLanguage }
                return .automatic
            case .v3, .ultra, .fluidSpeechPro:
                guard Self.europeanLanguages.contains(base), let language = Language(rawValue: base) else {
                    throw Failure.unsupportedLanguage
                }
                // Fluid Speech uses the plain joint model, without top-K script filtering.
                return self == .fluidSpeechPro ? .automatic : .script(language)
            case .nemotron:
                guard let locales = Self.nemotronLocales[base == "nb" ? "no" : base],
                      let defaultLocale = locales.first else { throw Failure.unsupportedLanguage }
                let locale = locales.first { $0.caseInsensitiveCompare(normalizedTag) == .orderedSame }
                return .locale(locale ?? defaultLocale)
            }
        }

        enum Prepared {
            case tdt(AsrManager, Language?)
            case nemotron(StreamingNemotronMultilingualAsrManager)

            func transcribe(_ samples: [Float]) async throws -> String {
                switch self {
                case .tdt(let asr, let language):
                    var samples = samples
                    let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: modelSampleRate)
                    if samples.count < minimum {
                        samples.append(contentsOf: repeatElement(0, count: minimum - samples.count))
                    }
                    var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
                    return try await asr.transcribe(samples, decoderState: &state, language: language).text
                case .nemotron(let asr):
                    return try await Model.transcribeNemotron(samples, asr: asr)
                }
            }
        }

        func prepare(from directory: URL, language: Hint) async throws -> Prepared {
            if self == .nemotron {
                return .nemotron(try await loadNemotron(from: directory, locale: language.locale))
            }
            do {
                // Only local, compiled models. Never repair or download from this process.
                let models = try loadTDT(from: directory)
                return .tdt(AsrManager(config: .default, models: models), language.script)
            } catch {
                throw Failure.modelUnavailable
            }
        }

        private func loadTDT(from directory: URL) throws -> AsrModels {
            switch self {
            case .v3: return try AsrModels.loadLocal(from: directory, version: .v3, encoderPrecision: .int8)
            case .v2: return try AsrModels.loadLocal(from: directory, version: .v2)
            case .ultra: return try AsrModels.loadLocal(from: directory, version: .ultra)
            case .fluidSpeechMini, .fluidSpeechPro:
                // The real Fluid Speech weights use Ultra's tokenizer and decoder state, but ship
                // JointDecision.mlmodelc (no top-K). The standard .ultra loader expects JointDecisionv3.
                let names = ModelNames.ASR.self
                let version = AsrModelVersion.ultra
                let data = try Data(contentsOf: directory.appendingPathComponent(names.vocabularyFile))
                let tokens = try JSONDecoder().decode([String: String].self, from: data)
                var vocabulary: [Int: String] = [:]
                for id in 0...version.blankId {
                    vocabulary[id] = tokens[String(id)]
                }
                guard (0..<version.blankId).allSatisfy({ vocabulary[$0] != nil }) else {
                    throw Failure.modelUnavailable
                }
                let config = AsrModels.defaultConfiguration()
                let frontend = MLModelConfiguration()
                frontend.computeUnits = .cpuOnly
                frontend.allowLowPrecisionAccumulationOnGPU = config.allowLowPrecisionAccumulationOnGPU
                func load(_ name: String, _ configuration: MLModelConfiguration) throws -> MLModel {
                    try MLModel(contentsOf: directory.appendingPathComponent(name), configuration: configuration)
                }
                return try AsrModels(
                    encoder: load(names.encoderFile, config),
                    preprocessor: load(names.preprocessorFile, frontend),
                    decoder: load(names.decoderFile, config),
                    joint: load(names.jointFile, config),
                    configuration: config,
                    vocabulary: vocabulary,
                    version: version
                )
            case .nemotron: throw Failure.modelUnavailable
            }
        }

        private func loadNemotron(from directory: URL, locale: String?) async throws -> StreamingNemotronMultilingualAsrManager {
            let asr = StreamingNemotronMultilingualAsrManager()
            do {
                let names = ModelNames.NemotronMultilingualStreaming.self
                let components = [names.encoderFile, names.decoderFile, names.jointFile, "decoder_joint.mlmodelc"]
                guard components.allSatisfy({
                    let bundle = directory.appendingPathComponent($0, isDirectory: true)
                    return FileManager.default.fileExists(atPath: bundle.appendingPathComponent("coremldata.bin").path)
                }) else { throw Failure.modelUnavailable }
                let models = try await StreamingNemotronMultilingualAsrManager.preloadShared(from: directory)
                guard models.config.chunkMs == 1120, models.decoderJoint != nil,
                      models.decoderJointArgmax == nil, models.decoderJointNoEncProj == nil,
                      models.jointNoEncProjBatched == nil else { throw Failure.modelUnavailable }
                try await asr.loadFromShared(models)
            } catch {
                throw Failure.modelUnavailable
            }
            await asr.setLanguage(locale)
            return asr
        }

        private static func transcribeNemotron(_ samples: [Float], asr: StreamingNemotronMultilingualAsrManager) async throws -> String {
            // Leave space for speech right at either edge of a completed recording. Process in
            // bounded blocks rather than sending the entire take to the streaming manager at once.
            let silence = [Float](repeating: 0, count: modelSampleRate)
            let blockSize = 10 * modelSampleRate
            _ = try await asr.process(samples: silence)
            for start in stride(from: 0, to: samples.count, by: blockSize) {
                try Task.checkCancellation()
                let end = min(start + blockSize, samples.count)
                _ = try await asr.process(samples: Array(samples[start..<end]))
            }
            _ = try await asr.process(samples: silence)
            return try await asr.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

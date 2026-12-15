import Observation
import Foundation

/// Lives with the Settings window, not with the sidebar page or a dictation session.
@MainActor @Observable
final class FileTranscription {
    enum Phase: String {
        case opening = "Opening file…"
        case preparing = "Preparing audio…"
        case transcribing = "Transcribing…"
        case cancelling = "Cancelling…"
    }

    var engine: ModelChoice = .apple
    var language: String?
    private(set) var input: FileSpeechInput?
    private(set) var phase: Phase?
    private(set) var transcript: String?
    private(set) var transcriptEngine: String?
    var message: PageFeedback?
    @ObservationIgnored private var task: Task<Void, Never>?

    func open(_ url: URL) {
        guard task == nil else { return }
        message = nil
        phase = .opening
        AppDiagnostics.log(.file, "open.requested")
        task = Task {
            defer { finish() }
            do {
                let source = try await FileSpeechInput.open(url)
                try Task.checkCancellation()
                input = source
                AppDiagnostics.log(.file, "open.finished", ["durationSeconds": String(source.seconds)])
                transcript = nil
                transcriptEngine = nil
            } catch {
                AppDiagnostics.log(.file, "open.failed", AppDiagnostics.failure(error))
                if !Task.isCancelled { message = .error(error.localizedDescription) }
            }
        }
    }

    func start(controller: DictationController, approval: RemotePermission?) {
        guard task == nil, let input else { return }
        let choice = engine
        let language = language
        let name = controller.choiceName(choice)
        message = nil
        phase = .preparing
        AppDiagnostics.$operation.withValue(UUID()) {
            AppDiagnostics.log(.file, "transcription.started", ["model": choice.model, "durationSeconds": String(input.seconds)])
            launchTranscription(controller: controller, approval: approval, input: input, choice: choice, language: language, name: name)
        }
    }

    private func launchTranscription(controller: DictationController, approval: RemotePermission?, input: FileSpeechInput,
                                     choice: ModelChoice, language: String?, name: String) {
        let started = ContinuousClock.now
        task = Task {
            defer { finish() }
            do {
                let text = try await controller.transcribeFile(input, using: choice, language: language, approval: approval) {
                    AppDiagnostics.log(.file, "audio.prepared", ["elapsed": String(describing: started.duration(to: .now))])
                    phase = .transcribing
                }
                try Task.checkCancellation()
                AppDiagnostics.log(.file, "transcription.finished", ["characters": String(text.count),
                    "elapsed": String(describing: started.duration(to: .now))], transcript: text.isEmpty ? nil : text)
                transcript = text.isEmpty ? nil : text
                transcriptEngine = text.isEmpty ? nil : name
                message = text.isEmpty ? .info("No speech was found in this file.") : .success("Transcription complete.")
            } catch {
                AppDiagnostics.log(.file, "transcription.failed", AppDiagnostics.failure(error))
                message = Task.isCancelled ? .info("Transcription cancelled.") : .error(error.localizedDescription)
            }
        }
    }

    func clearTranscript() {
        guard task == nil, transcript != nil else { return }
        transcript = nil
        transcriptEngine = nil
        AppDiagnostics.log(.file, "transcript.cleared")
        message = .success("Transcript cleared.")
    }

    func cancel() {
        guard let task else { return }
        AppDiagnostics.log(.file, "cancel.requested", ["phase": phase?.rawValue ?? "none"])
        phase = .cancelling
        task.cancel()
    }

    func waitForFinish() async { await task?.value }

    private func finish() {
        task = nil
        phase = nil
    }
}

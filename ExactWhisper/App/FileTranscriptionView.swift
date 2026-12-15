import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileTranscriptionView: View {
    let job: FileTranscription
    let controller: DictationController
    let readiness: ModelReadiness
    @State private var choosing = false
    @State private var export: TranscriptDocument?
    @State private var exporting = false
    @State private var appleLanguages: [String] = []

    private var selection: ModelReadiness.Selection { .init(choice: job.engine, language: job.language) }
    private var connection: EngineConnection? { controller.engine(for: job.engine) }
    private var status: ModelStatus { readiness.status(selection) }
    private var approval: RemotePermission? { controller.remoteApproval(for: job.engine) }
    private var working: Bool { job.phase != nil }
    private var limitIssue: FileInputError? {
        guard let connection else { return nil }
        return job.input?.durationProblem(limit: connection.kind == .apple ? FileSpeechInput.appleLimit : FileSpeechInput.otherEngineLimit)
    }
    private var canStart: Bool {
        job.input != nil && !working && status.allowsWorkflowEnablement && limitIssue == nil &&
            !controller.changingModelStorage && !controller.updatingCatalogPlugin
    }

    var body: some View {
        @Bindable var job = job
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                SettingsHeading(title: "Transcribe File", notice: job.message.map { message in
                    PageNotice(feedback: message) { job.message = nil }
                }, identifier: "file.message")
                Text("Turn a saved audio or video file into text.").foregroundStyle(.secondary)
            }.padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    source
                    VStack(alignment: .leading, spacing: 10) {
                        EnginePicker(title: "Transcribe with", controller: controller, readiness: readiness,
                                     selection: Binding(get: { job.engine }, set: { if let engine = $0 { job.engine = engine } }),
                                     availability: .language(job.language))
                            .accessibilityIdentifier("file.engine")
                        LanguagePicker(language: $job.language,
                                       model: connection?.officialPlugin?.localModel(job.engine.model),
                                       languages: selection.isApple && !appleLanguages.isEmpty ? appleLanguages : nil,
                                       automaticLabel: selection.isApple ? "System Language" : "Automatic",
                                       deepgram: connection?.deepgramModel(job.engine.model))
                            .accessibilityIdentifier("file.language")
                        if job.input != nil && !status.allowsWorkflowEnablement {
                            if status.canDownload {
                                Text(selection.isApple ? "This language needs setup in Plugins → Installed → Apple Speech."
                                     : "This model needs a download in Plugins → Installed.")
                                    .font(.callout).foregroundStyle(.secondary)
                            } else if status != .checking {
                                ModelStatusLabel(status: status, showsLanguage: false)
                            }
                        }
                    }.disabled(working)

                    if let limitIssue {
                        Label(limitIssue.localizedDescription, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary).accessibilityIdentifier("file.limit")
                    }
                    actions
                    if let transcript = job.transcript { result(transcript) }
                }
                .frame(maxWidth: 760).padding(20).frame(maxWidth: .infinity)
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: Self.mediaTypes) { selection in
            switch selection {
            case let .success(url): receive([url])
            case .failure: job.message = .error("Couldn’t open the file. Choose it again and retry.")
            }
        }
        .fileExporter(isPresented: $exporting, document: export, contentType: .plainText,
                      defaultFilename: job.input?.url.deletingPathExtension().lastPathComponent) { result in
            switch result {
            case .success:
                AppDiagnostics.log(.file, "export.finished")
                job.message = .success("Transcript saved.")
            case let .failure(error):
                AppDiagnostics.log(.file, "export.failed", AppDiagnostics.failure(error))
                job.message = .error("Couldn’t save the transcript. Try a different location.")
            }
            export = nil
        }
        .task(id: selection) { await readiness.watch([selection], controller: controller) }
        .task(id: job.engine) {
            let choice = job.engine
            appleLanguages = []
            guard selection.isApple else { return }
            let tags = await LocalSpeech.supportedLanguageTags(model: choice.model)
            if !Task.isCancelled, job.engine == choice { appleLanguages = tags }
        }
        .onChange(of: job.engine) { _, _ in job.message = nil }
        .onChange(of: job.language) { _, _ in job.message = nil }
    }

    private static var mediaTypes: [UTType] {
        // Some versions of macOS declare .opus as an opaque file type rather than .audio.
        [.audio, .movie] + ["opus", "ogg", "oga"].compactMap { UTType(filenameExtension: $0) }
    }

    private var source: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform").font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let input = job.input {
                    Text(verbatim: input.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                        .accessibilityIdentifier("file.selected")
                    Text(Duration.seconds(input.seconds.rounded()).formatted(.time(pattern: input.seconds >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                } else {
                    Text("Drop an audio or video file here").font(.headline)
                    Text("Including WhatsApp Opus, M4A, MP3, WAV, MP4 and MOV.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button(job.input == nil ? "Choose File…" : "Change File…") { choosing = true }
                .accessibilityIdentifier("file.choose").disabled(working)
        }
        .padding(14).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        .dropDestination(for: URL.self, isEnabled: !working) { urls, _ in receive(urls) }
    }

    private var actions: some View {
        let approval = approval
        return HStack {
            if let phase = job.phase {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(phase.rawValue).accessibilityIdentifier("file.status")
                Spacer()
                Button("Cancel", role: .cancel, action: job.cancel)
                    .disabled(phase == .cancelling).accessibilityIdentifier("file.cancel")
            } else {
                if job.input != nil, let approval {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("Audio upload:")
                        Text(verbatim: approval.destination).textSelection(.enabled)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("file.uploadNotice")
                }
                Spacer(minLength: 12)
                Button("Transcribe") {
                    job.start(controller: controller, approval: approval)
                }
                .buttonStyle(.borderedProminent).disabled(!canStart).accessibilityIdentifier("file.transcribe")
            }
        }
    }

    private func result(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Transcript").font(.headline).accessibilityAddTraits(.isHeader)
                    if let engine = job.transcriptEngine {
                        Text(verbatim: engine).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Clear", action: job.clearTranscript)
                    .accessibilityLabel("Clear transcript")
                    .accessibilityIdentifier("file.clear").disabled(working)
                Button("Copy") {
                    TextInsertion.explicitCopy(text)
                    job.message = .success("Transcript copied.")
                }.accessibilityIdentifier("file.copy").disabled(working)
                Button("Save as TXT…") {
                    export = TranscriptDocument(text: text)
                    exporting = true
                }.accessibilityIdentifier("file.save").disabled(working)
            }
            Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("file.transcript")
        }
    }

    private func receive(_ urls: [URL]) {
        guard !working else { return }
        guard urls.count == 1, let url = urls.first, url.isFileURL else {
            job.message = .error("Choose one saved audio or video file.")
            return
        }
        job.open(url)
    }
}

private struct TranscriptDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

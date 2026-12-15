import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DictionarySettingsView: View {
    @Binding var library: DictionaryLibrary
    let controller: DictationController
    @State private var showingSettings = false
    @State private var search = ""
    @State private var editor: ReplacementDraft?
    @State private var preview: DictionaryDocument?
    @State private var deleting: Deletion?
    @State private var feedback: PageFeedback?

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? library.corrections : library.corrections.filter {
            $0.from.localizedCaseInsensitiveContains(query) || $0.to.localizedCaseInsensitiveContains(query)
        }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SettingsHeading(title: "Dictionary", notice: feedback.map { message in
                    PageNotice(feedback: message) { feedback = nil }
                }, identifier: "dictionary.message")
                Button("Add Word", systemImage: "plus") { editor = .init() }.buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("dictionary.add")
                Menu {
                    Button("Import…", action: openFile)
                    Button("Export…", action: export)
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Dictionary actions")
                Button { showingSettings = true } label: {
                    Label("Dictionary Settings", systemImage: "gearshape").labelStyle(.iconOnly)
                }
                .help("Dictionary Settings")
                .accessibilityIdentifier("dictionary.settings")

            }
            if library.corrections.isEmpty {
                Text("Add a wrong word and what it should be replaced with.").foregroundStyle(.secondary)
                Spacer()
            } else {
                TextField("Search dictionary", text: $search).accessibilityIdentifier("dictionary.search")
                if matches.isEmpty {
                    Text("No matches").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List(matches, id: \.from) { entry in
                        HStack {
                            Button { editor = .init(from: entry.from, to: entry.to, previous: entry) } label: {
                                pair(entry).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("Edit replacement: \(entry.from) to \(entry.to)")
                            Button { deleting = Deletion(entry: entry) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).accessibilityLabel("Delete replacement for \(entry.from)")
                        }.padding(.vertical, 3)
                    }.listStyle(.plain)
                }
            }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .sheet(item: $editor) { draft in
                ReplacementEditor(draft: draft) { from, to in
                    try update { _ = try $0.saveCorrection(from: from, to: to, editing: draft.previous) }
                    feedback = .success("Replacement saved.")
                }
            }
            .sheet(item: $preview) { document in
                ImportPreview(document: document, changed: library.changedExistingVariants(document)) { replacing in
                    try update { try $0.importDocument(document, replacing: replacing) }
                    feedback = .success("Dictionary imported.")
                }
            }
            .sheet(isPresented: $showingSettings) { settings }
            .sheet(item: $deleting) { deletion in
                SettingsReview(title: "Delete this replacement?", detail: "Future dictations won’t replace “\(deletion.entry.from)” with “\(deletion.entry.to)”.",
                               actionTitle: "Delete Replacement", close: { deleting = nil }) {
                    try update { $0.removeCorrection(deletion.entry) }
                    feedback = .success("Replacement deleted.")
                }
            }
    }

    private struct Deletion: Identifiable {
        let entry: DictionaryCorrection
        var id: String { entry.from }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Dictionary Settings").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            LabeledContent("Quick Add to Dictionary") {
                ShortcutRecorder(key: Binding(get: { controller.settings.quickAddDictionaryKey }, set: { value in
                    controller.update { $0.quickAddDictionaryKey = value }
                }), controller: controller)
                .accessibilityIdentifier("dictionary.quickAddShortcut")
            }
            if case let .error(message)? = controller.settingsMessage {
                Label(message, systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red)
            }
            if let problem = controller.problems[DictationController.quickAddDictionaryKeyID] {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            Text("Press it in any app to add a replacement without opening Settings.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { showingSettings = false }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 450)
    }

    private func pair(_ entry: DictionaryCorrection) -> some View {
        HStack {
            Text(verbatim: entry.from).foregroundStyle(.secondary)
            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(verbatim: entry.to).fontWeight(.medium)
            Spacer()
        }
    }

    private func update(_ change: (inout DictionaryLibrary) throws -> Void) throws {
        var copy = library
        try change(&copy)
        library = copy
        guard library == copy else { throw CocoaError(.fileWriteUnknown) }
    }

    private func openFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        showPanel(panel) { preview = try DictionaryDocument.read(from: $0) }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ExactWhisper Dictionary.json"
        showPanel(panel) {
            try library.exportDocument.write(to: $0)
            feedback = .success("Dictionary exported.")
        }
    }

    private func showPanel(_ panel: NSSavePanel, select: @escaping (URL) throws -> Void) {
        feedback = nil
        panel.allowedContentTypes = [.json]
        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do { try select(url) }
            catch { feedback = .error(error.localizedDescription) }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: complete) }
        else { panel.begin(completionHandler: complete) }
    }
}

struct ReplacementDraft: Identifiable {
    let id = UUID()
    var from = ""
    var to = ""
    var previous: DictionaryCorrection?
    var transcript: String?
}

struct ReplacementEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: ReplacementDraft
    let save: (String, String) throws -> Void
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.transcript != nil ? "Teach Dictionary" : draft.previous == nil ? "Add Word" : "Edit Word")
                .font(.title2.weight(.semibold))
            if let transcript = draft.transcript {
                Text("Select the misheard word or phrase, then enter what it should say.")
                    .foregroundStyle(.secondary)
                TranscriptSelection(text: transcript) { draft.from = $0 }
                    .frame(height: 105)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 5))
            }
            Grid(alignment: .leading, verticalSpacing: 10) {
                GridRow {
                    Text("Wrong word")
                    TextField("What the transcript says", text: $draft.from).focused($focused)
                        .accessibilityLabel("Wrong word").accessibilityIdentifier("dictionary.from")
                }
                GridRow {
                    Text("Correct word")
                    TextField("What it should write", text: $draft.to)
                        .accessibilityLabel("Correct word").accessibilityIdentifier("dictionary.to")
                }
            }
            if draft.transcript != nil {
                Text("This saves a replacement for future dictations. It doesn’t change this transcript.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Word") {
                    do { try save(draft.from, draft.to); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
                    .disabled([draft.from, draft.to].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            }
        }.padding(20).frame(width: 435).task { focused = true }
    }
}

private struct TranscriptSelection: NSViewRepresentable {
    let text: String
    let select: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(select: select) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.isRichText = false
            view.drawsBackground = false
            view.textContainerInset = NSSize(width: 7, height: 7)
            view.font = .systemFont(ofSize: NSFont.systemFontSize)
            view.string = text
            view.setAccessibilityLabel("Dictation transcript")
            view.setAccessibilityIdentifier("dictionary.transcript")
            view.delegate = context.coordinator
        }
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.select = select }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var select: (String) -> Void
        init(select: @escaping (String) -> Void) { self.select = select }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView,
                  view.selectedRanges.count == 1, let range = Range(view.selectedRange(), in: view.string),
                  !range.isEmpty else { return }
            let selected = view.string[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !selected.isEmpty { select(selected) }
        }
    }
}

private struct ImportPreview: View {
    @Environment(\.dismiss) private var dismiss
    let document: DictionaryDocument
    let changed: Int
    let approve: (Bool) throws -> Void
    @State private var replace = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Dictionary").font(.title2.weight(.semibold))
            Text("\(document.corrections.count.formatted()) replacements")
            if document.reassignedVariants > 0 {
                Text("\(document.reassignedVariants) wrong words had more than one correction. The last entry in the file wins.")
            }
            if document.ignoredWords > 0 {
                Text("\(document.ignoredWords) standalone words were skipped because they have no replacement.")
            }
            if changed > 0, !replace { Text("\(changed) existing replacements will be updated.") }
            Toggle("Replace my existing dictionary", isOn: $replace)
            if let error { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(replace ? "Replace Dictionary" : "Import", role: replace ? .destructive : nil) {
                    do { try approve(replace); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.disabled(document.corrections.isEmpty)
            }
        }.padding(20).frame(width: 440)
    }
}

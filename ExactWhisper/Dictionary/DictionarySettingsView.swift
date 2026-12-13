import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DictionarySettingsView: View {
    @Binding var library: DictionaryLibrary
    @Binding var correctionLearning: DictationController.CorrectionLearning
    let suggestions: CorrectionSuggestions
    let undoableAutoCorrection: DictionaryCorrection?
    let undoAutoCorrection: (DictionaryCorrection) throws -> Void
    @State private var showingSettings = false
    @State private var search = ""
    @State private var sourceFilter: SourceFilter = .all
    @State private var editor: ReplacementDraft?
    @State private var reviewing: CorrectionReview?
    @State private var preview: DictionaryDocument?
    @State private var deleting: DictionaryCorrection?
    @State private var feedback: PageFeedback?

    private enum SourceFilter { case all, autoLearned }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = library.corrections.filter { entry in
            (sourceFilter == .all || entry.isAutoLearned) && (query.isEmpty ||
                entry.from.localizedCaseInsensitiveContains(query) || entry.to.localizedCaseInsensitiveContains(query))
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
                Button { showingSettings.toggle() } label: {
                    Label("Dictionary Settings", systemImage: "gearshape").labelStyle(.iconOnly)
                }
                .help("Dictionary Settings")
                .accessibilityIdentifier("dictionary.settings")
                .popover(isPresented: $showingSettings) { settings }
            }
            if !library.corrections.isEmpty {
                HStack {
                    TextField("Search dictionary", text: $search).accessibilityIdentifier("dictionary.search")
                    Picker("Filter replacements", selection: $sourceFilter) {
                        Text("All").tag(SourceFilter.all)
                        Text("Auto-learned").tag(SourceFilter.autoLearned)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("dictionary.sourceFilter")
                }
            }
            if library.corrections.isEmpty && suggestions.items.isEmpty {
                Text("Add a wrong word and what it should be replaced with.").foregroundStyle(.secondary)
                Spacer()
            } else {
                List {
                    if !suggestions.items.isEmpty {
                        Section("Suggestions") {
                            ForEach(suggestions.items) { suggestion in
                                let rule = suggestion.preferredRule
                                HStack {
                                    pair(rule)
                                    if suggestion.requiresReview || (correctionLearning == .automatic && !suggestion.canSaveAutomatically) {
                                        Button("Review…") { review(suggestion) }
                                        .accessibilityIdentifier("dictionary.suggestion.review")
                                    } else {
                                        Button("Save") {
                                            do { try save(rule.from, rule.to, source: .approvedLearned) }
                                            catch { feedback = .error(error.localizedDescription) }
                                        }
                                        .accessibilityIdentifier("dictionary.suggestion.save")
                                    }
                                    Button("Dismiss") { suggestions.dismiss(suggestion) }
                                        .accessibilityIdentifier("dictionary.suggestion.dismiss")
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                    if !library.corrections.isEmpty {
                        if matches.isEmpty {
                            Text(query.isEmpty && sourceFilter == .autoLearned ? "No auto-learned replacements" : "No matches")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(matches, id: \.from) { entry in
                            HStack {
                                Button { editor = .init(from: entry.from, to: entry.to, previous: entry) } label: {
                                    HStack {
                                        pair(entry)
                                        if entry.isAutoLearned {
                                            Text("Auto-learned")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.quaternary, in: Capsule())
                                                .fixedSize()
                                        }
                                    }.contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Edit replacement: \(entry.from) to \(entry.to)")
                                .accessibilityValue(entry.isAutoLearned ? "Auto-learned" : "")
                                if entry == undoableAutoCorrection {
                                    Button("Undo") {
                                        do {
                                            try undoAutoCorrection(entry)
                                            feedback = .success("Automatic replacement undone.")
                                        } catch { feedback = .error(error.localizedDescription) }
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityIdentifier("dictionary.autoCorrection.undo")
                                }
                                Button { deleting = entry } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).accessibilityLabel("Delete replacement for \(entry.from)")
                            }.padding(.vertical, 3)
                        }
                    }
                }.listStyle(.plain)
            }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onChange(of: suggestions.requestedReview, initial: true) { _, request in
                guard let request else { return }
                suggestions.requestedReview = nil
                if suggestions.items.contains(request) { review(request) }
            }
            .sheet(item: $editor, onDismiss: { reviewing = nil }) { draft in
                ReplacementEditor(draft: draft) { from, to in
                    if let reviewing, !suggestions.items.contains(reviewing) {
                        throw EngineError("This suggestion is no longer available.")
                    }
                    try save(from, to, editing: draft.previous, source: reviewing == nil ? nil : .approvedLearned)
                    if let reviewing { suggestions.remove(reviewing) }
                }
            }
            .sheet(item: $preview) { document in
                ImportPreview(document: document, changed: library.changedExistingVariants(document)) { replacing in
                    try update { try $0.importDocument(document, replacing: replacing) }
                    feedback = .success("Dictionary imported.")
                }
            }
            .confirmationDialog("Delete this replacement?", isPresented: Binding(get: { deleting != nil },
                set: { if !$0 { deleting = nil } }), presenting: deleting) { entry in
                Button("Delete Replacement", role: .destructive) {
                    do {
                        try update { $0.removeCorrection(entry) }
                        feedback = .success("Replacement deleted.")
                    } catch { feedback = .error(error.localizedDescription) }
                }
            }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Dictionary Settings").font(.headline)
            Picker("Learn from edits", selection: $correctionLearning) {
                Text("Off").tag(DictationController.CorrectionLearning.off)
                Text("Ask before saving").tag(DictationController.CorrectionLearning.ask)
                Text("Save clear corrections automatically").tag(DictationController.CorrectionLearning.automatic)
            }.accessibilityIdentifier("dictionary.correctionLearning")
            Text("Only edits to freshly pasted dictation in supported fields are checked, on this Mac. Auto-save adds clear spelling fixes to your Dictionary with a chance to undo. Other suggestions need approval. In terminals or unsupported fields, use Teach Dictionary in History.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16).frame(width: 315)
    }

    private func review(_ suggestion: CorrectionReview) {
        let rule = suggestion.preferredRule
        reviewing = suggestion
        editor = .init(from: rule.from, to: rule.to, reviewingSuggestion: true)
    }

    private func pair(_ entry: DictionaryCorrection) -> some View {
        HStack {
            Text(verbatim: entry.from).foregroundStyle(.secondary)
            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(verbatim: entry.to).fontWeight(.medium)
            Spacer()
        }
    }

    private func save(_ from: String, _ to: String, editing previous: DictionaryCorrection? = nil,
                      source: DictionaryCorrection.Source? = nil) throws {
        try update { _ = try $0.saveCorrection(from: from, to: to, editing: previous, source: source) }
        feedback = .success("Replacement saved.")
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
    var reviewingSuggestion = false
}

struct ReplacementEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: ReplacementDraft
    let save: (String, String) throws -> Void
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.transcript != nil ? "Teach Dictionary" : draft.reviewingSuggestion ? "Review Correction" : draft.previous == nil ? "Add Word" : "Edit Word")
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
            if draft.reviewingSuggestion {
                Text("This replaces every match in future dictations. Use a phrase instead of a common word to avoid changing things you meant to say.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if draft.transcript != nil {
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

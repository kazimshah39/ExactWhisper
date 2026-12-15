import SwiftUI

struct DictationHistoryView: View {
    let history: DictationHistory
    let saveCorrection: (String, String) throws -> Void
    @State private var teaching: ReplacementDraft?
    @State private var showingSettings = false
    @State private var confirmingClear = false
    @State private var feedback: PageFeedback?
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool

    private var notice: PageNotice? {
        if let error = history.message {
            return PageNotice(feedback: .error(error), button: "Refresh") { history.refresh() }
        }
        return feedback.map { message in PageNotice(feedback: message) { feedback = nil } }
    }

    var body: some View {
        let results = history.searchResults(for: searchText)
        VStack(alignment: .leading, spacing: 0) {
            header.padding(20)
            Divider()
            if history.entries.isEmpty {
                ContentUnavailableView("No dictation history", systemImage: "clock",
                                       description: Text("Finished dictations will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.isEmpty {
                ContentUnavailableView {
                    Label("No matching dictations", systemImage: "magnifyingglass")
                } description: {
                    Text("Try another word, phrase, or model name.")
                } actions: {
                    Button("Clear Search", action: clearSearch)
                        .accessibilityIdentifier("history.search.clearNoResults")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(results) { result in row(result) }
                    .listStyle(.plain)
                    .accessibilityIdentifier("history.entries")
            }
        }
        .onAppear { history.refresh() }
        .sheet(isPresented: $showingSettings) {
            HistorySettings(history: history, retention: history.retention)
        }
        .sheet(isPresented: $confirmingClear) {
            SettingsReview(title: "Clear all dictation history?",
                           detail: "This deletes every saved dictation from this Mac, including any hidden by search.",
                           actionTitle: "Clear All", close: { confirmingClear = false }) {
                history.clear()
                if let message = history.message { throw EngineError(message) }
                searchText = ""
                feedback = .success("History cleared.")
            }
        }
        .sheet(item: $teaching) { draft in
            ReplacementEditor(draft: draft) { from, to in
                try saveCorrection(from, to)
                feedback = .success("Replacement saved to Dictionary.")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                SettingsHeading(title: "History", notice: notice, identifier: "history.message")
                Button("Clear All") { confirmingClear = true }
                    .disabled(history.entries.isEmpty)
                    .accessibilityIdentifier("history.clearAll")
                Button { showingSettings = true } label: {
                    Label("History Settings", systemImage: "gearshape").labelStyle(.iconOnly)
                }
                .help("History Settings")
                .accessibilityIdentifier("history.settings")
            }
            Text("Keeps the last 20 dictations for up to \(history.retention.label). Text stays on this Mac.")
                .foregroundStyle(.secondary)
            searchField.padding(.top, 7)
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Button { searchFocused = true } label: {
                Label("Focus History Search", systemImage: "magnifyingglass").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("f", modifiers: .command)
            .help("Focus History Search (⌘F)")
            TextField("Search history", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityIdentifier("history.search")
            if !searchText.isEmpty {
                Button(action: clearSearch) {
                    Label("Clear Search", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Clear Search")
                .accessibilityIdentifier("history.search.clear")
            }
        }
        .padding(7)
        .background(.background, in: .rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(searchFocused ? Color.accentColor : Color(nsColor: .separatorColor),
                              lineWidth: searchFocused ? 2 : 1)
                .allowsHitTesting(false)
        }
    }

    private func clearSearch() {
        searchText = ""
        searchFocused = true
    }

    private func row(_ result: DictationHistory.SearchResult) -> some View {
        let entry = result.entry
        let time = entry.createdAt.formatted(date: .abbreviated, time: .shortened)
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(time).fixedSize()
                    if let engine = entry.engine {
                        Text("·").accessibilityHidden(true)
                        (result.engineMatch.map { Text($0) } ?? Text(verbatim: engine))
                            .lineLimit(1).help(engine)
                            .accessibilityLabel("Transcribed with \(engine)")
                    }
                }.font(.caption).foregroundStyle(.secondary)
                (result.textMatch.map { Text($0) } ?? Text(verbatim: entry.text)).lineLimit(4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy") {
                TextInsertion.explicitCopy(entry.text)
                feedback = .success("Dictation copied.")
            }
            .accessibilityLabel("Copy dictation from \(time)")
            Menu {
                Button("Teach Dictionary…") { teaching = .init(transcript: entry.text) }
                    .accessibilityIdentifier("history.teachDictionary")
            } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden)
                .accessibilityLabel("More actions for dictation from \(time)")
                .accessibilityIdentifier("history.rowActions")
            Button(role: .destructive) {
                history.delete(entry.id)
                feedback = history.message == nil ? .success("Dictation deleted.") : nil
            } label: {
                Label("Delete", systemImage: "trash").labelStyle(.iconOnly)
            }
            .help("Delete this dictation")
            .accessibilityLabel("Delete dictation from \(time)")
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 8)
    }
}

private struct HistorySettings: View {
    @Environment(\.dismiss) private var dismiss
    let history: DictationHistory
    @State var retention: DictationHistory.Retention
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("History Settings").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Picker("Keep history for", selection: $retention) {
                ForEach(DictationHistory.Retention.allCases) { option in Text(option.label).tag(option) }
            }.accessibilityIdentifier("history.retention")
            if retention.rawValue < history.retention.rawValue {
                Text("Saving this shorter limit deletes dictations older than \(retention.label).")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error { Label(error, systemImage: "xmark.octagon").foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    history.setRetention(retention)
                    if let message = history.message { error = message }
                    else { dismiss() }
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("history.saveSettings")
            }
        }.padding(22).frame(width: 400)
    }
}

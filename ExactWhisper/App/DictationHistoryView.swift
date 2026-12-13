import SwiftUI

struct DictationHistoryView: View {
    let history: DictationHistory
    let saveCorrection: (String, String) throws -> Void
    @State private var teaching: ReplacementDraft?
    @State private var showingSettings = false
    @State private var confirmingClear = false
    @State private var feedback: PageFeedback?

    private var notice: PageNotice? {
        if let error = history.message {
            return PageNotice(feedback: .error(error), button: "Refresh") { history.refresh() }
        }
        return feedback.map { message in PageNotice(feedback: message) { feedback = nil } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(20)
            Divider()
            if history.entries.isEmpty {
                ContentUnavailableView("No dictation history", systemImage: "clock",
                                       description: Text("Finished dictations will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(history.entries) { entry in row(entry) }
                    .listStyle(.plain)
                    .accessibilityIdentifier("history.entries")
            }
        }
        .onAppear { history.refresh() }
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
                    .confirmationDialog("Clear all dictation history?", isPresented: $confirmingClear, titleVisibility: .visible) {
                        Button("Clear All", role: .destructive) {
                            history.clear()
                            feedback = history.message == nil ? .success("History cleared.") : nil
                        }
                    } message: {
                        Text("This deletes your History from this Mac.")
                    }
                Button { showingSettings.toggle() } label: {
                    Label("History Settings", systemImage: "gearshape").labelStyle(.iconOnly)
                }
                .help("History Settings")
                .accessibilityIdentifier("history.settings")
                .popover(isPresented: $showingSettings) { settings }
            }
            Text("Keeps the last 20 dictations for up to \(history.retention.label). Text stays on this Mac.")
                .foregroundStyle(.secondary)
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("History Settings").font(.headline)
            Picker("Keep history for", selection: Binding(get: { history.retention }, set: { history.setRetention($0) })) {
                ForEach(DictationHistory.Retention.allCases) { option in Text(option.label).tag(option) }
            }.accessibilityIdentifier("history.retention")
            Text("Choosing a shorter time deletes older entries.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 300)
    }

    private func row(_ entry: DictationHistory.Entry) -> some View {
        let time = entry.createdAt.formatted(date: .abbreviated, time: .shortened)
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(time).fixedSize()
                    if let engine = entry.engine {
                        Text("·").accessibilityHidden(true)
                        Text(verbatim: engine).lineLimit(1).help(engine)
                            .accessibilityLabel("Transcribed with \(engine)")
                    }
                }.font(.caption).foregroundStyle(.secondary)
                Text(verbatim: entry.text).lineLimit(4)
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

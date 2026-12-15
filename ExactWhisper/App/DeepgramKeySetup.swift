import SwiftUI

struct DeepgramKeySetup: View {
    let controller: DictationController
    let connection: EngineConnection
    let feedback: (PageFeedback) -> Void

    @State private var key = ""
    @State private var editing = false
    @State private var confirmingRemoval = false

    private var hasKey: Bool { connection.tokenReference != nil }
    private var canEdit: Bool { !controller.busy && !controller.transcribingFile && !controller.updatingCatalogPlugin }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Deepgram API key").font(.headline).accessibilityAddTraits(.isHeader)
            if !hasKey {
                Text("Add a key before choosing Deepgram in a workflow.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Add API Key…") { editing = true }.buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("deepgram.addKey")
            } else {
                Label("API key saved on this Mac", systemImage: "key")
                    .accessibilityIdentifier("deepgram.keySaved")
                HStack {
                    Button("Replace API Key…") { editing = true }
                    Button("Remove API Key…", role: .destructive) { confirmingRemoval = true }
                }
            }
        }
        .disabled(!canEdit)
        .sheet(isPresented: $editing, onDismiss: { key = ""; error = nil }) { keyEditor }
        .sheet(isPresented: $confirmingRemoval) {
            SettingsReview(title: "Remove the Deepgram API key?",
                           detail: "Your workflows keep their settings, but Deepgram won’t work until you add a key again.",
                           actionTitle: "Remove API Key", disabled: !canEdit, close: { confirmingRemoval = false }) {
                try controller.saveDeepgramKey(nil, connection: connection)
                feedback(.success("API key removed."))
            }
        }
    }

    @State private var error: String?
    @FocusState private var keyFocused: Bool

    private var keyEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(hasKey ? "Replace Deepgram API Key" : "Add Deepgram API Key")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("The key stays in your Mac’s Keychain.").foregroundStyle(.secondary)
            Link("Get a Deepgram API Key", destination: URL(string: "https://console.deepgram.com/")!)
            SecureField("API key", text: $key).textFieldStyle(.roundedBorder)
                .focused($keyFocused).accessibilityIdentifier("deepgram.key")
            if let error { Label(error, systemImage: "xmark.octagon").foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { editing = false }.keyboardShortcut(.cancelAction)
                Button("Save API Key") {
                    do {
                        try controller.saveDeepgramKey(key, connection: connection)
                        feedback(.success("API key saved."))
                        editing = false
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!canEdit || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("deepgram.saveKey")
            }
        }.padding(22).frame(width: 440).task { keyFocused = true }
    }
}

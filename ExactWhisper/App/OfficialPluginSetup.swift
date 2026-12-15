import SwiftUI

struct OfficialModelSetup: View {
    let controller: DictationController
    let connection: EngineConnection
    let readiness: ModelReadiness
    let tint: Color
    @State private var removal: ModelReadiness.Selection?
    @State private var languageDetails: LanguageDetails?

    private struct LanguageDetails: Identifiable {
        let title: String
        let codes: [String]
        var id: String { title }
    }

    private var models: [OfficialLocalModel] {
        guard let plugin = connection.officialPlugin else { return [] }
        return plugin.modelIDs.filter { connection.models.contains($0.rawValue) }
    }

    private var sharedLanguages: [String]? {
        guard let first = models.first, models.allSatisfy({ $0.languageCodes == first.languageCodes }) else { return nil }
        return first.languageCodes
    }

    private func selection(for model: OfficialLocalModel) -> ModelReadiness.Selection {
        .init(choice: .init(connectionID: connection.id, model: model.rawValue), language: nil, checksLanguage: false)
    }

    var body: some View {
        let selections = Set(models.map(selection(for:)))
        VStack(alignment: .leading, spacing: 12) {
            Text(models.count == 1 ? "Speech model" : "Speech models")
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text("Download only the models you want. Dictation stays on this Mac.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(models, id: \.self) { model in
                if model != models.first { Divider() }
                modelRow(model)
            }
            if let sharedLanguages { languageButton(sharedLanguages) }
        }
        .task(id: selections) { await readiness.watch(selections, controller: controller) }
        .sheet(item: $removal, content: removalReview)
        .sheet(item: $languageDetails) { details in
            let names = details.codes.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            VStack(alignment: .leading, spacing: 12) {
                Text("Supported languages").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(details.title).foregroundStyle(.secondary)
                List(Array(names.enumerated()), id: \.offset) { _, name in Text(name) }
                    .listStyle(.plain)
                HStack {
                    Spacer()
                    Button("Done") { languageDetails = nil }.keyboardShortcut(.cancelAction)
                }
            }.padding(22).frame(width: 420, height: 390)
        }
    }

    private func modelRow(_ model: OfficialLocalModel) -> some View {
        let selection = selection(for: model)
        let status = readiness.status(selection)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.displayName).fontWeight(.medium)
                    if let note = model.note {
                        Text(note)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                ModelDownloadAction(controller: controller, readiness: readiness, selection: selection, prominent: model == models.first)
                if let action = readiness.removalTitle(selection) {
                    Button(action, role: .destructive) { removal = selection }
                        .disabled(controller.busy || controller.transcribingFile || controller.changingModelStorage)
                        .accessibilityLabel("Remove download for \(model.displayName)")
                        .accessibilityIdentifier("officialModel.remove.\(model.rawValue)")
                }
            }
            if status.showsDownloadActivity {
                modelProgress(status, model: model)
            } else {
                ModelStatusLabel(status: status, showsLanguage: false, usesNeutralText: true)
            }
            if model.requiresLanguage {
                Text("Choose a language in the workflow.").font(.caption).foregroundStyle(.secondary)
            }
            if sharedLanguages == nil { languageButton(model.languageCodes, model: model.displayName) }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("officialModel.row.\(model.rawValue)")
    }

    private func languageButton(_ codes: [String], model: String? = nil) -> some View {
        Button("Supported languages (\(codes.count))…") {
            languageDetails = .init(title: model ?? connection.displayName, codes: codes)
        }
        .buttonStyle(.link)
        .accessibilityIdentifier("officialModel.languages")
    }

    private func removalReview(_ selection: ModelReadiness.Selection) -> some View {
        let name = connection.modelName(selection.choice.model)
        let affected = controller.settings.shortcuts.filter {
            $0.primary == selection.choice || $0.backup == selection.choice
        }.map(\.name)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Remove model download?").font(.title2.weight(.semibold))
            Text("This removes \(name) from this Mac. Other model downloads are not affected.")
            if !affected.isEmpty {
                Text("Workflows keep their model choice, but these need a new download to use \(name): \(affected.formatted(.list(type: .and))).")
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { removal = nil }.keyboardShortcut(.cancelAction)
                Button("Remove Download", role: .destructive) {
                    removal = nil
                    Task {
                        do { try await readiness.remove(selection, controller: controller) }
                        catch { controller.settingsMessage = .error(error.localizedDescription) }
                    }
                }.disabled(controller.busy || controller.transcribingFile || controller.changingModelStorage)
                    .accessibilityIdentifier("officialModel.confirmRemove")
            }
        }.padding(24).frame(width: 440)
    }

    @ViewBuilder private func modelProgress(_ status: ModelStatus, model: OfficialLocalModel) -> some View {
        let name = model.displayName
        let id = "plugin.model.\(model.rawValue)"
        switch status {
        case .transferring(_, let transfer):
            PluginTransferMeter(title: "Downloading model…", name: "Download progress for \(name)", identifier: id, tint: tint, transfer: transfer)
        case .retrying(_, let transfer):
            PluginTransferMeter(title: "Retrying after a connection interruption…", name: "Retrying download for \(name)", identifier: id, tint: tint, transfer: transfer, indeterminate: true)
        case .verifying:
            PluginTransferMeter(title: "Verifying model…", name: "Verifying \(name)", identifier: id, tint: tint)
        case .cancelling:
            PluginTransferMeter(title: "Cancelling…", name: "Cancelling download for \(name)", identifier: id, tint: tint)
        default:
            PluginTransferMeter(title: "Connecting to download the model…", name: "Connecting to download \(name)", identifier: id, tint: tint)
        }
    }
}

struct OfficialConnectionsView: View {
    let controller: DictationController
    @State private var sheet: Sheet?

    private enum Sheet: Identifiable {
        case edit(EngineConnection?)
        case move(EngineConnection)
        case remove(EngineConnection)
        var id: String {
            switch self {
            case .edit(let connection): "edit-\(connection?.id.uuidString ?? "new")"
            case .move(let connection): "move-\(connection.id)"
            case .remove(let connection): "remove-\(connection.id)"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connections").font(.headline).accessibilityAddTraits(.isHeader)
            if controller.connectorProfiles.isEmpty {
                Text("Add a server that supports OpenAI-compatible audio transcription.").foregroundStyle(.secondary)
            }
            ForEach(controller.connectorProfiles) { profile in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name).fontWeight(.medium)
                        Text(profile.destination ?? "No destination").textSelection(.enabled)
                        Text(profile.models.joined(separator: ", "))
                    }.font(.callout)
                    Spacer()
                    Button("Edit…") { sheet = .edit(profile) }.accessibilityLabel("Edit \(profile.name)")
                        .accessibilityIdentifier("connector.edit.\(profile.id)")
                    Button("Remove…", role: .destructive) { sheet = .remove(profile) }
                        .accessibilityLabel("Remove \(profile.name)")
                }
            }
            ForEach(controller.settings.connections.filter { $0.kind == .api }) { legacy in
                HStack {
                    Text("Move \(legacy.name) from Custom Connections")
                    Spacer()
                    Button("Move…") { sheet = .move(legacy) }.accessibilityLabel("Move \(legacy.name)")
                        .accessibilityIdentifier("connector.move.\(legacy.id)")
                }
            }
            Button("Add Connection…", systemImage: "plus") { sheet = .edit(nil) }
                .accessibilityIdentifier("connector.add")
        }
        .sheet(item: $sheet) { action in
            switch action {
            case .edit(let profile): ConnectorEditor(controller: controller, profile: profile)
            case .move(let legacy):
                confirmation(title: "Move \(legacy.name)?", message: "Use OpenAI Compatible for this connection. The address, model, saved key, workflows and audio approvals stay the same.",
                             action: "Move Connection") {
                    do { try controller.moveToCompatible(legacy) }
                    catch { controller.settingsMessage = .error(error.localizedDescription) }
                }
            case .remove(let profile):
                confirmation(title: "Remove \(profile.name)?", message: "This removes the connection and its API key. Workflows keep their choices but can’t use this connection.",
                             action: "Remove Connection", destructive: true) {
                    controller.removeConnection(profile)
                }
            }
        }
    }

    private func confirmation(title: String, message: String, action: String, destructive: Bool = false,
                              perform: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.semibold))
            Text(message)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { sheet = nil }.keyboardShortcut(.cancelAction)
                Button(action, role: destructive ? .destructive : nil) { sheet = nil; perform() }
                    .disabled(controller.busy)
            }
        }.padding(24).frame(width: 440)
    }
}

private struct ConnectorEditor: View {
    @Environment(\.dismiss) private var dismiss
    let controller: DictationController
    let profile: EngineConnection?
    @State private var name: String
    @State private var endpoint: String
    @State private var models: String
    @State private var key = ""
    @State private var clearKey = false
    @State private var confirmingModelRemoval = false
    @State private var message: String?

    init(controller: DictationController, profile: EngineConnection?) {
        self.controller = controller
        self.profile = profile
        _name = State(initialValue: profile?.name ?? "")
        _endpoint = State(initialValue: profile?.endpoint ?? "")
        _models = State(initialValue: profile?.models.joined(separator: "\n") ?? "")
    }

    private var modelIDs: [String] {
        models.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var removesUsedModel: Bool {
        guard let id = profile?.id else { return false }
        return controller.settings.shortcuts.contains { workflow in
            [workflow.primary, workflow.backup].compactMap { $0 }.contains { $0.connectionID == id && !modelIDs.contains($0.model) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(profile == nil ? "Add OpenAI Compatible Connection" : "Edit OpenAI Compatible Connection")
                .font(.title2.weight(.semibold))
            Form {
                TextField("Name", text: $name).accessibilityIdentifier("connector.name")
                TextField("Transcription URL", text: $endpoint, prompt: Text("https://server.example/v1/audio/transcriptions"))
                    .accessibilityIdentifier("connector.endpoint")
                TextField("Model IDs, one per line", text: $models, axis: .vertical).lineLimit(3...6)
                    .accessibilityIdentifier("connector.models")
                SecureField("API key (optional)", text: $key).disabled(clearKey).accessibilityIdentifier("connector.key")
                if profile?.tokenReference != nil { Toggle("Remove saved API key", isOn: $clearKey) }
            }
            Text("Add speech model IDs as your server lists them. A saved key stays in Keychain and won’t be reused at a different address.")
                .foregroundStyle(.secondary).font(.callout)
            if let message { Text(message).foregroundStyle(.red) }
            if confirmingModelRemoval {
                Label("Some workflows use a model you’re removing. Their choices won’t change, but that model won’t be available.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(confirmingModelRemoval ? "Save and Remove Models" : "Save Connection") {
                    if removesUsedModel && !confirmingModelRemoval { confirmingModelRemoval = true; return }
                    do {
                        try controller.saveConnector(id: profile?.id, name: name, endpoint: endpoint, models: modelIDs,
                                                     key: key, clearKey: clearKey)
                        dismiss()
                    } catch { message = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(controller.busy).accessibilityIdentifier("connector.save")
            }
        }.padding(24).frame(width: 535)
            .onChange(of: models) { _, _ in confirmingModelRemoval = false }
    }
}

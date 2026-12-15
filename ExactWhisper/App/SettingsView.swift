import AppKit
import SwiftUI

struct SettingsView: View {
    @Bindable var controller: DictationController
    @Bindable var permissions: PermissionsSetup
    let fileTranscription: FileTranscription
    @State private var page: SectionName = .workflows
    @AppStorage("completedFirstDictation") private var completedFirstDictation = false
    @State private var settingsVisible = true
    #if DEBUG
    @State private var loggingMode = AppDiagnostics.savedMode
    #endif
    @State private var readiness = ModelReadiness()
    @State private var pluginStore = PluginStoreState()

    private var enabledSelections: Set<ModelReadiness.Selection> {
        var selections = Set(controller.settings.shortcuts.filter(\.enabled).flatMap(\.modelSelections))
        if let starter = starterWorkflow, starter.primary == .apple {
            selections.insert(.init(choice: .appleExtended, language: starter.language))
        }
        return selections
    }
    @State private var editor: DictationShortcut?

    private enum SectionName: String, CaseIterable, Identifiable {
        case general = "General", workflows = "Workflows", plugins = "Plugins", dictionary = "Dictionary"
        case transcribeFile = "Transcribe File", history = "History", recovery = "Recovery"
        var id: Self { self }
        var icon: String {
            switch self {
            case .general: "gearshape"
            case .workflows: "point.3.connected.trianglepath.dotted"
            case .plugins: "puzzlepiece.extension"
            case .dictionary: "text.book.closed"
            case .transcribeFile: "waveform"
            case .history: "clock"
            case .recovery: "arrow.counterclockwise.circle"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            Group {
                switch page {
                case .general: formPage("General") { general }
                case .workflows: formPage("Workflows") { workflows }
                case .plugins: PluginsSettingsView(controller: controller, readiness: readiness, store: pluginStore)
                case .dictionary:
                    DictionarySettingsView(library: Binding(get: { controller.settings.dictionary }, set: { library in
                        controller.update { $0.dictionary = library }
                    }), controller: controller)
                case .transcribeFile:
                    FileTranscriptionView(job: fileTranscription, controller: controller, readiness: readiness)
                case .history:
                    DictationHistoryView(history: controller.history) { from, to in
                        try controller.saveDictionaryCorrection(from, to)
                    }
                case .recovery: RecoveryView(controller: controller, readiness: readiness)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.settingsNotice, controller.settingsMessage.map { message in
                PageNotice(feedback: message) { controller.settingsMessage = nil }
            })
        }
        .sheet(item: $editor) { shortcut in
            WorkflowEditor(controller: controller, readiness: readiness, pluginStore: pluginStore, shortcut: shortcut)
        }
        .sheet(isPresented: $permissions.presented) {
            PermissionsSetupView(setup: permissions, busy: controller.busy)
        }
        .onChange(of: controller.settings.shortcuts) { _, _ in permissions.refresh() }
        .onChange(of: controller.settings.pasteLastKey) { _, _ in permissions.refresh() }
        .onChange(of: controller.settings.quickAddDictionaryKey) { _, _ in permissions.refresh() }
        .onChange(of: controller.lastResult) { _, result in
            if result != nil { completedFirstDictation = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if (notification.object as? NSWindow)?.identifier?.rawValue == "ExactWhisper.Settings" { settingsVisible = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if (notification.object as? NSWindow)?.identifier?.rawValue == "ExactWhisper.Settings" { settingsVisible = true }
        }
        .task(id: settingsVisible && page == .workflows ? enabledSelections : []) {
            guard settingsVisible && page == .workflows else { return }
            await readiness.watch(enabledSelections, controller: controller)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(SectionName.allCases) { section in
                Button {
                    page = section
                    if section == .recovery { controller.refreshRecovery() }
                } label: {
                    HStack {
                        Label(section.rawValue, systemImage: section.icon)
                        Spacer()
                        if section == .recovery, !controller.recovery.isEmpty {
                            Text(controller.recovery.count, format: .number).monospacedDigit()
                        }
                    }.padding(.horizontal, 10).padding(.vertical, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(section.rawValue)
                .accessibilityIdentifier(section == .transcribeFile ? "settings.section.transcribeFile" : "settings.section.\(section.rawValue.lowercased())")
                .background(page == section ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityAddTraits(page == section ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }.padding(12).frame(width: 168).background(.bar)
    }

    private func formPage(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            SettingsHeading(title: title).padding(20)
            Divider()
            content()
        }
    }

    private var workflows: some View {
        Form {
            if let starter = starterWorkflow {
                Section("Try your first dictation") { starterSteps(starter) }
            }
            Section {
                ForEach(controller.settings.shortcuts) { item in
                    HStack {
                        Toggle(item.name, isOn: Binding(get: { item.enabled }, set: { active in
                            if active { enable(item) }
                            else { setEnabled(false, id: item.id) }
                        })).toggleStyle(.switch).labelsHidden().accessibilityLabel(item.name)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).fontWeight(.medium)
                            Text(controller.choiceName(item.primary))
                                .font(.caption).foregroundStyle(.secondary)
                            if item.enabled && controller.needsUploadApproval(item) {
                                Label("Finish setup to use this shortcut", systemImage: "exclamationmark.circle")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if item.enabled {
                                WorkflowModelWarning(workflow: item, readiness: readiness)
                            }
                            if let problem = controller.problems[item.id] {
                                Text(problem).font(.caption).foregroundStyle(.red)
                            }
                        }
                        Spacer()
                        Text(item.key?.label ?? "No shortcut").monospaced().foregroundStyle(.secondary)
                        Button(controller.needsUploadApproval(item) ? "Finish Setup…" : "Edit…") { editor = item }
                            .accessibilityLabel("Edit \(item.name)")
                            .accessibilityIdentifier("shortcut.edit.\(item.id.uuidString)")
                    }.padding(.vertical, 4)
                }
                Button("New Workflow", systemImage: "plus") { editor = DictationShortcut() }
            } header: { Text("Dictation shortcuts") }
            if let notice = controller.notice, let engine = notice.engine, notice.phase != .message {
                Section("Current dictation") { LabeledContent(notice.label, value: engine) }
            }
        }.formStyle(.grouped)
    }

    private var starterWorkflow: DictationShortcut? {
        guard !completedFirstDictation, controller.history.entries.isEmpty, controller.lastResult == nil,
              controller.settings.shortcuts.count == 1, let workflow = controller.settings.shortcuts.first,
              workflow.enabled, workflow.key != nil,
              workflow.primary.connectionID == EngineConnection.apple.id else { return nil }
        return workflow
    }

    @ViewBuilder private func starterSteps(_ workflow: DictationShortcut) -> some View {
        let selection = ModelReadiness.Selection(choice: workflow.primary, language: workflow.language)
        let status = readiness.status(selection)
        if permissions.status.microphone != .granted {
            Text("Allow microphone access so ExactWhisper can record when you use your shortcut.")
            Button("Set Up Microphone…", action: permissions.open)
                .accessibilityIdentifier("starter.microphone")
        } else if status.canDownload || status.showsDownloadActivity {
            Text("Set up Apple Speech for \(workflow.languageLabel). macOS downloads any missing files. No account or plugin is needed.")
            if status.showsDownloadActivity { ModelStatusLabel(status: status) }
            if case let .downloadFailed(_, reason) = status {
                Text(reason).foregroundStyle(.secondary)
            }
            ModelDownloadAction(controller: controller, readiness: readiness, selection: selection,
                                setupLabel: starterDownloadTitle(status))
        } else if !status.isReadyOffline {
            if case .unavailable = status {
                let alternate = readiness.status(.init(choice: .appleExtended, language: workflow.language))
                if workflow.primary == .apple && alternate == .checking {
                    Text("Checking Apple Speech…").foregroundStyle(.secondary)
                } else if workflow.primary == .apple && (alternate.canDownload || alternate.isReadyOffline || alternate.showsDownloadActivity) {
                    Text("Apple Speech Standard isn’t available for \(workflow.languageLabel) on this Mac. You can use Extended Languages to stay offline.")
                    Button("Use Extended Languages") {
                        controller.update { settings in
                            if let index = settings.shortcuts.firstIndex(where: { $0.id == workflow.id }) {
                                settings.shortcuts[index].primary = .appleExtended
                            }
                        }
                    }.accessibilityIdentifier("starter.extendedLanguages")
                } else {
                    Text("Apple Speech isn’t ready for \(workflow.languageLabel). Edit the workflow to choose another language or model.")
                    Button("Edit Workflow…") { editor = workflow }
                }
            } else {
                Text("Checking Apple Speech…").foregroundStyle(.secondary)
            }
        } else if let problem = controller.problems[workflow.id] {
            Text(problem)
            Button("Edit Workflow…") { editor = workflow }
        } else if let key = workflow.key {
            if workflow.mode == .holdToTalk {
                Text("Hold \(key.label), say a short sentence, then release. Find the text in History.")
            } else {
                Text("Press \(key.label), say a short sentence, then press it again. Find the text in History.")
            }
            if permissions.status.accessibility != .granted {
                Text("You can try dictation without turning on paste at the cursor.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func starterDownloadTitle(_ status: ModelStatus) -> String {
        if case .downloadFailed = status { return "Try Setup Again" }
        return "Set Up Apple Speech"
    }

    private var general: some View {
        Form {
            Section("Dictation controls") {
                Toggle("Escape cancels dictation", isOn: Binding(get: { controller.settings.escapeCancelsDictation ?? true }, set: { active in
                    controller.update { $0.escapeCancelsDictation = active }
                })).accessibilityIdentifier("general.escapeCancelsDictation")
            }
            Section("Paste Last Dictation") {
                LabeledContent("Shortcut") {
                    ShortcutRecorder(key: Binding(get: { controller.settings.pasteLastKey }, set: { value in
                        controller.update { $0.pasteLastKey = value }
                    }), controller: controller)
                }
                if let problem = controller.problems[DictationController.pasteKeyID] { Text(problem).foregroundStyle(.red) }
                Text("Pastes your most recent result at the current cursor without recording again.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Copy Last Dictation", action: controller.copyLast).disabled(controller.lastResult == nil)
            }
            Section("Permissions") {
                Button(permissions.reviewTitle, action: permissions.open)
                    .accessibilityIdentifier("general.permissions")
            }
            #if DEBUG
            Section("Troubleshooting") {
                Picker("Debug logging", selection: $loggingMode) {
                    Text("Off").tag(AppDiagnostics.Mode.off)
                    Text("Standard").tag(AppDiagnostics.Mode.standard)
                    Text("Include transcripts").tag(AppDiagnostics.Mode.includeTranscripts)
                }
                .accessibilityIdentifier("general.debugLogging")
                .onChange(of: loggingMode) { _, mode in AppDiagnostics.setMode(mode) }
                Text(loggingMode == .includeTranscripts
                     ? "Recent logs include what you dictate or transcribe. Log files stay on this Mac."
                     : "Logs stay on this Mac and never upload. Turning logging off keeps existing files.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open Log Folder") {
                    Task {
                        let diagnostics = AppDiagnostics.shared
                        await diagnostics.waitForWrites()
                        if FileManager.default.fileExists(atPath: diagnostics.directory.path) {
                            NSWorkspace.shared.open(diagnostics.directory)
                        } else {
                            controller.settingsMessage = .info("There are no debug logs yet.")
                        }
                    }
                }.accessibilityIdentifier("general.openLogFolder")
            }
            #endif
        }.formStyle(.grouped)
    }

    private func setEnabled(_ enabled: Bool, id: UUID) {
        controller.update { state in
            guard let index = state.shortcuts.firstIndex(where: { $0.id == id }) else { return }
            state.shortcuts[index].enabled = enabled
        }
    }

    private func enable(_ item: DictationShortcut) {
        Task {
            let ready = await readiness.verifyForEnablement(.init(choice: item.primary, language: item.language), controller: controller)
            guard controller.settings.shortcuts.contains(item), editor == nil else { return }
            if ready && !controller.needsUploadApproval(item) &&
                !hasShortcutConflict(item.key, id: item.id, settings: controller.settings) {
                setEnabled(true, id: item.id)
            }
            else {
                var draft = item
                draft.enabled = true
                editor = draft
            }
        }
    }

}

struct LanguagePicker: View {
    @Binding var language: String?
    var model: OfficialLocalModel? = nil
    var languages: [String]? = nil
    var automaticLabel = "Automatic / System"
    var deepgram: DeepgramSpeech.Model? = nil

    private static let standard = ["en": "en-US", "fr": "fr-FR", "tr": "tr-TR"]
    private var choices: [String] {
        (deepgram?.languageCodes ?? languages ?? (model?.languageCodes ?? ["en", "fr", "tr"]).map { Self.standard[$0] ?? $0 })
            .sorted { label($0).localizedStandardCompare(label($1)) == .orderedAscending }
    }

    private func label(_ value: String) -> String {
        if value.lowercased() == "multi", deepgram != nil { return "Multilingual" }
        if languages != nil || deepgram != nil { return Locale.current.localizedString(forIdentifier: value) ?? value }
        let code = String(value.prefix { $0 != "-" && $0 != "_" })
        return Locale.current.localizedString(forLanguageCode: code) ?? value
    }

    var body: some View {
        let tags = choices
        Picker("Language", selection: $language) {
            if model?.requiresLanguage != true || language == nil {
                Text(model?.requiresLanguage == true ? "Choose a language" : (deepgram?.automaticLabel ?? automaticLabel)).tag(String?.none)
            }
            if let language, !tags.contains(language) {
                Text(model?.supports(language: language) == false || deepgram?.languageProblem(language) != nil
                     ? "\(label(language)) (not supported)" : label(language))
                    .tag(Optional(language))
            }
            ForEach(tags, id: \.self) { tag in Text(label(tag)).tag(Optional(tag)) }
        }
    }
}

private struct WorkflowEditor: View {
    @Environment(\.dismiss) private var dismiss
    let controller: DictationController
    let readiness: ModelReadiness
    let pluginStore: PluginStoreState
    @State var shortcut: DictationShortcut
    @State private var showingPlugins = false
    @State private var appleSetup: ModelReadiness.Selection?
    @State private var message: String?
    @State private var confirmingRemoval = false
    @State private var verifying = false
    @State private var advanced = false

    private var primarySelection: ModelReadiness.Selection { .init(choice: shortcut.primary, language: shortcut.language) }
    private var primaryStatus: ModelStatus { readiness.status(primarySelection) }
    private var canEnable: Bool { primaryStatus.allowsWorkflowEnablement }
    private var pendingApproval: RemotePermission? {
        guard shortcut.enabled, controller.needsUploadApproval(shortcut) else { return nil }
        return controller.remoteApproval(for: shortcut.primary)
    }

    var body: some View {
        if confirmingRemoval {
            SettingsReview(title: "Remove this workflow?", detail: "Its shortcut will stop working. Saved dictations and recordings won’t be deleted.",
                           actionTitle: "Remove Workflow", close: { confirmingRemoval = false }) {
                controller.update { $0.shortcuts.removeAll { $0.id == shortcut.id } }
                guard !controller.settings.shortcuts.contains(where: { $0.id == shortcut.id }) else {
                    throw EngineError(controller.settingsMessage?.text ?? "The workflow couldn’t be removed.")
                }
                dismiss()
            }
        } else {
            Group {
                if advanced { moreOptions } else { editor }
            }
            .task(id: shortcut.modelSelections) { await readiness.watch(shortcut.modelSelections, controller: controller) }
            .interactiveDismissDisabled(verifying)
            .sheet(item: $appleSetup) { selection in
                VStack(spacing: 0) {
                    HStack {
                        Button(advanced ? "Back to More Options" : "Back to Workflow", systemImage: "chevron.left") { appleSetup = nil }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("workflow.backFromAppleSpeech")
                        Spacer()
                    }.padding(16)
                    Divider()
                    AppleSpeechSetup(controller: controller, readiness: readiness,
                                     model: selection.choice, language: selection.language)
                }.frame(width: 580, height: 540)
            }
            .sheet(isPresented: $showingPlugins) {
                VStack(spacing: 0) {
                    PluginsSettingsView(controller: controller, readiness: readiness, store: pluginStore)
                    Divider()
                    HStack {
                        Spacer()
                        Button("Back to Workflow") { showingPlugins = false }.keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("workflow.backFromModels")
                    }.padding(14)
                }.frame(width: 750, height: 550)
            }
        }
    }

    private var editor: some View {
        let approval = pendingApproval
        let hasLocalPlugins = controller.settings.connections.contains { $0.officialPlugin?.isLocal == true }
        return VStack(spacing: 0) {
            Form {
                Section("Workflow") {
                    TextField("Name", text: $shortcut.name)
                    LabeledContent("Shortcut") { ShortcutRecorder(key: $shortcut.key, controller: controller) }
                    EnginePicker(title: "Transcribe with", controller: controller, readiness: readiness,
                                 selection: Binding(get: { shortcut.primary }, set: { if let choice = $0 { shortcut.primary = choice } }),
                                 availability: .language(shortcut.language))
                        .accessibilityIdentifier("workflow.primary").onChange(of: shortcut.primary) { _, current in
                            shortcut.primaryPermission = nil
                            if shortcut.backup == current { shortcut.backup = nil; shortcut.backupPermission = nil }
                        }
                    HStack(spacing: 16) {
                        Button("Set Up Apple Speech…") { openAppleSetup(for: shortcut.primary) }
                            .accessibilityIdentifier("workflow.setupAppleSpeech")
                        Button("Get More Models…") { showPlugins(hasLocalPlugins: hasLocalPlugins) }
                            .accessibilityIdentifier("workflow.moreModels")
                    }.buttonStyle(.link)
                    LanguagePicker(language: $shortcut.language,
                                   model: controller.engine(for: shortcut.primary)?.officialPlugin?.localModel(shortcut.primary.model),
                                   deepgram: controller.engine(for: shortcut.primary)?.deepgramModel(shortcut.primary.model))
                        .accessibilityIdentifier("workflow.language")
                    if primarySelection.isApple && primaryStatus.isReadyOffline {
                        ModelStatusLabel(status: primaryStatus, showsLanguage: false)
                    } else if !canEnable && primaryStatus != .checking && !(primarySelection.isApple && primaryStatus.canDownload) {
                        ModelSetupStatus(controller: controller, readiness: readiness, selection: primarySelection)
                    }
                    if !shortcut.enabled || controller.settings.shortcuts.contains(where: { $0.id == shortcut.id && !$0.enabled }) {
                        Toggle("Enable workflow", isOn: $shortcut.enabled)
                            .accessibilityIdentifier("workflow.enable").disabled(!canEnable && !shortcut.enabled)
                    }
                }
                Section {
                    Button("More Options…") { advanced = true }
                        .accessibilityIdentifier("workflow.advanced")
                }
            }.formStyle(.grouped).disabled(verifying)
            if let message { Text(message).foregroundStyle(.red).padding(.horizontal).padding(.bottom, 4) }
            if let approval {
                AudioDestinationNote(destination: approval.destination, scope: "Saving allows this shortcut to send recordings to:")
                    .accessibilityIdentifier("workflow.uploadNotice")
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
            Divider()
            HStack {
                if controller.settings.shortcuts.contains(where: { $0.id == shortcut.id }) {
                    Button("Remove Workflow…", role: .destructive) { confirmingRemoval = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if approval != nil, canEnable {
                    Button("Save Without Enabling") { save(enabled: false) }
                }
                if canEnable || !shortcut.enabled || primaryStatus == .checking || verifying {
                    Button("Save Workflow") { saveWorkflow(approval: approval) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(approval == nil ? .defaultAction : nil)
                        .disabled(shortcut.enabled && primaryStatus == .checking)
                        .accessibilityIdentifier("workflow.save")
                } else {
                    Button("Save Disabled") { save(enabled: false) }
                }
            }.padding(14).disabled(verifying)
        }.frame(width: 555, height: 460)
    }

    private var moreOptions: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("More Options").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader).padding(20)
            Form { advancedOptions }.formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Back to Workflow", systemImage: "chevron.left") { advanced = false }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("workflow.doneOptions")
            }.padding(16)
        }.frame(width: 555, height: 460)
    }

    private func openAppleSetup(for choice: ModelChoice) {
        appleSetup = .init(choice: choice.connectionID == EngineConnection.apple.id ? choice : .apple,
                           language: shortcut.language)
    }

    private func showPlugins(hasLocalPlugins: Bool) {
        pluginStore.detail = nil
        pluginStore.tab = hasLocalPlugins ? .installed : .discover
        if !hasLocalPlugins {
            pluginStore.query = ""
            pluginStore.location = .onDevice
        }
        showingPlugins = true
    }

    private var advancedOptions: some View {
        Group {
            Picker("Recording mode", selection: Binding(get: { shortcut.mode }, set: { shortcut.recordingMode = $0 })) {
                ForEach(RecordingMode.allCases) { mode in Text(mode.label).tag(mode) }
            }
            Picker("Formatting", selection: $shortcut.format) {
                ForEach(DictationFormat.allCases) { format in Text(format.label).tag(format) }
            }.pickerStyle(.segmented)
            Toggle("Paste automatically", isOn: $shortcut.autoPaste)
            Toggle("Use Dictionary", isOn: $shortcut.useDictionary)
            EnginePicker(title: "If transcription fails", controller: controller, readiness: readiness,
                         selection: $shortcut.backup, noneLabel: "Save to Recovery", excluding: shortcut.primary,
                         availability: .language(shortcut.language))
                .accessibilityIdentifier("workflow.backup").onChange(of: shortcut.backup) { _, _ in shortcut.backupPermission = nil }
            if let backup = shortcut.backup {
                let selection = ModelReadiness.Selection(choice: backup, language: shortcut.language)
                let status = readiness.status(selection)
                if selection.isApple && !status.allowsWorkflowEnablement && status != .checking {
                    Button("Set Up Apple Speech…") { openAppleSetup(for: backup) }
                        .buttonStyle(.link).accessibilityIdentifier("workflow.setupAppleBackup")
                }
                if !status.allowsWorkflowEnablement && !(selection.isApple && (status.canDownload || status == .checking)) {
                    ModelSetupStatus(controller: controller, readiness: readiness, selection: selection)
                }
                if let approval = controller.remoteApproval(for: backup) {
                    AudioDestinationNote(destination: approval.destination, scope: "Backup audio destination:")
                    Toggle("Allow automatic upload to this destination if transcription fails", isOn: Binding(
                        get: { shortcut.backupPermission == approval },
                        set: { shortcut.backupPermission = $0 ? approval : nil }
                    )).accessibilityIdentifier("workflow.approveBackup")
                }
            }
            if let approval = controller.remoteApproval(for: shortcut.primary), shortcut.primaryPermission == approval {
                AudioDestinationNote(destination: approval.destination, scope: "Approved audio destination:")
                Button("Turn Off Uploads for This Shortcut") {
                    shortcut.primaryPermission = nil
                    shortcut.enabled = false
                }
            }
        }
    }

    private func saveWorkflow(approval: RemotePermission? = nil) {
        guard shortcut.enabled else { save(enabled: false); return }
        let selected = primarySelection
        verifying = true
        Task {
            let ready = await readiness.verifyForEnablement(selected, controller: controller)
            verifying = false
            if ready, selected == primarySelection { save(enabled: true, approval: approval) }
        }
    }

    private func save(enabled: Bool, approval: RemotePermission? = nil) {
        guard !enabled || canEnable else { return }
        var saved = shortcut
        saved.enabled = enabled
        if enabled, controller.needsUploadApproval(saved) {
            guard let approval, approval == controller.remoteApproval(for: saved.primary) else {
                message = "The audio destination changed. Review it before saving."
                return
            }
            saved.primaryPermission = approval
        }
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saved.name.isEmpty, saved.name.count <= 80 else { message = "Enter a name of up to 80 characters."; return }
        if enabled && hasShortcutConflict(saved.key, id: saved.id, settings: controller.settings) {
            message = "This key combination is already in use."; return
        }
        controller.update {
            if let i = $0.shortcuts.firstIndex(where: { $0.id == saved.id }) { $0.shortcuts[i] = saved }
            else { $0.shortcuts.append(saved) }
        }
        if controller.settings.shortcuts.contains(saved) { dismiss() }
        else {
            message = controller.settingsMessage?.text
            controller.settingsMessage = nil
        }
    }
}

private func hasShortcutConflict(_ key: ShortcutKey?, id: UUID, settings: AppSettings) -> Bool {
    guard let key else { return false }
    func matches(_ other: ShortcutKey?) -> Bool {
        other?.keyCode == key.keyCode && other?.modifiers == key.modifiers
    }
    return matches(settings.pasteLastKey) || matches(settings.quickAddDictionaryKey) ||
        settings.shortcuts.contains { $0.id != id && $0.enabled && matches($0.key) }
}

struct AudioDestinationNote: View {
    let destination: String
    let scope: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(scope).fontWeight(.medium)
            Text(verbatim: destination).textSelection(.enabled).foregroundStyle(.secondary)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

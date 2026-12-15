import SwiftUI

struct RecoveryView: View {
    let controller: DictationController
    let readiness: ModelReadiness
    @State private var showingSettings = false
    @State private var recordingsToDiscard: [RecoveryTake] = []
    @State private var confirmingClear = false
    @State private var appleSetup: ModelReadiness.Selection?
    @State private var retryRequest: RetryRequest?
    @State private var pendingUpload: PendingUpload?
    @State private var retryIssue: RetryIssue?
    private var checking: UUID? { retryRequest?.take.id }

    private struct RetryRequest: Equatable {
        let take: RecoveryTake
        let choice: ModelChoice
        var permission: RemotePermission? = nil
    }

    private struct PendingUpload: Identifiable {
        let request: RetryRequest
        let permission: RemotePermission
        var id: UUID { request.take.id }
    }

    private struct RetryIssue {
        let request: RetryRequest
        let status: ModelStatus
    }

    private var preferences: RecoveryPreferences { controller.recoveryPreferences }
    private var blocked: Bool { controller.busy || controller.changingModelStorage || checking != nil }
    private var readyEngines: [EnginePickerAvailability: EnginePickerOptions] {
        let languages = Set(controller.recovery.map { EnginePickerAvailability.recordingLanguage($0.shortcut.language) })
        return Dictionary(uniqueKeysWithValues: languages.map {
            ($0, EnginePickerOptions(controller: controller, readiness: readiness, availability: $0))
        })
    }

    var body: some View {
        let engines = readyEngines
        let checks = engines.values.reduce(into: Set<ModelReadiness.Selection>()) { $0.formUnion($1.checks) }
        VStack(alignment: .leading, spacing: 0) {
            header.padding(20)
            Divider()
            if controller.recovery.isEmpty {
                ContentUnavailableView("No failed recordings", systemImage: "arrow.counterclockwise.circle",
                    description: Text("Recordings that couldn’t be transcribed will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(controller.recovery) { take in
                    row(take, options: engines[.recordingLanguage(take.shortcut.language)])
                }
                    .listStyle(.plain)
                    .accessibilityIdentifier("recovery.entries")
            }
        }
        .sheet(isPresented: $showingSettings) {
            RecoverySettings(controller: controller, readiness: readiness, draft: preferences)
        }
        .sheet(isPresented: $confirmingClear) {
            SettingsReview(title: "Discard all saved recordings?", detail: "This deletes the saved audio from this Mac.",
                           actionTitle: "Discard All", disabled: blocked, close: { confirmingClear = false }) {
                controller.discardRecovery(recordingsToDiscard)
                if let message = controller.recoveryMessage { throw EngineError(message) }
                if recordingsToDiscard.contains(where: { take in controller.recovery.contains { $0.id == take.id } }) {
                    throw EngineError("Some recordings couldn’t be discarded. Try again.")
                }
            }
        }
        .sheet(item: $appleSetup) { selection in
            VStack(spacing: 0) {
                HStack {
                    Button("Back to Recovery", systemImage: "chevron.left") { appleSetup = nil }
                        .keyboardShortcut(.cancelAction).accessibilityIdentifier("recovery.backFromAppleSpeech")
                    Spacer()
                }.padding(16)
                Divider()
                AppleSpeechSetup(controller: controller, readiness: readiness,
                                 model: selection.choice, language: selection.language)
            }.frame(width: 580, height: 540)
        }
        .sheet(item: $pendingUpload) { upload in
            VStack(alignment: .leading, spacing: 14) {
                Text("Send This Recording?").font(.title2.weight(.semibold))
                Text(controller.choiceName(upload.request.choice)).foregroundStyle(.secondary)
                AudioDestinationNote(destination: upload.permission.destination, scope: "Send only this recording to:")
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { pendingUpload = nil }.keyboardShortcut(.cancelAction)
                    Button("Send & Retry") {
                        pendingUpload = nil
                        var authorized = upload.request
                        authorized.permission = upload.permission
                        retryRequest = authorized
                    }.buttonStyle(.borderedProminent).accessibilityIdentifier("recovery.transcribe")
                }
            }.padding(22).frame(width: 460)
        }
        .onAppear { controller.refreshRecovery() }
        .task(id: checks) { await readiness.watch(checks, controller: controller) }
        .task(id: retryRequest) { await checkRequestedRetry() }
    }

    private var feedback: PageNotice? {
        if let error = controller.recoveryMessage {
            return PageNotice(feedback: .error(error), button: "Refresh", action: controller.refreshRecovery)
        }
        return controller.recoveryFeedback.map { message in
            PageNotice(feedback: message) { controller.recoveryFeedback = nil }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                SettingsHeading(title: "Recovery", notice: feedback, identifier: "recovery.message")
                Button("Discard All") {
                    recordingsToDiscard = controller.recovery
                    confirmingClear = true
                }
                .disabled(blocked || controller.recovery.isEmpty)
                .accessibilityIdentifier("recovery.discardAll")
                Button { showingSettings = true } label: {
                    Label("Recovery Settings", systemImage: "gearshape").labelStyle(.iconOnly)
                }
                .help("Recovery Settings")
                .disabled(blocked)
                .accessibilityIdentifier("recovery.settings")
            }
            Text("Failed recordings stay on this Mac. Retrying does not paste the result.")
                .foregroundStyle(.secondary)
            Text("\(controller.recovery.count) of \(preferences.countLimit) recordings · \(storageSize(controller.recoveryBytes)) of \(storageSize(RecoveryStore.diskLimit))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func storageSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    private func row(_ take: RecoveryTake, options: EnginePickerOptions?) -> some View {
        let choice = controller.preferredRetryChoice(for: take)
        let name = controller.choiceName(choice)
        let language = take.shortcut.language
        let ready = options?.available ?? []
        let selected = ModelReadiness.Selection(choice: choice, language: language)
        let apple = options?.checks.filter(\.isApple) ?? []
        let setup = apple.first(where: { $0 == selected && readiness.status($0).canDownload }) ??
            apple.first(where: { $0.choice == .apple && readiness.status($0).canDownload }) ??
            apple.first(where: { readiness.status($0).canDownload })
        let issue = retryIssue.flatMap { $0.request.take.id == take.id && $0.request.choice == choice ? $0.status : nil }
        let available = ready.contains(choice)
        let status = options?.checks.contains(selected) == true ? readiness.status(selected) : nil
        let message = issue != nil || (!available && status != .checking)
            ? readinessMessage(for: issue ?? status, engine: name) : nil
        let timestamp = take.createdAt.formatted(date: .abbreviated, time: .shortened)
        let expiry = preferences.retention.expiration(of: take.createdAt).map {
            "Expires \($0.formatted(date: .abbreviated, time: .shortened))"
        } ?? "Kept until discarded"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: take.routeName).fontWeight(.medium).lineLimit(1)
                    Text(timestamp).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .help(expiry).accessibilityLabel("\(timestamp). \(expiry)")
                }
                Spacer(minLength: 6)
                HStack(spacing: 8) {
                    engineMenu(for: take, choice: choice, name: name, ready: ready)
                    Button(checking == take.id ? "Checking…" : "Retry") {
                        retryIssue = nil
                        retryRequest = RetryRequest(take: take, choice: choice)
                    }
                    .buttonStyle(.bordered).fixedSize().disabled(!available)
                    .accessibilityIdentifier("recovery.retry.\(take.id.uuidString)")
                    Button("Discard", systemImage: "trash", role: .destructive) { controller.discardRecovery([take]) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .frame(minWidth: 22, minHeight: 22)
                        .help("Discard this recording").accessibilityLabel("Discard recording from \(timestamp)")
                        .accessibilityIdentifier("recovery.discard.\(take.id.uuidString)")
                }.controlSize(.small).disabled(blocked)
            }
            if let message {
                HStack(spacing: 10) {
                    Text(message).foregroundStyle(.secondary)
                    if let setup, selected.isApple || ready.isEmpty {
                        Button("Set Up Apple Speech…") { appleSetup = setup }
                            .buttonStyle(.link).disabled(blocked)
                            .accessibilityIdentifier("recovery.setupAppleSpeech.\(take.id.uuidString)")
                    }
                }.font(.caption)
            }
        }.padding(.vertical, 5)
    }

    private func engineMenu(for take: RecoveryTake, choice: ModelChoice, name: String, ready: [ModelChoice]) -> some View {
        Menu {
            ForEach(ready, id: \.self) { engine in
                Button {
                    retryIssue = nil
                    controller.setRetryOverride(engine, for: take)
                } label: {
                    if engine == choice { Label(controller.choiceName(engine), systemImage: "checkmark") }
                    else { Text(controller.choiceName(engine)) }
                }
            }
            if controller.recoveryRetryOverrides[take.id] != nil {
                if !ready.isEmpty { Divider() }
                Button("Use Default") {
                    retryIssue = nil
                    controller.setRetryOverride(nil, for: take)
                }
            }
        } label: {
            Text(verbatim: name).font(.caption).lineLimit(1).frame(maxWidth: 174, alignment: .trailing)
        }
        .menuStyle(.borderlessButton)
        .disabled(ready.isEmpty && controller.recoveryRetryOverrides[take.id] == nil)
        .help("Retry with: \(name)")
        .accessibilityLabel("Retry with: \(name)")
        .accessibilityIdentifier("recovery.rowEngine.\(take.id.uuidString)")
    }

    private func readinessMessage(for status: ModelStatus?, engine: String) -> String {
        if case let .unavailable(_, reason) = status { return reason }
        if let status, let tag = status.language {
            let language = Locale.current.localizedString(forIdentifier: tag) ?? tag
            return "\(engine) isn’t ready for \(language)."
        }
        return "\(engine) isn’t ready for this recording."
    }

    private func checkRequestedRetry() async {
        guard let request = retryRequest else { return }
        let take = request.take
        let choice = request.choice
        let language = take.shortcut.language
        let selected = ModelReadiness.Selection(choice: choice, language: language)
        let ready = await readiness.verifyForEnablement(selected, controller: controller)
        guard !Task.isCancelled, retryRequest == request else { return }
        retryRequest = nil
        guard !controller.busy, !controller.changingModelStorage,
              controller.recovery.contains(where: { $0.id == take.id }),
              controller.preferredRetryChoice(for: take) == choice else { return }
        guard ready else {
            retryIssue = RetryIssue(request: request, status: readiness.status(selected))
            return
        }
        let approval = controller.remoteApproval(for: choice)
        if let granted = request.permission {
            // Keep consent tied to the destination that was actually displayed.
            if granted == approval {
                controller.retry(take, using: choice, permission: granted, language: language)
            } else if let approval {
                pendingUpload = PendingUpload(request: request, permission: approval)
            } else {
                retryIssue = RetryIssue(request: request, status: .unavailable(
                    language: nil, reason: "The audio destination changed. Review your choice before retrying."))
            }
        } else if controller.canRetryDirectly(take, using: choice) {
            controller.retry(take, using: choice, language: language)
        } else if let approval {
            pendingUpload = PendingUpload(request: request, permission: approval)
        }
    }
}

private struct RecoverySettings: View {
    @Environment(\.dismiss) private var dismiss
    let controller: DictationController
    let readiness: ModelReadiness
    @State var draft: RecoveryPreferences
    @State private var reviewing = false
    @State private var error: String?

    var body: some View {
        if reviewing {
            SettingsReview(title: "Discard older recordings?", detail: "Recordings older than the new limit will be removed from this Mac.",
                           actionTitle: "Discard & Apply", disabled: controller.busy, close: { reviewing = false }) {
                try save()
            }
        } else {
            editor
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Recovery Settings").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader).padding(20)
            Form {
                Section {
                    LabeledContent("Maximum recordings") {
                        let limit = Binding(get: { draft.countLimit }, set: { count in
                            draft.maximumRecordings = min(100, max(1, count))
                        })
                        TextField("Maximum recordings", value: limit, format: .number)
                            .labelsHidden().frame(width: 52)
                            .accessibilityIdentifier("recovery.maximumRecordings")
                        Stepper("Maximum recordings", value: limit, in: RecoveryPreferences.allowedLimits).labelsHidden()
                    }
                    Picker("When Recovery is full", selection: $draft.whenFull) {
                        ForEach(RecoveryPreferences.WhenFull.allCases) { Text($0.label).tag($0) }
                    }.accessibilityIdentifier("recovery.whenFull")
                    Text("The count and storage limits apply to new recordings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Picker("Keep recordings for", selection: $draft.retention) {
                        ForEach(RecoveryPreferences.Retention.allCases) { Text($0.label).tag($0) }
                    }.accessibilityIdentifier("recovery.retention")
                    EnginePicker(title: "Default for retries", controller: controller, readiness: readiness,
                                 selection: $draft.retryEngine, noneLabel: "Use original selection", availability: .anyReadyLanguage)
                        .accessibilityIdentifier("recovery.defaultEngine")
                    Text("Apple Speech is listed when at least one language is ready. Retry checks the recording’s language. Choosing an online option does not approve uploads.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).disabled(controller.busy)
            Divider()
            if let error { Label(error, systemImage: "xmark.octagon").foregroundStyle(.red).padding(.horizontal, 16).padding(.top, 10) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { reviewOrSave() }.buttonStyle(.borderedProminent)
                    .disabled(controller.busy).accessibilityIdentifier("recovery.saveSettings")
            }.padding(16)
        }.frame(width: 480, height: 450)
    }

    private func reviewOrSave() {
        error = nil
        let now = Date.now
        if draft.retention != controller.recoveryPreferences.retention,
           controller.recovery.contains(where: { draft.retention.expiration(of: $0.createdAt).map { $0 <= now } ?? false }) {
            reviewing = true
        } else {
            do { try save() }
            catch { self.error = error.localizedDescription }
        }
    }

    private func save() throws {
        guard !controller.busy else { throw EngineError("Wait for dictation to finish, then try again.") }
        if controller.recoveryPreferences == draft, controller.recoveryMessage != nil {
            controller.refreshRecovery()
        } else {
            controller.updateRecovery { $0 = draft }
        }
        guard controller.recoveryPreferences == draft else {
            throw EngineError(controller.settingsMessage?.text ?? "Recovery settings couldn’t be saved.")
        }
        if let message = controller.recoveryMessage {
            throw EngineError("Settings saved. \(message)")
        }
        dismiss()
    }
}

import AppKit
import Network
import Observation

@MainActor @Observable
final class DictationController {
    static let pasteKeyID = UUID(uuidString: "718EA428-8F3C-4A06-A00A-000000000003")!
    static let quickAddDictionaryKeyID = UUID(uuidString: "718EA428-8F3C-4A06-A00A-000000000005")!
    struct Notice: Equatable {
        var label: String
        var message: String
        enum Phase { case recording, processing, slow, fallback, message }
        var phase: Phase = .message
        var engine: String? = nil
        var retryID: UUID? = nil
        var canCancel: Bool { phase != .message }
    }

    private struct Route {
        let choice: ModelChoice
        let connection: EngineConnection
        var label: String { connection.label(choice.model) }

        func display(for language: String?) -> String {
            let requested = try? SpeechInput.languageTag(language)
            let resolved: String?
            switch connection.kind {
            case .apple: resolved = requested ?? Locale.current.identifier(.bcp47)
            case .api, .plugin, .connector: resolved = requested
            }
            guard let resolved else { return "\(label) · Automatic language" }
            return "\(label) · \(Locale.current.localizedString(forIdentifier: resolved) ?? resolved)"
        }
    }

    private struct Session {
        let id = UUID()
        let shortcut: DictationShortcut
        let primary: Route
        let backup: Route?
        let dictionary: DictionaryLibrary
        let recording: URL
        let started = ContinuousClock.now
    }

    private struct PrimaryAttempt {
        let id: UUID
        let work: Task<String, any Error>
        let target: InsertionTarget?
        var retryRequested = false
    }

    @ObservationIgnored private var primaryAttempt: PrimaryAttempt?
    @ObservationIgnored private let files: AppFiles
    @ObservationIgnored private let recoveryStore: RecoveryStore
    @ObservationIgnored private let tokens: Tokens
    @ObservationIgnored private let officialModels: OfficialModelStorage
    @ObservationIgnored private let hotkeys = HotkeyRegistry()
    @ObservationIgnored private let escape = DictationEscape()
    @ObservationIgnored private let mic = Microphone()
    @ObservationIgnored private let network = NWPathMonitor()
    @ObservationIgnored private var internetUnavailable = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var localTake: PluginSpeech.LocalTake?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var retryingTakeID: UUID?
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var readOnly = false
    @ObservationIgnored private var permissionRequested = false
    @ObservationIgnored private var lastKeyboardPermission: Bool?
    @ObservationIgnored private let fixture: URL?
    @ObservationIgnored private let qaDirectory: URL?
    @ObservationIgnored var onNotice: ((Notice?) -> Void)?
    @ObservationIgnored var onQuickAddDictionary: (() -> Void)?
    @ObservationIgnored var onDismissQuickAddDictionary: (() -> Void)?

    private(set) var settings: AppSettings
    var settingsMessage: PageFeedback?
    private(set) var problems: [UUID: String] = [:]
    private(set) var notice: Notice? {
        didSet {
            updateEscape()
            onNotice?(notice)
        }
    }
    private(set) var recovery: [RecoveryTake] = []
    private(set) var recoveryRetryOverrides: [UUID: ModelChoice] = [:]
    private(set) var recoveryBytes: Int64 = 0
    private(set) var recoveryMessage: String?
    var recoveryFeedback: PageFeedback?
    var recoveryPreferences: RecoveryPreferences { settings.recoveryPreferences ?? .init() }
    private(set) var lastResult: String?
    let history: DictationHistory
    private(set) var busy = false
    private(set) var transcribingFile = false
    private(set) var changingModelStorage = false
    private(set) var downloadingPluginModel = false
    private(set) var updatingCatalogPlugin = false
    private(set) var recording = false
    var editingKey = false {
        didSet {
            updateEscape()
            refreshBindings()
        }
    }

    init(files: AppFiles = .live()) {
        self.files = files
        self.recoveryStore = RecoveryStore(folder: files.recovery)
        self.history = DictationHistory(folder: files.root.appendingPathComponent("History", isDirectory: true))
        let appID = Bundle.main.bundleIdentifier ?? "com.kazim.exactwhisper"
        let tokens = Tokens(service: appID)
        self.tokens = tokens
        self.officialModels = OfficialModelStorage(root: files.root)
        #if DEBUG
        let isQA = (Bundle.main.bundleIdentifier ?? "").hasSuffix(".qa")
        let environment = ProcessInfo.processInfo.environment
        self.fixture = isQA ? environment["EXACTWHISPER_QA_WAV"].map { URL(filePath: $0) } : nil
        self.qaDirectory = isQA ? environment["EXACTWHISPER_QA_EVIDENCE"].map { URL(filePath: $0) } : nil
        #else
        self.fixture = nil
        self.qaDirectory = nil
        #endif
        settings = AppSettings()
        do {
            if appID == "com.kazim.exactwhisper", files.root == AppFiles.live().root {
                let source = AppFiles(root: files.root.deletingLastPathComponent()
                    .appending(path: LegacyIdentity.bundleID, directoryHint: .isDirectory))
                let previous = Tokens(service: LegacyIdentity.bundleID)
                let migrated = try ProfileMigration.copy(from: source, to: files, canReadSource: {
                    NSRunningApplication.runningApplications(withBundleIdentifier: LegacyIdentity.bundleID).isEmpty
                }, copyKey: { tokens.copyIfAvailable($0, from: previous) })
                if let migrated, !migrated.unavailableKeys.isEmpty {
                    settingsMessage = .warning("Settings moved. In Plugins → Installed, re-enter any API keys that didn’t transfer.")
                }
            }
            try files.prepare()
            try files.clearPreviousWork()
            if FileManager.default.fileExists(atPath: files.settings.path) {
                settings = try JSONFiles.read(AppSettings.self, from: files.settings)
            }
            AppDiagnostics.log(.settings, "profile.loaded", ["workflows": String(settings.shortcuts.count),
                "connections": String(settings.connections.count), "dictionaryRules": String(settings.dictionary.corrections.count)])
        } catch {
            AppDiagnostics.log(.settings, "profile.loadFailed", AppDiagnostics.failure(error))
            readOnly = true
            settingsMessage = .error((error as? EngineError)?.localizedDescription ??
                "Settings or local storage couldn’t be opened. Existing files were left untouched.")
        }
        refreshRecovery()
        history.refresh()
        refreshBindings()
        network.pathUpdateHandler = { [weak self] path in
            let unavailable = path.status == .unsatisfied
            Task { @MainActor in
                guard let self else { return }
                if self.internetUnavailable != unavailable {
                    AppDiagnostics.log(.network, "reachability.changed", ["unavailable": String(unavailable)])
                }
                self.internetUnavailable = unavailable
            }
        }
        network.start(queue: DispatchQueue(label: "ExactWhisper.BackupReachability"))
    }

    deinit {
        expiry?.cancel()
        network.cancel()
    }

    private var engines: [EngineConnection] { [.apple] + settings.connections }
    var connectorProfiles: [EngineConnection] { settings.connections.filter { $0.kind == .connector } }
    var compatiblePlugin: EngineConnection? { settings.connections.first { $0.officialPlugin == .compatible } }
    var microphoneAuthorized: Bool { Microphone.authorized || fixture != nil }
    var microphoneLevel: Double { mic.level() }
    var accessibilityAuthorized: Bool { TextInsertion.accessibilityAuthorized }

    func requestMicrophone() async {
        guard !permissionRequested else { return }
        permissionRequested = true
        let allowed = await Microphone.requestAccess()
        permissionRequested = false
        AppDiagnostics.log(.settings, "permission.microphone", ["granted": String(allowed)])
        settingsMessage = allowed ? .success("Microphone access granted.")
            : .warning("Allow microphone access in System Settings → Privacy & Security → Microphone.")
    }

    func requestAccessibility() { TextInsertion.requestAccessibility() }

    private var usesKeyboardMonitoring: Bool {
        settings.shortcuts.contains { $0.enabled && $0.key.map(HotkeyRegistry.requiresMonitoring) == true }
            || settings.pasteLastKey.map(HotkeyRegistry.requiresMonitoring) == true
            || settings.quickAddDictionaryKey.map(HotkeyRegistry.requiresMonitoring) == true
    }

    var keyboardPermissionState: (granted: Bool, operational: Bool)? {
        guard usesKeyboardMonitoring else { return nil }
        return (HotkeyRegistry.hasStandaloneMonitoringPermission, hotkeys.standaloneMonitoringActive)
    }

    func requestKeyboardPermission() { _ = CGRequestListenEventAccess() }

    func refreshPermissionBindingsIfNeeded() {
        guard usesKeyboardMonitoring, !busy, !editingKey else { return }
        let granted = HotkeyRegistry.hasStandaloneMonitoringPermission
        if lastKeyboardPermission != granted { refreshBindings() }
    }

    func update(_ changes: (inout AppSettings) -> Void) {
        guard !readOnly else { settingsMessage = .error("Settings are read-only until local storage can be opened."); return }
        var candidate = settings
        changes(&candidate)
        guard candidate != settings else { return }
        do {
            try JSONFiles.write(candidate, to: files.settings)
            let register = candidate.pasteLastKey != settings.pasteLastKey || candidate.quickAddDictionaryKey != settings.quickAddDictionaryKey ||
                candidate.shortcuts.map { $0.enabled ? $0.key?.binding(for: $0.id) : nil } !=
                settings.shortcuts.map { $0.enabled ? $0.key?.binding(for: $0.id) : nil } ||
                candidate.shortcuts.map(\.mode) != settings.shortcuts.map(\.mode)
            let escapeChanged = candidate.escapeCancelsDictation != settings.escapeCancelsDictation
            let dictionaryChanged = candidate.dictionary != settings.dictionary
            let previousShortcuts = settings.shortcuts
            AppDiagnostics.log(.settings, "profile.saved", ["bindingsChanged": String(register),
                "workflowsChanged": String(candidate.shortcuts != previousShortcuts),
                "connectionsChanged": String(candidate.connections != settings.connections),
                "dictionaryChanged": String(dictionaryChanged), "escapeChanged": String(escapeChanged),
                "recoveryChanged": String(candidate.recoveryPreferences != settings.recoveryPreferences)])
            settings = candidate
            if escapeChanged { updateEscape() }
            settingsMessage = nil
            if register { refreshBindings() }
        } catch {
            AppDiagnostics.log(.settings, "profile.saveFailed", AppDiagnostics.failure(error))
            settingsMessage = .error("Couldn’t save settings. The previous settings are still in use.")
        }
    }

    func saveDictionaryCorrection(_ from: String, _ to: String) throws {
        var dictionary = settings.dictionary
        try dictionary.saveCorrection(from: from, to: to)
        update { $0.dictionary = dictionary }
        guard settings.dictionary == dictionary else {
            throw EngineError(settingsMessage?.text ?? "The replacement couldn’t be saved.")
        }
    }

    func savePluginSettings(_ options: [String: String], connection: EngineConnection) throws {
        try PluginSpeech.validate(settings: options)
        update {
            guard let i = $0.connections.firstIndex(where: { $0.id == connection.id && $0.kind == .plugin }) else { return }
            $0.connections[i].pluginSettings = options.isEmpty ? nil : options
        }
        guard settings.connections.first(where: { $0.id == connection.id })?.pluginSettings ?? [:] == options else {
            throw EngineError(settingsMessage?.text ?? "The plugin settings couldn’t be saved.")
        }
    }

    func hasPlugin(_ id: UUID) -> Bool {
        settings.connections.contains { $0.manifest?.id == id.uuidString.lowercased() }
    }

    func installCatalogPlugin(_ entry: PluginCatalogEntry, from catalog: PluginCatalog,
                              onStatus: PluginInstallStatus.Update? = nil) async throws {
        guard !readOnly else { throw EngineError("Settings are read-only.") }
        guard !hasPlugin(entry.id) else { throw EngineError("A plugin with that ID is already installed.") }
        AppDiagnostics.log(.plugins, "install.requested", ["plugin": entry.id.uuidString, "version": entry.version])
        let payload = try await catalog.verifiedArtifact(for: entry, onStatus: onStatus)
        try Task.checkCancellation()
        guard !hasPlugin(entry.id) else { throw EngineError("A plugin with that ID is already installed.") }
        let id = UUID()
        let storage = ManagedPluginFiles(root: files.root)
        // Signature verification touches disk; keep Settings responsive while it runs.
        let manifest = try await Task.detached(priority: .userInitiated) {
            try storage.stage(payload, entry: entry, connectionID: id)
        }.value
        do {
            try Task.checkCancellation()
            guard !hasPlugin(entry.id) else { throw EngineError("A plugin with that ID is already installed.") }
        } catch {
            try storage.remove(connectionID: id, manifest: manifest)
            throw error
        }
        update { $0.connections.append(.init(id: id, name: manifest.name, kind: .plugin, manifest: manifest,
                                             catalogVersion: entry.version, catalogSHA256: entry.sha256)) }
        guard settings.connections.contains(where: { $0.id == id }) else {
            try storage.remove(connectionID: id, manifest: manifest)
            throw EngineError(settingsMessage?.text ?? "The plugin could not be saved.")
        }
        AppDiagnostics.log(.plugins, "install.finished", ["plugin": entry.id.uuidString, "version": entry.version])
    }

    func updateCatalogPlugin(_ entry: PluginCatalogEntry, from catalog: PluginCatalog,
                             onStatus: PluginInstallStatus.Update? = nil) async throws {
        guard !readOnly else { throw EngineError("Settings are read-only.") }
        guard !updatingCatalogPlugin, !busy, !transcribingFile, !changingModelStorage, !downloadingPluginModel else {
            throw EngineError("Wait for transcription or model work to finish before updating this plugin.")
        }
        guard let installed = settings.connections.first(where: entry.canUpdate), let oldManifest = installed.manifest else {
            throw EngineError("This update is no longer available for the installed plugin.")
        }
        AppDiagnostics.log(.plugins, "update.requested", ["plugin": entry.id.uuidString, "version": entry.version])
        updatingCatalogPlugin = true
        defer { updatingCatalogPlugin = false }
        let payload = try await catalog.verifiedArtifact(for: entry, onStatus: onStatus)
        let storage = ManagedPluginFiles(root: files.root)
        let manifest = try await Task.detached(priority: .userInitiated) {
            try storage.stage(payload, entry: entry, connectionID: installed.id, updating: true)
        }.value
        do {
            try Task.checkCancellation()
            guard !busy, !transcribingFile, !changingModelStorage, !downloadingPluginModel else {
                throw EngineError("Wait for transcription or model work to finish, then try the update again.")
            }
            guard var current = settings.connections.first(where: { $0.id == installed.id }), entry.canUpdate(current) else {
                throw EngineError("This update is no longer available for the installed plugin.")
            }
            current.manifest = manifest
            current.catalogVersion = entry.version
            current.catalogSHA256 = entry.sha256
            try replaceConnection(current)
        } catch {
            try? storage.remove(connectionID: installed.id, manifest: manifest, digest: entry.sha256)
            throw error
        }
        do { try storage.remove(connectionID: installed.id, manifest: oldManifest, digest: installed.catalogSHA256) }
        catch {
            AppDiagnostics.log(.plugins, "update.cleanupFailed", AppDiagnostics.failure(error))
            settingsMessage = .warning("Plugin updated, but the previous executable could not be deleted.")
        }
        AppDiagnostics.log(.plugins, "update.finished", ["plugin": entry.id.uuidString, "version": entry.version])
    }

    func install(_ manifest: PluginManifest) {
        guard !settings.connections.contains(where: { $0.manifest?.id == manifest.id }) else {
            settingsMessage = .warning("A plugin with that ID is already installed."); return
        }
        update { $0.connections.append(.init(id: UUID(), name: manifest.name, kind: .plugin, manifest: manifest)) }
        AppDiagnostics.log(.plugins, "manualImport.finished", ["plugin": manifest.id, "saved": String(settings.connections.contains { $0.manifest?.id == manifest.id })])
    }

    func saveAPI(id: UUID?, name: String, endpoint: String, model: String, key: String) throws {
        guard !readOnly else { throw EngineError("Settings are read-only.") }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = try CompatibleAPI.validate(endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !name.isEmpty, name.count <= 80, !model.isEmpty, model.count <= 128 else {
            throw EngineError("Enter a name and model (up to 80 and 128 characters).")
        }
        guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw EngineError("The API key is not valid.")
        }
        let previous = settings.connections.first { $0.id == id && $0.kind == .api }
        let sameEndpoint = previous?.endpoint == canonical.absoluteString
        let tokenID = key.isEmpty ? (sameEndpoint ? previous?.tokenReference : nil) : try tokens.save(key)
        let updated = EngineConnection(id: previous?.id ?? UUID(), name: name, kind: .api,
            endpoint: canonical.absoluteString, configuredModel: model, tokenReference: tokenID)
        update {
            if let i = $0.connections.firstIndex(where: { $0.id == updated.id }) { $0.connections[i] = updated }
            else { $0.connections.append(updated) }
            if previous?.endpoint != updated.endpoint {
                for index in $0.shortcuts.indices {
                    if $0.shortcuts[index].primary.connectionID == updated.id {
                        $0.shortcuts[index].primaryPermission = nil
                    }
                    if $0.shortcuts[index].backup?.connectionID == updated.id {
                        $0.shortcuts[index].backupPermission = nil
                    }
                }
            }
        }
        guard settings.connections.contains(updated) else {
            if !key.isEmpty { tokens.remove(tokenID) }
            throw EngineError(settingsMessage?.text ?? "The connection couldn’t be saved.")
        }
        if let previous, previous.tokenReference != tokenID { tokens.remove(previous.tokenReference) }
    }

    func moveToCompatible(_ legacy: EngineConnection) throws {
        guard !busy, !readOnly, let installed = compatiblePlugin,
              let current = settings.connections.first(where: { $0.id == legacy.id }), current.kind == .api,
              !current.models.isEmpty, let endpoint = current.endpoint,
              try CompatibleAPI.validate(endpoint: endpoint).absoluteString == endpoint else {
            throw EngineError("This connection can’t be moved right now.")
        }
        _ = try ManagedPluginFiles(root: files.root).verifiedOfficialExecutable(.compatible, installed: installed)
        var moved = current
        moved.kind = .connector
        moved.connectorModels = current.models
        moved.configuredModel = nil
        try replaceConnection(moved)
    }

    func saveDeepgramKey(_ value: String?, connection: EngineConnection) throws {
        guard !busy, !transcribingFile, !updatingCatalogPlugin, !readOnly,
              var installed = settings.connections.first(where: { $0.id == connection.id && $0.officialPlugin == .deepgram }) else {
            throw EngineError("Wait for transcription or the plugin update to finish, then try again.")
        }
        let old = installed.tokenReference
        if let value {
            let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard DeepgramSpeech.validKey(key) else { throw SpeechRouteError.invalidAPIKey }
            _ = try ManagedPluginFiles(root: files.root).verifiedOfficialExecutable(.deepgram, installed: installed)
            installed.tokenReference = try tokens.save(key)
        } else {
            installed.tokenReference = nil
        }
        do { try replaceConnection(installed) }
        catch { tokens.remove(installed.tokenReference); throw error }
        tokens.remove(old)
    }

    func saveConnector(id: UUID?, name: String, endpoint: String, models: [String], key: String,
                       clearKey: Bool = false) throws {
        guard !busy, !readOnly, let installed = compatiblePlugin else {
            throw EngineError("Install OpenAI Compatible and wait for any dictation to finish.")
        }
        _ = try ManagedPluginFiles(root: files.root).verifiedOfficialExecutable(.compatible, installed: installed)
        let previous = connectorProfiles.first { $0.id == id }
        guard id == nil || previous != nil else { throw EngineError("This connection was removed.") }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let models = models.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = try CompatibleAPI.validate(endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)).absoluteString
        guard (1...80).contains(name.count), (1...32).contains(models.count), Set(models).count == models.count,
              models.allSatisfy({ SpeechRouteSupport.valid($0, maxBytes: 200) }) else {
            throw EngineError("Enter a name and 1–32 unique transcription model IDs, one per line.")
        }
        guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw EngineError("The API key is not valid.")
        }
        let savedKey = key.isEmpty || clearKey ? nil : try tokens.save(key)
        let keptKey = !clearKey && canonical == previous?.endpoint ? previous?.tokenReference : nil
        let profile = EngineConnection(id: id ?? UUID(), name: name, kind: .connector, endpoint: canonical,
                                       tokenReference: savedKey ?? keptKey, connectorModels: models)
        do { try replaceConnection(profile, comparedTo: previous) }
        catch { tokens.remove(savedKey); throw error }
        if previous?.tokenReference != profile.tokenReference { tokens.remove(previous?.tokenReference) }
    }

    private func replaceConnection(_ connection: EngineConnection, comparedTo previous: EngineConnection? = nil) throws {
        update { state in
            if let index = state.connections.firstIndex(where: { $0.id == connection.id }) { state.connections[index] = connection }
            else { state.connections.append(connection) }
            guard let previous else { return }
            for index in state.shortcuts.indices {
                func invalid(_ route: ModelChoice) -> Bool {
                    route.connectionID == connection.id && (previous.endpoint != connection.endpoint || !connection.models.contains(route.model))
                }
                if invalid(state.shortcuts[index].primary) { state.shortcuts[index].primaryPermission = nil }
                if let backup = state.shortcuts[index].backup, invalid(backup) { state.shortcuts[index].backupPermission = nil }
            }
        }
        guard settings.connections.contains(connection) else {
            throw EngineError(settingsMessage?.text ?? "The connection couldn’t be saved.")
        }
    }

    func removePluginModel(_ choice: ModelChoice) async throws {
        guard let model = engine(for: choice)?.officialPlugin?.localModel(choice.model) else {
            throw EngineError("This model is no longer available.")
        }
        try await withModelStorageChange { try await officialModels.remove(model) }
        AppDiagnostics.log(.models, "download.removed", ["model": choice.model])
    }

    func releaseAppleLanguage(_ language: String) async throws {
        try await withModelStorageChange { try await LocalSpeech.releaseLanguage(language) }
        AppDiagnostics.log(.models, "language.released", ["language": language])
    }

    private func withModelStorageChange(_ action: () async throws -> Void) async throws {
        guard !busy, !transcribingFile, !changingModelStorage, !downloadingPluginModel else {
            throw EngineError("Wait for transcription or model work to finish, then try again.")
        }
        changingModelStorage = true
        defer { changingModelStorage = false }
        do { try await action() }
        catch {
            AppDiagnostics.log(.models, "storageChange.failed", AppDiagnostics.failure(error))
            throw error
        }
    }

    private func pluginModelStatus(_ connection: EngineConnection, modelID: String, language: String?,
                                   checksLanguage: Bool) async -> ModelStatus {
        if connection.needsDeepgramKey { return .unavailable(language: language, reason: DeepgramSpeech.keySetup) }
        if connection.officialPlugin == .deepgram {
            if checksLanguage, let problem = connection.languageProblem(for: modelID, language: language) {
                return .unavailable(language: language, reason: problem)
            }
            return .configured
        }
        guard let plugin = connection.officialPlugin, plugin.isLocal else { return .configured }
        guard let model = plugin.localModel(modelID) else {
            return .unavailable(language: language, reason: "This model is unavailable in this build.")
        }
        if checksLanguage, let problem = model.languageProblem(language) {
            return .unavailable(language: language, reason: problem)
        }
        return await officialModels.status(model)
    }

    func removeConnection(_ requested: EngineConnection) {
        guard let connection = settings.connections.first(where: { $0.id == requested.id }) else { return }
        if connection.officialPlugin == .compatible, !connectorProfiles.isEmpty {
            settingsMessage = .warning("Remove the connections using OpenAI Compatible before uninstalling it.")
            return
        }
        if (connection.kind == .plugin || connection.kind == .connector),
           busy || transcribingFile || updatingCatalogPlugin || changingModelStorage || (connection.officialPlugin?.isLocal == true && downloadingPluginModel) {
            settingsMessage = .warning("Wait for transcription, the plugin update or model work to finish before removing this plugin.")
            return
        }
        update { state in
            state.connections.removeAll { $0.id == connection.id }
            for i in state.shortcuts.indices {
                if state.shortcuts[i].primary.connectionID == connection.id { state.shortcuts[i].primaryPermission = nil }
                if state.shortcuts[i].backup?.connectionID == connection.id { state.shortcuts[i].backupPermission = nil }
            }
        }
        if !settings.connections.contains(where: { $0.id == connection.id }) {
            AppDiagnostics.log(.plugins, "connection.removed", ["kind": String(describing: connection.kind), "connection": connection.id.uuidString])
            tokens.remove(connection.tokenReference)
            if connection.catalogVersion != nil, let manifest = connection.manifest {
                do { try ManagedPluginFiles(root: files.root).remove(connectionID: connection.id, manifest: manifest, digest: connection.catalogSHA256) }
                catch { settingsMessage = .warning("Plugin removed from Settings, but its managed file could not be deleted. \(error.localizedDescription)") }
            }
        }
    }

    func choiceName(_ choice: ModelChoice) -> String { engine(for: choice)?.label(choice.model) ?? "Unavailable choice" }

    func engine(for choice: ModelChoice) -> EngineConnection? {
        engines.first { $0.id == choice.connectionID && $0.models.contains(choice.model) && ($0.kind != .connector || compatiblePlugin != nil) }
    }

    func remoteApproval(for choice: ModelChoice) -> RemotePermission? {
        engine(for: choice)?.destination.map { RemotePermission(route: choice, destination: $0) }
    }

    func needsUploadApproval(_ shortcut: DictationShortcut) -> Bool {
        !RemotePermission.permits(shortcut.primaryPermission, route: shortcut.primary, destination: engine(for: shortcut.primary)?.destination)
    }

    private func standingRecoveryPermission(for take: RecoveryTake, choice: ModelChoice,
                                            destination: String?) -> RemotePermission? {
        let current = settings.shortcuts.first { $0.id == take.shortcut.id }
        return RemotePermission.recoveryPermission(for: choice, destination: destination, original: take.shortcut, current: current)
    }

    func choices() -> [ModelChoice] {
        let hasConnector = compatiblePlugin != nil
        return engines.filter { ($0.kind != .connector || hasConnector) && !$0.needsDeepgramKey }
            .flatMap { engine in engine.models.map { ModelChoice(connectionID: engine.id, model: $0) } }
    }

    func prepare(_ choice: ModelChoice, language: String?, checksLanguage: Bool = true,
                 onStatus: ModelStatus.Update? = nil) async throws {
        let started = ContinuousClock.now
        let fields = ["model": choice.model, "language": language ?? "automatic"]
        AppDiagnostics.log(.models, "prepare.requested", fields)
        do {
            try await prepareModel(choice, language: language, checksLanguage: checksLanguage, onStatus: onStatus)
            AppDiagnostics.log(.models, "prepare.finished", fields.merging(["elapsedMs": String(milliseconds(since: started))]) { a, _ in a })
        } catch {
            AppDiagnostics.log(.models, "prepare.failed", fields.merging(AppDiagnostics.failure(error)) { a, _ in a })
            throw error
        }
    }

    private func prepareModel(_ choice: ModelChoice, language: String?, checksLanguage: Bool,
                              onStatus: ModelStatus.Update?) async throws {
        guard let connection = engine(for: choice) else { return }
        let request = EngineRequest(audioURL: files.newRecording(), model: choice.model, language: language)
        switch connection.kind {
        case .apple: try await LocalSpeech.prepare(request, onStatus: onStatus)
        case .plugin:
            guard let plugin = connection.officialPlugin, plugin.isLocal else { return }
            guard let model = plugin.localModel(choice.model) else { throw EngineError("This model is unavailable in this build.") }
            if checksLanguage, let problem = model.languageProblem(language) { throw EngineError(problem) }
            guard !changingModelStorage, !downloadingPluginModel else { throw EngineError("Wait for the current model operation to finish.") }
            // A download stages only its own model. Other ready models remain usable.
            downloadingPluginModel = true
            defer { downloadingPluginModel = false }
            try await officialModels.prepare(model, onStatus: onStatus)
        case .api, .connector: return
        }
    }

    func modelStatus(_ choice: ModelChoice, language: String?, checksLanguage: Bool = true) async -> ModelStatus {
        guard let connection = engine(for: choice) else {
            return .unavailable(language: language, reason: "This transcription choice is no longer available.")
        }
        let request = EngineRequest(audioURL: files.newRecording(), model: choice.model, language: language)
        return switch connection.kind {
        case .apple: checksLanguage ? await LocalSpeech.status(request) : await LocalSpeech.anyReadyLanguageStatus(model: choice.model)
        case .plugin: await pluginModelStatus(connection, modelID: choice.model, language: language, checksLanguage: checksLanguage)
        case .api, .connector: .configured
        }
    }

    /// Imports are independent of the microphone, hotkeys, Recovery and the last dictation.
    func transcribeFile(_ input: FileSpeechInput, using choice: ModelChoice, language: String?,
                        approval: RemotePermission?, onPrepared: () -> Void) async throws -> String {
        try Task.checkCancellation()
        guard !readOnly else { throw EngineError("Local storage couldn’t be opened. Reopen ExactWhisper and try again.") }
        guard !transcribingFile, !changingModelStorage, !updatingCatalogPlugin else {
            throw EngineError("Wait for the current file, plugin or model work to finish, then try again.")
        }
        guard let connection = engine(for: choice) else { throw EngineError("Choose another option under Transcribe with and try again.") }
        guard remoteApproval(for: choice) == approval else {
            throw EngineError("Review the audio upload destination and try again.")
        }
        let route = Route(choice: choice, connection: connection)
        let connector = connection.kind == .connector ? compatiblePlugin : nil
        let dictionary = settings.dictionary
        let wav = files.newRecording()
        transcribingFile = true
        defer {
            remove(wav)
            transcribingFile = false
        }
        let limit = connection.kind == .apple ? FileSpeechInput.appleLimit : FileSpeechInput.otherEngineLimit
        try await input.writeWAV(to: wav, limit: limit)
        let status = await modelStatus(choice, language: language)
        try Task.checkCancellation()
        guard engine(for: choice) == connection, connection.kind != .connector || connector == compatiblePlugin,
              remoteApproval(for: choice) == approval else {
            throw EngineError("Your transcription choice or upload destination changed. Review it and try again.")
        }
        if case let .unavailable(_, reason) = status { throw EngineError(reason) }
        guard status.isReadyOffline || status == .configured else {
            throw EngineError("Set up your transcription choice for this language, then try again.")
        }
        onPrepared()
        let raw = try await transcribe(route, audio: wav, language: language)
        return try await Self.formatFileTranscript(raw, language: language, dictionary: dictionary)
    }

    @concurrent private static func formatFileTranscript(_ text: String, language: String?,
                                                         dictionary: DictionaryLibrary) async throws -> String {
        try Task.checkCancellation()
        let formatted = dictionary.apply(to: text, language: language, format: .clean, useDictionary: true)
        try Task.checkCancellation()
        return formatted.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func dismissNotice() {
        AppDiagnostics.log(.indicator, "message.dismiss", ["blockedByBusy": String(busy)])
        if !busy { notice = nil }
    }

    func copyLast() {
        guard let lastResult else { settingsMessage = .info("Record a dictation first."); return }
        TextInsertion.explicitCopy(lastResult)
        AppDiagnostics.log(.paste, "copyLast.requested")
        settingsMessage = .success("Last dictation copied.")
    }

    private func recordResult(_ text: String, route: Route) {
        guard !text.isEmpty else { return }
        lastResult = text
        history.record(text, engine: route.label)
    }

    private func updateEscape() {
        let enabled = settings.escapeCancelsDictation != false && !editingKey && notice?.canCancel == true
        let heldKey = recording && session?.shortcut.mode == .holdToTalk ? session?.shortcut.key : nil
        escape.update(enabled: enabled, heldKey: heldKey) { [weak self] in self?.cancelDictation(source: "escape") }
    }

    func retrySlowDictation(_ id: UUID, click: InsertionTarget.Interaction?) {
        guard let attempt = primaryAttempt, attempt.id == id, !attempt.retryRequested,
              let notice, notice.retryID == id, task?.isCancelled == false else { return }
        AppDiagnostics.log(.dictation, "retry.requested", ["take": id.uuidString])
        if let click { attempt.target?.allowIndicatorClick(click) }
        primaryAttempt?.retryRequested = true
        attempt.work.cancel()
        show("Retrying…", notice.message, phase: .processing, engine: notice.engine)
    }

    func cancelDictation(source: String) {
        AppDiagnostics.log(.indicator, "cancel.requested", ["source": source, "available": String(notice?.canCancel == true)])
        guard notice?.canCancel == true else { return }
        stop()
    }

    func stop() {
        AppDiagnostics.log(.dictation, "stop.requested", ["recording": String(recording), "busy": String(busy),
            "take": session?.id.uuidString ?? retryingTakeID?.uuidString ?? "none"])
        preparation?.cancel()
        preparation = nil
        if recording {
            notice = nil
            mic.cancel()
            if let session {
                remove(session.recording)
            }
            session = nil
            recording = false
            if let take = localTake {
                localTake = nil
                take.cancel()
                // Stay busy until the worker is gone, including when quitting.
                task = Task {
                    await take.cancelAndWait()
                    busy = false
                    task = nil
                    refreshBindings()
                }
            } else {
                busy = false
                refreshBindings()
            }
            event("cancelled")
        } else if busy {
            if notice?.canCancel == true { notice = nil }
            task?.cancel()
        }
    }

    func updateRecovery(_ updatePreferences: (inout RecoveryPreferences) -> Void) {
        guard !busy else { return }
        var preferences = recoveryPreferences
        updatePreferences(&preferences)
        guard preferences != recoveryPreferences else { return }
        update { $0.recoveryPreferences = preferences }
        if recoveryPreferences == preferences { refreshRecovery() }
    }

    func refreshRecovery() {
        guard !readOnly else { return }
        expiry?.cancel()
        do {
            let retention = recoveryPreferences.retention
            let items = try recoveryStore.list(retention: retention, protecting: retryingTakeID)
            recovery = items.map(\.take)
            if !recoveryRetryOverrides.isEmpty {
                let retained = Set(recovery.map(\.id))
                recoveryRetryOverrides = recoveryRetryOverrides.filter { retained.contains($0.key) }
            }
            recoveryBytes = items.reduce(0) { $0 + $1.bytes }
            recoveryMessage = nil
            if let deadline = recovery.lazy.filter({ $0.id != self.retryingTakeID })
                .compactMap({ retention.expiration(of: $0.createdAt) }).min() {
                scheduleRecoveryRefresh(after: max(0, deadline.timeIntervalSinceNow) + 0.05)
            }
        } catch {
            AppDiagnostics.log(.recovery, "list.failed", AppDiagnostics.failure(error))
            recoveryMessage = "Recovery couldn’t be refreshed. Try again."
            scheduleRecoveryRefresh(after: 60)
        }
    }

    private func scheduleRecoveryRefresh(after seconds: TimeInterval) {
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.refreshRecovery()
        }
    }

    func discardRecovery(_ takes: [RecoveryTake]) {
        guard !busy else { return }
        let retained = takes.filter { take in recovery.contains(where: { $0.id == take.id }) }
        guard !retained.isEmpty else { return }
        var failed = false
        for take in retained {
            do { try recoveryStore.discard(take) }
            catch {
                AppDiagnostics.log(.recovery, "discard.failed", AppDiagnostics.failure(error))
                failed = true
            }
        }
        AppDiagnostics.log(.recovery, "discard.finished", ["count": String(retained.count), "failed": String(failed)])
        refreshRecovery()
        recoveryFeedback = failed ? .error("Some recordings couldn’t be discarded. Try again.")
            : .success(retained.count == 1 ? "Recording discarded." : "Recordings discarded.")
    }

    func preferredRetryChoice(for take: RecoveryTake) -> ModelChoice {
        recoveryRetryOverrides[take.id] ?? recoveryPreferences.preferredEngine(original: take.shortcut.primary)
    }

    func setRetryOverride(_ choice: ModelChoice?, for take: RecoveryTake) {
        guard recovery.contains(where: { $0.id == take.id }) else { return }
        recoveryRetryOverrides[take.id] = choice
    }

    func canRetryDirectly(_ take: RecoveryTake, using choice: ModelChoice) -> Bool {
        guard let connection = engine(for: choice) else { return false }
        return RemotePermission.permits(standingRecoveryPermission(for: take, choice: choice, destination: connection.destination),
                                        route: choice, destination: connection.destination)
    }

    func retry(_ take: RecoveryTake, using choice: ModelChoice, permission: RemotePermission? = nil, language: String?) {
        guard !busy, !changingModelStorage else { return }
        recoveryFeedback = nil
        refreshRecovery()
        guard recoveryMessage == nil, recovery.contains(where: { $0.id == take.id }) else {
            recoveryFeedback = .warning("This recording has expired or was removed."); return
        }
        let standing = standingRecoveryPermission(for: take, choice: choice, destination: engine(for: choice)?.destination)
        guard let route = approvedRoute(choice, permission: permission ?? standing) else {
            recoveryFeedback = .warning("Choose an available option to retry this recording."); return
        }
        if route.connection.needsDeepgramKey { recoveryFeedback = .warning(DeepgramSpeech.keySetup); return }
        if let problem = route.connection.languageProblem(for: choice.model, language: language) {
            recoveryFeedback = .warning(problem); return
        }
        let audio = recoveryStore.audio(for: take)
        let dictionary = settings.dictionary
        AppDiagnostics.log(.recovery, "retry.started", ["take": take.id.uuidString, "model": route.choice.model])
        retryingTakeID = take.id
        busy = true
        show("Retrying saved recording…", route.label, phase: .processing, engine: route.display(for: language))
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.retryingTakeID = nil
                self.busy = false
                self.task = nil
                self.notice = nil
                self.refreshRecovery()
            }
            do {
                try Task.checkCancellation()
                let raw = try await self.transcribe(route, audio: audio, language: language)
                try Task.checkCancellation()
                var shortcut = take.shortcut
                shortcut.language = language
                let corrected = self.format(raw, with: shortcut, library: dictionary)
                guard !corrected.isEmpty else {
                    AppDiagnostics.log(.recovery, "retry.empty", ["take": take.id.uuidString])
                    self.recoveryFeedback = .info("No speech found. Try another transcription option or language.")
                    return
                }
                AppDiagnostics.log(.recovery, "retry.result", ["take": take.id.uuidString, "characters": String(corrected.count)], transcript: corrected)
                self.recordResult(corrected, route: route)
                do {
                    try self.recoveryStore.discard(take)
                    let inHistory = self.history.entries.first?.text == corrected && self.history.message == nil
                    let feedback = inHistory ? "Recording recovered. Find the transcript in History."
                        : "Recording recovered. Copy it in General."
                    self.recoveryFeedback = .success(feedback)
                    self.event("notice", ["title": "Recovered", "message": feedback])
                } catch {
                    self.recoveryFeedback = .warning("Transcript recovered. Use Discard to remove the saved audio.")
                }
            } catch {
                AppDiagnostics.log(.recovery, "retry.failed", AppDiagnostics.failure(error).merging(["take": take.id.uuidString]) { a, _ in a })
                if Task.isCancelled || error is CancellationError {
                    self.notice = nil
                    self.event("cancelled")
                } else {
                    self.recoveryFeedback = .error("\(error.localizedDescription) The recording remains in Recovery.")
                }
            }
        }
    }

    private func refreshBindings() {
        if recording { return }
        if editingKey {
            _ = hotkeys.replace([]) { _, _ in }; return
        }
        let enabled = settings.shortcuts.filter(\.enabled)
        var bindings = enabled.compactMap { $0.key?.binding(for: $0.id) }
        if let key = settings.pasteLastKey { bindings.append(key.binding(for: Self.pasteKeyID)) }
        if let key = settings.quickAddDictionaryKey { bindings.append(key.binding(for: Self.quickAddDictionaryKeyID)) }
        let holdIDs = Set(enabled.filter { $0.mode == .holdToTalk }.map(\.id))
        lastKeyboardPermission = usesKeyboardMonitoring ? HotkeyRegistry.hasStandaloneMonitoringPermission : nil
        problems = hotkeys.replace(bindings, holdIDs: holdIDs, onInterruptedHold: { [weak self] id in
            guard let self, self.recording, self.session?.shortcut.id == id else { return }
            self.stop()
        }) { [weak self] id, down in self?.keyEvent(id, down: down) }
    }

    private func keyEvent(_ id: UUID, down: Bool) {
        if down {
            let action = id == Self.pasteKeyID ? "pasteLast" : id == Self.quickAddDictionaryKeyID ? "quickAddDictionary" : id.uuidString
            AppDiagnostics.log(.shortcut, "action.received", ["action": action,
                "recording": String(recording), "busy": String(busy), "editing": String(editingKey)])
        }
        if recording, let current = session {
            let active = current.shortcut
            // Only the shortcut that started this recording can finish it. Its mode
            // is frozen, even if Settings changes while the mic is open.
            guard id == active.id, down == (active.mode == .pressStartStop) else {
                if down, id != active.id { AppDiagnostics.log(.shortcut, "action.ignoredOtherRecording") }
                return
            }
            if active.mode == .pressStartStop, current.started.duration(to: .now) < .milliseconds(300) {
                stop()
            } else {
                finish()
            }
            return
        }
        guard down else { return }
        guard !busy else { AppDiagnostics.log(.shortcut, "action.ignoredBusy"); return }
        if id == Self.quickAddDictionaryKeyID { onQuickAddDictionary?(); return }
        if id == Self.pasteKeyID { onDismissQuickAddDictionary?(); pasteLast(); return }
        guard !changingModelStorage else { AppDiagnostics.log(.shortcut, "action.ignoredModelChange"); return }
        guard let shortcut = settings.shortcuts.first(where: { $0.id == id && $0.enabled }) else { return }
        start(shortcut)
    }

    private func start(_ shortcut: DictationShortcut) {
        guard !readOnly else {
            AppDiagnostics.log(.dictation, "start.blocked", ["reason": "profileReadOnly"])
            show("Can’t save audio", "Local storage could not be opened.")
            return
        }
        if engine(for: shortcut.primary)?.needsDeepgramKey == true {
            AppDiagnostics.log(.dictation, "start.blocked", ["reason": "missingProviderKey"])
            show("Finish shortcut setup", DeepgramSpeech.keySetup + " Nothing was recorded.")
            event("setupRequired")
            return
        }
        if needsUploadApproval(shortcut) {
            AppDiagnostics.log(.dictation, "start.blocked", ["reason": "uploadApprovalRequired"])
            show("Finish shortcut setup", "Open Workflows and finish setup for “\(shortcut.name)”. Nothing was recorded.")
            event("setupRequired")
            return
        }
        guard let primary = approvedRoute(shortcut.primary, permission: shortcut.primaryPermission) else {
            // Preserve the take and offer the pre-approved fallback when the primary is missing.
            startUnavailable(shortcut)
            return
        }
        if let problem = primary.connection.languageProblem(for: shortcut.primary.model, language: shortcut.language) {
            AppDiagnostics.log(.dictation, "start.blocked", ["reason": "languageUnsupported", "model": shortcut.primary.model])
            show("Finish shortcut setup", "\(problem) Open Workflows to update “\(shortcut.name)”. Nothing was recorded.")
            event("setupRequired")
            return
        }
        begin(shortcut, primary: primary)
    }

    private func startUnavailable(_ shortcut: DictationShortcut) {
        let connection = engine(for: shortcut.primary) ?? EngineConnection(id: shortcut.primary.connectionID,
            name: "Unavailable choice", kind: .plugin)
        begin(shortcut, primary: Route(choice: shortcut.primary, connection: connection))
    }

    private func begin(_ shortcut: DictationShortcut, primary: Route) {
        guard microphoneAuthorized else {
            AppDiagnostics.log(.microphone, "capture.permissionMissing")
            show("Microphone access needed", "Open Settings to allow microphone access, then try again.")
            return
        }
        let backup = shortcut.backup.flatMap { choice -> Route? in
            guard choice != shortcut.primary, let route = approvedRoute(choice, permission: shortcut.backupPermission),
                  !route.connection.needsDeepgramKey else { return nil }
            return route
        }
        let dictionary = settings.dictionary
        let next = Session(shortcut: shortcut, primary: primary, backup: backup,
            dictionary: dictionary, recording: files.newRecording())
        AppDiagnostics.$operation.withValue(next.id) {
            AppDiagnostics.log(.dictation, "recording.startRequested", ["workflow": shortcut.id.uuidString,
                "mode": String(describing: shortcut.mode), "model": primary.choice.model, "autoPaste": String(shortcut.autoPaste)])
        }
        do {
            if fixture == nil { try mic.start(to: next.recording) }
            AppDiagnostics.$operation.withValue(next.id) { AppDiagnostics.log(.microphone, "capture.started", ["fixture": String(fixture != nil)]) }
            session = next
            busy = true
            recording = true
            if primary.connection.destination == nil, let plugin = primary.connection.officialPlugin,
               plugin.preparesLiveTake(version: primary.connection.catalogVersion) {
                let storage = officialModels
                let managed = ManagedPluginFiles(root: files.root)
                localTake = PluginSpeech.LocalTake {
                    try await Self.verifiedLocalModel(primary, language: shortcut.language, storage: storage, managed: managed)
                }
            } else if primary.connection.kind == .apple {
                let request = EngineRequest(audioURL: next.recording, model: primary.choice.model, language: shortcut.language)
                preparation = Task {
                    // Resolve assets off the hotkey path, without downloading anything.
                    _ = await LocalSpeech.status(request)
                }
            }
            event("recording", ["route": primary.label, "ms": milliseconds(since: next.started)])
            let instruction = shortcut.mode == .holdToTalk ? "Release to finish" : "Press \(shortcut.key?.label ?? "again") to finish"
            show("Recording", instruction,
                 phase: .recording, engine: primary.display(for: shortcut.language))
        } catch {
            AppDiagnostics.$operation.withValue(next.id) { AppDiagnostics.log(.microphone, "capture.startFailed", AppDiagnostics.failure(error)) }
            remove(next.recording)
            show("Couldn’t start recording", error.localizedDescription)
        }
    }

    private func finish() {
        guard let current = session else { return }
        AppDiagnostics.$operation.withValue(current.id) { finish(current) }
    }

    private func finish(_ current: Session) {
        let take = localTake
        localTake = nil
        let released = ContinuousClock.now
        AppDiagnostics.log(.dictation, "recording.finishRequested", ["elapsedMs": String(milliseconds(since: current.started))])
        let target = current.shortcut.autoPaste ? InsertionTarget.capture(purpose: .automatic) : nil
        AppDiagnostics.log(.dictation, "paste.decision", ["autoPaste": String(current.shortcut.autoPaste), "targetCaptured": String(target != nil)])
        recording = false
        show("Transcribing…", current.primary.label, phase: .processing,
             engine: current.primary.display(for: current.shortcut.language))
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.preparation?.cancel()
                self.preparation = nil
                self.mic.cancel()
                self.remove(current.recording)
                self.session = nil
                self.task = nil
                self.busy = false
                AppDiagnostics.log(.dictation, "operation.cleanedUp", ["cancelled": String(Task.isCancelled)])
                self.refreshBindings()
            }
            do {
                try Task.checkCancellation()
                if let fixture = self.fixture {
                    try FileManager.default.copyItem(at: fixture, to: current.recording)
                } else {
                    try await self.mic.captureReleaseTail()
                    try Task.checkCancellation()
                    try self.mic.stop()
                }
                AppDiagnostics.log(.microphone, "capture.finished")
            } catch {
                AppDiagnostics.log(.microphone, "capture.finishFailed", AppDiagnostics.failure(error))
                await take?.cancelAndWait()
                if Task.isCancelled || error is CancellationError {
                    self.notice = nil
                    self.event("cancelled")
                } else { self.show("Couldn’t finish recording", error.localizedDescription) }
                return
            }
            do {
                let result = try await self.transcribeSession(current, localTake: take, released: released, target: target)
                try Task.checkCancellation()
                let text = self.format(result.raw, with: current.shortcut, library: current.dictionary)
                guard !text.isEmpty else {
                    AppDiagnostics.log(.dictation, "result.empty")
                    self.notice = nil
                    self.event("emptyResult")
                    return
                }
                AppDiagnostics.log(.dictation, "result.ready", ["model": result.route.choice.model,
                    "backup": String(result.usedBackup), "characters": String(text.count)], transcript: text)
                self.recordResult(text, route: result.route)
                var inserted = false
                if let target {
                    inserted = await TextInsertion.insert(text, target: target, canPostPaste: self.hotkeys.canPostPaste).posted
                }
                // A result without a safe destination stays in memory without a notice.
                self.notice = nil
                AppDiagnostics.log(.dictation, "result.finished", ["inserted": String(inserted), "elapsedMs": String(self.milliseconds(since: released))])
                let routeLabel = result.route.label + (result.usedBackup ? " (backup)" : "")
                self.event("result", ["route": routeLabel, "text": text, "inserted": inserted, "ms": self.milliseconds(since: released)])
            } catch {
                if Task.isCancelled || error is CancellationError {
                    AppDiagnostics.log(.dictation, "result.cancelled")
                    self.notice = nil
                    self.event("cancelled")
                    return
                }
                AppDiagnostics.log(.dictation, "result.failed", AppDiagnostics.failure(error))
                do {
                    _ = try self.recoveryStore.save(current.recording, shortcut: current.shortcut, routeName: current.primary.label,
                                                    preferences: self.recoveryPreferences)
                    self.refreshRecovery()
                    self.show("Recording saved in Recovery", "\(self.notice?.engine ?? current.primary.label): \(error.localizedDescription)")
                    AppDiagnostics.log(.recovery, "recording.saved", ["count": String(self.recovery.count)])
                    self.event("saved", ["count": self.recovery.count])
                } catch let saveError {
                    AppDiagnostics.log(.recovery, "recording.saveFailed", AppDiagnostics.failure(saveError))
                    self.refreshRecovery()
                    self.show("Recording wasn’t saved", "\(error.localizedDescription) \(saveError.localizedDescription)")
                    self.event("notSaved")
                }
            }
        }
    }

    private func requirePrimaryUploadApproval(_ session: Session) throws {
        // Never resend to a destination that changed or lost approval after recording began.
        guard session.primary.connection.destination != nil else { return }
        let active = settings.shortcuts.first { $0.id == session.shortcut.id }
        guard active?.primaryPermission == session.shortcut.primaryPermission,
              stillApproved(session.primary, permission: session.shortcut.primaryPermission) else {
            throw EngineError("This workflow isn’t approved to send audio to the selected destination.")
        }
    }

    private func runPrimary(_ session: Session, localTake: PluginSpeech.LocalTake?) async throws -> String {
        try Task.checkCancellation()
        guard stillApproved(session.primary, permission: session.shortcut.primaryPermission) else {
            throw EngineError("This workflow’s first transcription choice isn’t available.")
        }
        if let localTake {
            // A speculative load failure must not trigger a backup for valid silence.
            if try await Self.isSilentLocalTake(session.recording) {
                AppDiagnostics.log(.speech, "preloaded.silent")
                return ""
            }
            let started = ContinuousClock.now
            AppDiagnostics.log(.speech, "preloaded.started", ["model": session.primary.choice.model])
            do {
                let text = try await localTake.transcribe(session.recording)
                AppDiagnostics.log(.speech, "preloaded.finished", ["elapsedMs": String(milliseconds(since: started)), "empty": String(text.isEmpty)])
                return text
            } catch {
                AppDiagnostics.log(.speech, "preloaded.failed", AppDiagnostics.failure(error))
                throw error
            }
        }
        return try await transcribe(session.primary, audio: session.recording, language: session.shortcut.language)
    }

    private func primaryResult(_ session: Session, localTake: PluginSpeech.LocalTake?,
                               released: ContinuousClock.Instant, target: InsertionTarget?) async throws -> String {
        let work = Task {
            try requirePrimaryUploadApproval(session)
            return try await runPrimary(session, localTake: localTake)
        }
        primaryAttempt = .init(id: session.id, work: work, target: target)
        let offerAt = released + .seconds(5)
        let offer = Task { [weak self] in
            do { try await Task.sleep(until: offerAt, clock: .continuous) } catch { return }
            guard let self, self.primaryAttempt?.id == session.id, self.task?.isCancelled == false else { return }
            self.show("Still transcribing…", session.primary.label, phase: .slow,
                      engine: session.primary.display(for: session.shortcut.language), retryID: session.id)
        }
        let result = await withTaskCancellationHandler {
            await work.result
        } onCancel: {
            work.cancel()
        }
        offer.cancel()
        let retryRequested = primaryAttempt?.retryRequested == true
        primaryAttempt = nil
        if notice?.retryID == session.id {
            show("Transcribing…", session.primary.label, phase: .processing,
                 engine: session.primary.display(for: session.shortcut.language))
        }
        // Stop a preloaded worker even if it never got the WAV.
        await localTake?.cancelAndWait()
        try Task.checkCancellation()
        guard retryRequested else { return try result.get() }
        try requirePrimaryUploadApproval(session)
        AppDiagnostics.log(.dictation, "retry.started")
        event("retry", ["route": session.primary.label])
        return try await runPrimary(session, localTake: nil)
    }

    private func transcribeSession(_ session: Session, localTake: PluginSpeech.LocalTake?, released: ContinuousClock.Instant,
                                   target: InsertionTarget?) async throws -> (raw: String, route: Route, usedBackup: Bool) {
        do {
            let result = try await primaryResult(session, localTake: localTake, released: released, target: target)
            return (result, session.primary, false)
        } catch {
            if error is CancellationError { throw CancellationError() }
            try Task.checkCancellation()
            try requirePrimaryUploadApproval(session)
            guard let backup = session.backup, stillApproved(backup, permission: session.shortcut.backupPermission) else { throw error }
            if let destination = backup.connection.destination {
                guard settings.shortcuts.first(where: { $0.id == session.shortcut.id })?.backupPermission == session.shortcut.backupPermission else {
                    AppDiagnostics.log(.dictation, "backup.blocked", ["reason": "approvalChanged"])
                    throw error
                }
                if internetUnavailable && !isLoopbackDestination(destination) {
                    AppDiagnostics.log(.dictation, "backup.blocked", ["reason": "networkUnavailable"])
                    throw error
                }
            }
            let primaryFailure = "\(session.primary.label): \(error.localizedDescription)"
            show("Trying \(backup.label)", primaryFailure, phase: .fallback, engine: backup.display(for: session.shortcut.language))
            AppDiagnostics.log(.dictation, "backup.started", AppDiagnostics.failure(error).merging(["model": backup.choice.model]) { a, _ in a })
            event("fallback", ["route": backup.label])
            let result = try await transcribe(backup, audio: session.recording, language: session.shortcut.language)
            return (result, backup, true)
        }
    }

    private func pasteLast() {
        guard !busy else { return }
        AppDiagnostics.$operation.withValue(UUID()) { pasteLastAtCursor() }
    }

    private func pasteLastAtCursor() {
        AppDiagnostics.log(.paste, "repeat.requested", ["hasResult": String(lastResult != nil)])
        guard let lastResult else { show("No dictation yet", "Record something first."); return }
        guard let target = InsertionTarget.capture(purpose: .explicit) else {
            if !accessibilityAuthorized {
                show("Allow pasting", "Open ExactWhisper → General → Permissions to enable Accessibility.")
            } else {
                show("Couldn’t paste dictation", "Click where you want the text and try again, or use Copy Last Dictation in General.")
            }
            event("repeat", ["inserted": false])
            return
        }
        guard TextInsertion.allows(lastResult, in: target) else {
            AppDiagnostics.log(.paste, "repeat.multilineRejected")
            show("Use Copy Last Dictation", "This field might run text with line breaks. Copy Last Dictation is in General.")
            event("repeat", ["inserted": false])
            return
        }
        busy = true
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.busy = false; self.task = nil }
            let result = await TextInsertion.insert(lastResult, target: target, waitForShortcutRelease: false,
                                                    canPostPaste: self.hotkeys.canPostPaste)
            switch result {
            case .posted:
                self.notice = nil
            case .clipboardCannotBePreserved:
                self.show("Clipboard left unchanged", "Copy something you no longer need to keep on the clipboard, then try Paste Last Dictation again.")
            case .notPosted:
                if !Task.isCancelled {
                    self.show("Couldn’t paste dictation", "Click where you want the text and try again, or use Copy Last Dictation in General.")
                }
            }
            AppDiagnostics.log(.paste, "repeat.finished", ["result": result.rawValue])
            self.event("repeat", ["inserted": result.posted])
        }
    }

    private func approvedRoute(_ choice: ModelChoice, permission: RemotePermission?) -> Route? {
        guard let connection = engine(for: choice) else { return nil }
        guard RemotePermission.permits(permission, route: choice, destination: connection.destination) else { return nil }
        return Route(choice: choice, connection: connection)
    }

    private func stillApproved(_ route: Route, permission: RemotePermission?) -> Bool {
        approvedRoute(route.choice, permission: permission)?.connection == route.connection
    }

    private func isLoopbackDestination(_ destination: String) -> Bool {
        let host = URL(string: destination)?.host?.lowercased()
        return host == "localhost" || host == "127.0.0.1" || host == "[::1]" || host == "::1"
    }

    @concurrent private static func isSilentLocalTake(_ url: URL) async throws -> Bool {
        try SpeechRouteSupport.withWAV(at: url) { _, _, _ in }
        return try !SpeechInput.hasNonzeroAudio(SpeechInput.openWAV(url))
    }

    @concurrent private static func verifiedLocalModel(_ route: Route, language: String?, storage: OfficialModelStorage,
                                                       managed: ManagedPluginFiles) async throws -> PluginSpeech.LocalModel {
        guard let plugin = route.connection.officialPlugin, plugin.isLocal,
              let model = plugin.localModel(route.choice.model),
              route.connection.manifest?.models.contains(route.choice.model) == true else {
            throw EngineError("This model is unavailable in this build.")
        }
        if let problem = model.languageProblem(language) { throw EngineError(problem) }
        let modelPath = try await storage.pathForTake(model)
        try Task.checkCancellation()
        let executable = try managed.verifiedOfficialExecutable(plugin, installed: route.connection)
        return .init(executable: executable, model: route.choice.model, language: language, modelPath: modelPath)
    }

    private func transcribe(_ route: Route, audio: URL, language: String?) async throws -> String {
        let started = ContinuousClock.now
        AppDiagnostics.log(.speech, "route.started", ["kind": String(describing: route.connection.kind), "model": route.choice.model,
            "language": language ?? "automatic", "remote": String(route.connection.destination != nil)])
        do {
            let text = try await dispatchTranscription(route, audio: audio, language: language)
            AppDiagnostics.log(.speech, "route.finished", ["elapsedMs": String(milliseconds(since: started)), "empty": String(text.isEmpty)])
            return text
        } catch {
            var detail = AppDiagnostics.failure(error)
            if let routeError = error as? SpeechRouteError {
                detail["reason"] = String(describing: routeError)
                if case let .httpStatus(status) = routeError { detail["httpStatus"] = String(status) }
            }
            detail["elapsedMs"] = String(milliseconds(since: started))
            AppDiagnostics.log(.speech, "route.failed", detail)
            throw error
        }
    }

    private func dispatchTranscription(_ route: Route, audio: URL, language: String?) async throws -> String {
        let request = EngineRequest(audioURL: audio, model: route.choice.model, language: language)
        switch route.connection.kind {
        case .apple: return try await LocalSpeech.transcribe(request)
        case .plugin:
            guard let manifest = route.connection.manifest else { throw EngineError("The plugin is unavailable.") }
            if let plugin = route.connection.officialPlugin, plugin.isLocal {
                let model = try await Self.verifiedLocalModel(route, language: language, storage: officialModels, managed: .init(root: files.root))
                return try await PluginSpeech.transcribe(request, manifest: manifest, settings: ["modelPath": model.modelPath.path])
            }
            if route.connection.officialPlugin == .deepgram {
                let executable = try ManagedPluginFiles(root: files.root).verifiedOfficialExecutable(.deepgram, installed: route.connection)
                guard let key = try? tokens.load(route.connection.tokenReference), DeepgramSpeech.validKey(key) else {
                    throw EngineError(DeepgramSpeech.keySetup)
                }
                if let problem = route.connection.languageProblem(for: request.model, language: language) { throw EngineError(problem) }
                return try await PluginSpeech.transcribeDeepgram(request, executable: executable, apiKey: key)
            }
            return try await PluginSpeech.transcribe(request, manifest: manifest, settings: route.connection.pluginSettings ?? [:])
        case .connector:
            guard let installed = compatiblePlugin, route.connection.models.contains(request.model),
                  let endpoint = route.connection.endpoint, try CompatibleAPI.validate(endpoint: endpoint).absoluteString == endpoint else {
                throw EngineError("Install OpenAI Compatible and choose a valid connection and model.")
            }
            // Only a catalog-installed, unchanged executable for the reserved official ID can receive a key.
            let executable = try ManagedPluginFiles(root: files.root).verifiedOfficialExecutable(.compatible, installed: installed)
            let token = try tokens.load(route.connection.tokenReference)
            return try await PluginSpeech.transcribeCompatible(request, executable: executable, endpoint: endpoint, apiKey: token)
        case .api:
            guard let endpoint = route.connection.endpoint else { throw EngineError("No API endpoint is configured.") }
            let token = try tokens.load(route.connection.tokenReference)
            return try await CompatibleAPI.transcribe(request, endpoint: endpoint, apiKey: token)
        }
    }

    private func format(_ text: String, with shortcut: DictationShortcut, library: DictionaryLibrary) -> String {
        let result = library.apply(to: text, language: shortcut.language, format: shortcut.format,
                      useDictionary: shortcut.useDictionary)
        return result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : result
    }

    private func show(_ label: String, _ message: String, phase: Notice.Phase = .message, engine: String? = nil,
                      retryID: UUID? = nil) {
        notice = .init(label: label, message: message, phase: phase, engine: engine, retryID: retryID)
        AppDiagnostics.log(.indicator, "shown", ["phase": String(describing: phase), "canCancel": String(phase != .message),
            "kind": phase == .message ? label : String(describing: phase)])
        event("notice", ["title": label, "message": message])
    }

    private func remove(_ url: URL) { try? FileManager.default.removeItem(at: url) }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let time = start.duration(to: .now).components
        return Double(time.seconds) * 1000 + Double(time.attoseconds) / 1e15
    }

    func event(_ kind: String, _ fields: [String: Any] = [:]) {
        #if DEBUG
        guard let qaDirectory else { return }
        let payload = fields.merging(["event": kind, "at": Date().timeIntervalSince1970]) { current, _ in current }
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: qaDirectory.appendingPathComponent(UUID().uuidString + ".json"), options: .atomic)
        }
        #endif
    }
}

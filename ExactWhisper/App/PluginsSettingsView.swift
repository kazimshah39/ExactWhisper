import SwiftUI
import UniformTypeIdentifiers

/// Retain navigation and in-flight package feedback when leaving the Plugins section.
@MainActor @Observable
final class PluginStoreState {
    var tab: StoreTab = .discover
    var query = ""
    var location: ProcessingFilter = .all
    var detail: Detail?
    var installation: Installation?
    var feedback: [UUID: PageFeedback] = [:]
    var lastPackageID: UUID?

    struct Installation {
        let id: UUID
        let isUpdate: Bool
        var status: PluginInstallStatus
    }

    enum Detail {
        case listing(PluginCatalogEntry)
        case installed(UUID)
        case appleSpeech
    }

    enum StoreTab: String, CaseIterable {
        case discover = "Discover", installed = "Installed"
    }

    enum ProcessingFilter: String, CaseIterable {
        case all = "All", onDevice = "On-device", network = "Network"

        func includes(_ entry: PluginCatalogEntry) -> Bool {
            let usesServer = entry.isConfigurable || entry.destination != nil
            return switch self {
            case .all: true
            case .onDevice: !usesServer
            case .network: usesServer
            }
        }
    }

}

struct PluginsSettingsView: View {
    let controller: DictationController
    let readiness: ModelReadiness
    @Bindable var store: PluginStoreState
    @State private var importing = false
    private let catalog = PluginCatalog.configured
    @State private var discover: DiscoverState = .loading
    @State private var refresh = 0
    @FocusState private var focus: FocusTarget?

    private enum FocusTarget: Hashable { case back, row(UUID) }

    private enum DiscoverState {
        case loading, unavailable, notConfigured
        case ready([PluginCatalogEntry])
    }
    @State private var sheet: Sheet?

    private enum Sheet: Identifiable {
        case review(PluginManifest)
        case settings(EngineConnection)
        case removal(EngineConnection)
        case api(EngineConnection)
        case developerHelp

        var id: String {
            switch self {
            case .review: "review"
            case .settings: "settings"
            case .removal: "removal"
            case .api(let connection): "api-\(connection.id.uuidString)"
            case .developerHelp: "developerHelp"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let detail = store.detail {
                detailPage(detail)
            } else {
                HStack(spacing: 14) {
                    SettingsHeading(title: "Plugins", titleFont: .title.weight(.semibold), notice: packageNotice(store.lastPackageID))
                    Picker("Plugins view", selection: $store.tab) {
                        ForEach(PluginStoreState.StoreTab.allCases, id: \.self) { page in
                            Text(page.rawValue).tag(page)
                                .accessibilityIdentifier("plugins.tab.\(page.rawValue.lowercased())")
                        }
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }.padding(20)
                Divider()
                switch store.tab {
                case .discover: discoverPage
                case .installed: installedPage
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: refresh) { await loadCatalog() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                sheet = .review(try PluginManifest.load(from: url))
            } catch { controller.settingsMessage = .error(error.localizedDescription) }
        }
        .sheet(item: $sheet) { presented in
            switch presented {
            case .review(let manifest): pluginReview(manifest)
            case .settings(let connection): PluginSettingsEditor(controller: controller, connection: connection)
            case .removal(let connection): removalReview(connection)
            case .api(let connection): APIEditor(controller: controller, connection: connection)
            case .developerHelp: developerHelp
            }
        }
    }

    private func loadCatalog() async {
        guard let catalog else { discover = .notConfigured; return }
        AppDiagnostics.log(.plugins, "catalog.requested")
        discover = .loading
        do {
            let entries = try await catalog.entries()
            guard !Task.isCancelled else { return }
            discover = .ready(entries)
            AppDiagnostics.log(.plugins, "catalog.finished", ["entries": String(entries.count)])
        } catch {
            AppDiagnostics.log(.plugins, "catalog.failed", AppDiagnostics.failure(error))
            if !Task.isCancelled { discover = .unavailable }
        }
    }

    private var discoverPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search plugins", text: $store.query, prompt: Text("Search by name, author, or model"))
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search plugins by name, author, or model")
                        .accessibilityIdentifier("catalog.search")
                    if !store.query.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") { store.query = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .background(.background, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.separator) }
                Picker("Processing location", selection: $store.location) {
                    ForEach(PluginStoreState.ProcessingFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                            .accessibilityIdentifier("catalog.location.\(filter.rawValue.lowercased())")
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier("catalog.location")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    catalogResults
                }
                .frame(maxWidth: 780)
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private var catalogResults: some View {
        switch discover {
        case .loading:
            ProgressView("Loading plugin catalog…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 180)
        case .notConfigured:
            ContentUnavailableView {
                Label("Catalog Not Configured", systemImage: "puzzlepiece.extension")
            } description: {
                Text("No public catalog is configured for this build. You can still install a trusted manifest from a file.")
            } actions: {
                Button("Open Installed") { store.tab = .installed }
                    .accessibilityIdentifier("catalog.openInstalled")
            }
        case .unavailable:
            ContentUnavailableView {
                Label("The plugin catalog is unavailable.", systemImage: "network.slash")
            } description: {
                Text("Check your connection and try again. Installed plugins are still listed under Installed.")
            } actions: {
                Button("Try Again") { refresh += 1 }
                    .accessibilityIdentifier("catalog.retry")
            }
        case .ready(let entries):
            let installedIDs = Set(controller.settings.connections.compactMap { $0.manifest?.id })
            let available = entries.filter { !installedIDs.contains($0.id.uuidString.lowercased()) }
            let matching = matchingEntries(available)
            if entries.isEmpty {
                ContentUnavailableView("No Compatible Releases", systemImage: "puzzlepiece.extension",
                    description: Text("The catalog has no releases for this Mac."))
            } else if available.isEmpty {
                ContentUnavailableView {
                    Label("All Available Plugins Installed", systemImage: "checkmark.circle")
                } description: {
                    Text("Manage your plugins and check for updates in Installed.")
                } actions: {
                    Button("Open Installed") { store.tab = .installed }
                        .accessibilityIdentifier("catalog.openInstalled")
                }
            } else if matching.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Plugins", systemImage: "magnifyingglass")
                } description: {
                    Text("Try a different name, author, model, or processing filter.")
                } actions: {
                    Button("Clear Search and Filters") { store.query = ""; store.location = .all }
                }
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(matching) { entry in catalogRow(entry) }
                }
                Text("Catalog releases are reviewed and built by ExactWhisper maintainers. Installation neither assigns a workflow nor approves sending audio.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
        }
    }

    private func matchingEntries(_ entries: [PluginCatalogEntry]) -> [PluginCatalogEntry] {
        let search = store.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            let modelNames = entry.models.compactMap { entry.officialPlugin?.modelName($0) }
            return store.location.includes(entry) && (search.isEmpty || ([entry.displayName, entry.author] + entry.models + modelNames)
                .contains { $0.localizedStandardContains(search) })
        }
    }

    private func installedPlugin(for entry: PluginCatalogEntry) -> EngineConnection? {
        controller.settings.connections.first { $0.kind == .plugin && $0.manifest?.id == entry.id.uuidString.lowercased() }
    }

    private func listing(for connection: EngineConnection) -> PluginCatalogEntry? {
        guard case .ready(let entries) = discover else { return nil }
        return entries.first {
            $0.id.uuidString.lowercased() == connection.manifest?.id && ($0.version == connection.catalogVersion || $0.canUpdate(connection))
        }
    }

    private func openDetail(_ detail: PluginStoreState.Detail) {
        store.detail = detail
        moveFocus(to: .back)
    }

    private func goBack(_ detail: PluginStoreState.Detail) {
        store.detail = nil
        switch detail {
        case .listing(let entry): moveFocus(to: .row(entry.id))
        case .installed(let id): moveFocus(to: .row(id))
        case .appleSpeech: moveFocus(to: .row(EngineConnection.apple.id))
        }
    }

    private func moveFocus(to target: FocusTarget) {
        // Wait for the destination's new controls to enter the view tree.
        DispatchQueue.main.async { focus = target }
    }

    private func catalogRow(_ entry: PluginCatalogEntry) -> some View {
        PluginStoreRow(
            name: entry.displayName, artwork: artwork(for: entry),
            metadata: (badges(for: entry) + [entry.author]).joined(separator: " · "), summary: entry.summary,
            activity: store.installation?.id == entry.id ? "Installing plugin…" : nil
        ) { openDetail(.listing(entry)) }
            .focused($focus, equals: .row(entry.id))
            .accessibilityIdentifier("catalog.detail.\(entry.id.uuidString)")
    }

    private var installedPage: some View {
        let plugins = controller.settings.connections.filter { $0.kind == .plugin }
        let existingAPIs = controller.settings.connections.filter { $0.kind == .api }
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Installed Plugins").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Install from File…", systemImage: "plus") { importing = true }
                        .accessibilityIdentifier("plugins.installFromFile")
                        .help("Review a trusted speech plugin manifest from this Mac.")
                }
                LazyVStack(spacing: 6) {
                    PluginStoreRow(name: "Apple Speech", artwork: AppleSpeechSetup.artwork,
                                   metadata: "On-device · Manage languages") { openDetail(.appleSpeech) }
                        .focused($focus, equals: .row(EngineConnection.apple.id))
                        .accessibilityIdentifier("plugins.detail.appleSpeech")
                    ForEach(plugins) { connection in installedRow(connection) }
                }
                if !existingAPIs.isEmpty {
                    Text("Existing API Connections").font(.headline).accessibilityAddTraits(.isHeader).padding(.top, 10)
                    Text("These connections still work without a plugin. To move one, open OpenAI Compatible.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(existingAPIs) { connection in legacyAPICard(connection) }
                }
                Button("Developer Plugin Help…") { sheet = .developerHelp }
                    .buttonStyle(.link).padding(.top, 8)
                    .accessibilityIdentifier("plugins.developerOptions")
            }
            .frame(maxWidth: 780)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private func installedRow(_ connection: EngineConnection) -> some View {
        let selections = localSelections(connection)
        let entry = listing(for: connection)
        let updating = store.installation?.isUpdate == true && entry?.id == store.installation?.id
        return PluginStoreRow(
            name: connection.displayName, artwork: artwork(for: connection),
            metadata: (badges(for: connection) + [sourceLabel(connection)]).joined(separator: " · "),
            activity: updating ? "Updating plugin…" : entry?.canUpdate(connection) == true ? "Update available" : nil,
            status: localStatus(selections), modelCount: localModelCount(selections)
        ) { openDetail(.installed(connection.id)) }
            .focused($focus, equals: .row(connection.id))
            .accessibilityIdentifier("plugins.detail.\(connection.id.uuidString)")
            .task(id: selections) { await readiness.watch(selections, controller: controller) }
    }

    private func localSelections(_ connection: EngineConnection) -> Set<ModelReadiness.Selection> {
        guard let plugin = connection.officialPlugin, plugin.isLocal else { return [] }
        return Set(connection.models.compactMap { id in
            guard plugin.localModel(id) != nil else { return nil }
            return .init(choice: .init(connectionID: connection.id, model: id), language: nil, checksLanguage: false)
        })
    }

    private func localStatus(_ selections: Set<ModelReadiness.Selection>) -> ModelStatus? {
        if selections.count == 1 { return selections.first.map(readiness.status) }
        return selections.lazy.map(readiness.status).first(where: \.showsDownloadActivity)
    }

    private func localModelCount(_ selections: Set<ModelReadiness.Selection>) -> (ready: Int, total: Int)? {
        guard selections.count > 1 else { return nil }
        return (selections.count(where: { readiness.status($0).isReadyOffline }), selections.count)
    }

    private func sourceLabel(_ connection: EngineConnection) -> String {
        connection.catalogVersion.map { "Catalog · \($0)" } ?? "Installed from file"
    }

    private func locationLabel(_ entry: PluginCatalogEntry) -> String {
        entry.isConfigurable ? "Configurable server" : entry.destination == nil ? "On-device" : "Network"
    }

    private func badges(for entry: PluginCatalogEntry) -> [String] {
        [entry.isExperimentalCodex ? "Experimental" : entry.isOfficial ? "Official" : "Community", locationLabel(entry)]
    }

    private func badges(for connection: EngineConnection) -> [String] {
        let location = connection.officialPlugin == .compatible ? "Configurable server" :
            connection.destination != nil ? "Network" : connection.catalogVersion == nil ? "No server declared" : "On-device"
        if ExperimentalCodexPlugin.matches(connection.manifest) { return ["Experimental", location] }
        guard connection.catalogVersion != nil else { return [location] }
        return [connection.officialPlugin == nil ? "Community" : "Official", location]
    }

    private func artwork(for entry: PluginCatalogEntry) -> PluginArtwork {
        .init(official: entry.officialPlugin, network: entry.destination != nil, experimentalCodex: entry.isExperimentalCodex)
    }

    private func artwork(for connection: EngineConnection) -> PluginArtwork {
        .init(official: connection.officialPlugin, network: connection.destination != nil,
              experimentalCodex: ExperimentalCodexPlugin.matches(connection.manifest))
    }

    private func detailPage(_ detail: PluginStoreState.Detail) -> some View {
        let entry: PluginCatalogEntry?
        let installed: EngineConnection?
        switch detail {
        case .listing(let listing):
            installed = installedPlugin(for: listing)
            entry = installed == nil || installed?.catalogVersion == listing.version || installed.map(listing.canUpdate) == true ? listing : nil
        case .installed(let id):
            installed = controller.settings.connections.first { $0.id == id && $0.kind == .plugin }
            entry = installed.flatMap(listing(for:))
        case .appleSpeech:
            installed = nil
            entry = nil
        }
        return VStack(spacing: 0) {
            HStack {
                Button(store.tab.rawValue, systemImage: "chevron.left") { goBack(detail) }
                    .accessibilityLabel("Back to \(store.tab.rawValue)")
                    .accessibilityIdentifier("plugins.detail.back")
                    .keyboardShortcut("[", modifiers: .command)
                    .focused($focus, equals: .back)
                Spacer()
            }.padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            if case .appleSpeech = detail {
                AppleSpeechSetup(controller: controller, readiness: readiness)
            } else if let name = installed?.displayName ?? entry?.displayName {
                let art = installed.map(artwork(for:)) ?? entry.map(artwork(for:)) ?? .init(official: nil, network: false)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        PluginDetailHeader(name: name, byline: installed.map(sourceLabel) ?? entry.map { "By \($0.author) · \($0.version)" } ?? "",
                                           summary: entry?.summary, artwork: art,
                                           badges: installed.map(badges(for:)) ?? entry.map(badges(for:)) ?? [],
                                           notice: packageNotice(entry?.id ?? installed?.manifest.flatMap { UUID(uuidString: $0.id) }))
                        if let installed {
                            if let entry, entry.canUpdate(installed) { card { packageUpdate(entry, tint: art.tint) } }
                            if installed.officialPlugin?.isLocal == true {
                                card { OfficialModelSetup(controller: controller, connection: installed, readiness: readiness, tint: art.tint) }
                            } else if installed.officialPlugin == .compatible {
                                card { OfficialConnectionsView(controller: controller) }
                            } else if installed.officialPlugin == .deepgram {
                                card {
                                    DeepgramKeySetup(controller: controller, connection: installed) { message in
                                        if let id = installed.manifest.flatMap({ UUID(uuidString: $0.id) }) { store.feedback[id] = message }
                                    }
                                }
                            } else if art.experimentalCodex {
                                card { CodexSignInSetup(controller: controller, connection: installed) }
                            } else {
                                card {
                                    Button("Plugin Settings…", systemImage: "slider.horizontal.3") { sheet = .settings(installed) }
                                        .accessibilityLabel("Settings for \(installed.displayName)")
                                }
                            }
                        } else if let entry {
                            card { packageSetup(entry, tint: art.tint) }
                        }
                        card { pluginFacts(entry, installed: installed) }
                        if let installed {
                            HStack {
                                Spacer()
                                removeButton(installed)
                            }.padding(.top, 4)
                        }
                    }.frame(maxWidth: 780).padding(20).frame(maxWidth: .infinity, alignment: .top)
                }
            } else {
                SettingsHeading(title: "Plugins").padding(20)
                ContentUnavailableView("Plugin Not Installed", systemImage: "puzzlepiece.extension",
                                       description: Text("Go back to browse your plugins."))
            }
        }
    }

    private func packageNotice(_ id: UUID?) -> PageNotice? {
        guard let id, let message = store.feedback[id] else { return nil }
        return PageNotice(feedback: message) { store.feedback[id] = nil }
    }

    private func packageSetup(_ entry: PluginCatalogEntry, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Plugin installation").font(.headline).accessibilityAddTraits(.isHeader)
            if let installation = store.installation, installation.id == entry.id {
                PluginPackageProgress(status: installation.status, tint: tint)
            } else {
                Text("\(ByteCountFormatter.string(fromByteCount: Int64(entry.bytes), countStyle: .file)) plugin executable")
                    .font(.callout).foregroundStyle(.secondary)
                fact("Audio destination", audioDestination(entry, installed: nil))
                Text("Built and signed by ExactWhisper maintainers. Plugins run with your Mac account’s permissions. Installing doesn’t approve uploads.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if entry.officialPlugin?.isLocal == true {
                    Text("Speech models are separate downloads.").font(.callout).foregroundStyle(.secondary)
                }
                Button("Install Plugin", systemImage: "arrow.down.circle") {
                    startInstallation(entry)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.installation != nil)
                .accessibilityIdentifier("catalog.install.\(entry.id.uuidString)")
            }
        }
    }

    private func packageUpdate(_ entry: PluginCatalogEntry, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Plugin update available").font(.headline).accessibilityAddTraits(.isHeader)
            if let installation = store.installation, installation.id == entry.id, installation.isUpdate {
                PluginPackageProgress(status: installation.status, tint: tint)
            } else {
                Text("Version \(entry.version) keeps your workflows and downloads. No models are downloaded automatically.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Update Plugin", systemImage: "arrow.down.circle") { startInstallation(entry, updating: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.installation != nil || controller.busy || controller.transcribingFile ||
                              controller.changingModelStorage || controller.downloadingPluginModel)
                    .accessibilityIdentifier("catalog.update.\(entry.id.uuidString)")
            }
        }
    }

    private func pluginFacts(_ entry: PluginCatalogEntry?, installed: EngineConnection?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("About this plugin").font(.headline).accessibilityAddTraits(.isHeader)
            if let author = entry?.author, installed != nil { fact("Author", author) }
            let configurable = installed.map { $0.officialPlugin == .compatible } ?? entry?.isConfigurable ?? false
            if installed != nil { fact("Audio destination", audioDestination(entry, installed: installed)) }
            let local = installed?.officialPlugin?.isLocal ?? entry?.officialPlugin?.isLocal ?? false
            if !configurable, !local || installed == nil {
                let models = installed?.models.map { installed?.modelName($0) ?? $0 } ?? entry?.models.map {
                    entry?.officialPlugin?.modelName($0) ?? $0
                } ?? []
                if !models.isEmpty { fact(models.count == 1 ? "Model" : "Models", models.joined(separator: ", ")) }
            }
            if let entry {
                fact("Compatibility", "macOS \(entry.minimumMacOS) or later · Apple Silicon")
                if installed == nil || !ExperimentalCodexPlugin.matches(installed?.manifest) {
                    Text(entry.requirements).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if ExperimentalCodexPlugin.matches(installed?.manifest) {
                Text("This experimental plugin uses an unofficial ChatGPT endpoint that may stop working.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func audioDestination(_ entry: PluginCatalogEntry?, installed: EngineConnection?) -> String {
        if installed?.officialPlugin == .compatible || (installed == nil && entry?.isConfigurable == true) {
            return "Transcription server you configure"
        }
        if let destination = installed?.destination ?? entry?.destination { return destination }
        if (installed?.officialPlugin ?? entry?.officialPlugin)?.isLocal == true { return "On this Mac" }
        return "No server declared by the plugin"
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func legacyAPICard(_ connection: EngineConnection) -> some View {
        card(verticalPadding: 8) {
            HStack(spacing: 10) {
                PluginArtwork(official: nil, network: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(connection.name).font(.headline)
                    if let destination = connection.destination {
                        Text(verbatim: destination).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Edit") { sheet = .api(connection) }.accessibilityLabel("Edit \(connection.name)")
                removeButton(connection)
            }
        }
    }

    private func removeButton(_ connection: EngineConnection) -> some View {
        Button("Remove…", role: .destructive) { sheet = .removal(connection) }
            .accessibilityLabel("Remove \(connection.displayName)")
            .accessibilityIdentifier("plugins.remove.\(connection.id.uuidString)")
            .fixedSize()
    }

    private func card<Content: View>(verticalPadding: CGFloat = 12, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator) }
    }

    private func startInstallation(_ entry: PluginCatalogEntry, updating: Bool = false) {
        guard let catalog, store.installation == nil else { return }
        store.feedback[entry.id] = nil
        store.lastPackageID = entry.id
        store.installation = .init(id: entry.id, isUpdate: updating, status: .connecting)
        Task { [store, controller] in
            defer { store.installation = nil }
            let status: PluginInstallStatus.Update = { store.installation?.status = $0 }
            do {
                if updating {
                    try await controller.updateCatalogPlugin(entry, from: catalog, onStatus: status)
                } else {
                    try await controller.installCatalogPlugin(entry, from: catalog, onStatus: status)
                    // Follow the install only if the user is still on this listing.
                    if case .listing(let current) = store.detail, current.id == entry.id,
                       let installed = installedPlugin(for: entry) {
                        store.tab = .installed
                        openDetail(.installed(installed.id))
                    }
                }
                if controller.settingsMessage == nil {
                    store.feedback[entry.id] = .success(updating ? "Plugin updated." : "Plugin installed.")
                }
            } catch {
                AppDiagnostics.log(.plugins, "package.failed", AppDiagnostics.failure(error).merging(["plugin": entry.id.uuidString,
                    "version": entry.version, "update": String(updating)]) { a, _ in a })
                store.feedback[entry.id] = .error((error as? EngineError)?.localizedDescription ??
                    "Couldn’t download or install the plugin. Check your connection and try again.")
            }
        }
    }

    private var developerHelp: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Developer Plugin Help").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("Install from File accepts an ExactWhisper speech plugin manifest (.json). Keep its executable on this Mac and review its location and audio destination before installing. Setup examples are in the repository’s Examples folder.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { sheet = nil }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 440)
    }

    private func pluginReview(_ manifest: PluginManifest) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Install \(manifest.name)?").font(.title2.weight(.semibold))
            Text("Only install a program you trust. It runs with your macOS account’s permissions; a separate process is not a sandbox.")
            LabeledContent("Executable") { Text(verbatim: manifest.executable).textSelection(.enabled) }
            LabeledContent("Audio destination", value: manifest.destination ?? "On this Mac, as declared by the plugin")
            if ExperimentalCodexPlugin.matches(manifest) {
                Text("Experimental: this unofficial plugin reads your local Codex sign-in. Installing it does not give it workflow permission to send audio to ChatGPT.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { sheet = nil }.keyboardShortcut(.cancelAction)
                Button("Install Plugin") {
                    let alreadyInstalled = controller.settings.connections.contains { $0.manifest?.id == manifest.id }
                    controller.install(manifest)
                    sheet = nil
                    if !alreadyInstalled, let added = controller.settings.connections.first(where: { $0.manifest?.id == manifest.id }) {
                        openDetail(.installed(added.id))
                    }
                }.keyboardShortcut(.defaultAction).accessibilityIdentifier("plugins.confirmInstall")
            }
        }.padding(22).frame(width: 525)
    }

    private func removalReview(_ connection: EngineConnection) -> some View {
        let affected = controller.settings.shortcuts.filter {
            $0.primary.connectionID == connection.id || $0.backup?.connectionID == connection.id
        }
        let profiles = connection.officialPlugin == .compatible ? controller.connectorProfiles : []
        return VStack(alignment: .leading, spacing: 12) {
            Text("Remove \(connection.displayName)?").font(.title2.weight(.semibold))
            if connection.catalogVersion != nil {
                Text(connection.tokenReference != nil && connection.officialPlugin == .deepgram
                     ? "This removes the plugin, its executable, and the saved API key from ExactWhisper."
                     : "This removes the plugin and its executable from ExactWhisper.")
                if connection.officialPlugin?.isLocal == true {
                    Text("To free the separate model’s storage, use Remove Download on this plugin’s page before uninstalling it.")
                }
            } else if connection.kind == .plugin {
                Text("This removes the plugin from ExactWhisper. It does not delete the executable or manifest from your Mac.")
            } else {
                Text("This removes the connection and its saved API key from ExactWhisper.")
            }
            if !profiles.isEmpty {
                Text("Installed connections: \(profiles.count)").fontWeight(.semibold)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(profiles) { profile in Text(profile.name) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: min(CGFloat(profiles.count) * 24, 120))
                Text("Remove its connections on this plugin’s page before uninstalling. Saved workflow choices are not changed automatically.")
            }
            if !affected.isEmpty {
                Text("Affected workflows").fontWeight(.semibold)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(affected) { shortcut in
                            LabeledContent(shortcut.name, value: affectedRoute(in: shortcut, connection: connection))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: min(CGFloat(affected.count) * 40, 160))
                Text("These choices stay saved but won’t be available. Backup settings still apply.")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { sheet = nil }.keyboardShortcut(.cancelAction)
                Button(connection.kind == .plugin ? "Remove Plugin" : "Remove Connection", role: .destructive) {
                    controller.removeConnection(connection)
                    sheet = nil
                    if !controller.settings.connections.contains(where: { $0.id == connection.id }),
                       case .installed(let id) = store.detail, id == connection.id {
                        store.detail = nil
                    }
                }.accessibilityIdentifier(connection.kind == .plugin ? "plugins.confirmRemove" : "plugins.confirmRemoveConnection")
                    .disabled(!profiles.isEmpty || (connection.kind == .plugin && (controller.busy || controller.transcribingFile || controller.updatingCatalogPlugin || controller.changingModelStorage ||
                        (connection.officialPlugin?.isLocal == true && controller.downloadingPluginModel))))
            }
        }.padding(22).frame(width: 525)
    }

    private func affectedRoute(in shortcut: DictationShortcut, connection: EngineConnection) -> String {
        let isPrimary = shortcut.primary.connectionID == connection.id
        let isBackup = shortcut.backup?.connectionID == connection.id
        if isPrimary && isBackup { return "Primary and backup" }
        return isPrimary ? "Primary" : "Backup"
    }
}

private struct APIEditor: View {
    let controller: DictationController
    let connection: EngineConnection
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var endpoint = ""
    @State private var model = ""
    @State private var key = ""
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Existing Connection").font(.title2.weight(.semibold))
            Form {
                TextField("Name", text: $name)
                TextField("Transcription URL", text: $endpoint, prompt: Text("https://api.openai.com/v1/audio/transcriptions"))
                TextField("Model", text: $model, prompt: Text("whisper-1"))
                SecureField("API key (optional)", text: $key, prompt: Text(connection.tokenReference == nil ? "Stored in Keychain" : "Leave blank to keep the existing key"))
                    .accessibilityIdentifier("legacyConnection.key")
            }
            Text("Use the full OpenAI-compatible transcription URL. Editing it removes the old destination’s approval and does not carry its key to the new destination.")
                .font(.caption).foregroundStyle(.secondary)
            if let message { Text(message).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Connection") {
                    do { try controller.saveAPI(id: connection.id, name: name, endpoint: endpoint, model: model, key: key); dismiss() }
                    catch { message = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 585)
        .onAppear {
            name = connection.name
            endpoint = connection.endpoint ?? ""
            model = connection.configuredModel ?? ""
        }
    }
}

private struct PluginSettingsEditor: View {
    let controller: DictationController
    let connection: EngineConnection
    @Environment(\.dismiss) private var dismiss
    @State private var document = "{}"
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(connection.displayName) Settings").font(.title2.weight(.semibold))
            Text("Use the setting names and values documented by the plugin. Enter a JSON object with text values. Do not enter secrets here.")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $document).font(.system(.body, design: .monospaced)).frame(height: 160)
                .accessibilityLabel("Plugin settings JSON")
            if let message { Text(message).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Settings") {
                    do {
                        guard document.utf8.count <= 8192,
                              let settings = try? JSONDecoder().decode([String: String].self, from: Data(document.utf8)) else {
                            throw EngineError("Enter a JSON object with text values, for example {\"mode\": \"fast\"}.")
                        }
                        try controller.savePluginSettings(settings, connection: connection)
                        dismiss()
                    } catch { message = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 495)
        .onAppear {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(connection.pluginSettings ?? [:]) {
                document = String(decoding: data, as: UTF8.self)
            }
        }
    }
}

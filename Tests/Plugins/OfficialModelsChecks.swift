import CryptoKit
import Foundation

extension SpeechRoutesChecks {
    static func officialModels(root: URL, workspace: URL, audio: URL) async throws {
        let nano = OfficialLocalModel.cohereNano
        let full = OfficialLocalModel.cohereFull
        let models = [nano, full]
        let bundleURL = workspace.appending(path: "ModelPins.bundle")
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try checkModelInventory(root)
        let pins = root.appending(path: "PluginRegistry/plugins/cohere-local")
        for model in models {
            let bytes = try Data(contentsOf: pins.appending(path: "\(model.assetResource).json"))
            let assets = try JSONDecoder().decode([OfficialModelStorage.Asset].self, from: bytes)

            // Same name and verification logic as the packaged model, with tiny distinct payloads.
            let data = Data(model.rawValue.utf8)
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let fixture: [[String: Any]] = [["path": model.entry, "url": assets[0].url.absoluteString,
                                              "bytes": data.count, "sha256": hash]]
            try JSONSerialization.data(withJSONObject: fixture)
                .write(to: bundleURL.appending(path: "\(model.assetResource).json"))
        }
        guard let bundle = Bundle(url: bundleURL) else { preconditionFailure("Missing model fixture bundle") }
        let storage = OfficialModelStorage(root: workspace, bundle: bundle)
        func stage(_ model: OfficialLocalModel) throws -> URL {
            let folder = workspace.appending(path: "Models/Plugins/\(model.plugin.rawValue)/\(model.rawValue)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: model.entry)
            try Data(model.rawValue.utf8).write(to: file)
            return file
        }

        let launchFeed = root.appending(path: "PluginRegistry/full-models/catalog-v1.json")
        let released = try PluginCatalog.decode(Data(contentsOf: launchFeed))
        guard let codex = released.first(where: { $0.id.uuidString.lowercased() == ExperimentalCodexPlugin.id }) else {
            preconditionFailure("Codex Dictation is missing from Discover")
        }
        let codexManifest = try codex.manifest(executable: workspace.appending(path: "codex"))
        precondition(codex.isExperimentalCodex && ExperimentalCodexPlugin.matches(codexManifest))
        precondition(released.filter(\.isExperimentalCodex).count == 1)
        precondition(!ExperimentalCodexPlugin.matches(id: ExperimentalCodexPlugin.id, destination: "https://example.com/transcribe"))
        for plugin in [OfficialPlugin.cohere, .parakeet] {
            precondition(released.first { $0.officialPlugin == plugin }?.models == plugin.modelIDs.map(\.rawValue))
        }
        let build5 = try PluginCatalog.decode(Data(contentsOf: root.appending(path: "PluginRegistry/catalog-v1.json")))
        precondition(build5.first { $0.officialPlugin == .cohere }?.models == models.map(\.rawValue))
        precondition(build5.first { $0.officialPlugin == .parakeet }?.models == [OfficialLocalModel.parakeetV3.rawValue])
        var feed = try JSONSerialization.jsonObject(with: Data(contentsOf: launchFeed)) as! [String: Any]
        var entries = feed["plugins"] as! [[String: Any]]
        let index = entries.firstIndex { $0["id"] as? String == OfficialPlugin.cohere.rawValue }!
        let publishedCount = released.count
        entries[index]["models"] = models.map(\.rawValue)
        feed["plugins"] = entries
        let catalog = try PluginCatalog.decode(JSONSerialization.data(withJSONObject: feed))
        precondition(catalog.count == publishedCount)
        let entry = catalog[index]
        precondition(entry.models == models.map(\.rawValue))
        let officialNames: [OfficialPlugin: String] = [
            .cohere: "Cohere Transcribe (Local)", .parakeet: "Parakeet", .compatible: "OpenAI Compatible", .deepgram: "Deepgram"
        ]
        for listing in catalog {
            if let plugin = listing.officialPlugin {
                precondition(listing.name == officialNames[plugin] && listing.displayName == officialNames[plugin])
            }
        }
        entries[index]["name"] = "Sample catalog title"
        feed["plugins"] = entries
        let renamed = try PluginCatalog.decode(JSONSerialization.data(withJSONObject: feed))[index]
        precondition(renamed.name == "Sample catalog title" && renamed.displayName == "Cohere Transcribe (Local)")
        for invalid in [[nano.rawValue, OfficialLocalModel.parakeetV3.rawValue], [nano.rawValue, nano.rawValue], ["unreviewed"]] {
            entries[index]["models"] = invalid
            feed["plugins"] = entries
            do {
                _ = try PluginCatalog.decode(JSONSerialization.data(withJSONObject: feed))
                preconditionFailure("Accepted invalid official model list: \(invalid)")
            } catch let error as EngineError {
                precondition(error.localizedDescription == PluginCatalog.invalidCatalog.localizedDescription)
            }
        }

        let binary = workspace.appending(path: "dual-model-test")
        let program = """
        #!/usr/bin/python3 -I
        import json, pathlib, sys
        request = json.load(sys.stdin)
        model = request['model']
        path = pathlib.Path(request['settings']['modelPath'])
        assert path.name == model + '.gguf' and path.parent.name == model
        assert path.read_text() == model
        print(json.dumps({'version': 1, 'text': model}))
        """
        try Data(program.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let manifest = try entry.manifest(executable: binary)
        let connection = EngineConnection(id: UUID(), name: "Sample saved title", kind: .plugin, manifest: manifest,
                                          catalogVersion: entry.version, catalogSHA256: entry.sha256)
        precondition(connection.name == "Sample saved title" && connection.displayName == "Cohere Transcribe (Local)")
        precondition(connection.label(nano.rawValue) == "Cohere Transcribe (Local) · Transcribe 2 Nano")
        precondition(connection.label(full.rawValue) == "Cohere Transcribe (Local) · Transcribe 2 (Q5_K)")
        let manual = EngineConnection(id: UUID(), name: "Manual speech", kind: .plugin, manifest: manifest)
        precondition(manual.displayName == "Manual speech" && manual.officialPlugin == nil)
        precondition(!entry.canUpdate(manual) && !entry.canUpdate(connection))
        func older(models modelIDs: [String], version: String = "1.0.9", destination: String? = nil) throws -> EngineConnection {
            var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as! [String: Any]
            fields["models"] = modelIDs
            fields["destination"] = destination as Any? ?? NSNull()
            var installed = connection
            installed.manifest = try JSONDecoder().decode(PluginManifest.self, from: JSONSerialization.data(withJSONObject: fields))
            installed.catalogVersion = version
            installed.catalogSHA256 = String(repeating: "0", count: 64)
            return installed
        }
        let nanoOnly = try older(models: [nano.rawValue])
        precondition(entry.canUpdate(nanoOnly))
        let future = try older(models: [nano.rawValue], version: "99.0.0")
        let unknown = try older(models: ["unlisted"])
        let differentDestination = try older(models: [nano.rawValue], destination: "https://example.org/transcribe")
        precondition(!entry.canUpdate(future) && !entry.canUpdate(unknown) && !entry.canUpdate(differentDestination))
        let parakeet = catalog.first { $0.officialPlugin == .parakeet }!
        let parakeetConnection = EngineConnection(id: UUID(), name: parakeet.name, kind: .plugin,
            manifest: try parakeet.manifest(executable: binary), catalogVersion: parakeet.version, catalogSHA256: parakeet.sha256)
        precondition(parakeetConnection.label(OfficialLocalModel.parakeetV3.rawValue) == "Parakeet · TDT v3")
        let nanoChoice = ModelChoice(connectionID: connection.id, model: nano.rawValue)
        let fullChoice = ModelChoice(connectionID: connection.id, model: full.rawValue)
        let workflows = [DictationShortcut(name: "Nano QA", primary: nanoChoice, backup: fullChoice),
                         DictationShortcut(name: "Full QA", primary: fullChoice)]
        let saved = try JSONEncoder().encode(workflows)
        let restored = try JSONDecoder().decode([DictationShortcut].self, from: saved)
        precondition(restored == workflows && connection.modelName(fullChoice.model) == "Transcribe 2 (Q5_K)")

        let nanoPath = try stage(nano)
        let firstStates = await (storage.status(nano), storage.status(full))
        precondition(firstStates.0.isReadyOffline && firstStates.1.canDownload)
        let fullPath = try stage(full)
        for (workflow, expectedPath) in zip(restored, [nanoPath, fullPath]) {
            let model = connection.officialPlugin!.localModel(workflow.primary.model)!
            let path = try await storage.pathForTake(model)
            precondition(path == expectedPath)
            let result = try await PluginSpeech.transcribe(.init(audioURL: audio, model: workflow.primary.model, language: "en-US"),
                                                           manifest: manifest, settings: ["modelPath": path.path])
            precondition(result == workflow.primary.model)
        }
        try Data(repeating: 0, count: full.rawValue.utf8.count).write(to: fullPath, options: .atomic)
        let corrupt = await storage.status(full)
        precondition(corrupt.canDownload, "Same-size corruption must not be ready")
        _ = try stage(full)
        try await storage.remove(full)
        let afterRemoval = await (storage.status(nano), storage.status(full))
        precondition(afterRemoval.0.isReadyOffline && afterRemoval.1.canDownload)
        let remaining = try await storage.pathForTake(nano)
        precondition(remaining == nanoPath && !FileManager.default.fileExists(atPath: fullPath.path))
        print("Official models: checked all 13 pinned models, rejected invalid IDs, verified per-workflow routing and independent removal.")
    }

    private static func checkModelInventory(_ root: URL) throws {
        // Exact model IDs advertised by the official catalog.
        let expected: [OfficialPlugin: Set<String>] = [
            .cohere: ["cohere-transcribe-2-nano-q8_0", "cohere-transcribe-2-q5_k", "cohere-transcribe-2-q8_0",
                      "cohere-transcribe-03-2026-q4_k", "cohere-transcribe-03-2026-q5_0", "cohere-transcribe-03-2026-q6_k",
                      "cohere-transcribe-03-2026-q8_0"],
            .parakeet: ["parakeet-tdt-0.6b-v2", "parakeet-tdt-0.6b-v3", "parakeet-ultra", "fluid-speech-pro",
                        "fluid-speech-mini", "nemotron-3.5-asr-streaming-0.6b"],
        ]
        let project = try String(contentsOf: root.appending(path: "project.yml"), encoding: .utf8)
        let all = OfficialLocalModel.allCases
        precondition(all.count == 13 && Set(all.map(\.assetResource)).count == all.count)
        for (plugin, ids) in expected {
            precondition(Set(plugin.modelIDs.map(\.rawValue)) == ids)
            let registryData = try Data(contentsOf: root.appending(path: "PluginRegistry/community-v1/\(plugin.rawValue).json"))
            let registryEntry = try JSONSerialization.jsonObject(with: registryData) as? [String: Any]
            precondition(Set(registryEntry?["models"] as? [String] ?? []) == ids)
            for model in plugin.modelIDs {
                precondition(model.plugin == plugin && model.supports(language: "en-US"))
                let directory = plugin == .cohere ? "cohere-local" : "parakeet"
                let path = "PluginRegistry/plugins/\(directory)/\(model.assetResource).json"
                precondition(project.contains("- path: \(path)\n"))
                let bytes = try Data(contentsOf: root.appending(path: path))
                let assets = try JSONDecoder().decode([OfficialModelStorage.Asset].self, from: bytes)
                try OfficialModelStorage.Definition(entry: model.entry, assets: assets).validate()
                precondition(assets.allSatisfy { $0.url.path.range(of: #"/resolve/[a-f0-9]{40}/"#, options: .regularExpression) != nil })
            }
        }
        precondition(OfficialLocalModel.cohereMarchQ5.languageProblem(nil) == "Choose a language for this model.")
        precondition(OfficialLocalModel.cohereMarchQ5.supports(language: "pt-BR"))
        precondition(!OfficialLocalModel.fluidSpeechMini.supports(language: "fr-FR"))
        precondition(!OfficialLocalModel.parakeetV2.supports(language: "es"))
        precondition(OfficialLocalModel.nemotron.supports(language: "nb-NO"))
        precondition(!OfficialLocalModel.parakeetV3.supports(language: "tr-TR"))
        precondition(OfficialLocalModel.nemotron.supports(language: "tr-TR"))
    }
}

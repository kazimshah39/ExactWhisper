import Foundation

extension SpeechRoutesChecks {
    static func deepgram(root: URL, workspace: URL, audio: URL) async throws {
        let plugin = OfficialPlugin.deepgram
        let source = root.appending(path: "PluginRegistry/community-v1/\(plugin.rawValue).json")
        var fields = try JSONSerialization.jsonObject(with: Data(contentsOf: source)) as! [String: Any]
        fields.removeValue(forKey: "sourceDirectory")
        fields["version"] = "1.0.0"
        fields["bytes"] = 1
        fields["sha256"] = String(repeating: "a", count: 64)
        func decode(_ entry: [String: Any]) throws -> PluginCatalogEntry {
            try PluginCatalog.decode(JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "plugins": [], "hostPlugins": [entry]]))[0]
        }
        let feedPath = root.appending(path: "PluginRegistry/full-models/catalog-v1.json")
        var feed = try JSONSerialization.jsonObject(with: Data(contentsOf: feedPath)) as! [String: Any]
        let legacyEntries = feed["plugins"] as! [[String: Any]]
        precondition(!legacyEntries.contains { $0["id"] as? String == plugin.rawValue })
        let future = fields.merging(["id": UUID().uuidString.lowercased()]) { _, new in new }
        feed["hostPlugins"] = [fields, future]
        let supported = try PluginCatalog.decode(JSONSerialization.data(withJSONObject: feed))
        precondition(supported.count == legacyEntries.count + 1 && supported.last?.officialPlugin == plugin)
        feed["hostPlugins"] = [fields, legacyEntries[0]]
        let duplicate = try JSONSerialization.data(withJSONObject: feed)
        precondition((try? PluginCatalog.decode(duplicate)) == nil)
        let entry = try decode(fields)
        precondition(entry.isOfficial && !entry.isConfigurable && !plugin.isLocal && !plugin.preparesLiveTake(version: "9.0.0"))
        precondition(entry.destination == DeepgramSpeech.destination && entry.models == DeepgramSpeech.Model.allCases.map(\.rawValue))
        for changed in [["models": ["flux-general-en"]], ["destination": NSNull()],
                        ["destination": "https://example.org/v1/listen"],
                        ["destination": DeepgramSpeech.destination + "?model=other"]] as [[String: Any]] {
            precondition((try? decode(fields.merging(changed) { _, new in new })) == nil)
        }

        // Observe the exact private request, not just the returned text. Public v1 never includes the credential.
        let worker = workspace.appending(path: "deepgram-fixture.sh")
        let body = #"""
            #!/bin/sh
            /usr/bin/python3 -I -c 'import json, sys
            request = json.load(sys.stdin)
            inner = request.get("connection")
            if inner is None:
                result = dict(version=1, text="public v1 has no key")
            elif inner == dict(endpoint="https://api.deepgram.com/v1/listen", apiKey="deepgram-test-key"):
                assert request["settings"] == {} and request["version"] == 1
                assert request["language"] == "fr-CA" and request["model"] == "nova-3"
                with open(request["audioPath"], "rb") as wav:
                    assert wav.read(4) == b"RIFF"
                result = dict(version=1, error="rate_limited")
            else:
                sys.exit(2)
            print(json.dumps(result))'
            """# + "\n"
        try Data(body.utf8).write(to: worker)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let manifest = try entry.manifest(executable: worker)
        var connection = EngineConnection(id: UUID(), name: "Manual copy", kind: .plugin, manifest: manifest)
        precondition(connection.officialPlugin == nil && connection.deepgramModel("nova-3") == nil)
        let request = EngineRequest(audioURL: audio, model: "nova-3", language: "fr-CA")
        let publicText = try await PluginSpeech.transcribe(request, manifest: manifest)
        precondition(publicText == "public v1 has no key")
        connection.catalogVersion = entry.version
        connection.catalogSHA256 = entry.sha256
        precondition(connection.needsDeepgramKey && connection.label("nova-3") == "Deepgram · Nova-3")
        precondition(connection.languageProblem(for: "nova-2", language: "ur-PK") != nil)
        precondition(connection.languageProblem(for: "nova-3", language: "ur-PK") == nil)
        connection.tokenReference = UUID()
        precondition(!connection.needsDeepgramKey)
        let route = ModelChoice(connectionID: connection.id, model: "nova-3")
        let grant = RemotePermission(route: route, destination: DeepgramSpeech.destination)
        precondition(RemotePermission.permits(grant, route: route, destination: connection.destination))
        precondition(!RemotePermission.permits(nil, route: route, destination: connection.destination))
        precondition(!RemotePermission.permits(grant, route: .init(connectionID: connection.id, model: "nova-2"),
                                              destination: connection.destination))
        let saved = try JSONDecoder().decode(EngineConnection.self, from: JSONEncoder().encode(connection))
        precondition(saved.tokenReference == connection.tokenReference && saved.destination == DeepgramSpeech.destination)
        fields["version"] = "1.0.1"
        fields["sha256"] = String(repeating: "b", count: 64)
        let update = try decode(fields)
        precondition(update.canUpdate(saved))
        fields["models"] = ["nova-3"]
        let shrinking = try decode(fields)
        precondition(!shrinking.canUpdate(saved))
        do {
            _ = try ManagedPluginFiles(root: workspace).verifiedOfficialExecutable(.deepgram, installed: saved)
            preconditionFailure("An unmanaged/tampered path must never be trusted with Keychain data")
        } catch { }
        do {
            _ = try await PluginSpeech.transcribeDeepgram(request, executable: worker, apiKey: "deepgram-test-key")
            preconditionFailure("A provider failure cannot become silence or success.")
        } catch {
            precondition(error.localizedDescription == DeepgramSpeech.Failure.message(for: "rate_limited"))
        }
        print("Deepgram host: catalog trust, fixed destination, language readiness, consent, private stdin, safe error and update compatibility passed.")
    }
}

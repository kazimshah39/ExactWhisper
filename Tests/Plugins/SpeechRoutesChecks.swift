import Darwin
import Foundation

@main
struct SpeechRoutesChecks {
    private static let id = "427ff526-acde-4f5b-ae5c-af76aef661ba"
    private static let key = "fixture-key-not-a-credential"

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fixtureURL = try requireNonNil(CommandLine.arguments.dropFirst(2).first)
        let workspace = FileManager.default.temporaryDirectory.appending(path: "ExactWhisperPluginChecks-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let audio = workspace.appending(path: "known take.wav")
        try initializedWAV().write(to: audio)
        try await plugins(root: root, workspace: workspace, audio: audio)
        try codexSignIn(workspace: workspace)
        try await deepgram(root: root, workspace: workspace, audio: audio)
        try await officialModels(root: root, workspace: workspace, audio: audio)
        try await api(fixture: fixtureURL, audio: audio)
        try require(try Data(contentsOf: audio) == initializedWAV(), "recording belongs to the caller")
        print("Speech plugin and compatible HTTP checks passed.")
    }

    private static func codexSignIn(workspace: URL) throws {
        let folder = workspace.appending(path: "Codex test home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let auth = folder.appending(path: "auth.json")
        try require(!CodexSignIn.isAvailable(folder: folder.path), "no sign-in file")
        try Data(#"{"auth_mode":"apikey"}"#.utf8).write(to: auth)
        try require(!CodexSignIn.isAvailable(folder: folder.path), "API-key sign-in is not compatible")
        let signIn = Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"fixture-token"}}"#.utf8)
        try signIn.write(to: auth)
        try require(CodexSignIn.isAvailable(folder: folder.path), "file-backed ChatGPT sign-in found in the selected folder")
        try require(!CodexSignIn.isAvailable(folder: auth.path), "select a folder, not the sign-in file")
        try require(!CodexSignIn.isAvailable(folder: "relative"), "an invalid path does not fall back")
        try Data(count: 512 * 1024 + 1).write(to: auth)
        try require(!CodexSignIn.isAvailable(folder: folder.path), "oversized file is not read")
        try FileManager.default.removeItem(at: auth)
        let other = workspace.appending(path: "other-auth.json")
        try signIn.write(to: other)
        try FileManager.default.createSymbolicLink(at: auth, withDestinationURL: other)
        try require(!CodexSignIn.isAvailable(folder: folder.path), "sign-in symlinks are not followed")
    }

    private static func plugins(root: URL, workspace: URL, audio: URL) async throws {
        let installed = workspace.appending(path: "sample plugin.sh")
        try FileManager.default.copyItem(at: root.appending(path: "Examples/fixed-reply.sh"), to: installed)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installed.path)
        let template = root.appending(path: "Examples/fixed-reply.manifest.json")
        var fields = try requireNonNil(JSONSerialization.jsonObject(with: Data(contentsOf: template)) as? [String: Any])
        let file = workspace.appending(path: "manifest.json")
        fields["executable"] = installed.path
        try JSONSerialization.data(withJSONObject: fields).write(to: file)
        let example = try PluginManifest.load(from: file)
        try require(example.id == id && example.name == "Fixed Reply Sample" && example.destination == nil, "load and display sample")
        try require(try JSONDecoder().decode(PluginManifest.self, from: JSONEncoder().encode(example)) == example, "saved manifest round trip")
        let request = EngineRequest(audioURL: audio, model: "fixed-reply", language: "tr-TR")
        try require(try await PluginSpeech.transcribe(request, manifest: example) == "ExactWhisper sample plugin is working.", "fixed reply")

        func rejectManifest(_ edits: [String: Any?], _ error: SpeechRouteError) async throws {
            var changed = fields
            for (name, value) in edits { changed[name] = value }
            try JSONSerialization.data(withJSONObject: changed).write(to: file)
            try await expect(error) { _ = try PluginManifest.load(from: file) }
        }
        try await rejectManifest(["version": 2], .unsupportedProtocol)
        try await rejectManifest(["id": "not-a-uuid"], .invalidManifest)
        try await rejectManifest(["destination": nil], .invalidManifest)
        try await rejectManifest(["destination": "http://example.com/api"], .invalidEndpoint)
        try await rejectManifest(["destination": "https://example.com/api?secret=no"], .invalidEndpoint)
        try await rejectManifest(["models": ["duplicate", "duplicate"]], .invalidManifest)
        try await rejectManifest(["argv": ["--not-part-of-the-schema"]], .invalidManifest)
        try await rejectManifest(["executable": "relative.sh"], .invalidExecutable)
        try await rejectManifest(["executable": workspace.path], .invalidExecutable)
        let link = workspace.appending(path: "symlink.sh")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: installed)
        try await rejectManifest(["executable": link.path], .invalidExecutable)
        try Data(count: 32 * 1_024 + 1).write(to: file)
        try await expect(.unreadableManifest) { _ = try PluginManifest.load(from: file) }

        func script(_ body: String, interpreter: String = "/usr/bin/python3 -I") throws -> PluginManifest {
            let executable = workspace.appending(path: "fixture-\(UUID())")
            try ("#!\(interpreter)\n" + body).write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            var changed = fields
            changed["executable"] = executable.path
            try JSONSerialization.data(withJSONObject: changed).write(to: file)
            return try PluginManifest.load(from: file)
        }

        let validatesInput = try script("""
            import json, os, sys, wave
            request = json.loads(sys.stdin.readline())
            assert set(request) == {'version', 'audioPath', 'language', 'model', 'settings'}
            assert request['version'] == 1 and request['language'] == 'tr-TR' and request['model'] == 'fixed-reply'
            assert request['settings'] == {'punctuation': 'manual', 'preset.id': 'plain text'}
            assert not sys.stdin.read() and request['audioPath'].endswith('/known take.wav')
            with wave.open(request['audioPath']) as audio:
                assert (audio.getnchannels(), audio.getsampwidth(), audio.getframerate(), audio.getnframes()) == (1, 2, 16000, 1600)
                assert audio.readframes(1600) == b'\\0' * 3200
            assert os.getcwd() == '/' and os.environ['LANG'] == 'en_US.UTF-8'
            assert not {'HOME', 'EXACTWHISPER_TEST_SECRET', 'OPENAI_API_KEY', 'HTTPS_PROXY'}.intersection(os.environ)
            print(json.dumps({'version': 1, 'text': ''}))
            """)
        let options = ["punctuation": "manual", "preset.id": "plain text"]
        try require(try await PluginSpeech.transcribe(request, manifest: validatesInput, settings: options).isEmpty,
                    "request paths, saved settings, sanitized environment, and silence")
        let defaults = try script("""
            import json, sys
            request = json.loads(sys.stdin.readline())
            assert request['settings'] == {} and 'language' not in request
            print(json.dumps({'version': 1, 'text': ''}))
            """)
        let auto = EngineRequest(audioURL: audio, model: "fixed-reply", language: nil)
        try require(try await PluginSpeech.transcribe(auto, manifest: defaults).isEmpty, "default settings and automatic language")
        let manyBytes = Dictionary(uniqueKeysWithValues: (0..<9).map { ("key\($0)", String(repeating: "a", count: 500)) })
        let manyEntries = Dictionary(uniqueKeysWithValues: (0..<17).map { ("key\($0)", "") })
        for settings in [["has space": "bad"], ["controlValue": "foo\nbar"], ["long": String(repeating: "é", count: 257)], manyBytes, manyEntries] {
            try await expect(.invalidPluginSettings) {
                _ = try await PluginSpeech.transcribe(request, manifest: example, settings: settings)
            }
        }
        let wrongModel = EngineRequest(audioURL: audio, model: "unknown", language: nil)
        try await expect(.invalidModel) { _ = try await PluginSpeech.transcribe(wrongModel, manifest: example) }
        let badWAV = workspace.appending(path: "invalid.wav")
        try Data(count: 100).write(to: badWAV)
        try await expect(.unreadableWAV) {
            _ = try await PluginSpeech.transcribe(.init(audioURL: badWAV, model: "fixed-reply", language: nil), manifest: example)
        }
        let largeWAV = workspace.appending(path: "oversize.wav")
        try initializedWAV().write(to: largeWAV)
        let large = try FileHandle(forWritingTo: largeWAV)
        try large.truncate(atOffset: UInt64(SpeechRouteSupport.maxWAVBytes + 1))
        try large.close()
        try await expect(.audioTooLarge) {
            _ = try await PluginSpeech.transcribe(.init(audioURL: largeWAV, model: "fixed-reply", language: nil), manifest: example)
        }

        for (line, error) in [
            ("print('not-json')", SpeechRouteError.invalidPluginResponse),
            (#"print('{"version":1,"text":"hi"}'); print('{}')"#, .invalidPluginResponse),
            (#"print('{"version":1,"text":"hi"}', end='')"#, .invalidPluginResponse),
            (#"print('{"version":2,"text":"hi"}')"#, .unsupportedProtocol),
            (#"print('{"version":1,"error":"secret output"}')"#, .pluginFailed),
            (#"print('{"version":1,"text":"hi","error":"also wrong"}')"#, .invalidPluginResponse),
            ("print('x' * 1000001)", .outputTooLarge),
            ("sys.stderr.write('x' * 65537)", .outputTooLarge),
            ("sys.stderr.write('secret diagnostics'); sys.exit(3)", .pluginFailed)
        ] {
            let invalid = try script("import sys\nsys.stdin.read()\n\(line)\n")
            try await expect(error) { _ = try await PluginSpeech.transcribe(request, manifest: invalid, timeout: .seconds(3)) }
        }

        // Record the PID after stdin arrives, then verify that timeout and cancellation reap it.
        let ready = workspace.appending(path: "ready")
        let quotedMarker = "'" + ready.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let stalls = try script("""
            IFS= read -r request || exit 1
            printf '%s' "$$" > \(quotedMarker).tmp
            /bin/mv \(quotedMarker).tmp \(quotedMarker)
            exec /bin/sleep 30
            """, interpreter: "/bin/sh")
        let start = ContinuousClock.now
        try await expect(.timedOut) { _ = try await PluginSpeech.transcribe(request, manifest: stalls, timeout: .seconds(2)) }
        try require(ContinuousClock.now - start < .seconds(4), "plugin deadline")
        try assertReaped(ready)
        try FileManager.default.removeItem(at: ready)
        let canceled = Task { try await PluginSpeech.transcribe(request, manifest: stalls, timeout: .seconds(10)) }
        try await until { FileManager.default.fileExists(atPath: ready.path) }
        canceled.cancel()
        do { _ = try await canceled.value; throw Failure("expected plugin cancellation") }
        catch is CancellationError {}
        try assertReaped(ready)
        try FileManager.default.removeItem(at: ready)

        try require(!OfficialPlugin.parakeet.preparesLiveTake(version: "1.1.0") &&
                    OfficialPlugin.parakeet.preparesLiveTake(version: "1.2.0") &&
                    !OfficialPlugin.cohere.preparesLiveTake(version: "1.2.1") &&
                    OfficialPlugin.cohere.preparesLiveTake(version: "1.3.0") &&
                    !OfficialPlugin.compatible.preparesLiveTake(version: "9.0.0"), "catalog release gates for the private take mode")
        let prepared = try script("""
            import json, os, sys
            assert sys.argv[1:] == ['--prepare-take']
            setup = json.loads(sys.stdin.readline())
            assert setup == {'version': 2, 'model': 'offline-test', 'language': 'fr', 'modelPath': \(String(reflecting: ready.path))}
            with open(setup['modelPath'] + '.tmp', 'w') as marker:
                marker.write(str(os.getpid()))
            os.rename(setup['modelPath'] + '.tmp', setup['modelPath'])
            print('{"version":2,"ready":true}', flush=True)
            audio = json.loads(sys.stdin.readline())
            assert set(audio) == {'version', 'audioPath'} and audio['version'] == 2
            assert audio['audioPath'].endswith('/known take.wav') and not sys.stdin.read()
            print(json.dumps({'version': 2, 'text': str(os.getpid())}))
            """)
        let makeTake: (String, Duration) -> PluginSpeech.LocalTake = { executable, timeout in
            PluginSpeech.LocalTake(timeout: timeout) {
                .init(executable: URL(filePath: executable), model: "offline-test", language: "fr", modelPath: ready)
            }
        }
        let waiting = makeTake(prepared.executable, .seconds(1))
        try await until { FileManager.default.fileExists(atPath: ready.path) }
        // Time spent recording after readiness must not use the transcription deadline.
        try await Task.sleep(for: .milliseconds(1_050))
        let pid = try String(contentsOf: ready, encoding: .utf8)
        try require(try await waiting.transcribe(audio) == pid, "ready before audio, same worker for prepare and transcription")
        try assertReaped(ready)
        try FileManager.default.removeItem(at: ready)

        let discard = makeTake(prepared.executable, .seconds(3))
        try await until { FileManager.default.fileExists(atPath: ready.path) }
        await discard.cancelAndWait()
        try assertReaped(ready)
        try FileManager.default.removeItem(at: ready)

        let loading = makeTake(stalls.executable, .seconds(10))
        try await until { FileManager.default.fileExists(atPath: ready.path) }
        let stopped = Task { try await loading.transcribe(audio) }
        stopped.cancel()
        do { _ = try await stopped.value; throw Failure("expected canceled preload") }
        catch is CancellationError {}
        await loading.cancelAndWait()
        try assertReaped(ready)
        try FileManager.default.removeItem(at: ready)
        let timedOut = makeTake(stalls.executable, .seconds(1))
        try await expect(.timedOut) { _ = try await timedOut.transcribe(audio) }
        try assertReaped(ready)

        let brokenModel = try script("""
            import sys
            sys.stdin.readline()
            print('{"version":2,"error":"model_unavailable"}')
            """)
        let failed = makeTake(brokenModel.executable, .seconds(3))
        try await expect(.pluginFailed) { _ = try await failed.transcribe(audio) }
        let badAcknowledgment = try script("""
            import sys
            sys.stdin.readline()
            print('{"version":2,"ready":true,"text":"not a ready frame"}', flush=True)
            assert not sys.stdin.read()
            """)
        let invalid = makeTake(badAcknowledgment.executable, .seconds(3))
        try await expect(.invalidPluginResponse) { _ = try await invalid.transcribe(audio) }
        let instantStop = makeTake(prepared.executable, .seconds(3))
        let instantPID = try await instantStop.transcribe(audio)
        try require(instantPID == String(contentsOf: ready, encoding: .utf8), "audio queued before readiness")
        try assertReaped(ready)
    }

    private static func api(fixture: String, audio: URL) async throws {
        let request = EngineRequest(audioURL: audio, model: "fixture-model", language: "tr-TR")
        let auto = EngineRequest(audioURL: audio, model: "fixture-model", language: nil)
        let validated = try CompatibleAPI.validate(endpoint: fixture + "/v1/audio/transcriptions")
        try require(validated.path == "/v1/audio/transcriptions", "keep full configured path")
        try require(try CompatibleAPI.validate(endpoint: "http://localhost:1234/v1").host() == "127.0.0.1", "localhost pinned to IPv4")
        try require(try CompatibleAPI.validate(endpoint: "http://[::1]:1234/v1").path == "/v1", "IPv6 loopback accepted")
        try require(try CompatibleAPI.validate(endpoint: "https://example.com/custom/path").path == "/custom/path", "HTTPS accepted")
        for url in ["file:///tmp/a", "http://example.com/a", "https://someone@example.com/a", "http://127.1/a", "http://2130706433/a",
                    "http://127.0.0.1.example.com/a", "http://[::ffff:127.0.0.1]/a", "https://example.com/a?key=x",
                    "https://example.com/a#fragment", "https://example.com:65536/a", "https://example.com:99999999999999999999/a",
                    "https://example.com/a b"] {
            try await expect(.invalidEndpoint) { _ = try CompatibleAPI.validate(endpoint: url) }
        }
        try require(try await CompatibleAPI.transcribe(request, endpoint: fixture + "/assert-auth-and-language", apiKey: key)
                    == "Fixture checked Bearer, language, and WAV bytes.", "multipart WAV, key, model, and ISO language")
        try require(try await CompatibleAPI.transcribe(auto, endpoint: fixture + "/silence", apiKey: nil).isEmpty, "empty string, automatic language and no token")
        try require(try await CompatibleAPI.transcribe(auto, endpoint: fixture + "/echo-key", apiKey: key) == "Bearer [redacted]", "echoed key redaction")
        for (path, error) in [("/redirect", SpeechRouteError.redirect), ("/oversize", .outputTooLarge), ("/malformed", .invalidAPIResponse), ("/failure", .httpStatus(401))] {
            try await expect(error) { _ = try await CompatibleAPI.transcribe(request, endpoint: fixture + path, apiKey: key) }
        }
        try require(try await readFixture(fixture + "/redirect-probe", key: "redirect_hits") as? Int == 0, "no audio or credentials reached redirected target")
        try await expect(.invalidAPIKey) {
            _ = try await CompatibleAPI.transcribe(request, endpoint: fixture + "/failure", apiKey: "unsafe\r\nHeader")
        }

        try await expect(.timedOut) {
            _ = try await CompatibleAPI.transcribe(request, endpoint: fixture + "/stall", apiKey: key, timeout: 0.4)
        }
        try await until { try await readFixture(fixture + "/ready", key: "active") as? Bool == false }
        let canceled = Task { try await CompatibleAPI.transcribe(request, endpoint: fixture + "/stall", apiKey: key, timeout: 10) }
        try await until { try await readFixture(fixture + "/ready", key: "active") as? Bool == true }
        canceled.cancel()
        do { _ = try await canceled.value; throw Failure("expected HTTP cancellation") }
        catch is CancellationError {}
        try await until { try await readFixture(fixture + "/ready", key: "active") as? Bool == false }
    }

    private static func readFixture(_ url: String, key: String) async throws -> Any? {
        let (data, _) = try await URLSession.shared.data(from: URL(string: url)!)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?[key]
    }

    private static func assertReaped(_ marker: URL) throws {
        let raw = try String(contentsOf: marker, encoding: .utf8)
        let child = try requireNonNil(pid_t(raw))
        try require(kill(child, 0) == -1 && errno == ESRCH, "plugin process was reaped")
    }

    private static func until(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure("fixture did not reach the expected state")
    }

    private static func initializedWAV() -> Data {
        // 100ms of mono PCM16 silence at 16kHz. Header and data sizes are initialized.
        var audio = Data("RIFF".utf8)
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { audio.append(contentsOf: $0) } }
        add(UInt32(3236)); audio.append(contentsOf: "WAVEfmt ".utf8); add(UInt32(16)); add(UInt16(1)); add(UInt16(1))
        add(UInt32(16000)); add(UInt32(32000)); add(UInt16(2)); add(UInt16(16))
        audio.append(contentsOf: "data".utf8); add(UInt32(3200)); audio.append(Data(count: 3200))
        return audio
    }

    private static func expect(_ expected: SpeechRouteError, _ action: () async throws -> Void) async throws {
        do { try await action(); throw Failure("expected \(expected)") }
        catch let error as SpeechRouteError {
            try require(error == expected, "expected \(expected), got \(error)")
            try require(!error.localizedDescription.contains("secret") && !error.localizedDescription.contains(key), "no error content leaked")
        }
    }

    private static func require(_ condition: Bool, _ label: String) throws {
        if !condition { throw Failure(label) }
    }

    private static func requireNonNil<T>(_ value: T?) throws -> T {
        guard let value else { throw Failure("fixture value missing") }
        return value
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}

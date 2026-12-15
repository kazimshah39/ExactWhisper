import Darwin
import Foundation

enum PluginSpeech {
    static func transcribe(_ request: EngineRequest, manifest: PluginManifest, settings: [String: String] = [:]) async throws -> String {
        try await transcribe(request, manifest: manifest, settings: settings, timeout: .seconds(60))
    }

    /// General plugin settings contain only non-secret options.
    static func validate(settings: [String: String]) throws {
        guard settings.count <= 16, settings.allSatisfy({ key, value in
            (1...64).contains(key.utf8.count) && key.utf8.allSatisfy { byte in
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95].contains(byte)
            } && value.utf8.count <= 512 && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }), try JSONEncoder().encode(settings).count <= 4_096 else { throw SpeechRouteError.invalidPluginSettings }
    }

    // Separate deadline for the isolated tests, without changing the installation contract.
    static func transcribe(
        _ request: EngineRequest, manifest: PluginManifest, settings: [String: String] = [:], timeout: Duration
    ) async throws -> String {
        try manifest.validateExecutable()
        guard manifest.models.contains(request.model) else { throw SpeechRouteError.invalidModel }
        let errorMessage: (@Sendable (String) -> String?)? = ExperimentalCodexPlugin.matches(manifest) ? ExperimentalCodexPlugin.message(for:) : nil
        return try await invoke(request, executable: manifest.executable, settings: settings, errorMessage: errorMessage, timeout: timeout)
    }

    /// Used only by the verified first-party connector. Manual v1 requests omit the extra field.
    static func transcribeCompatible(_ request: EngineRequest, executable: URL, endpoint: String, apiKey: String?) async throws -> String {
        let connection = Connection(endpoint: endpoint, apiKey: apiKey)
        return try await invoke(request, executable: executable.path, settings: [:], connection: connection, timeout: .seconds(60))
    }

    /// Only callable with a verified Deepgram executable. The destination is never editable.
    static func transcribeDeepgram(_ request: EngineRequest, executable: URL, apiKey: String) async throws -> String {
        let connection = Connection(endpoint: DeepgramSpeech.destination, apiKey: apiKey)
        return try await invoke(request, executable: executable.path, settings: [:], connection: connection,
                                errorMessage: DeepgramSpeech.Failure.message(for:), timeout: .seconds(60))
    }

    private static func invoke(_ request: EngineRequest, executable: String, settings: [String: String],
                               connection: Connection? = nil, errorMessage: (@Sendable (String) -> String?)? = nil,
                               timeout: Duration) async throws -> String {
        try Task.checkCancellation()
        try validate(settings: settings)
        let language = try SpeechRouteSupport.languageTag(request.language)
        try SpeechRouteSupport.withWAV(at: request.audioURL) { _, _, _ in }

        let wire = Request(audioPath: request.audioURL.path, model: request.model, language: language, settings: settings, connection: connection)
        var input = try JSONEncoder().encode(wire)
        input.append(10)
        guard input.count <= (connection == nil ? 8_192 : 16_384) else { throw SpeechRouteError.invalidPluginSettings }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        try Task.checkCancellation()
        let process = try PluginProcess(executable: executable)
        let response: Data
        do {
            response = try await process.exchange(input: input, deadline: deadline)
        } catch {
            await process.close()
            try Task.checkCancellation()
            throw error
        }
        await process.close()
        try Task.checkCancellation()
        return try Response.transcript(from: response, errorMessage: errorMessage)
    }

    /// One verified model and one recording. Only the worker task touches the process.
    struct LocalTake: Sendable {
        private let audio: AsyncStream<URL>.Continuation
        private let worker: Task<String, any Error>

        init(timeout: Duration = .seconds(60), prepare: @escaping @Sendable () async throws -> LocalModel) {
            let (recording, audio) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingOldest(1))
            self.audio = audio
            worker = Task {
                let model = try await prepare()
                try Task.checkCancellation()
                let text = try await PluginSpeech.runLocalTake(model, recording: recording, timeout: timeout)
                try Task.checkCancellation()
                return text
            }
        }

        func transcribe(_ url: URL) async throws -> String {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                audio.yield(url)
                audio.finish()
                let text = try await worker.value
                try Task.checkCancellation()
                return text
            } onCancel: {
                cancel()
            }
        }

        func cancel() {
            worker.cancel()
            audio.finish()
        }

        func cancelAndWait() async {
            cancel()
            _ = await worker.result
        }
    }

    struct LocalModel: Sendable {
        let executable: URL
        let model: String
        let language: String?
        let modelPath: URL
    }

    private struct PrepareRequest: Encodable {
        let version = 2
        let model: String
        let language: String?
        let modelPath: String
    }

    private struct AudioRequest: Encodable {
        let version = 2
        let audioPath: String
    }

    private struct Ready: Decodable {
        private enum Keys: String, CodingKey { case version, ready }

        init(from decoder: Decoder) throws {
            let all = try decoder.container(keyedBy: SpeechJSONKey.self)
            let fields = try decoder.container(keyedBy: Keys.self)
            guard Set(all.allKeys.map(\.stringValue)) == ["version", "ready"],
                  try fields.decode(Int.self, forKey: .version) == 2,
                  try fields.decode(Bool.self, forKey: .ready) else {
                throw SpeechRouteError.invalidPluginResponse
            }
        }
    }

    private static func localFrame(_ payload: some Encodable) throws -> Data {
        var bytes = try JSONEncoder().encode(payload)
        bytes.append(10)
        guard bytes.count <= 8_192 else { throw SpeechRouteError.invalidPluginSettings }
        return bytes
    }

    private static func runLocalTake(_ model: LocalModel, recording: AsyncStream<URL>, timeout: Duration) async throws -> String {
        let language = try SpeechRouteSupport.languageTag(model.language)
        let prepare = try localFrame(PrepareRequest(model: model.model, language: language, modelPath: model.modelPath.path))
        let clock = ContinuousClock()
        try Task.checkCancellation()
        let process = try PluginProcess(executable: model.executable.path, argument: "--prepare-take")
        do {
            let response = try await process.exchange(input: prepare, deadline: clock.now.advanced(by: timeout), keepInputOpen: true)
            guard response.last == 10, !response.dropLast().contains(10),
                  (try? JSONDecoder().decode(Ready.self, from: response)) != nil else {
                _ = try Response.transcript(from: response, errorMessage: nil, version: 2)
                throw SpeechRouteError.invalidPluginResponse
            }
            var iterator = recording.makeAsyncIterator()
            guard let audio = await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            try SpeechRouteSupport.withWAV(at: audio) { _, _, _ in }
            let frame = try localFrame(AudioRequest(audioPath: audio.path))
            let transcript = try await process.exchange(input: frame, deadline: clock.now.advanced(by: timeout))
            let text = try Response.transcript(from: transcript, errorMessage: nil, version: 2)
            await process.close()
            return text
        } catch {
            await process.close()
            try Task.checkCancellation()
            throw error
        }
    }

    private struct PluginFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Request: Encodable {
        let version = 1
        let audioPath: String
        let model: String
        let language: String?
        let settings: [String: String]
        let connection: Connection?
    }

    private struct Connection: Encodable {
        let endpoint: String
        let apiKey: String?
    }

    private struct Response: Decodable {
        let version: Int
        let text: String?
        let error: String?

        static func transcript(from wire: Data, errorMessage: ((String) -> String?)?, version: Int = 1) throws -> String {
            guard wire.last == 10, !wire.dropLast().contains(10),
                  let json = String(data: wire.dropLast(), encoding: .utf8),
                  let response = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)) else {
                throw SpeechRouteError.invalidPluginResponse
            }
            guard response.version == version else { throw SpeechRouteError.unsupportedProtocol }
            if let text = response.text, response.error == nil { return text }
            if let error = response.error, response.text == nil, !error.isEmpty {
                if let message = errorMessage?(error) { throw PluginFailure(message: message) }
                throw SpeechRouteError.pluginFailed
            }
            throw SpeechRouteError.invalidPluginResponse
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: SpeechJSONKey.self)
            let keys = Set(fields.allKeys.map(\.stringValue))
            let versionKey = SpeechJSONKey(stringValue: "version")!
            let textKey = SpeechJSONKey(stringValue: "text")!
            let errorKey = SpeechJSONKey(stringValue: "error")!
            version = try fields.decode(Int.self, forKey: versionKey)
            switch keys {
            case ["version", "text"]:
                text = try fields.decode(String.self, forKey: textKey)
                error = nil
            case ["version", "error"]:
                text = nil
                error = try fields.decode(String.self, forKey: errorKey)
            default:
                throw SpeechRouteError.invalidPluginResponse
            }
        }
    }
}

/// Direct spawn with no shell, inherited environment, or inherited app file descriptors.
/// Only the exchange task owns these descriptors and the unreaped process group leader.
private final class PluginProcess {
    private let pid: pid_t
    private var stdin: Int32
    private var stdout: Int32
    private var stderr: Int32

    init(executable: String, argument: String? = nil) throws {
        let input = try Self.makePipe()
        defer { Darwin.close(input.read) }
        var inputWriter = input.write
        defer { if inputWriter >= 0 { Darwin.close(inputWriter) } }
        let output = try Self.makePipe()
        defer { Darwin.close(output.write) }
        var outputReader = output.read
        defer { if outputReader >= 0 { Darwin.close(outputReader) } }
        let diagnostics = try Self.makePipe()
        defer { Darwin.close(diagnostics.write) }
        var diagnosticReader = diagnostics.read
        defer { if diagnosticReader >= 0 { Darwin.close(diagnosticReader) } }

        for fd in [input.write, output.read, diagnostics.read] {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw SpeechRouteError.pluginLaunch }
        }
        // Avoid SIGPIPE killing the app if the plugin exits before reading its request.
        guard fcntl(input.write, F_SETNOSIGPIPE, 1) == 0 else { throw SpeechRouteError.pluginLaunch }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw SpeechRouteError.pluginLaunch }
        defer { posix_spawnattr_destroy(&attributes) }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw SpeechRouteError.pluginLaunch }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_addchdir(&actions, "/") == 0,
              posix_spawn_file_actions_adddup2(&actions, input.read, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.write, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, diagnostics.write, STDERR_FILENO) == 0,
              let program = strdup(executable) else { throw SpeechRouteError.pluginLaunch }
        defer { free(program) }
        guard let locale = strdup("LANG=en_US.UTF-8") else { throw SpeechRouteError.pluginLaunch }
        defer { free(locale) }
        let option = argument.flatMap { strdup($0) }
        defer { free(option) }
        guard argument == nil || option != nil else { throw SpeechRouteError.pluginLaunch }
        var argv: [UnsafeMutablePointer<CChar>?] = argument == nil ? [program, nil] : [program, option, nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [locale, nil]
        var child: pid_t = 0
        guard posix_spawn(&child, executable, &actions, &attributes, &argv, &environment) == 0 else {
            throw SpeechRouteError.pluginLaunch
        }
        pid = child
        stdin = inputWriter
        stdout = outputReader
        stderr = diagnosticReader
        inputWriter = -1
        outputReader = -1
        diagnosticReader = -1
    }

    func exchange(input: Data, deadline: ContinuousClock.Instant, keepInputOpen: Bool = false) async throws -> Data {
        var sent = 0
        var response = Data()
        var diagnosticsSize = 0
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let clock = ContinuousClock()
        while true {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw SpeechRouteError.timedOut }
            if stdin >= 0, sent < input.count {
                let count = input.withUnsafeBytes { Darwin.write(stdin, $0.baseAddress! + sent, $0.count - sent) }
                if count > 0 { sent += count }
                else if count < 0, errno != EAGAIN, errno != EINTR { throw SpeechRouteError.pluginCommunication }
                if sent == input.count, !keepInputOpen { Self.close(&stdin) }
            }
            let limit = keepInputOpen ? 8_192 : SpeechRouteSupport.maxResponseBytes
            try Self.drain(&stdout, into: &buffer) { bytes in
                guard response.count + bytes.count <= limit else {
                    throw SpeechRouteError.outputTooLarge
                }
                response.append(contentsOf: bytes)
            }
            // Discard diagnostic bytes; never store or show them.
            try Self.drain(&stderr, into: &buffer) { bytes in
                diagnosticsSize += bytes.count
                guard diagnosticsSize <= 65_536 else { throw SpeechRouteError.outputTooLarge }
            }
            if keepInputOpen, sent == input.count, response.contains(10) { return response }
            if let success = try exitSuccess() {
                guard success else { throw SpeechRouteError.pluginFailed }
                if stdout < 0, stderr < 0, sent == input.count { return response }
            }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(8))))
        }
    }

    /// Limit work per pass so a busy pipe cannot starve the deadline or cancellation check.
    private static func drain(_ fd: inout Int32, into buffer: inout [UInt8], receive: (ArraySlice<UInt8>) throws -> Void) throws {
        guard fd >= 0 else { return }
        for _ in 0..<8 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if count > 0 { try receive(buffer.prefix(count)) }
            else if count == 0 { close(&fd); return }
            else if errno == EAGAIN || errno == EINTR { return }
            else { throw SpeechRouteError.pluginCommunication }
        }
    }

    private func exitSuccess() throws -> Bool? {
        var info = siginfo_t()
        guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 else {
            if errno == EINTR { return nil }
            throw SpeechRouteError.pluginCommunication
        }
        guard info.si_pid != 0 else { return nil }
        return info.si_code == CLD_EXITED && info.si_status == 0
    }

    func close() async {
        Self.close(&stdin)
        Self.close(&stdout)
        Self.close(&stderr)
        let child = pid
        // Signal before reaping: this unreaped PID still anchors the group. Do not signal it again later.
        _ = kill(-child, SIGKILL)
        // Reap on a blocking queue, not the Swift executor. An uninterruptible OS wait must not hang the caller.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let until = ContinuousClock.now.advanced(by: .milliseconds(250))
                while true {
                    let status = waitpid(child, nil, WNOHANG)
                    if status > 0 || (status < 0 && errno != EINTR) { break }
                    if ContinuousClock.now >= until {
                        continuation.resume()
                        while waitpid(child, nil, 0) < 0, errno == EINTR {}
                        return
                    }
                    usleep(1_000)
                }
                continuation.resume()
            }
        }
    }

    private static func makePipe() throws -> (read: Int32, write: Int32) {
        var fds = [Int32](repeating: -1, count: 2)
        guard pipe(&fds) == 0 else { throw SpeechRouteError.pluginLaunch }
        // Duplicate only if a standard descriptor was closed in the parent; spawn dup2 must not alias it.
        for i in fds.indices {
            if fds[i] <= STDERR_FILENO {
                let fd = fcntl(fds[i], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                if fd >= 0 { Darwin.close(fds[i]); fds[i] = fd; continue }
            } else if fcntl(fds[i], F_SETFD, FD_CLOEXEC) == 0 {
                continue
            }
            fds.forEach { _ = Darwin.close($0) }
            throw SpeechRouteError.pluginLaunch
        }
        return (fds[0], fds[1])
    }

    private static func close(_ fd: inout Int32) {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }
}

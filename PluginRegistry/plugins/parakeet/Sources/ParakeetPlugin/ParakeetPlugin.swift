import AVFoundation
import Darwin
import FluidAudio
import Foundation

@main
struct ParakeetPlugin {
    static let modelSampleRate = 16_000

    private struct Request: Decodable {
        let version: Int
        let audioPath: String
        let model: Model
        let language: String?
        let settings: [String: String]
    }

    private struct Setup: Decodable {
        let version: Int
        let model: Model
        let language: String?
        let modelPath: String
    }

    private struct Audio: Decodable {
        let version: Int
        let audioPath: String
    }

    enum Failure: String, Error {
        case invalidRequest = "invalid_request"
        case unsupportedLanguage = "unsupported_language"
        case invalidWAV = "invalid_wav"
        case modelUnavailable = "model_unavailable"
        case transcriptionFailed = "transcription_failed"
    }

    private struct Reply: Encodable {
        let version: Int
        let text: String?
        let error: String?
    }

    static func main() async {
        let prepared = CommandLine.arguments.dropFirst().elementsEqual(["--prepare-take"])
        guard prepared || CommandLine.arguments.count == 1 else { exit(EXIT_FAILURE) }
        let version = prepared ? 2 : 1
        // Core ML can print diagnostics to stdout, even after inference returns. Keep the
        // original pipe for the reply and leave stdout redirected until the process exits.
        guard let replyOutput = isolateReplyOutput() else { exit(EXIT_FAILURE) }
        // FluidAudio logs must not enter the wire response or record the transcript.
        AppLogger.mirrorsToConsole = false
        AppLogger.minimumLevel = .fault
        let reply: Reply
        do {
            let text = if prepared {
                try await preparedTake(replyOutput)
            } else {
                try await transcribe(readRequest())
            }
            reply = Reply(version: version, text: text, error: nil)
        } catch {
            reply = Reply(version: version, text: nil, error: (error as? Failure ?? .transcriptionFailed).rawValue)
        }
        let fallback = Data("{\"version\":\(version),\"error\":\"transcription_failed\"}".utf8)
        var encoded = (try? JSONEncoder().encode(reply)) ?? fallback
        if encoded.count >= 1_000_000 { encoded = fallback }
        encoded.append(10)
        do {
            try replyOutput.write(contentsOf: encoded)
            try replyOutput.close()
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    private static func isolateReplyOutput() -> FileHandle? {
        let wire = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard wire >= 0 else { return nil }
        let sink = open("/dev/null", O_WRONLY | O_CLOEXEC)
        defer { if sink >= 0 { _ = close(sink) } }
        guard sink >= 0, dup2(sink, STDOUT_FILENO) == STDOUT_FILENO else {
            _ = close(wire)
            return nil
        }
        return FileHandle(fileDescriptor: wire, closeOnDealloc: true)
    }

    private static func readRequest() throws -> Request {
        let maxBytes = 8_192
        var input = Data()
        // The host closes stdin after the final LF. Do not read unbounded input or accept a second request.
        while input.count <= maxBytes,
              let chunk = try FileHandle.standardInput.read(upToCount: maxBytes + 1 - input.count),
              !chunk.isEmpty {
            input.append(chunk)
        }
        guard input.count <= maxBytes, input.last == 10, !input.dropLast().contains(10),
              String(data: input, encoding: .utf8) != nil,
              let request = try? JSONDecoder().decode(Request.self, from: input),
              request.version == 1 else { throw Failure.invalidRequest }
        return request
    }

    // The setup frame must finish before EOF; the final audio frame must end the input.
    private static func readFrame<T: Decodable>(_ type: T.Type, keys: Set<String>, optional: Set<String> = [], final: Bool = false) throws -> T {
        var bytes = Data()
        for _ in 0..<8_192 {
            guard let byte = try FileHandle.standardInput.read(upToCount: 1)?.first, byte != 0 else { break }
            if byte == 10 {
                if final, let extra = try FileHandle.standardInput.read(upToCount: 1), !extra.isEmpty { break }
                guard String(data: bytes, encoding: .utf8) != nil,
                      let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { break }
                let actual = Set(object.keys)
                guard keys.isSubset(of: actual), actual.isSubset(of: keys.union(optional)),
                      let frame = try? JSONDecoder().decode(type, from: bytes) else { break }
                return frame
            }
            bytes.append(byte)
        }
        throw Failure.invalidRequest
    }

    private static func preparedTake(_ output: FileHandle) async throws -> String {
        let setup = try readFrame(Setup.self, keys: ["version", "model", "modelPath"], optional: ["language"])
        guard setup.version == 2 else { throw Failure.invalidRequest }
        let hint = try setup.model.languageHint(setup.language)
        let engine = try await setup.model.prepare(from: modelDirectory(setup.modelPath), language: hint)
        try output.write(contentsOf: Data("{\"version\":2,\"ready\":true}\n".utf8))
        let audio = try readFrame(Audio.self, keys: ["version", "audioPath"], final: true)
        guard audio.version == 2 else { throw Failure.invalidRequest }
        let samples = try readSamples(audio.audioPath)
        guard samples.contains(where: { $0 != 0 }) else { return "" }
        return try await engine.transcribe(samples)
    }

    private static func transcribe(_ request: Request) async throws -> String {
        let language = try request.model.languageHint(request.language)
        let directory = try modelDirectory(request.settings["modelPath"])
        let samples = try readSamples(request.audioPath)
        guard samples.contains(where: { $0 != 0 }) else { return "" }
        let engine = try await request.model.prepare(from: directory, language: language)
        return try await engine.transcribe(samples)
    }

    private static func modelDirectory(_ modelPath: String?) throws -> URL {
        guard let modelPath, modelPath.utf8.count <= 512,
              isAbsolutePath(modelPath) else { throw Failure.modelUnavailable }
        let directory = URL(fileURLWithPath: modelPath, isDirectory: true)
        guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw Failure.modelUnavailable
        }
        return directory
    }

    private static func readSamples(_ path: String) throws -> [Float] {
        let wav = try checkedWAV(for: path)
        let samples: [Float]
        do {
            // Read and resample in memory. FluidAudio's URL transcription can create a disk-backed audio copy.
            samples = try AudioConverter().resampleAudioFile(wav)
            guard samples.allSatisfy(\.isFinite) else { throw Failure.invalidWAV }
        } catch {
            throw Failure.invalidWAV
        }
        return samples
    }

    private static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func checkedWAV(for path: String) throws -> URL {
        guard isAbsolutePath(path) else { throw Failure.invalidWAV }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard url.pathExtension.lowercased() == "wav" else { throw Failure.invalidWAV }

        let maxWAVBytes: Int64 = 24_000_000
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidWAV }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (44...maxWAVBytes).contains(info.st_size),
              let header = try? handle.read(upToCount: 12), header.count == 12,
              header.prefix(4).elementsEqual("RIFF".utf8), header.suffix(4).elementsEqual("WAVE".utf8),
              let audio = try? AVAudioFile(forReading: url),
              let format = audio.fileFormat.formatDescription.audioStreamBasicDescription,
              format.mFormatID == kAudioFormatLinearPCM, format.mBytesPerFrame > 0,
              (8_000...192_000).contains(format.mSampleRate),
              audio.length <= info.st_size / Int64(format.mBytesPerFrame),
              // Keep resampled audio within the host's maximum 16 kHz mono 16-bit take duration.
              Double(audio.length) * Double(modelSampleRate) <= Double(maxWAVBytes / 2) * format.mSampleRate
        else { throw Failure.invalidWAV }
        return url
    }
}

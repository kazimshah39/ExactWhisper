import AVFoundation
import Foundation
import Darwin

@main
struct FileSpeechChecks {
    static func main() async {
        do { try await check(Array(CommandLine.arguments.dropFirst())) }
        catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func check(_ arguments: [String]) async throws {
        guard (2...5).contains(arguments.count), arguments.count <= 3 || arguments.count == 5 else {
            throw Failure("Usage: file-speech-checks AUDIO_OR_VIDEO LANGUAGE [MODEL [PLUGIN MODEL_PATH]] (or use decode-only instead of LANGUAGE)")
        }
        let source = URL(filePath: arguments[0])
        let work = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }

        let wav = work.appending(path: "prepared.wav")
        let input = try await FileSpeechInput.open(source)
        try require(input.seconds > 0, "positive duration")
        try require(input.durationProblem(limit: 0) != nil, "size guard rejects input above the limit")
        do {
            try await input.writeWAV(to: wav, limit: 0)
            throw Failure("over-limit input was accepted")
        } catch FileInputError.tooLong { }
        try require(!FileManager.default.fileExists(atPath: wav.path), "size guard leaves no output")

        try await input.writeWAV(to: wav, limit: FileSpeechInput.appleLimit)
        let prepared = try SpeechInput.openWAV(wav)
        let format = prepared.fileFormat
        try require(format.sampleRate == 16_000 && format.channelCount == 1, "16 kHz mono WAV")
        try require(abs(Double(prepared.length) / format.sampleRate - input.seconds) < 0.25, "audio duration preserved")
        try require(try SpeechInput.hasNonzeroAudio(prepared), "nonzero signal survives decoding")
        prepared.close()

        let copy = work.appending(path: source.lastPathComponent, directoryHint: .notDirectory)
        try FileManager.default.copyItem(at: source, to: copy)
        let previous = try await FileSpeechInput.open(copy)
        let modified = try FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate] as! Date
        let writer = try FileHandle(forWritingTo: copy)
        let size = try writer.seekToEnd()
        try writer.seek(toOffset: size - 1)
        let originalByte = try FileHandle(forReadingFrom: copy)
        try originalByte.seek(toOffset: size - 1)
        let byte = try originalByte.read(upToCount: 1)?.first ?? 0
        try originalByte.close()
        try writer.write(contentsOf: Data([byte ^ 1]))
        try writer.close()
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: copy.path)
        let changed = work.appending(path: "changed.wav")
        do {
            try await previous.writeWAV(to: changed, limit: FileSpeechInput.appleLimit)
            throw Failure("same-size edit with restored modification time was accepted")
        } catch FileInputError.changed { }
        try require(!FileManager.default.fileExists(atPath: changed.path), "revision guard leaves no output")

        try FileManager.default.removeItem(at: copy)
        do {
            try await previous.writeWAV(to: changed, limit: FileSpeechInput.appleLimit)
            throw Failure("removed source was accepted")
        } catch FileInputError.changed { }

        if arguments[1] != "decode-only" {
            let model = arguments.count >= 3 ? arguments[2] : "speech"
            let language = arguments[1] == "auto" ? nil : arguments[1]
            let request = EngineRequest(audioURL: wav, model: model, language: language)
            let text: String
            if arguments.count == 5 {
                let manifest = try JSONDecoder().decode(PluginManifest.self, from: JSONSerialization.data(withJSONObject: [
                    "version": 1, "id": UUID().uuidString.lowercased(), "name": "Local QA",
                    "executable": arguments[3], "destination": NSNull(), "models": [model]
                ]))
                text = try await PluginSpeech.transcribe(request, manifest: manifest, settings: ["modelPath": arguments[4]])
            } else {
                text = try await LocalSpeech.transcribe(request)
            }
            try require(!text.isEmpty, "on-device recognition returned text")
            print("On-device engine returned \(text.count) characters (transcript not logged).")
        }
        print("File input checks passed (\(String(format: "%.1f", input.seconds)) seconds).")
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw Failure(message) }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

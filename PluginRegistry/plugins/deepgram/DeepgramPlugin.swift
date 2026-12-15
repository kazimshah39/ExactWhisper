import Foundation

/// This executable is invoked once for each approved take. No audio is kept or sent before stop.
@main
struct DeepgramPlugin {
    private struct Request: Decodable {
        struct Connection: Decodable {
            let endpoint: String
            let apiKey: String
        }

        let version: Int
        let audioPath: String
        let model: String
        let language: String?
        let settings: [String: String]
        let connection: Connection
    }

    private struct Response: Encodable {
        var version = 1
        var text: String? = nil
        var error: String? = nil
    }

    static func main() async {
        #if DEEPGRAM_LOOPBACK_TEST
        // The test-only executable is never packaged or signed by the release recipe.
        let port = CommandLine.arguments.dropFirst().first.flatMap(UInt16.init)
        let endpoint = port.flatMap { URL(string: "http://127.0.0.1:\($0)/v1/listen") }
        #else
        let endpoint = URL(string: DeepgramSpeech.destination)
        #endif
        let response = await respond(to: readRequest(), at: endpoint)
        try? FileHandle.standardOutput.write(contentsOf: response)
    }

    private static func respond(to request: Request?, at endpoint: URL?) async -> Data {
        let output: Response
        do {
            guard let request, let endpoint, request.version == 1, request.settings.isEmpty,
                  request.audioPath.hasPrefix("/"), !request.audioPath.utf8.contains(0),
                  request.connection.endpoint == DeepgramSpeech.destination,
                  let model = DeepgramSpeech.Model(rawValue: request.model) else {
                return failure("invalid_request")
            }
            let text = try await DeepgramAPI.transcribe(
                audioURL: URL(filePath: request.audioPath, directoryHint: .notDirectory), model: model,
                language: request.language, apiKey: request.connection.apiKey, endpoint: endpoint
            )
            output = Response(text: text)
        } catch let failure as DeepgramSpeech.Failure {
            output = Response(error: failure.rawValue)
        } catch {
            // Never print request data, provider errors, or errors thrown by Foundation.
            output = Response(error: "transcription_failed")
        }
        guard var line = try? JSONEncoder().encode(output), line.count < SpeechRouteSupport.maxResponseBytes else {
            return failure(DeepgramSpeech.Failure.invalidResponse.rawValue)
        }
        line.append(10)
        return line
    }

    private static func failure(_ code: String) -> Data {
        Data((#"{"version":1,"error":"\#(code)"}"# + "\n").utf8)
    }

    private static func readRequest() -> Request? {
        let limit = 16_384 // Includes the final LF and matches the host’s private connector limit.
        var wire = Data()
        do {
            while wire.count <= limit {
                guard let chunk = try FileHandle.standardInput.read(upToCount: limit + 1 - wire.count),
                      !chunk.isEmpty else { break }
                wire.append(chunk)
            }
        } catch { return nil }
        guard wire.count <= limit, wire.last == 10, !wire.dropLast().contains(10),
              String(data: wire.dropLast(), encoding: .utf8) != nil else { return nil }
        return try? JSONDecoder().decode(Request.self, from: wire.dropLast())
    }
}

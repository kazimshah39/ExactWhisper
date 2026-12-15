import Foundation

/// Deepgram’s prerecorded API takes the WAV as the body, not as multipart form data.
enum DeepgramAPI {
    typealias Failure = DeepgramSpeech.Failure
    private static let maxProviderBytes = 8 * 1024 * 1024 // Includes Deepgram’s per-word metadata.

    static func transcribe(audioURL: URL, model: DeepgramSpeech.Model, language: String?,
                           apiKey: String, endpoint: URL) async throws -> String {
        guard DeepgramSpeech.validKey(apiKey) else { throw Failure.authorization }
        guard let code = try? model.languageCode(language) else { throw Failure.rejectedAudio }
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            .init(name: "model", value: model.rawValue),
            .init(name: "language", value: code),
            .init(name: "smart_format", value: "true"),
            .init(name: "mip_opt_out", value: "true"),
        ]
        var request = URLRequest(url: parts.url!)
        request.httpMethod = "POST"
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        request.httpBody = try SpeechRouteSupport.withWAV(at: audioURL) { file, size, header in
            var body = Data(capacity: size)
            body.append(header)
            while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty {
                try Task.checkCancellation()
                guard body.count + chunk.count <= size else { throw SpeechRouteError.unreadableWAV }
                body.append(chunk)
            }
            guard body.count == size else { throw SpeechRouteError.unreadableWAV }
            return body
        }

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 55 // Leave time to reply before the host’s 60-second process deadline.
        let session = URLSession(configuration: config, delegate: RequestPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.invalidResponse }
            switch http.statusCode {
            case 200: break
            case 401: throw Failure.authorization
            case 402: throw Failure.billing
            case 403: throw Failure.modelAccess
            case 429: throw Failure.rateLimited
            case 408, 504: throw Failure.timedOut
            case 500...599: throw Failure.serviceUnavailable
            default: throw Failure.rejectedAudio
            }
            guard http.expectedContentLength <= Int64(maxProviderBytes) else { throw Failure.invalidResponse }
            var body = Data(capacity: max(0, Int(http.expectedContentLength)))
            for try await byte in stream {
                guard body.count < maxProviderBytes else { throw Failure.invalidResponse }
                body.append(byte)
            }
            let result = try? JSONDecoder().decode(Transcript.self, from: body)
            guard let text = result?.results.channels.first?.alternatives.first?.transcript,
                  text.range(of: apiKey, options: .literal) == nil else { throw Failure.invalidResponse }
            return text // A present, empty transcript is silence; an absent one is a failed reply.
        } catch {
            try Task.checkCancellation()
            if let failure = error as? Failure { throw failure }
            if (error as? URLError)?.code == .timedOut { throw Failure.timedOut }
            throw Failure.connectionFailed
        }
    }

    private struct Transcript: Decodable {
        struct Results: Decodable {
            struct Channel: Decodable {
                struct Alternative: Decodable { let transcript: String }
                let alternatives: [Alternative]
            }
            let channels: [Channel]
        }
        let results: Results
    }

    private final class RequestPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let disposition: URLSession.AuthChallengeDisposition = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                ? .performDefaultHandling : .rejectProtectionSpace
            completionHandler(disposition, nil)
        }
    }
}

import CryptoKit
import Darwin
import Foundation
import Security

struct PluginCatalogEntry: Decodable, Identifiable, Sendable {
    // Never give an installed plugin the identity of a retired built-in route.
    private static let retiredWhisperID = UUID(uuidString: "718EA428-8F3C-4A06-A00A-000000000002")!

    let id: UUID
    let name: String
    let author: String
    let summary: String
    let models: [String]
    let destination: String?
    let requirements: String
    let minimumMacOS: String
    let architecture: String
    let version: String
    let bytes: Int
    let sha256: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, author, summary, models, destination, requirements, minimumMacOS, architecture, version, bytes, sha256
    }

    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: SpeechJSONKey.self).allKeys.map(\.stringValue)
        guard Set(keys) == Set(CodingKeys.allCases.map(\.rawValue)) else { throw PluginCatalog.invalidCatalog }
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try fields.decode(String.self, forKey: .id)
        guard let id = UUID(uuidString: rawID), id.uuidString.lowercased() == rawID else { throw PluginCatalog.invalidCatalog }
        self.id = id
        name = try fields.decode(String.self, forKey: .name)
        author = try fields.decode(String.self, forKey: .author)
        summary = try fields.decode(String.self, forKey: .summary)
        models = try fields.decode([String].self, forKey: .models)
        destination = try fields.decodeIfPresent(String.self, forKey: .destination)
        requirements = try fields.decode(String.self, forKey: .requirements)
        minimumMacOS = try fields.decode(String.self, forKey: .minimumMacOS)
        architecture = try fields.decode(String.self, forKey: .architecture)
        version = try fields.decode(String.self, forKey: .version)
        bytes = try fields.decode(Int.self, forKey: .bytes)
        sha256 = try fields.decode(String.self, forKey: .sha256)
    }

    var officialPlugin: OfficialPlugin? { OfficialPlugin(rawValue: id.uuidString.lowercased()) }
    var displayName: String { officialPlugin?.displayName ?? name }
    var isOfficial: Bool { officialPlugin != nil }
    var isConfigurable: Bool { officialPlugin == .compatible }
    var isExperimentalCodex: Bool { ExperimentalCodexPlugin.matches(id: id.uuidString.lowercased(), destination: destination) }

    var identifier: String { "com.kazim.exactwhisper.plugin.\(id.uuidString.lowercased())" }
    var assetName: String { "\(id.uuidString.lowercased())-\(version)-arm64" }

    func validate() throws {
        let (major, minor, patch) = try Self.systemVersion(minimumMacOS)
        guard major >= 26, minor <= 99, patch <= 99,
              id != EngineConnection.apple.id, id != Self.retiredWhisperID,
              SpeechRouteSupport.valid(name, maxBytes: 200), SpeechRouteSupport.valid(author, maxBytes: 160),
              SpeechRouteSupport.valid(summary, maxBytes: 500), SpeechRouteSupport.valid(requirements, maxBytes: 600),
              (1...32).contains(models.count), Set(models).count == models.count,
              models.allSatisfy({ SpeechRouteSupport.valid($0, maxBytes: 200) }),
              architecture == "arm64", (1...PluginCatalog.maxBinaryBytes).contains(bytes),
              sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw PluginCatalog.invalidCatalog
        }
        _ = try Self.systemVersion(version)
        if let officialPlugin {
            guard destination == officialPlugin.destination,
                  officialPlugin == .compatible || models.allSatisfy({ officialPlugin.modelName($0) != nil }) else {
                throw PluginCatalog.invalidCatalog
            }
        }
        if let destination {
            guard destination.hasPrefix("https://"), try CompatibleAPI.validate(endpoint: destination).absoluteString == destination else {
                throw PluginCatalog.invalidCatalog
            }
        }
    }

    func canUpdate(_ installed: EngineConnection) -> Bool {
        guard let officialPlugin, installed.officialPlugin == officialPlugin,
              let current = installed.catalogVersion, let oldModels = installed.manifest?.models,
              installed.destination == destination, Set(oldModels).isSubset(of: Set(models)),
              sha256 != installed.catalogSHA256,
              let newer = try? Self.systemVersion(version), let older = try? Self.systemVersion(current) else { return false }
        return newer > older
    }

    var isCompatible: Bool {
        #if arch(arm64)
        guard let (major, minor, patch) = try? Self.systemVersion(minimumMacOS) else { return false }
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch))
        #else
        return false
        #endif
    }

    func manifest(executable: URL) throws -> PluginManifest {
        // Keep the installed manifest and its validation identical to a manual plugin's.
        let fields: [String: Any] = ["version": 1, "id": id.uuidString.lowercased(), "name": name,
            "executable": executable.path, "destination": destination as Any? ?? NSNull(), "models": models]
        return try JSONDecoder().decode(PluginManifest.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    static func systemVersion(_ value: String) throws -> (Int, Int, Int) {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ (1...4).contains($0.utf8.count) }),
              let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]), "\(a).\(b).\(c)" == value,
              min(a, b, c) >= 0 else { throw PluginCatalog.invalidCatalog }
        return (a, b, c)
    }
}

enum PluginInstallStatus: Equatable, Sendable {
    typealias Update = @MainActor @Sendable (PluginInstallStatus) -> Void

    case connecting
    case downloading(received: Int, total: Int)
    case verifying
}

struct PluginCatalog: Sendable {
    static let maxBinaryBytes = 16 * 1024 * 1024
    static let invalidCatalog = EngineError("The plugin catalog is invalid or unsupported.")
    static let issuerTeam = "FF33RHF3AX"
    private let source: URL
    private let repository: String
    private let localAssetBase: URL?

    static var configured: Self? {
        #if DEBUG
        if (Bundle.main.bundleIdentifier ?? "").hasSuffix(".qa"),
           let value = ProcessInfo.processInfo.environment["EXACTWHISPER_QA_CATALOG_PORT"],
           let port = UInt16(value), port > 0 {
            let base = URL(string: "http://127.0.0.1:\(port)")!
            return Self(source: base.appending(path: "catalog.json"), repository: "qa/exactwhisper", localAssetBase: base)
        }
        #endif
        guard let repository = Bundle.main.object(forInfoDictionaryKey: "ExactWhisperPluginRepository") as? String,
              let url = Bundle.main.object(forInfoDictionaryKey: "ExactWhisperPluginCatalogURL") as? String,
              let source = URL(string: url) else { return nil }
        return Self(source: source, repository: repository)
    }

    init?(source: URL, repository: String) {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            (1...100).contains(part.utf8.count) && part != "." && part != ".." &&
                part.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) })
        }), Self.isHTTPS(source), source.query == nil, source.path.hasSuffix("/catalog-v1.json") else { return nil }
        self.init(source: source, repository: repository, localAssetBase: nil)
    }

    private init(source: URL, repository: String, localAssetBase: URL?) {
        self.source = source
        self.repository = repository
        self.localAssetBase = localAssetBase
    }

    func entries() async throws -> [PluginCatalogEntry] {
        let data = try await fetch(source, limit: 256 * 1024)
        return try Self.decode(data).filter(\.isCompatible)
    }

    static func decode(_ data: Data) throws -> [PluginCatalogEntry] {
        struct Feed: Decodable {
            let schemaVersion: Int
            let plugins: [PluginCatalogEntry]
            // Older app versions ignore this field and keep their existing Discover listings.
            let hostPlugins: [PluginCatalogEntry]?
        }
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        let hostPlugins = feed.hostPlugins ?? []
        let all = feed.plugins + hostPlugins
        guard feed.schemaVersion == 1, all.count <= 100,
              Set(all.map(\.id)).count == all.count else { throw invalidCatalog }
        let supported = feed.plugins + hostPlugins.filter { $0.officialPlugin == .deepgram }
        for entry in supported { try entry.validate() }
        return supported
    }

    func verifiedArtifact(for entry: PluginCatalogEntry, onStatus: PluginInstallStatus.Update? = nil) async throws -> Data {
        try entry.validate()
        guard entry.isCompatible else { throw EngineError("This plugin is not compatible with this Mac.") }
        try Task.checkCancellation()
        await onStatus?(.connecting)
        let data = try await fetch(assetURL(for: entry), limit: entry.bytes, isAsset: true, onStatus: onStatus)
        try Task.checkCancellation()
        await onStatus?(.verifying) // Covers the artifact checks and the signature check before installation.
        try Task.checkCancellation()
        // MH_MAGIC_64, CPU_TYPE_ARM64 and MH_EXECUTE in a thin little-endian Mach-O.
        guard data.count == entry.bytes, data.count >= 32,
              data.prefix(8).elementsEqual([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1]),
              data[12..<16].elementsEqual([2, 0, 0, 0]),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == entry.sha256 else {
            throw EngineError("The plugin download failed verification. Nothing was installed.")
        }
        return data
    }

    func assetURL(for entry: PluginCatalogEntry) -> URL {
        let subpath = "/releases/download/plugin-\(entry.id.uuidString.lowercased())-v\(entry.version)/\(entry.assetName)"
        if let localAssetBase { return localAssetBase.appending(path: String(subpath.dropFirst())) }
        return URL(string: "https://github.com/\(repository)\(subpath)")!
    }

    static func allowsAssetRedirect(from: URL?, original: URL, to: URL) -> Bool {
        from == original && isHTTPS(to) && to.host?.lowercased() == "release-assets.githubusercontent.com" &&
            (to.path.hasPrefix("/github-production-release-asset/") ||
             to.path.hasPrefix("/github-production-release-asset-"))
    }

    private static func isHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host != nil && (url.port == nil || url.port == 443) &&
            url.user == nil && url.password == nil && url.fragment == nil
    }

    private func fetch(_ url: URL, limit: Int, isAsset: Bool = false,
                       onStatus: PluginInstallStatus.Update? = nil) async throws -> Data {
        try Task.checkCancellation()
        let policy = CatalogNetwork(original: url, allowAssetRedirect: isAsset && localAssetBase == nil)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        // Keep a short stall timeout, but allow a slow link to finish a verified package.
        config.timeoutIntervalForResource = isAsset ? 180 : 60
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: policy, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.expectedContentLength <= Int64(limit) else {
            throw EngineError(isAsset ? "The plugin download failed or exceeded its published size." : "The plugin catalog is unavailable.")
        }
        try Task.checkCancellation()
        await onStatus?(.downloading(received: 0, total: limit))
        let clock = ContinuousClock()
        var lastUpdate = clock.now
        var lastReceived = 0
        var data = Data(capacity: max(0, Int(response.expectedContentLength)))
        for try await byte in stream {
            guard data.count < limit else { throw EngineError("The plugin download exceeded its published size limit.") }
            data.append(byte)
            // Check the clock at byte intervals rather than for every byte. Publish the final count at EOF.
            if let onStatus, data.count < limit, data.count.isMultiple(of: 4096),
               clock.now - lastUpdate >= .milliseconds(200) {
                try Task.checkCancellation()
                await onStatus(.downloading(received: data.count, total: limit))
                lastReceived = data.count
                lastUpdate = clock.now
            }
        }
        try Task.checkCancellation()
        if data.count != lastReceived { await onStatus?(.downloading(received: data.count, total: limit)) }
        return data
    }
}

private final class CatalogNetwork: NSObject, URLSessionTaskDelegate {
    let original: URL
    let allowAssetRedirect: Bool

    init(original: URL, allowAssetRedirect: Bool) {
        self.original = original
        self.allowAssetRedirect = allowAssetRedirect
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = allowAssetRedirect && request.url.map { PluginCatalog.allowsAssetRedirect(from: response.url, original: original, to: $0) } == true
        completionHandler(allowed ? request : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }
}

struct ManagedPluginFiles {
    let root: URL

    func executable(for connectionID: UUID) -> URL {
        root.appending(path: "Plugins/Catalog/\(connectionID.uuidString.lowercased())/plugin")
    }

    private func revision(for connectionID: UUID, digest: String) -> URL? {
        guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return executable(for: connectionID).deletingLastPathComponent().appending(path: "plugin-\(digest)")
    }

    func stage(_ data: Data, entry: PluginCatalogEntry, connectionID: UUID, updating: Bool = false) throws -> PluginManifest {
        let original = executable(for: connectionID)
        guard let revision = revision(for: connectionID, digest: entry.sha256) else { throw PluginCatalog.invalidCatalog }
        let final = updating ? revision : original
        let directory = final.deletingLastPathComponent()
        let catalogDirectory = directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: catalogDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard owns(catalogDirectory) else { throw EngineError("The catalog folder is not an app-owned folder.") }
        let temporary = catalogDirectory.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let binary = temporary.appending(path: "plugin")
        try data.write(to: binary)
        try Self.verify(binary, identifier: entry.identifier)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: binary.path)
        let manifest = try entry.manifest(executable: final)
        if updating {
            // A separate revision lets settings atomically switch the manifest and digest together.
            // The old executable stays usable if saving settings fails or the app quits early.
            guard owns(directory), owns(final), rename(binary.path, final.path) == 0 else {
                throw EngineError("The new plugin could not be saved. The existing version is unchanged.")
            }
        } else {
            try FileManager.default.moveItem(at: temporary, to: directory)
        }
        return manifest
    }

    func verifiedOfficialExecutable(_ plugin: OfficialPlugin, installed: EngineConnection) throws -> URL {
        guard installed.officialPlugin == plugin, let manifest = installed.manifest,
              let digest = installed.catalogSHA256, let path = managedPath(connectionID: installed.id, manifest: manifest, digest: digest),
              owns(path),
              let size = try? path.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              size.isRegularFile == true, let bytes = size.fileSize, (1...PluginCatalog.maxBinaryBytes).contains(bytes),
              let payload = try? Data(contentsOf: path), payload.count == bytes,
              SHA256.hash(data: payload).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw EngineError("The installed plugin is missing or has changed. Reinstall it from Discover.")
        }
        try Self.verifyInstalled(path, pluginID: plugin.rawValue)
        return path
    }

    func remove(connectionID: UUID, manifest: PluginManifest, digest: String? = nil) throws {
        guard let path = managedPath(connectionID: connectionID, manifest: manifest, digest: digest),
              owns(path.deletingLastPathComponent()), owns(path) else {
            throw EngineError("The installed file is outside ExactWhisper’s catalog storage and was not removed.")
        }
        let directory = path.deletingLastPathComponent()
        // Never recursively delete arbitrary contents, even if the file path has become a directory.
        if unlink(path.path) != 0, errno != ENOENT {
            throw EngineError("The managed executable could not be deleted.")
        }
        _ = rmdir(directory.path) // Only succeeds for an empty directory.
    }

    private func managedPath(connectionID: UUID, manifest: PluginManifest, digest: String?) -> URL? {
        let original = executable(for: connectionID)
        if original.path == manifest.executable { return original }
        guard let digest, let revision = revision(for: connectionID, digest: digest),
              revision.path == manifest.executable else { return nil }
        return revision
    }

    private func owns(_ path: URL) -> Bool {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        let candidate = path.standardizedFileURL.path
        guard candidate == rootPath + "/Plugins/Catalog" || candidate.hasPrefix(rootPath + "/Plugins/Catalog/") else { return false }
        let relative = candidate.dropFirst(rootPath.count)
        return path.resolvingSymlinksInPath().standardizedFileURL.path == base + relative
    }

    static func verifyInstalled(_ executable: URL, pluginID: String) throws {
        // Previously installed bytes already have a pinned digest and publisher team.
        // Discover requires the current identifier for all new installs.
        do { try verify(executable, identifier: "com.kazim.exactwhisper.plugin.\(pluginID)") }
        catch { try verify(executable, identifier: LegacyIdentity.pluginIdentifier(pluginID)) }
    }

    static func verify(_ executable: URL, identifier: String) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        // Developer ID Application certificate, expected team and identifier, and a valid signature.
        let rule = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(PluginCatalog.issuerTeam)\" and identifier \"\(identifier)\""
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw EngineError("The plugin’s publisher signature could not be verified. Nothing was installed.")
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any], let signingFlags = dictionary[kSecCodeInfoFlags as String] as? NSNumber,
              signingFlags.uint32Value & 0x10000 != 0 else {
            throw EngineError("The plugin was not signed with hardened runtime. Nothing was installed.")
        }
    }
}

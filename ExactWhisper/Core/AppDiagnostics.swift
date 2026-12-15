import Foundation
import OSLog

/// Local, bounded diagnostics. Pass decision codes and state, not raw errors or request payloads.
final class AppDiagnostics: @unchecked Sendable {
    enum Mode: String, Sendable { case off, standard, includeTranscripts }
    enum Category: String, Sendable {
        case app, settings, shortcut, dictation, microphone, paste, indicator, speech, file, recovery, history, dictionary, plugins, models, network
    }

    static let preferenceKey = "debugLoggingMode"
    static let shared = AppDiagnostics(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.kazim.exactwhisper", isDirectory: true)
        .appendingPathComponent("Logs", isDirectory: true), mode: Bundle.main.bundleIdentifier == nil ? .off : savedMode)
    static var savedMode: Mode {
        #if DEBUG
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Mode.init(rawValue:)) ?? .standard
        #else
        .off
        #endif
    }
    @TaskLocal static var operation: UUID?

    let directory: URL
    private let runID = UUID()
    private let queue = DispatchQueue(label: "ExactWhisper.Diagnostics", qos: .utility)
    private let lock = NSLock()
    private var mode: Mode // guarded by lock; queue submissions are ordered under the same lock
    private var pending = 0
    private var dropped = 0
    private let maximumPending = 512
    private let maximumBytes: UInt64
    private let archiveCount: Int
    // The properties below are used only on the writer queue.
    private let encoder = JSONEncoder()
    private var directoryReady = false
    private var reportedError = false
    private var writeRetryAt: ContinuousClock.Instant?
    private let fallback = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.kazim.exactwhisper", category: "Diagnostics")

    private struct Entry: Encodable, Sendable {
        let time: Date
        let run: UUID
        let operation: UUID?
        let category: Category.RawValue
        let event: String
        let fields: [String: String]
        let transcript: String?
        let transcriptTruncated: Bool?
        let droppedBefore: Int?
    }

    init(directory: URL, mode: Mode, maximumBytes: UInt64 = 2 * 1_048_576, archiveCount: Int = 4) {
        precondition(maximumBytes > 0 && archiveCount >= 0)
        self.directory = directory
        self.mode = mode
        self.maximumBytes = maximumBytes
        self.archiveCount = archiveCount
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(format.format(date))
        }
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    var isEnabled: Bool { lock.withLock { mode != .off } }

    static func setMode(_ mode: Mode) {
        #if DEBUG
        shared.setMode(mode)
        UserDefaults.standard.set(mode.rawValue, forKey: preferenceKey)
        #endif
    }

    func setMode(_ value: Mode) {
        lock.withLock {
            mode = value
            if value == .off { dropped = 0 }
        }
        // Already accepted entries can finish on the writer queue. Reject all new entries when off.
        if value != .off { record(.settings, "logging.mode", ["mode": value.rawValue]) }
    }

    static func log(_ category: Category, _ event: StaticString,
                    _ fields: @autoclosure () -> [String: String] = [:],
                    transcript: @autoclosure () -> String? = nil) {
        shared.record(category, event, fields(), transcript: transcript())
    }

    func record(_ category: Category, _ event: StaticString,
                _ fields: @autoclosure () -> [String: String] = [:],
                transcript: @autoclosure () -> String? = nil) {
        lock.withLock {
            guard mode != .off else { return }
            guard pending < maximumPending else { dropped += 1; return }
            let excerpt = mode == .includeTranscripts ? transcript().map { Array($0.utf8.prefix(4_097)) } : nil
            let clip = excerpt.map { bytes in
                var end = min(4_096, bytes.count)
                // If the first excluded byte continues a UTF-8 character, leave that character out.
                if end < bytes.count {
                    while end > 0 && bytes[end] & 0xC0 == 0x80 { end -= 1 }
                }
                return String(decoding: bytes.prefix(end), as: UTF8.self)
            }
            let entry = Entry(time: .now, run: runID, operation: Self.operation, category: category.rawValue,
                event: event.description, fields: fields(), transcript: clip,
                transcriptTruncated: excerpt.map { $0.count > 4_096 }, droppedBefore: dropped == 0 ? nil : dropped)
            dropped = 0
            pending += 1
            queue.async { [self] in
                defer { lock.withLock { pending -= 1 } }
                write(entry)
            }
        }
    }

    /// Used at normal quit and in tests, never from the hotkey or paste path.
    func flush() { queue.sync {} }

    func waitForWrites() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    static func failure(_ error: any Error) -> [String: String] {
        if error is CancellationError { return ["error": "cancelled"] }
        let failure = error as NSError
        return ["errorType": String(describing: type(of: error)), "domain": failure.domain, "code": String(failure.code)]
    }

    private func logURL(_ index: Int) -> URL {
        directory.appendingPathComponent(index == 0 ? "ExactWhisper.jsonl" : "ExactWhisper.\(index).jsonl")
    }

    private func write(_ entry: Entry) {
        guard writeRetryAt.map({ ContinuousClock.now >= $0 }) ?? true else { return }
        do {
            if !directoryReady {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                var folder = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? folder.setResourceValues(values)
                directoryReady = true
            }
            var line = try encoder.encode(entry)
            line.append(0x0a)
            guard line.count <= maximumBytes else { return }
            let active = logURL(0)
            let files = FileManager.default
            if files.fileExists(atPath: active.path) {
                let bytes = (try files.attributesOfItem(atPath: active.path)[.size] as? NSNumber)?.uint64Value ?? 0
                if bytes > maximumBytes - UInt64(line.count) { try rotate() }
            }
            if !files.fileExists(atPath: active.path) {
                guard files.createFile(atPath: active.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            let file = try FileHandle(forWritingTo: active)
            defer { try? file.close() }
            let offset = try file.seekToEnd()
            do { try file.write(contentsOf: line) }
            catch {
                // Keep the next entry parseable even if the OS accepted only part of this line.
                try? file.truncate(atOffset: offset)
                throw error
            }
            reportedError = false
            writeRetryAt = nil
        } catch {
            directoryReady = false
            writeRetryAt = ContinuousClock.now + .seconds(10)
            if !reportedError {
                fallback.error("Could not write local diagnostics (code \((error as NSError).code)). Will retry.")
                reportedError = true
            }
        }
    }

    private func rotate() throws {
        let files = FileManager.default
        let oldest = logURL(archiveCount)
        if files.fileExists(atPath: oldest.path) { try files.removeItem(at: oldest) }
        guard archiveCount > 0 else { return }
        for index in stride(from: archiveCount - 1, through: 0, by: -1) {
            let source = logURL(index)
            if files.fileExists(atPath: source.path) {
                try files.moveItem(at: source, to: logURL(index + 1))
            }
        }
    }
}

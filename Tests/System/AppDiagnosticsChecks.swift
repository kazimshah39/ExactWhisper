import Foundation

@main
struct AppDiagnosticsChecks {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ExactWhisper-logs-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Logs", isDirectory: true)
        let logfile = folder.appendingPathComponent("ExactWhisper.jsonl")
        let writer = AppDiagnostics(directory: folder, mode: .off)

        writer.record(.app, "off.startup", ["shouldNotEvaluate": failIfEvaluated()], transcript: failIfEvaluated())
        writer.flush()
        precondition(!FileManager.default.fileExists(atPath: folder.path))

        writer.setMode(.standard)
        let operation = UUID()
        AppDiagnostics.$operation.withValue(operation) {
            writer.record(.paste, "target.rejected", ["reason": "secureInput"], transcript: failIfEvaluated())
        }
        writer.setMode(.includeTranscripts)
        writer.record(.dictation, "result.ready", transcript: "first line\nsecond line")
        writer.record(.file, "largeTranscript", transcript: "x" + String(repeating: "🙂", count: 2_000))
        writer.setMode(.standard)
        writer.record(.dictation, "noMoreTranscripts", transcript: failIfEvaluated())
        writer.setMode(.off)
        writer.record(.app, "off.shutdown", ["shouldNotEvaluate": failIfEvaluated()])
        await writer.waitForWrites()

        let records = try read(logfile)
        let byEvent = Dictionary(grouping: records, by: { $0["event"] as? String ?? "" })
        precondition(byEvent["off.startup"] == nil && byEvent["off.shutdown"] == nil)
        let rejected = byEvent["target.rejected"]?.first
        precondition(rejected?["operation"] as? String == operation.uuidString)
        precondition(rejected?["transcript"] == nil && (rejected?["fields"] as? [String: String])?["reason"] == "secureInput")
        precondition(byEvent["result.ready"]?.first?["transcript"] as? String == "first line\nsecond line")
        let large = byEvent["largeTranscript"]?.first
        precondition(large?["transcriptTruncated"] as? Bool == true)
        precondition((large?["transcript"] as? String)?.utf8.count == 4_093)
        precondition((large?["time"] as? String)?.range(of: #"\.\d{3}Z$"#, options: .regularExpression) != nil)
        precondition(byEvent["noMoreTranscripts"]?.first?["transcript"] == nil)
        let permissions = try FileManager.default.attributesOfItem(atPath: logfile.path)[.posixPermissions] as? NSNumber
        precondition(permissions?.intValue == 0o600)

        let rotating = root.appendingPathComponent("Rotation", isDirectory: true)
        let cap: UInt64 = 640
        let first = AppDiagnostics(directory: rotating, mode: .standard, maximumBytes: cap, archiveCount: 2)
        for index in 0..<12 { first.record(.shortcut, "rotation", ["index": String(index)]) }
        first.flush()
        // Restart tracking with an existing active log and an existing set of archives.
        let next = AppDiagnostics(directory: rotating, mode: .standard, maximumBytes: cap, archiveCount: 2)
        await withTaskGroup(of: Void.self) { group in
            for index in 12..<40 { group.addTask { next.record(.shortcut, "rotation", ["index": String(index)]) } }
        }
        next.record(.app, "rotation.final")
        next.flush()
        let files = try FileManager.default.contentsOfDirectory(at: rotating, includingPropertiesForKeys: [.fileSizeKey])
        precondition(files.count == 3)
        for file in files {
            let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let entries = try read(file)
            precondition(bytes > 0 && UInt64(bytes) <= cap && !entries.isEmpty)
        }
        let final = try read(rotating.appendingPathComponent("ExactWhisper.jsonl")).last
        precondition(final?["event"] as? String == "rotation.final")

        // A regular file where the log directory should be must not crash or touch that file.
        let blocked = root.appendingPathComponent("Unwritable")
        let sentinel = Data("sentinel".utf8)
        try sentinel.write(to: blocked)
        let unavailable = AppDiagnostics(directory: blocked, mode: .standard)
        unavailable.record(.app, "write.failed")
        unavailable.flush()
        let unchanged = try Data(contentsOf: blocked)
        precondition(unchanged == sentinel)

        print("Diagnostics checks passed: off, transcript opt-in, IDs, size cap, concurrent rotation, restart, write failure.")
    }

    private static func read(_ file: URL) throws -> [[String: Any]] {
        try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { line in
            try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        }
    }

    private static func failIfEvaluated() -> String { preconditionFailure("Disabled data was evaluated") }
}

import Foundation

@main @MainActor
struct DictationHistoryChecks {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("exactwhisper-history-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("History", isDirectory: true)
        let file = folder.appendingPathComponent("History.json")
        let now = Date.now
        let old = now.addingTimeInterval(-2 * 86_400)
        let history = DictationHistory(folder: folder)
        history.refresh(now: old)
        precondition(history.retention == .week && history.entries.isEmpty && history.message == nil)
        precondition(!fm.fileExists(atPath: file.path))
        history.record("", now: old)
        precondition(!fm.fileExists(atPath: file.path))
        history.record("Two days ago", now: old)
        history.record("Exact text\nwith a second line.", engine: "Apple Speech · Standard", now: now)
        precondition(history.message == nil)
        let info = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        precondition(info.isExcludedFromBackup == true)
        let permissions = try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
        precondition(permissions?.intValue == 0o700)

        let reopened = DictationHistory(folder: folder)
        reopened.refresh(now: now)
        precondition(reopened.entries == history.entries)
        precondition(reopened.entries.map(\.engine) == ["Apple Speech · Standard", nil])
        reopened.setRetention(.day, now: now)
        precondition(reopened.retention == .day && reopened.entries.map(\.text) == ["Exact text\nwith a second line."])
        reopened.setRetention(.month, now: now)
        precondition(reopened.entries.count == 1)
        for index in 1...21 { reopened.record("Dictation \(index)", now: now) }
        precondition(reopened.entries.map(\.text) == (2...21).reversed().map { "Dictation \($0)" })
        reopened.delete(reopened.entries[0].id, now: now)
        let afterDelete = DictationHistory(folder: folder)
        afterDelete.refresh(now: now)
        precondition(afterDelete.retention == .month && afterDelete.entries == reopened.entries)
        precondition(afterDelete.entries.count == 19 && afterDelete.entries.first?.text == "Dictation 20")
        afterDelete.clear(now: now)
        let afterClear = DictationHistory(folder: folder)
        afterClear.refresh(now: now)
        precondition(afterClear.entries.isEmpty && afterClear.retention == .month)

        afterClear.record("Expires in 30 days", now: now)
        let cutoff = now.addingTimeInterval(30 * 86_400)
        let atExpiry = DictationHistory(folder: folder)
        atExpiry.refresh(now: cutoff)
        precondition(atExpiry.entries.isEmpty && atExpiry.message == nil)
        let afterExpiry = DictationHistory(folder: folder)
        afterExpiry.refresh(now: now)
        precondition(afterExpiry.entries.isEmpty, "Expiry must remove the text from disk")

        let invalid = Data("invalid json".utf8)
        try invalid.write(to: file, options: .atomic)
        let corrupt = DictationHistory(folder: folder)
        corrupt.refresh(now: now)
        corrupt.record("Don’t overwrite unreadable data", now: now)
        let unchanged = try Data(contentsOf: file)
        precondition(corrupt.message != nil && corrupt.entries.isEmpty && unchanged == invalid)

        let blockedFolder = root.appendingPathComponent("Blocked", isDirectory: true)
        let blocked = DictationHistory(folder: blockedFolder)
        blocked.refresh(now: now)
        try invalid.write(to: blockedFolder)
        blocked.record("Can’t write", now: now)
        precondition(blocked.message != nil && blocked.entries.isEmpty)
        let liveFolder = root.appendingPathComponent("Live", isDirectory: true)
        let live = DictationHistory(folder: liveFolder)
        live.setRetention(.day)
        let almostOneDay = Date.now.addingTimeInterval(-86_400 + 0.4)
        live.record("Expires while running", now: almostOneDay)
        live.refresh()
        precondition(live.entries.count == 1)
        for _ in 0..<40 where !live.entries.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(live.entries.isEmpty && live.message == nil)
        checkSearch(in: root, now: now)
        print("History checks passed: restart, retention, expiry, limit, deletion, local storage, failed writes, and search previews.")
    }

    private static func checkSearch(in root: URL, now: Date) {
        let history = DictationHistory(folder: root.appendingPathComponent("Search"))
        let expired = "Café expired"
        history.record(expired, now: now.addingTimeInterval(-2 * 86_400))
        history.record("Short café note", now: now)
        let long = String(repeating: "Earlier text\n", count: 30) + "🙂 **Café menu**\n" +
            String(repeating: "Later text ", count: 30)
        history.record(long, engine: "Demo Speech Server · whisper-1", now: now)
        history.record("Unrelated", now: now)

        let matches = history.searchResults(for: "  CAFE\n")
        precondition(matches.map(\.entry.text) == [long, "Short café note", expired])
        guard let preview = matches.first?.textMatch else { preconditionFailure("Missing long-text preview") }
        let plain = String(preview.characters)
        precondition(plain.hasPrefix("…") && plain.hasSuffix("…") && !plain.contains("\n"))
        precondition(plain.contains("🙂 **Café menu**"), "Preview must preserve literal text and Unicode")
        precondition(emphasized(in: preview) == ["Café"])
        precondition(history.searchResults(for: "cafe menu").map(\.entry.text) == [long])

        let model = history.searchResults(for: "WHISPER-1")
        precondition(model.count == 1 && model[0].entry.text == long && model[0].textMatch == nil)
        precondition(model[0].engineMatch.map { emphasized(in: $0) } == ["whisper-1"])
        precondition(history.searchResults(for: "no match").isEmpty)
        precondition(history.searchResults(for: " \n ").map(\.entry) == history.entries)

        let longQuery = String(repeating: "a", count: 200)
        history.record(longQuery, now: now)
        let capped = history.searchResults(for: longQuery).first?.textMatch
        precondition(capped.map { String($0.characters) } == String(repeating: "a", count: 96) + "…")

        history.setRetention(.day, now: now)
        precondition(history.searchResults(for: "cafe").map(\.entry.text) == [long, "Short café note"])
        history.delete(matches[0].id, now: now)
        precondition(history.searchResults(for: "cafe").map(\.entry.text) == ["Short café note"])
        history.clear(now: now)
        precondition(history.searchResults(for: "cafe").isEmpty && history.entries.isEmpty)
    }

    private static func emphasized(in preview: AttributedString) -> [String] {
        preview.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(preview[$0.range].characters) }
    }
}

import Foundation
import Observation

@MainActor @Observable
final class DictationHistory {
    enum Retention: Int, Codable, CaseIterable, Identifiable {
        case day = 1, week = 7, month = 30

        var id: Self { self }
        var label: String { self == .day ? "1 day" : "\(rawValue) days" }
        func expiration(of date: Date) -> Date { date.addingTimeInterval(Double(rawValue) * 86_400) }
    }

    struct Entry: Codable, Equatable, Identifiable {
        let id: UUID
        let createdAt: Date
        let text: String
        let engine: String?
    }

    struct SearchResult: Identifiable {
        let entry: Entry
        var textMatch: AttributedString? = nil
        var engineMatch: AttributedString? = nil

        var id: Entry.ID { entry.id }
    }

    private struct Snapshot: Codable, Equatable {
        var retention: Retention = .week
        var entries: [Entry] = []

        mutating func prune(at now: Date) {
            entries.removeAll { retention.expiration(of: $0.createdAt) <= now }
            if entries.count > 20 { entries.removeLast(entries.count - 20) }
        }
    }

    private static let maxFileBytes = 32 * 1024 * 1024
    private let folder: URL
    private var file: URL { folder.appendingPathComponent("History.json") }
    @ObservationIgnored private var saved: Snapshot?
    @ObservationIgnored private var expirationTask: Task<Void, Never>?

    private(set) var entries: [Entry] = []
    private(set) var retention: Retention = .week
    private(set) var message: String?

    init(folder: URL) { self.folder = folder }

    deinit { expirationTask?.cancel() }

    func searchResults(for search: String) -> [SearchResult] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries.map { SearchResult(entry: $0) } }
        return entries.compactMap { entry in
            let textMatch = Self.matchPreview(in: entry.text, for: query, leadingContext: 24)
            let engineMatch = entry.engine.flatMap { Self.matchPreview(in: $0, for: query, leadingContext: 12) }
            guard textMatch != nil || engineMatch != nil else { return nil }
            return SearchResult(entry: entry, textMatch: textMatch, engineMatch: engineMatch)
        }
    }

    private static func matchPreview(in text: String, for query: String, leadingContext: Int) -> AttributedString? {
        guard let match = text.localizedStandardRange(of: query) else { return nil }
        let start = text.index(match.lowerBound, offsetBy: -leadingContext, limitedBy: text.startIndex) ?? text.startIndex
        let matchEnd = text.index(match.lowerBound, offsetBy: 96, limitedBy: match.upperBound) ?? match.upperBound
        let end = matchEnd < match.upperBound ? matchEnd :
            (text.index(matchEnd, offsetBy: 72, limitedBy: text.endIndex) ?? text.endIndex)

        // Make a compact excerpt without changing the saved text or treating it as Markdown.
        func plain(_ slice: Substring) -> String {
            String(slice.map { $0.isWhitespace ? " " : $0 })
        }

        var preview = AttributedString((start == text.startIndex ? "" : "…") + plain(text[start..<match.lowerBound]))
        var emphasis = AttributedString(plain(text[match.lowerBound..<matchEnd]))
        emphasis.inlinePresentationIntent = .stronglyEmphasized
        preview += emphasis
        preview += AttributedString(plain(text[matchEnd..<end]) + (end == text.endIndex ? "" : "…"))
        return preview
    }

    func refresh(now: Date = .now) {
        change(now: now, failure: "History couldn’t be updated.") { _ in }
    }

    func record(_ text: String, engine: String? = nil, now: Date = .now) {
        guard !text.isEmpty else { return }
        change(now: now, failure: "This dictation couldn’t be saved to History.") {
            $0.entries.insert(Entry(id: UUID(), createdAt: now, text: text, engine: engine), at: 0)
        }
    }

    func setRetention(_ value: Retention, now: Date = .now) {
        change(now: now, failure: "The history setting couldn’t be saved.") { $0.retention = value }
    }

    func delete(_ id: UUID, now: Date = .now) {
        change(now: now, failure: "This dictation couldn’t be deleted.") { $0.entries.removeAll { $0.id == id } }
    }

    func clear(now: Date = .now) {
        change(now: now, failure: "History couldn’t be cleared.") { $0.entries.removeAll() }
    }

    private func change(now: Date, failure: String, _ update: (inout Snapshot) -> Void) {
        do {
            let current = try saved ?? load()
            saved = current
            var next = current
            next.prune(at: now)
            update(&next)
            next.prune(at: now)
            if next != current {
                try save(next)
                AppDiagnostics.log(.history, "store.saved", ["count": String(next.entries.count), "previousCount": String(current.entries.count),
                    "retentionDays": String(next.retention.rawValue)])
            }
            saved = next
            entries = next.entries
            retention = next.retention
            message = nil
        } catch {
            AppDiagnostics.log(.history, "store.failed", AppDiagnostics.failure(error))
            // Never present expired text or replace an unreadable history file.
            if var current = saved {
                current.prune(at: now)
                entries = current.entries
                retention = current.retention
            }
            message = failure
        }
        scheduleExpiration(now: now)
    }

    private func scheduleExpiration(now: Date) {
        expirationTask?.cancel()
        guard let saved, let deadline = saved.entries.map({ saved.retention.expiration(of: $0.createdAt) }).min() else { return }
        let delay = max(message == nil ? 0.05 : 60, deadline.timeIntervalSince(now))
        expirationTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.refresh()
        }
    }

    private func load() throws -> Snapshot {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.maxFileBytes + 1) ?? Data()
            guard data.count <= Self.maxFileBytes else { throw CocoaError(.fileReadTooLarge) }
            return try JSONDecoder().decode(Snapshot.self, from: data)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            return Snapshot()
        }
    }

    private func save(_ snapshot: Snapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= Self.maxFileBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        var directory = folder
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try data.write(to: file, options: .atomic)
    }
}

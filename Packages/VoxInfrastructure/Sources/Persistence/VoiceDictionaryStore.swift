import Foundation

/// A single user-approved correction retained in the app sandbox.
public struct VoiceDictionaryEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let source: String
    public let replacement: String
    public let occurrences: Int
    public let updatedAt: Date

    public init(
        id: UUID = UUID(),
        source: String,
        replacement: String,
        occurrences: Int = 1,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.source = source
        self.replacement = replacement
        self.occurrences = occurrences
        self.updatedAt = updatedAt
    }
}

public protocol VoiceDictionaryRepository: Sendable {
    func entries() async -> [VoiceDictionaryEntry]
    func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry
    func remove(id: UUID) async
    func suppress(source: String) async
    func isSuppressed(source: String) async -> Bool
    func topMatches(in text: String, limit: Int) async -> [VoiceDictionaryEntry]
    func clear() async
}

/// Small, actor-isolated JSON store. It never logs or emits dictionary contents.
public actor VoiceDictionaryStore: VoiceDictionaryRepository {
    public static let shared = VoiceDictionaryStore()

    private let fileURL: URL?
    private var loaded = false
    private var values: [VoiceDictionaryEntry] = []
    private var suppressed: Set<String> = []

    public init() {
        self.fileURL = Self.defaultURL()
    }

    public init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    public func entries() async -> [VoiceDictionaryEntry] {
        await loadIfNeeded()
        return values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry {
        await loadIfNeeded()
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = values.firstIndex(where: { $0.source == normalizedSource && $0.replacement == normalizedReplacement }) {
            let old = values[index]
            let updated = VoiceDictionaryEntry(id: old.id, source: old.source, replacement: old.replacement,
                                               occurrences: old.occurrences + 1, updatedAt: Date())
            values[index] = updated
            await persist()
            return updated
        }
        let entry = VoiceDictionaryEntry(source: normalizedSource, replacement: normalizedReplacement)
        values.append(entry)
        await persist()
        return entry
    }

    public func remove(id: UUID) async {
        await loadIfNeeded()
        values.removeAll { $0.id == id }
        await persist()
    }

    public func suppress(source: String) async {
        await loadIfNeeded()
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSource.isEmpty else { return }
        suppressed.insert(normalizedSource)
        values.removeAll { $0.source == normalizedSource }
        await persist()
    }

    public func isSuppressed(source: String) async -> Bool {
        await loadIfNeeded()
        return suppressed.contains(source)
    }

    public func clear() async {
        values.removeAll()
        suppressed.removeAll()
        loaded = true
        guard let fileURL else { return }
        do {
            try await persist(to: fileURL)
        } catch {
            // Keep cleared state authoritative and remove stale persisted content when possible.
            try? FileManager.default.removeItem(at: fileURL)
            loaded = true
        }
    }

    public func topMatches(in text: String, limit: Int = 12) async -> [VoiceDictionaryEntry] {
        await loadIfNeeded()
        let boundedLimit = max(0, min(limit, 12))
        return values
            .filter { entry in
                guard !entry.source.isEmpty, !entry.replacement.isEmpty,
                      entry.occurrences >= 2, text.localizedCaseInsensitiveContains(entry.source) else { return false }
                let competing = values.filter {
                    $0.source.caseInsensitiveCompare(entry.source) == .orderedSame
                        && $0.replacement != entry.replacement && $0.occurrences >= entry.occurrences
                }
                guard !competing.isEmpty else { return true }
                return competing.allSatisfy {
                    ($0.occurrences, $0.replacement) < (entry.occurrences, entry.replacement)
                }
            }
            .sorted { ($0.source.count, $0.updatedAt) > ($1.source.count, $1.updatedAt) }
            .prefix(boundedLimit)
            .map { $0 }
    }

    private func loadIfNeeded() async {
        guard !loaded else { return }
        loaded = true
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        values = payload.entries.filter {
            !$0.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        suppressed = Set(payload.suppressed.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    private func persist() async {
        guard let fileURL else { return }
        do { try await persist(to: fileURL) } catch { }
    }

    private func persist(to fileURL: URL) async throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Payload(entries: values, suppressed: Array(suppressed).sorted()))
        try data.write(to: fileURL, options: .atomic)
    }

    private struct Payload: Codable {
        let entries: [VoiceDictionaryEntry]
        let suppressed: [String]
    }

    private static func defaultURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VoxPocket", isDirectory: true)
            .appendingPathComponent("voice-dictionary.json", isDirectory: false)
    }
}

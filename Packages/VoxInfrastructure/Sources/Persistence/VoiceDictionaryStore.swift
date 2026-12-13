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

public protocol VoiceDictionaryMatchingPolicy: Sendable {
    func topMatches(in text: String, entries: [VoiceDictionaryEntry], limit: Int) -> [VoiceDictionaryEntry]
    func applying(_ matches: [VoiceDictionaryEntry], to text: String) -> String
}

public struct DefaultVoiceDictionaryMatchingPolicy: VoiceDictionaryMatchingPolicy {
    public static let shared = DefaultVoiceDictionaryMatchingPolicy()
    private let matcher = VoiceDictionaryMatcher()

    public init() {}

    public func topMatches(in text: String, entries: [VoiceDictionaryEntry], limit: Int) -> [VoiceDictionaryEntry] {
        return matcher.topMatches(in: text, entries: entries, limit: limit)
    }

    public func applying(_ matches: [VoiceDictionaryEntry], to text: String) -> String {
        matcher.applying(matches, to: text)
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
    public static let defaultMatchingPolicy = DefaultVoiceDictionaryMatchingPolicy.shared
    public static let shared = VoiceDictionaryStore(matchingPolicy: defaultMatchingPolicy)

    private let fileURL: URL?
    private let matchingPolicy: any VoiceDictionaryMatchingPolicy
    private var loaded = false
    private var values: [VoiceDictionaryEntry] = []
    private var suppressed: Set<String> = []

    public init(matchingPolicy: any VoiceDictionaryMatchingPolicy = VoiceDictionaryStore.defaultMatchingPolicy) {
        self.fileURL = Self.defaultURL()
        self.matchingPolicy = matchingPolicy
    }

    public init(fileURL: URL?, matchingPolicy: any VoiceDictionaryMatchingPolicy = VoiceDictionaryStore.defaultMatchingPolicy) {
        self.fileURL = fileURL
        self.matchingPolicy = matchingPolicy
    }

    public func entries() async -> [VoiceDictionaryEntry] {
        await loadIfNeeded()
        return values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry {
        await loadIfNeeded()
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSource.isEmpty, normalizedSource.count <= 64,
              !normalizedReplacement.isEmpty, normalizedReplacement.count <= 256 else {
            return VoiceDictionaryEntry(source: normalizedSource, replacement: normalizedReplacement, occurrences: 0)
        }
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
        let normalizedSource = normalizedKey(source)
        guard !normalizedSource.isEmpty else { return }
        suppressed.insert(normalizedSource)
        values.removeAll { normalizedKey($0.source) == normalizedSource }
        await persist()
    }

    public func isSuppressed(source: String) async -> Bool {
        await loadIfNeeded()
        return suppressed.contains(normalizedKey(source))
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
        return matchingPolicy.topMatches(in: text, entries: values, limit: boundedLimit)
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
        suppressed = Set(payload.suppressed.map(normalizedKey).filter { !$0.isEmpty })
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

    private func normalizedKey(_ source: String) -> String {
        source.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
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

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

    public init() {}

    public func topMatches(in text: String, entries: [VoiceDictionaryEntry], limit: Int) -> [VoiceDictionaryEntry] {
        guard limit > 0 else { return [] }
        let winners = Dictionary(grouping: entries.filter { $0.occurrences >= 2 }, by: { normalized($0.source) })
            .values
            .compactMap { group in
                group.max {
                    if $0.occurrences != $1.occurrences { return $0.occurrences < $1.occurrences }
                    if $0.updatedAt != $1.updatedAt { return $0.updatedAt < $1.updatedAt }
                    return $0.replacement > $1.replacement
                }
            }
        return winners.compactMap { entry -> (VoiceDictionaryEntry, Int)? in
            guard let quality = bestMatchQuality(of: entry.source, in: text) else { return nil }
            return (entry, quality)
        }
        .sorted {
            if $0.1 != $1.1 { return $0.1 < $1.1 }
            if $0.0.source.count != $1.0.source.count { return $0.0.source.count > $1.0.source.count }
            if $0.0.occurrences != $1.0.occurrences { return $0.0.occurrences > $1.0.occurrences }
            return $0.0.source < $1.0.source
        }
        .prefix(min(limit, 12))
        .map { $0.0 }
    }

    public func applying(_ matches: [VoiceDictionaryEntry], to text: String) -> String {
        var candidates: [Replacement] = []
        for entry in matches {
            for range in matchingRanges(of: entry.source, in: text) {
                candidates.append(Replacement(lower: range.lowerBound, upper: range.upperBound,
                                              text: entry.replacement, quality: range.quality))
            }
        }
        let accepted = candidates.sorted {
            if $0.lower != $1.lower { return $0.lower < $1.lower }
            if $0.upper - $0.lower != $1.upper - $1.lower { return $0.upper - $0.lower > $1.upper - $1.lower }
            return $0.quality < $1.quality
        }.reduce(into: [Replacement]()) { result, candidate in
            guard result.last?.upper ?? -1 <= candidate.lower else { return }
            result.append(candidate)
        }
        var output = text
        for replacement in accepted.reversed() {
            output.replaceSubrange(
                output.index(output.startIndex, offsetBy: replacement.lower)..<output.index(output.startIndex, offsetBy: replacement.upper),
                with: replacement.text
            )
        }
        return output
    }

    private struct Replacement {
        let lower: Int
        let upper: Int
        let text: String
        let quality: Int
    }

    private func matchingRanges(of source: String, in text: String) -> [(lowerBound: Int, upperBound: Int, quality: Int)] {
        guard !source.isEmpty, source.count <= 64 else { return [] }
        if isWordLike(source) {
            let key = normalized(source)
            return wordRanges(in: text).compactMap { range, token in
                guard let quality = distanceQuality(key, normalized(token)) else { return nil }
                return (range.lowerBound, range.upperBound, quality)
            }
        }
        var results: [(Int, Int, Int)] = []
        var searchStart = text.startIndex
        while let range = text.range(
            of: source,
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            range: searchStart..<text.endIndex,
            locale: Locale(identifier: "en_US_POSIX")
        ) {
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let upper = text.distance(from: text.startIndex, to: range.upperBound)
            results.append((lower, upper, 0))
            searchStart = range.upperBound
        }
        return results
    }

    private func bestMatchQuality(of source: String, in text: String) -> Int? {
        matchingRanges(of: source, in: text).map(\.quality).min()
    }

    private func wordRanges(in text: String) -> [(range: Range<Int>, token: String)] {
        let characters = Array(text)
        var ranges: [(Range<Int>, String)] = []
        var start: Int?
        for index in 0...characters.count {
            let isWord = index < characters.count && (characters[index].isLetter || characters[index].isNumber)
                && !containsCJK(characters[index])
            if isWord {
                if start == nil { start = index }
            } else if let tokenStart = start {
                ranges.append((tokenStart..<index, String(characters[tokenStart..<index])))
                start = nil
            }
        }
        return ranges
    }

    private func distanceQuality(_ source: String, _ candidate: String) -> Int? {
        guard !source.isEmpty, !candidate.isEmpty else { return nil }
        if source == candidate { return 0 }
        let sourceCharacters = Array(source)
        let candidateCharacters = Array(candidate)
        guard sourceCharacters.count >= 4,
              abs(sourceCharacters.count - candidateCharacters.count) <= 2 else { return nil }
        let maximumDistance = sourceCharacters.count <= 6 ? 1 : 2
        let distance = levenshteinDistance(sourceCharacters, candidateCharacters, limit: maximumDistance)
        return distance <= maximumDistance ? distance : nil
    }

    private func levenshteinDistance(_ left: [Character], _ right: [Character], limit: Int) -> Int {
        var previous = Array(0...right.count)
        for (leftIndex, leftCharacter) in left.enumerated() {
            var current = [leftIndex + 1] + Array(repeating: 0, count: right.count)
            var rowMinimum = current[0]
            for (rightIndex, rightCharacter) in right.enumerated() {
                current[rightIndex + 1] = min(
                    min(previous[rightIndex + 1] + 1, current[rightIndex] + 1),
                    previous[rightIndex] + (leftCharacter == rightCharacter ? 0 : 1)
                )
                rowMinimum = min(rowMinimum, current[rightIndex + 1])
            }
            if rowMinimum > limit { return limit + 1 }
            previous = current
        }
        return previous[right.count]
    }

    private func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private func isWordLike(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { ($0.isLetter || $0.isNumber) && !containsCJK($0) }
    }

    private func containsCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.value >= 0x3400 && $0.value <= 0x9FFF }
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

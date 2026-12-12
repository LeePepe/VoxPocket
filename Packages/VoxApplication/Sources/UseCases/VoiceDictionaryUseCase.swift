import Foundation
import Persistence
import Preferences

public protocol VoiceDictionaryUseCase: Sendable {
    func isLearningEnabled() async -> Bool
    func setLearningEnabled(_ enabled: Bool) async
    func clearAll() async
    func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry?
    func undo(_ entry: VoiceDictionaryEntry) async
    func suppress(source: String) async
    func topMatches(in text: String) async -> [VoiceDictionaryEntry]
    func applyLocally(to text: String) async -> String
}

public actor DefaultVoiceDictionaryUseCase: VoiceDictionaryUseCase {
    private let store: any VoiceDictionaryRepository
    private let preferences: any PreferencesStore
    private let matchingPolicy: any VoiceDictionaryMatchingPolicy

    public init(
        store: any VoiceDictionaryRepository,
        preferences: any PreferencesStore,
        matchingPolicy: any VoiceDictionaryMatchingPolicy = DefaultVoiceDictionaryMatchingPolicy.shared
    ) {
        self.store = store
        self.preferences = preferences
        self.matchingPolicy = matchingPolicy
    }

    public func isLearningEnabled() async -> Bool {
        await preferences.getValue(for: .voiceDictionaryLearningEnabled, default: true)
    }

    public func setLearningEnabled(_ enabled: Bool) async {
        await preferences.setValue(enabled, for: .voiceDictionaryLearningEnabled)
    }

    public func clearAll() async { await store.clear() }

    public func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? {
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await isLearningEnabled(), !normalizedSource.isEmpty, !normalizedReplacement.isEmpty,
              normalizedSource.count <= 64, normalizedReplacement.count <= 256,
              normalizedKey(normalizedSource) != normalizedKey(normalizedReplacement),
              !(await store.isSuppressed(source: normalizedSource)) else { return nil }
        let entry = await store.recordCorrection(source: normalizedSource, replacement: normalizedReplacement)
        return entry.occurrences >= 2 ? entry : nil
    }

    public func undo(_ entry: VoiceDictionaryEntry) async { await store.remove(id: entry.id) }
    public func suppress(source: String) async { await store.suppress(source: source) }
    public func topMatches(in text: String) async -> [VoiceDictionaryEntry] {
        guard await isLearningEnabled() else { return [] }
        return await store.topMatches(in: text, limit: 12)
    }

    public func applyLocally(to text: String) async -> String {
        guard await isLearningEnabled() else { return text }
        let matches = await store.topMatches(in: text, limit: 12)
        return matchingPolicy.applying(matches, to: text)
    }

    private func normalizedKey(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

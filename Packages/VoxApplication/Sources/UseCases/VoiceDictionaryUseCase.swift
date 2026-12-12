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
}

public actor DefaultVoiceDictionaryUseCase: VoiceDictionaryUseCase {
    private let store: any VoiceDictionaryRepository
    private let preferences: any PreferencesStore

    public init(store: any VoiceDictionaryRepository, preferences: any PreferencesStore) {
        self.store = store
        self.preferences = preferences
    }

    public func isLearningEnabled() async -> Bool {
        await preferences.getValue(for: .voiceDictionaryLearningEnabled, default: true)
    }

    public func setLearningEnabled(_ enabled: Bool) async {
        await preferences.setValue(enabled, for: .voiceDictionaryLearningEnabled)
    }

    public func clearAll() async { await store.clear() }

    public func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? {
        guard await isLearningEnabled(), !source.isEmpty, !replacement.isEmpty,
              source != replacement, !(await store.isSuppressed(source: source)) else { return nil }
        let entry = await store.recordCorrection(source: source, replacement: replacement)
        return entry.occurrences >= 2 ? entry : nil
    }

    public func undo(_ entry: VoiceDictionaryEntry) async { await store.remove(id: entry.id) }
    public func suppress(source: String) async { await store.suppress(source: source) }
    public func topMatches(in text: String) async -> [VoiceDictionaryEntry] {
        guard await isLearningEnabled() else { return [] }
        return await store.topMatches(in: text, limit: 12)
    }
}

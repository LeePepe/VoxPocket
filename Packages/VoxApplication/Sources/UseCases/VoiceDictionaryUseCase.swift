import Foundation
import Persistence
import Preferences
import VoxCore
import VoxKitBridge

public protocol VoiceDictionaryUseCase: Sendable {
    func isLearningEnabled() async -> Bool
    func setLearningEnabled(_ enabled: Bool) async
    func isICloudSyncEnabled() async -> Bool
    func setICloudSyncEnabled(_ enabled: Bool) async
    func isSyncAutoLearnedEnabled() async -> Bool
    func setSyncAutoLearnedEnabled(_ enabled: Bool) async
    func isCloudHotwordsEnabled() async -> Bool
    func setCloudHotwordsEnabled(_ enabled: Bool) async
    func isAutoDetectLanguageEnabled() async -> Bool
    func setAutoDetectLanguageEnabled(_ enabled: Bool) async
    func listEntries() async -> [VoiceDictionaryEntry]
    func addHotword(phrase: String, aliases: [String]) async -> VoiceDictionaryEntry?
    func addCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry?
    func updateEntry(_ entry: VoiceDictionaryEntry) async -> VoiceDictionaryEntry?
    func deleteEntry(id: UUID) async
    func clearAll() async
    func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry?
    func undo(_ entry: VoiceDictionaryEntry) async
    func suppress(source: String) async
    func topMatches(in text: String) async -> [VoiceDictionaryEntry]
    func applyLocally(to text: String) async -> String
    func recognitionHints(limit: Int, forCloud: Bool) async -> RecognitionHints
    func syncStatus() async -> VoiceDictionarySyncStatus
    @discardableResult
    func syncNow() async -> VoiceDictionarySyncStatus
    func refreshHintsSnapshot() async
}

public extension VoiceDictionaryUseCase {
    func isICloudSyncEnabled() async -> Bool { true }
    func setICloudSyncEnabled(_ enabled: Bool) async { _ = enabled }
    func isSyncAutoLearnedEnabled() async -> Bool { true }
    func setSyncAutoLearnedEnabled(_ enabled: Bool) async { _ = enabled }
    func isCloudHotwordsEnabled() async -> Bool { false }
    func setCloudHotwordsEnabled(_ enabled: Bool) async { _ = enabled }
    func isAutoDetectLanguageEnabled() async -> Bool { true }
    func setAutoDetectLanguageEnabled(_ enabled: Bool) async { _ = enabled }
    func listEntries() async -> [VoiceDictionaryEntry] { [] }
    func addHotword(phrase: String, aliases: [String] = []) async -> VoiceDictionaryEntry? {
        _ = phrase; _ = aliases; return nil
    }
    func addCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? {
        await recordCorrection(source: source, replacement: replacement)
    }
    func updateEntry(_ entry: VoiceDictionaryEntry) async -> VoiceDictionaryEntry? { entry }
    func deleteEntry(id: UUID) async { _ = id }
    func recognitionHints(limit: Int = 100, forCloud: Bool = true) async -> RecognitionHints {
        _ = limit; _ = forCloud; return RecognitionHints()
    }
    func syncStatus() async -> VoiceDictionarySyncStatus { .idle }
    @discardableResult
    func syncNow() async -> VoiceDictionarySyncStatus { .idle }
    func refreshHintsSnapshot() async {}
}

public actor DefaultVoiceDictionaryUseCase: VoiceDictionaryUseCase {
    private let store: any VoiceDictionaryRepository
    private let preferences: any PreferencesStore
    private let matchingPolicy: any VoiceDictionaryMatchingPolicy
    private let syncService: (any VoiceDictionarySyncServing)?
    private let hintsProvider: VoiceDictionaryHintsProvider?

    public init(
        store: any VoiceDictionaryRepository,
        preferences: any PreferencesStore,
        matchingPolicy: any VoiceDictionaryMatchingPolicy = DefaultVoiceDictionaryMatchingPolicy.shared,
        syncService: (any VoiceDictionarySyncServing)? = nil,
        hintsProvider: VoiceDictionaryHintsProvider? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.matchingPolicy = matchingPolicy
        self.syncService = syncService
        self.hintsProvider = hintsProvider
    }

    public func isLearningEnabled() async -> Bool {
        await preferences.getValue(for: .voiceDictionaryLearningEnabled, default: true)
    }

    public func setLearningEnabled(_ enabled: Bool) async {
        await preferences.setValue(enabled, for: .voiceDictionaryLearningEnabled)
        await refreshHintsSnapshot()
        notifyDictionaryChanged()
    }

    public func isICloudSyncEnabled() async -> Bool {
        await preferences.getValue(for: .voiceDictionaryICloudSyncEnabled, default: true)
    }

    public func setICloudSyncEnabled(_ enabled: Bool) async {
        await preferences.setValue(enabled, for: .voiceDictionaryICloudSyncEnabled)
        if enabled {
            _ = await syncNow()
        } else if let syncService {
            _ = await syncService.syncNow(syncEnabled: false, includeAutoLearned: await isSyncAutoLearnedEnabled())
        }
        notifyDictionaryChanged()
    }

    public func isSyncAutoLearnedEnabled() async -> Bool {
        await preferences.getValue(for: .voiceDictionarySyncAutoLearnedEnabled, default: true)
    }

    public func setSyncAutoLearnedEnabled(_ enabled: Bool) async {
        await preferences.setValue(enabled, for: .voiceDictionarySyncAutoLearnedEnabled)
        if enabled, await isICloudSyncEnabled() {
            _ = await syncNow()
        }
        notifyDictionaryChanged()
    }

    public func isCloudHotwordsEnabled() async -> Bool {
        await preferences.getValue(for: .voiceDictionaryCloudHotwordsEnabled, default: false)
    }

    public func setCloudHotwordsEnabled(_ enabled: Bool) async {
        await preferences.setValue(enabled, for: .voiceDictionaryCloudHotwordsEnabled)
        hintsProvider?.updateCloudHotwordsEnabled(enabled)
        notifyDictionaryChanged()
    }

    public func isAutoDetectLanguageEnabled() async -> Bool {
        await preferences.getValue(for: .speechAutoDetectLanguageEnabled, default: true)
    }

    public func setAutoDetectLanguageEnabled(_ enabled: Bool) async {
        await preferences.setValue(enabled, for: .speechAutoDetectLanguageEnabled)
        NotificationCenter.default.post(name: PreferencesNotification.stageModelsDidChange, object: nil)
        notifyDictionaryChanged()
    }

    public func listEntries() async -> [VoiceDictionaryEntry] {
        await store.entries()
    }

    public func addHotword(phrase: String, aliases: [String] = []) async -> VoiceDictionaryEntry? {
        guard let created = await store.addHotword(phrase: phrase, aliases: aliases) else { return nil }
        await refreshHintsSnapshot()
        await pushChangesIfEnabled()
        notifyDictionaryChanged()
        return created
    }

    public func addCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? {
        guard let created = await store.addCorrection(source: source, replacement: replacement) else { return nil }
        await refreshHintsSnapshot()
        await pushChangesIfEnabled()
        notifyDictionaryChanged()
        return created
    }

    public func updateEntry(_ entry: VoiceDictionaryEntry) async -> VoiceDictionaryEntry? {
        guard let updated = await store.updateEntry(entry) else { return nil }
        await refreshHintsSnapshot()
        await pushChangesIfEnabled()
        notifyDictionaryChanged()
        return updated
    }

    public func deleteEntry(id: UUID) async {
        await store.remove(id: id)
        await refreshHintsSnapshot()
        await pushChangesIfEnabled()
        notifyDictionaryChanged()
    }

    public func clearAll() async {
        await store.clear()
        await refreshHintsSnapshot()
        await pushChangesIfEnabled()
        notifyDictionaryChanged()
    }

    public func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? {
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await isLearningEnabled(), !normalizedSource.isEmpty, !normalizedReplacement.isEmpty,
              normalizedSource.count <= 64, normalizedReplacement.count <= 256,
              normalizedKey(normalizedSource) != normalizedKey(normalizedReplacement) else { return nil }
        let entry = await store.recordCorrection(source: normalizedSource, replacement: normalizedReplacement)
        await refreshHintsSnapshot()
        if entry.isEffective {
            await pushChangesIfEnabled()
            notifyDictionaryChanged()
            return entry
        }
        return nil
    }

    public func undo(_ entry: VoiceDictionaryEntry) async {
        await store.remove(id: entry.id)
        await refreshHintsSnapshot()
        await pushChangesIfEnabled()
        notifyDictionaryChanged()
    }

    public func suppress(source: String) async {
        await store.suppress(source: source)
        await refreshHintsSnapshot()
        await pushChangesIfEnabled()
        notifyDictionaryChanged()
    }

    public func topMatches(in text: String) async -> [VoiceDictionaryEntry] {
        let learningEnabled = await isLearningEnabled()
        let matches = await store.topMatches(in: text, limit: 12)
        if learningEnabled {
            return matches
        }
        return matches.filter { $0.origin == .manual }
    }

    public func applyLocally(to text: String) async -> String {
        let matches = await topMatches(in: text)
        guard !matches.isEmpty else { return text }
        return matchingPolicy.applying(matches, to: text)
    }

    public func recognitionHints(limit: Int = 100, forCloud: Bool = true) async -> RecognitionHints {
        if forCloud {
            let cloudEnabled = await isCloudHotwordsEnabled()
            guard cloudEnabled else {
                return RecognitionHints(hotwords: [], maximumHotwords: 0)
            }
        }
        let entries = await effectiveEntriesForHints()
        return VoiceDictionaryHintsProvider.makeRecognitionHints(from: entries, limit: limit)
    }

    public func syncStatus() async -> VoiceDictionarySyncStatus {
        guard let syncService else { return .idle }
        return await syncService.currentStatus()
    }

    @discardableResult
    public func syncNow() async -> VoiceDictionarySyncStatus {
        guard let syncService else { return .idle }
        let syncEnabled = await isICloudSyncEnabled()
        let includeAutoLearned = await isSyncAutoLearnedEnabled()
        let status = await syncService.syncNow(syncEnabled: syncEnabled, includeAutoLearned: includeAutoLearned)
        await refreshHintsSnapshot()
        notifyDictionaryChanged()
        return status
    }

    public func refreshHintsSnapshot() async {
        guard let hintsProvider else { return }
        let cloudEnabled = await isCloudHotwordsEnabled()
        let entries = await effectiveEntriesForHints()
        hintsProvider.updateCloudHotwordsEnabled(cloudEnabled)
        hintsProvider.update(entries: entries)
    }

    private func effectiveEntriesForHints() async -> [VoiceDictionaryEntry] {
        let learningEnabled = await isLearningEnabled()
        let all = await store.entries()
        if learningEnabled {
            return all.filter(\.isEffective)
        }
        return all.filter { $0.origin == .manual && $0.isEffective }
    }

    private func pushChangesIfEnabled() async {
        guard let syncService else { return }
        let syncEnabled = await isICloudSyncEnabled()
        guard syncEnabled else { return }
        let includeAutoLearned = await isSyncAutoLearnedEnabled()
        _ = await syncService.pushLocalChanges(syncEnabled: true, includeAutoLearned: includeAutoLearned)
    }

    private func notifyDictionaryChanged() {
        NotificationCenter.default.post(name: PreferencesNotification.voiceDictionaryDidChange, object: nil)
    }

    private func normalizedKey(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

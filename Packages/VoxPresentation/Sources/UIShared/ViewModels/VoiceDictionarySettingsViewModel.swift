import Foundation
import Persistence
import Preferences
import UseCases

/// 跨 macOS 与 iOS 共享的自定义词表管理 ViewModel。
@MainActor
public final class VoiceDictionarySettingsViewModel: ObservableObject {
    public enum EntryFilter: String, CaseIterable, Sendable {
        case all
        case hotword
        case correction

        public var title: String {
            switch self {
            case .all: return "全部"
            case .hotword: return "热词"
            case .correction: return "纠错替换"
            }
        }
    }

    public enum AddMode: String, CaseIterable, Sendable {
        case hotword
        case correction

        public var title: String {
            switch self {
            case .hotword: return "热词 / 专有名词"
            case .correction: return "纠错替换"
            }
        }
    }

    @Published public private(set) var entries: [VoiceDictionaryEntry] = []
    @Published public var searchQuery: String = ""
    @Published public var selectedFilter: EntryFilter = .all
    @Published public var addMode: AddMode = .hotword

    @Published public var hotwordPhraseDraft: String = ""
    @Published public var hotwordAliasesDraft: String = ""
    @Published public var correctionSourceDraft: String = ""
    @Published public var correctionReplacementDraft: String = ""

    @Published public var editingEntryID: UUID?
    @Published public var editSourceDraft: String = ""
    @Published public var editReplacementDraft: String = ""
    @Published public var editAliasesDraft: String = ""

    @Published public private(set) var isLearningEnabled: Bool = true
    @Published public private(set) var isICloudSyncEnabled: Bool = true
    @Published public private(set) var isSyncAutoLearnedEnabled: Bool = true
    @Published public private(set) var isCloudHotwordsEnabled: Bool = false
    @Published public private(set) var isAutoDetectLanguageEnabled: Bool = true
    @Published public private(set) var syncStatus: VoiceDictionarySyncStatus = .idle
    @Published public private(set) var isSyncing: Bool = false
    @Published public private(set) var validationMessage: String?

    private let useCase: any VoiceDictionaryUseCase

    public init(useCase: any VoiceDictionaryUseCase) {
        self.useCase = useCase
    }

    public var filteredEntries: [VoiceDictionaryEntry] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            switch selectedFilter {
            case .all:
                break
            case .hotword:
                guard entry.kind == .hotword else { return false }
            case .correction:
                guard entry.kind == .correction else { return false }
            }
            guard !trimmedQuery.isEmpty else { return true }
            if entry.source.localizedCaseInsensitiveContains(trimmedQuery) { return true }
            if entry.replacement.localizedCaseInsensitiveContains(trimmedQuery) { return true }
            if entry.aliases.contains(where: { $0.localizedCaseInsensitiveContains(trimmedQuery) }) { return true }
            return false
        }
    }

    public var activeEntryCount: Int {
        entries.filter(\.isEffective).count
    }

    public var hotwordCount: Int {
        entries.filter { $0.kind == .hotword }.count
    }

    public var correctionCount: Int {
        entries.filter { $0.kind == .correction }.count
    }

    public func load() async {
        isLearningEnabled = await useCase.isLearningEnabled()
        isICloudSyncEnabled = await useCase.isICloudSyncEnabled()
        isSyncAutoLearnedEnabled = await useCase.isSyncAutoLearnedEnabled()
        isCloudHotwordsEnabled = await useCase.isCloudHotwordsEnabled()
        isAutoDetectLanguageEnabled = await useCase.isAutoDetectLanguageEnabled()
        entries = await useCase.listEntries()
        syncStatus = await useCase.syncStatus()
    }

    public func setLearningEnabled(_ enabled: Bool) async {
        isLearningEnabled = enabled
        await useCase.setLearningEnabled(enabled)
        entries = await useCase.listEntries()
    }

    public func setICloudSyncEnabled(_ enabled: Bool) async {
        isICloudSyncEnabled = enabled
        await useCase.setICloudSyncEnabled(enabled)
        syncStatus = await useCase.syncStatus()
        entries = await useCase.listEntries()
    }

    public func setSyncAutoLearnedEnabled(_ enabled: Bool) async {
        isSyncAutoLearnedEnabled = enabled
        await useCase.setSyncAutoLearnedEnabled(enabled)
        syncStatus = await useCase.syncStatus()
        entries = await useCase.listEntries()
    }

    public func setCloudHotwordsEnabled(_ enabled: Bool) async {
        isCloudHotwordsEnabled = enabled
        await useCase.setCloudHotwordsEnabled(enabled)
    }

    public func setAutoDetectLanguageEnabled(_ enabled: Bool) async {
        isAutoDetectLanguageEnabled = enabled
        await useCase.setAutoDetectLanguageEnabled(enabled)
    }

    public func syncNow() async {
        isSyncing = true
        defer { isSyncing = false }
        syncStatus = await useCase.syncNow()
        entries = await useCase.listEntries()
    }

    @discardableResult
    public func submitAddDraft() async -> Bool {
        validationMessage = nil
        switch addMode {
        case .hotword:
            let phrase = hotwordPhraseDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty else {
                validationMessage = "请输入热词或专有名词（如 VoxPocket、SwiftData）。"
                return false
            }
            guard phrase.count <= 64 else {
                validationMessage = "热词长度不能超过 64 个字符。"
                return false
            }
            let aliases = Self.parseAliases(hotwordAliasesDraft)
            guard await useCase.addHotword(phrase: phrase, aliases: aliases) != nil else {
                validationMessage = "无法添加该热词，请检查输入内容。"
                return false
            }
            hotwordPhraseDraft = ""
            hotwordAliasesDraft = ""
            entries = await useCase.listEntries()
            syncStatus = await useCase.syncStatus()
            return true

        case .correction:
            let source = correctionSourceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = correctionReplacementDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty, !replacement.isEmpty else {
                validationMessage = "请同时填写「易错识别词」和「替换为」。"
                return false
            }
            guard source.count <= 64, replacement.count <= 256 else {
                validationMessage = "识别词最长 64 字符，替换词最长 256 字符。"
                return false
            }
            guard await useCase.addCorrection(source: source, replacement: replacement) != nil else {
                validationMessage = "识别词与替换词不能相同。"
                return false
            }
            correctionSourceDraft = ""
            correctionReplacementDraft = ""
            entries = await useCase.listEntries()
            syncStatus = await useCase.syncStatus()
            return true
        }
    }

    public func beginEditing(_ entry: VoiceDictionaryEntry) {
        validationMessage = nil
        editingEntryID = entry.id
        editSourceDraft = entry.source
        editReplacementDraft = entry.replacement
        editAliasesDraft = entry.aliases.joined(separator: ", ")
    }

    public func cancelEditing() {
        editingEntryID = nil
        editSourceDraft = ""
        editReplacementDraft = ""
        editAliasesDraft = ""
        validationMessage = nil
    }

    @discardableResult
    public func saveEditing() async -> Bool {
        guard let editingEntryID, let existing = entries.first(where: { $0.id == editingEntryID }) else {
            cancelEditing()
            return false
        }
        validationMessage = nil
        let updatedCandidate: VoiceDictionaryEntry
        switch existing.kind {
        case .hotword:
            let phrase = editSourceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty, phrase.count <= 64 else {
                validationMessage = "热词不能为空且不超过 64 个字符。"
                return false
            }
            let aliases = Self.parseAliases(editAliasesDraft)
            updatedCandidate = existing.updated(
                origin: .manual,
                source: phrase,
                replacement: phrase,
                aliases: aliases
            )
        case .correction:
            let source = editSourceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = editReplacementDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty, !replacement.isEmpty else {
                validationMessage = "识别词与替换词不能为空。"
                return false
            }
            updatedCandidate = existing.updated(
                origin: .manual,
                source: source,
                replacement: replacement
            )
        }
        guard await useCase.updateEntry(updatedCandidate) != nil else {
            validationMessage = "修改无效：纠错词条的原词与目标词不能相同。"
            return false
        }
        cancelEditing()
        entries = await useCase.listEntries()
        syncStatus = await useCase.syncStatus()
        return true
    }

    public func deleteEntry(_ entry: VoiceDictionaryEntry) async {
        if editingEntryID == entry.id {
            cancelEditing()
        }
        await useCase.deleteEntry(id: entry.id)
        entries = await useCase.listEntries()
        syncStatus = await useCase.syncStatus()
    }

    public func clearAll() async {
        cancelEditing()
        await useCase.clearAll()
        entries = await useCase.listEntries()
        syncStatus = await useCase.syncStatus()
    }

    public static func parseAliases(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",，;；\n")
        return raw
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

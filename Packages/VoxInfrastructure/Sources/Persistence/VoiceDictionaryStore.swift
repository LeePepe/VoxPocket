import Foundation

/// 词条类型：热词/专有名词，或纠错替换映射。
public enum VoiceDictionaryEntryKind: String, Codable, CaseIterable, Sendable, Hashable {
    /// 专有名词 / 热词（如 `VoxPocket`、`SwiftData`、`ExP`，可带易错别名）。
    case hotword
    /// 纠错替换（`source` -> `replacement`）。
    case correction
}

/// 词条来源：用户手动管理，或粘贴后观察自动学习。
public enum VoiceDictionaryEntryOrigin: String, Codable, CaseIterable, Sendable, Hashable {
    case manual
    case autoLearned
}

/// 单条自定义词表条目（支持热词、纠错、手动/自动来源以及跨端同步 tombstone）。
public struct VoiceDictionaryEntry: Codable, Equatable, Sendable, Identifiable, Hashable {
    public let id: UUID
    public let kind: VoiceDictionaryEntryKind
    public let origin: VoiceDictionaryEntryOrigin
    public let source: String
    public let replacement: String
    public let aliases: [String]
    public let occurrences: Int
    public let updatedAt: Date
    public let isDeleted: Bool

    private enum CodingKeys: String, CodingKey {
        case id, kind, origin, source, replacement, aliases, occurrences, updatedAt, isDeleted
    }

    public init(
        id: UUID = UUID(),
        kind: VoiceDictionaryEntryKind = .correction,
        origin: VoiceDictionaryEntryOrigin = .autoLearned,
        source: String,
        replacement: String,
        aliases: [String] = [],
        occurrences: Int = 1,
        updatedAt: Date = Date(),
        isDeleted: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.origin = origin
        self.source = source
        self.replacement = replacement
        self.aliases = aliases
        self.occurrences = occurrences
        self.updatedAt = updatedAt
        self.isDeleted = isDeleted
    }

    /// 便捷构造热词/专有名词条目（手动添加立即生效，无须 `occurrences >= 2`）。
    public static func hotword(
        id: UUID = UUID(),
        phrase: String,
        aliases: [String] = [],
        origin: VoiceDictionaryEntryOrigin = .manual,
        updatedAt: Date = Date(),
        isDeleted: Bool = false
    ) -> VoiceDictionaryEntry {
        VoiceDictionaryEntry(
            id: id,
            kind: .hotword,
            origin: origin,
            source: phrase,
            replacement: phrase,
            aliases: aliases,
            occurrences: max(1, origin == .manual ? 1 : 2),
            updatedAt: updatedAt,
            isDeleted: isDeleted
        )
    }

    /// 便捷构造手动纠错替换条目（立即生效）。
    public static func manualCorrection(
        id: UUID = UUID(),
        source: String,
        replacement: String,
        updatedAt: Date = Date(),
        isDeleted: Bool = false
    ) -> VoiceDictionaryEntry {
        VoiceDictionaryEntry(
            id: id,
            kind: .correction,
            origin: .manual,
            source: source,
            replacement: replacement,
            aliases: [],
            occurrences: 1,
            updatedAt: updatedAt,
            isDeleted: isDeleted
        )
    }

    /// 向后兼容旧版 `voice-dictionary.json`（缺失字段默认 `correction` + `autoLearned` + `isDeleted = false`）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try container.decodeIfPresent(VoiceDictionaryEntryKind.self, forKey: .kind) ?? .correction
        origin = try container.decodeIfPresent(VoiceDictionaryEntryOrigin.self, forKey: .origin) ?? .autoLearned
        source = try container.decode(String.self, forKey: .source)
        replacement = try container.decodeIfPresent(String.self, forKey: .replacement) ?? source
        aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
        occurrences = try container.decodeIfPresent(Int.self, forKey: .occurrences) ?? 1
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        isDeleted = try container.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
    }

    /// 该词条当前是否生效：手动条目立即生效，自动学习条目仍需 `occurrences >= 2`。
    public var isEffective: Bool {
        guard !isDeleted else { return false }
        switch origin {
        case .manual:
            return !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .autoLearned:
            return occurrences >= 2
                && !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// 该词条对应的标准目标词（热词为 `source`/`replacement`，纠错为 `replacement`）。
    public var canonicalPhrase: String {
        let trimmedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedReplacement.isEmpty ? source.trimmingCharacters(in: .whitespacesAndNewlines) : trimmedReplacement
    }

    /// 返回标记删除的 tombstone 副本（不可变更新）。
    public func markedDeleted(at date: Date = Date()) -> VoiceDictionaryEntry {
        VoiceDictionaryEntry(
            id: id,
            kind: kind,
            origin: origin,
            source: source,
            replacement: replacement,
            aliases: aliases,
            occurrences: occurrences,
            updatedAt: max(date, updatedAt.addingTimeInterval(0.001)),
            isDeleted: true
        )
    }

    /// 返回更新后的副本（不可变更新）。
    public func updated(
        kind: VoiceDictionaryEntryKind? = nil,
        origin: VoiceDictionaryEntryOrigin? = nil,
        source: String? = nil,
        replacement: String? = nil,
        aliases: [String]? = nil,
        occurrences: Int? = nil,
        updatedAt: Date = Date(),
        isDeleted: Bool? = nil
    ) -> VoiceDictionaryEntry {
        VoiceDictionaryEntry(
            id: id,
            kind: kind ?? self.kind,
            origin: origin ?? self.origin,
            source: source ?? self.source,
            replacement: replacement ?? self.replacement,
            aliases: aliases ?? self.aliases,
            occurrences: occurrences ?? self.occurrences,
            updatedAt: updatedAt,
            isDeleted: isDeleted ?? self.isDeleted
        )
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
        matcher.topMatches(in: text, entries: entries, limit: limit)
    }

    public func applying(_ matches: [VoiceDictionaryEntry], to text: String) -> String {
        matcher.applying(matches, to: text)
    }
}

public protocol VoiceDictionaryRepository: Sendable {
    func entries() async -> [VoiceDictionaryEntry]
    func allRecordsIncludingDeleted() async -> [VoiceDictionaryEntry]
    func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry
    func addHotword(phrase: String, aliases: [String]) async -> VoiceDictionaryEntry?
    func addCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry?
    func updateEntry(_ entry: VoiceDictionaryEntry) async -> VoiceDictionaryEntry?
    func remove(id: UUID) async
    func suppress(source: String) async
    func isSuppressed(source: String) async -> Bool
    func topMatches(in text: String, limit: Int) async -> [VoiceDictionaryEntry]
    func mergeRemoteEntries(_ remoteEntries: [VoiceDictionaryEntry]) async -> [VoiceDictionaryEntry]
    func clear() async
}

public extension VoiceDictionaryRepository {
    func allRecordsIncludingDeleted() async -> [VoiceDictionaryEntry] {
        await entries()
    }

    func addHotword(phrase: String, aliases: [String] = []) async -> VoiceDictionaryEntry? {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return .hotword(phrase: trimmed, aliases: aliases)
    }

    func addCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? {
        let first = await recordCorrection(source: source, replacement: replacement)
        return first
    }

    func updateEntry(_ entry: VoiceDictionaryEntry) async -> VoiceDictionaryEntry? {
        entry
    }

    func mergeRemoteEntries(_ remoteEntries: [VoiceDictionaryEntry]) async -> [VoiceDictionaryEntry] {
        await entries()
    }
}

/// Small, actor-isolated JSON store. It never logs or emits dictionary contents.
public actor VoiceDictionaryStore: VoiceDictionaryRepository {
    public static let defaultMatchingPolicy = DefaultVoiceDictionaryMatchingPolicy.shared
    public static let shared = VoiceDictionaryStore(matchingPolicy: defaultMatchingPolicy)

    /// 过期 tombstone 保留时长（30 天），防止长期累积。
    public static let tombstoneRetentionInterval: TimeInterval = 30 * 24 * 60 * 60

    private let fileURL: URL?
    private let matchingPolicy: any VoiceDictionaryMatchingPolicy
    private let nowProvider: @Sendable () -> Date
    private var loaded = false
    private var values: [VoiceDictionaryEntry] = []
    private var suppressed: Set<String> = []

    public init(
        matchingPolicy: any VoiceDictionaryMatchingPolicy = VoiceDictionaryStore.defaultMatchingPolicy,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = Self.defaultURL()
        self.matchingPolicy = matchingPolicy
        self.nowProvider = nowProvider
    }

    public init(
        fileURL: URL?,
        matchingPolicy: any VoiceDictionaryMatchingPolicy = VoiceDictionaryStore.defaultMatchingPolicy,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.matchingPolicy = matchingPolicy
        self.nowProvider = nowProvider
    }

    /// 仅返回未删除的词条（按更新时间倒序）。
    public func entries() async -> [VoiceDictionaryEntry] {
        loadIfNeeded()
        return values
            .filter { !$0.isDeleted }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 返回包含未过期 tombstone 在内的完整记录，供跨端 LWW 同步使用。
    public func allRecordsIncludingDeleted() async -> [VoiceDictionaryEntry] {
        loadIfNeeded()
        pruneExpiredTombstonesIfNeeded()
        return values.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 自动学习记录（需 `occurrences >= 2` 才生效）。
    public func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry {
        loadIfNeeded()
        let normalizedSource = Self.cleanPhrase(source)
        let normalizedReplacement = Self.cleanPhrase(replacement)
        guard !suppressed.contains(normalizedKey(normalizedSource)),
              !normalizedSource.isEmpty, normalizedSource.count <= 64,
              !normalizedReplacement.isEmpty, normalizedReplacement.count <= 256 else {
            return VoiceDictionaryEntry(source: normalizedSource, replacement: normalizedReplacement, occurrences: 0)
        }
        let now = nowProvider()
        if let index = values.firstIndex(where: {
            !$0.isDeleted && $0.kind == .correction
                && normalizedKey($0.source) == normalizedKey(normalizedSource)
                && normalizedKey($0.replacement) == normalizedKey(normalizedReplacement)
        }) {
            let old = values[index]
            let updated = old.updated(
                occurrences: old.occurrences + 1,
                updatedAt: max(now, old.updatedAt.addingTimeInterval(0.001)),
                isDeleted: false
            )
            values[index] = updated
            persist()
            return updated
        }
        let entry = VoiceDictionaryEntry(
            kind: .correction,
            origin: .autoLearned,
            source: normalizedSource,
            replacement: normalizedReplacement,
            aliases: [],
            occurrences: 1,
            updatedAt: now,
            isDeleted: false
        )
        values.append(entry)
        persist()
        return entry
    }

    /// 手动添加热词 / 专有名词（立即生效，去重更新）。
    public func addHotword(phrase: String, aliases: [String] = []) async -> VoiceDictionaryEntry? {
        loadIfNeeded()
        let normalizedPhrase = Self.cleanPhrase(phrase)
        guard !normalizedPhrase.isEmpty, normalizedPhrase.count <= 64 else { return nil }
        let cleanedAliases = Self.cleanAliases(aliases, excluding: normalizedPhrase)
        let key = normalizedKey(normalizedPhrase)
        suppressed.remove(key)
        let now = nowProvider()
        if let index = values.firstIndex(where: {
            !$0.isDeleted && $0.kind == .hotword && normalizedKey($0.source) == key
        }) {
            let old = values[index]
            let mergedAliases = Self.cleanAliases(old.aliases + cleanedAliases, excluding: normalizedPhrase)
            let updated = old.updated(
                origin: .manual,
                source: normalizedPhrase,
                replacement: normalizedPhrase,
                aliases: mergedAliases,
                occurrences: max(1, old.occurrences),
                updatedAt: max(now, old.updatedAt.addingTimeInterval(0.001)),
                isDeleted: false
            )
            values[index] = updated
            persist()
            return updated
        }
        let entry = VoiceDictionaryEntry.hotword(
            phrase: normalizedPhrase,
            aliases: cleanedAliases,
            origin: .manual,
            updatedAt: now
        )
        values.append(entry)
        persist()
        return entry
    }

    /// 手动添加纠错替换（立即生效，解除同名抑制）。
    public func addCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? {
        loadIfNeeded()
        let normalizedSource = Self.cleanPhrase(source)
        let normalizedReplacement = Self.cleanPhrase(replacement)
        let sourceKey = normalizedKey(normalizedSource)
        let replacementKey = normalizedKey(normalizedReplacement)
        guard !normalizedSource.isEmpty, normalizedSource.count <= 64,
              !normalizedReplacement.isEmpty, normalizedReplacement.count <= 256,
              sourceKey != replacementKey else {
            return nil
        }
        suppressed.remove(sourceKey)
        let now = nowProvider()
        if let index = values.firstIndex(where: {
            !$0.isDeleted && $0.kind == .correction && normalizedKey($0.source) == sourceKey
        }) {
            let old = values[index]
            let updated = old.updated(
                origin: .manual,
                source: normalizedSource,
                replacement: normalizedReplacement,
                occurrences: max(1, old.occurrences),
                updatedAt: max(now, old.updatedAt.addingTimeInterval(0.001)),
                isDeleted: false
            )
            values[index] = updated
            persist()
            return updated
        }
        let entry = VoiceDictionaryEntry.manualCorrection(
            source: normalizedSource,
            replacement: normalizedReplacement,
            updatedAt: now
        )
        values.append(entry)
        persist()
        return entry
    }

    /// 更新现有词条（按 `id` 查找，不可变替换）。
    public func updateEntry(_ entry: VoiceDictionaryEntry) async -> VoiceDictionaryEntry? {
        loadIfNeeded()
        let normalizedSource = Self.cleanPhrase(entry.source)
        let normalizedReplacement: String
        let cleanedAliases: [String]
        switch entry.kind {
        case .hotword:
            guard !normalizedSource.isEmpty, normalizedSource.count <= 64 else { return nil }
            normalizedReplacement = normalizedSource
            cleanedAliases = Self.cleanAliases(entry.aliases, excluding: normalizedSource)
        case .correction:
            let replacement = Self.cleanPhrase(entry.replacement)
            guard !normalizedSource.isEmpty, normalizedSource.count <= 64,
                  !replacement.isEmpty, replacement.count <= 256,
                  normalizedKey(normalizedSource) != normalizedKey(replacement) else {
                return nil
            }
            normalizedReplacement = replacement
            cleanedAliases = []
        }
        let now = nowProvider()
        if let index = values.firstIndex(where: { $0.id == entry.id }) {
            let old = values[index]
            let updated = VoiceDictionaryEntry(
                id: old.id,
                kind: entry.kind,
                origin: entry.origin,
                source: normalizedSource,
                replacement: normalizedReplacement,
                aliases: cleanedAliases,
                occurrences: max(1, entry.occurrences),
                updatedAt: max(now, old.updatedAt.addingTimeInterval(0.001)),
                isDeleted: entry.isDeleted
            )
            values[index] = updated
            suppressed.remove(normalizedKey(normalizedSource))
            persist()
            return updated
        }
        let inserted = VoiceDictionaryEntry(
            id: entry.id,
            kind: entry.kind,
            origin: entry.origin,
            source: normalizedSource,
            replacement: normalizedReplacement,
            aliases: cleanedAliases,
            occurrences: max(1, entry.occurrences),
            updatedAt: max(now, entry.updatedAt),
            isDeleted: entry.isDeleted
        )
        values.append(inserted)
        persist()
        return inserted
    }

    /// 删除指定词条：写入 tombstone 以便多端同步不会复活该词条。
    public func remove(id: UUID) async {
        loadIfNeeded()
        let now = nowProvider()
        guard let index = values.firstIndex(where: { $0.id == id }) else { return }
        values[index] = values[index].markedDeleted(at: now)
        pruneExpiredTombstonesIfNeeded()
        persist()
    }

    public func suppress(source: String) async {
        loadIfNeeded()
        let normalizedSource = normalizedKey(source)
        guard !normalizedSource.isEmpty else { return }
        suppressed.insert(normalizedSource)
        let now = nowProvider()
        for index in values.indices where !values[index].isDeleted && normalizedKey(values[index].source) == normalizedSource {
            values[index] = values[index].markedDeleted(at: now)
        }
        pruneExpiredTombstonesIfNeeded()
        persist()
    }

    public func isSuppressed(source: String) async -> Bool {
        loadIfNeeded()
        return suppressed.contains(normalizedKey(source))
    }

    /// 清除全部词条：为现有未删除条目写入 tombstone 以便同步端也清空，清空抑制表。
    public func clear() async {
        loadIfNeeded()
        let now = nowProvider()
        values = values.map { entry in
            entry.isDeleted ? entry : entry.markedDeleted(at: now)
        }
        suppressed.removeAll()
        pruneExpiredTombstonesIfNeeded()
        loaded = true
        guard let fileURL else { return }
        do {
            try persist(to: fileURL)
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            loaded = true
        }
    }

    /// LWW 合并远端词条（含 tombstone）；返回需要回推给远端的本地较新记录。
    @discardableResult
    public func mergeRemoteEntries(_ remoteEntries: [VoiceDictionaryEntry]) async -> [VoiceDictionaryEntry] {
        loadIfNeeded()
        var byID = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
        var mutated = false
        var localNewerForPush: [VoiceDictionaryEntry] = []

        for remote in remoteEntries {
            guard Self.isValidRecord(remote) else { continue }
            if let local = byID[remote.id] {
                if Self.shouldPrefer(candidate: remote, over: local) {
                    byID[remote.id] = remote
                    mutated = true
                } else if Self.shouldPrefer(candidate: local, over: remote) {
                    localNewerForPush.append(local)
                }
            } else {
                byID[remote.id] = remote
                mutated = true
            }
        }

        let remoteIDs = Set(remoteEntries.map(\.id))
        for local in byID.values where !remoteIDs.contains(local.id) {
            localNewerForPush.append(local)
        }

        if mutated {
            values = Array(byID.values).sorted { $0.updatedAt > $1.updatedAt }
            pruneExpiredTombstonesIfNeeded()
            persist()
        }
        return localNewerForPush.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func topMatches(in text: String, limit: Int = 12) async -> [VoiceDictionaryEntry] {
        loadIfNeeded()
        let boundedLimit = max(0, min(limit, 12))
        let active = values.filter { !$0.isDeleted }
        return matchingPolicy.topMatches(in: text, entries: active, limit: boundedLimit)
    }

    /// 供测试或清理检查：裁剪已超过保留期的 tombstone。
    public func pruneExpiredTombstones(referenceDate: Date? = nil) async {
        loadIfNeeded()
        if pruneExpiredTombstonesIfNeeded(referenceDate: referenceDate ?? nowProvider()) {
            persist()
        }
    }

    @discardableResult
    private func pruneExpiredTombstonesIfNeeded(referenceDate: Date? = nil) -> Bool {
        let cutoff = (referenceDate ?? nowProvider()).addingTimeInterval(-Self.tombstoneRetentionInterval)
        let beforeCount = values.count
        values.removeAll { $0.isDeleted && $0.updatedAt < cutoff }
        return values.count != beforeCount
    }

    private static func shouldPrefer(candidate: VoiceDictionaryEntry, over current: VoiceDictionaryEntry) -> Bool {
        if candidate.updatedAt != current.updatedAt {
            return candidate.updatedAt > current.updatedAt
        }
        if candidate.isDeleted != current.isDeleted {
            return candidate.isDeleted
        }
        if candidate.origin != current.origin {
            return candidate.origin == .manual
        }
        return candidate.occurrences > current.occurrences
    }

    private static func isValidRecord(_ entry: VoiceDictionaryEntry) -> Bool {
        let source = cleanPhrase(entry.source)
        let replacement = cleanPhrase(entry.replacement)
        guard !source.isEmpty, source.count <= 64,
              !replacement.isEmpty, replacement.count <= 256 else {
            return false
        }
        return true
    }

    private static func cleanPhrase(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanAliases(_ aliases: [String], excluding phrase: String) -> [String] {
        let excludedKey = normalizedStaticKey(phrase)
        var seen = Set<String>([excludedKey])
        var result: [String] = []
        for raw in aliases {
            let trimmed = cleanPhrase(raw)
            guard !trimmed.isEmpty, trimmed.count <= 64 else { continue }
            let key = normalizedStaticKey(trimmed)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(trimmed)
            if result.count >= 8 { break }
        }
        return result
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        values = payload.entries.filter { Self.isValidRecord($0) }
        suppressed = Set((payload.suppressed ?? []).map(normalizedKey).filter { !$0.isEmpty })
        pruneExpiredTombstonesIfNeeded()
    }

    private func persist() {
        guard let fileURL else { return }
        do { try persist(to: fileURL) } catch { }
    }

    private func persist(to fileURL: URL) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Payload(entries: values, suppressed: Array(suppressed).sorted()))
        try data.write(to: fileURL, options: .atomic)
    }

    private func normalizedKey(_ source: String) -> String {
        Self.normalizedStaticKey(source)
    }

    private static func normalizedStaticKey(_ source: String) -> String {
        source.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private struct Payload: Codable {
        let entries: [VoiceDictionaryEntry]
        let suppressed: [String]?
    }

    private static func defaultURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VoxPocket", isDirectory: true)
            .appendingPathComponent("voice-dictionary.json", isDirectory: false)
    }
}

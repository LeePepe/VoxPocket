import Foundation
import Synchronization
import VoxCore
import Persistence

/// 实时将自定义词表桥接为 `VoxKit` 的 `RecognitionHintsProviding`。
///
/// 通过内存快照缓存（`Mutex<Snapshot>`）满足同步 `currentRecognitionHints()` 契约，
/// 词表变更后刷新快照即可在下次录音立即生效，无须重建长期持有的 ASR Engine。
/// 绝不打印或上报任何词条正文（宪法 IV）。
public final class VoiceDictionaryHintsProvider: RecognitionHintsProviding, Sendable {
    private struct Snapshot: Sendable {
        var entries: [VoiceDictionaryEntry] = []
        var cloudHotwordsEnabled: Bool = false
        var locale: Locale? = nil
    }

    private let state: Mutex<Snapshot>
    private let maximumHotwords: Int
    private let isCloudChannel: Bool

    /// - Parameters:
    ///   - initialEntries: 初始词表快照。
    ///   - cloudHotwordsEnabled: 是否允许向云端 ASR 发送词表热词（端侧 Apple Speech 始终可用）。
    ///   - isCloudChannel: `true` 表示用于云端 ASR/Workflow（受 `cloudHotwordsEnabled` 开关控制）；`false` 表示端侧识别（始终生效）。
    ///   - locale: 可选语种提示。
    ///   - maximumHotwords: 上限（VoxKit 0.2.0 默认最大 100 条）。
    public init(
        initialEntries: [VoiceDictionaryEntry] = [],
        cloudHotwordsEnabled: Bool = false,
        isCloudChannel: Bool = true,
        locale: Locale? = nil,
        maximumHotwords: Int = 100
    ) {
        self.state = Mutex(Snapshot(
            entries: initialEntries,
            cloudHotwordsEnabled: cloudHotwordsEnabled,
            locale: locale
        ))
        self.maximumHotwords = max(0, maximumHotwords)
        self.isCloudChannel = isCloudChannel
    }

    /// 供词表保存/同步/开关切换后立即更新内存快照。
    public func update(entries: [VoiceDictionaryEntry]) {
        state.withLock { $0.entries = entries }
    }

    public func updateCloudHotwordsEnabled(_ enabled: Bool) {
        state.withLock { $0.cloudHotwordsEnabled = enabled }
    }

    public func updateLocale(_ locale: Locale?) {
        state.withLock { $0.locale = locale }
    }

    /// 生成供端侧渠道使用的视图（共享同一份底层状态快照，端侧忽略云端开关）。
    public func onDeviceView() -> any RecognitionHintsProviding {
        OnDeviceRecognitionHintsProxy(source: self)
    }

    public func currentRecognitionHints() -> RecognitionHints {
        currentRecognitionHints(forCloudChannel: isCloudChannel)
    }

    fileprivate func currentRecognitionHints(forCloudChannel cloud: Bool) -> RecognitionHints {
        let snapshot = state.withLock { $0 }
        if cloud && !snapshot.cloudHotwordsEnabled {
            return RecognitionHints(hotwords: [], locale: snapshot.locale, maximumHotwords: 0)
        }
        return Self.makeRecognitionHints(
            from: snapshot.entries,
            locale: snapshot.locale,
            limit: maximumHotwords
        )
    }

    /// 确定性地将活跃词表映射为 `RecognitionHints`（手动词条优先于自动学习词条，按更新时间倒序去重）。
    public static func makeRecognitionHints(
        from entries: [VoiceDictionaryEntry],
        locale: Locale? = nil,
        limit: Int = 100
    ) -> RecognitionHints {
        let boundedLimit = max(0, min(limit, 100))
        guard boundedLimit > 0 else {
            return RecognitionHints(hotwords: [], locale: locale, maximumHotwords: 0)
        }
        let sorted = entries
            .filter(\.isEffective)
            .sorted { lhs, rhs in
                if lhs.origin != rhs.origin {
                    return lhs.origin == .manual
                }
                if lhs.kind != rhs.kind {
                    return lhs.kind == .hotword
                }
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }

        var hotwords: [HotwordEntry] = []
        var seenPhrases = Set<String>()
        for entry in sorted {
            let phrase = entry.canonicalPhrase
            guard !phrase.isEmpty, phrase.count <= 64 else { continue }
            let phraseKey = normalizedKey(phrase)
            guard !phraseKey.isEmpty, seenPhrases.insert(phraseKey).inserted else { continue }
            var aliases: [String] = []
            var seenAliases = Set<String>([phraseKey])
            if entry.kind == .hotword {
                for alias in entry.aliases {
                    let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = normalizedKey(trimmed)
                    guard !trimmed.isEmpty, trimmed.count <= 64, seenAliases.insert(key).inserted else { continue }
                    aliases.append(trimmed)
                }
            } else {
                let source = entry.source.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = normalizedKey(source)
                if !source.isEmpty, source.count <= 64, seenAliases.insert(key).inserted {
                    aliases.append(source)
                }
            }
            let weight: Double = entry.origin == .manual ? 1.5 : 1.0
            hotwords.append(HotwordEntry(phrase: phrase, aliases: aliases, weight: weight))
            if hotwords.count >= boundedLimit { break }
        }
        return RecognitionHints(hotwords: hotwords, locale: locale, maximumHotwords: boundedLimit)
    }

    private static func normalizedKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

private struct OnDeviceRecognitionHintsProxy: RecognitionHintsProviding, Sendable {
    let source: VoiceDictionaryHintsProvider

    func currentRecognitionHints() -> RecognitionHints {
        source.currentRecognitionHints(forCloudChannel: false)
    }
}

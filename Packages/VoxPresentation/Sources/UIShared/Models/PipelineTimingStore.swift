import Combine
import CoreModels
import Foundation

/// 纯内存语音管道耗时环形缓冲 Store（遵循宪法 IV：不落磁盘、不打日志、零用户文本）。
///
/// 保留最近 `capacity`（默认 10）条 `PipelineTimingRecord`，最新记录始终在索引 0。
/// 供 ViewModel 写入、macOS MenuBar 实时订阅展示，并支持测试隔离注入。
@MainActor
public final class PipelineTimingStore: ObservableObject {
    public static let defaultCapacity = 10

    public let capacity: Int
    @Published public private(set) var recentRecords: [PipelineTimingRecord] = []
    /// 当前生效的非敏感 ASR 引擎简称（如 "豆包 Seed-ASR" / "Azure Realtime" / "Apple Speech"）。
    @Published public private(set) var activeASRLabel: String?
    /// 当前生效的非敏感 LLM 精炼简称（如 "本地网关" / "Azure Foundry" / "Apple Intelligence"）。
    @Published public private(set) var activeLLMLabel: String?

    public var latest: PipelineTimingRecord? {
        recentRecords.first
    }

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// 同步当前生效的非敏感 ASR / LLM 提供商简称（严禁包含 URL、端口或凭据）。
    public func updateActiveProviderLabels(asr: String?, llm: String?) {
        let sanitizedASR = Self.sanitizedLabel(asr)
        let sanitizedLLM = Self.sanitizedLabel(llm)
        if activeASRLabel != sanitizedASR {
            activeASRLabel = sanitizedASR
        }
        if activeLLMLabel != sanitizedLLM {
            activeLLMLabel = sanitizedLLM
        }
    }

    /// 写入一条耗时记录，置顶并按容量上限裁剪最旧条目。
    public func record(_ entry: PipelineTimingRecord) {
        var next = [entry]
        next.append(contentsOf: recentRecords.prefix(max(0, capacity - 1)))
        recentRecords = next
    }

    /// 清空全部内存耗时记录。
    public func clear() {
        recentRecords = []
    }

    private static func sanitizedLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

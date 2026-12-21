import Foundation

/// 单次语音管道（ASR 识别 + LLM 精炼）的纯数值耗时记录。
///
/// 严守宪法 IV 隐私红线：本结构只包含耗时毫秒数、时间戳、入口枚举与非敏感提供商简称，
/// 绝不包含或引用任何语音音频、转写原文、精炼结果或敏感端点/凭据。
public struct PipelineTimingRecord: Identifiable, Equatable, Sendable {
    public enum EntryPoint: String, CaseIterable, Equatable, Sendable {
        case quickRecording
        case workspace

        public var shortLabel: String {
            switch self {
            case .quickRecording: "快捷"
            case .workspace: "主窗"
            }
        }
    }

    public let id: UUID
    public let timestamp: Date
    public let entryPoint: EntryPoint
    /// 松手停止录音到最终识别文本收敛的毫秒数（不包含说话录音时长）。
    public let asrDurationMs: Int?
    /// LLM 精炼耗时毫秒数；关闭或跳过自动精炼时为 `nil`（不伪造 `0ms`）。
    public let refinementDurationMs: Int?
    /// 非敏感 ASR 提供商简称（如 "豆包 Seed-ASR" / "Azure Realtime" / "Azure Batch" / "Apple Speech" / "WhisperKit"）。
    public let asrProviderLabel: String?
    /// 非敏感 LLM 提供商简称（如 "Azure Foundry" / "Apple Intelligence"）。
    public let llmProviderLabel: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        entryPoint: EntryPoint,
        asrDurationMs: Int?,
        refinementDurationMs: Int?,
        asrProviderLabel: String? = nil,
        llmProviderLabel: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.entryPoint = entryPoint
        self.asrDurationMs = asrDurationMs.map { max(0, $0) }
        self.refinementDurationMs = refinementDurationMs.map { max(0, $0) }
        self.asrProviderLabel = Self.sanitizedLabel(asrProviderLabel)
        self.llmProviderLabel = Self.sanitizedLabel(llmProviderLabel)
    }

    /// 松手后识别与精炼两段耗时的总和（毫秒）；当两段均缺失时返回 `nil`。
    public var totalPostReleaseMs: Int? {
        switch (asrDurationMs, refinementDurationMs) {
        case let (asr?, refine?):
            return asr + refine
        case let (asr?, nil):
            return asr
        case let (nil, refine?):
            return refine
        case (nil, nil):
            return nil
        }
    }

    /// 紧凑摘要文本，例如 `识别 320ms · 精炼 480ms` 或 `识别 1.2s · 精炼 跳过`。
    public var compactSummary: String {
        let asrText = asrDurationMs.map(Self.formatDuration(ms:)) ?? "—"
        let refineText = refinementDurationMs.map(Self.formatDuration(ms:)) ?? "跳过"
        return "识别 \(asrText) · 精炼 \(refineText)"
    }

    /// 最近一次识别耗时展示行（含非敏感提供商标签）。
    public var asrDetailLine: String {
        let value = asrDurationMs.map(Self.formatDuration(ms:)) ?? "—"
        if let asrProviderLabel {
            return "最近识别：\(value)（\(asrProviderLabel)）"
        }
        return "最近识别：\(value)"
    }

    /// 最近一次精炼耗时展示行（含非敏感提供商标签；跳过时明确展示「跳过」）。
    public var refinementDetailLine: String {
        guard let refinementDurationMs else {
            return "最近精炼：跳过"
        }
        let value = Self.formatDuration(ms: refinementDurationMs)
        if let llmProviderLabel {
            return "最近精炼：\(value)（\(llmProviderLabel)）"
        }
        return "最近精炼：\(value)"
    }

    /// 历史列表单行格式（时间戳 + 入口 + 识别/精炼耗时）。
    public func historyRowLabel(timeText: String) -> String {
        "\(timeText) [\(entryPoint.shortLabel)] \(compactSummary)"
    }

    /// 格式化毫秒时长：`< 1000ms` 显示整数毫秒（如 `320ms`），`>= 1000ms` 显示保留 1 位小数的秒（如 `1.2s`）。
    public static func formatDuration(ms: Int) -> String {
        let clamped = max(0, ms)
        if clamped < 1000 {
            return "\(clamped)ms"
        }
        let seconds = Double(clamped) / 1000.0
        return String(format: "%.1fs", seconds)
    }

    private static func sanitizedLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

import Foundation

/// 灵动岛实时更新快照（纯值类型；遵守宪法 IV 隐私红线：仅携带 5 柱波形与非敏感字数指标，绝不携带转写/精炼文本）。
public struct VoxLiveActivityStreamUpdate: Equatable, Sendable {
    public let audioBars: [Double]
    public let characterCount: Int

    public init(audioBars: [Double], characterCount: Int) {
        self.audioBars = audioBars
        self.characterCount = max(0, characterCount)
    }
}

/// 纯 Swift 节流器 + 5 柱波形采样器：合并高频音频电平与非敏感识别字数，
/// 按 250ms–350ms 最小间隔且仅在发生实质变化时触发灵动岛更新，避免 ActivityKit 限流。
/// 被节流窗口抑制的最新字数变化会被暂存，并在后续任意更新或尾随 flush（`flushPending(now:)`）时送达。
public struct VoxLiveActivityUpdateThrottler: Sendable {
    public static let barCount = 5
    public static let restBars: [Double] = [0.20, 0.30, 0.38, 0.30, 0.20]

    public let minInterval: TimeInterval
    private let barChangeThreshold: Double

    private var lastEmitDate: Date?
    private var lastEmittedBars: [Double]?
    private var lastEmittedCharacterCount: Int = 0
    private var latestCharacterCount: Int = 0
    private var hasPendingCharacterCount = false
    private var history: [Double]
    private var smoothedLevel: Double = 0
    private var hasReceivedAudioSample = false

    public init(
        minInterval: TimeInterval = 0.30,
        barChangeThreshold: Double = 0.06
    ) {
        self.minInterval = max(0.05, minInterval)
        self.barChangeThreshold = max(0.01, barChangeThreshold)
        self.history = Self.restBars
    }

    /// 是否存在因节流窗口暂未推送的最新字数更新。
    public var hasPendingCharacterCountUpdate: Bool {
        hasPendingCharacterCount && latestCharacterCount != lastEmittedCharacterCount
    }

    /// 距离下一次允许发送尾随更新还需等待的秒数（无待发送更新时返回 `nil`）。
    public func remainingDelayForPendingUpdate(now: Date = Date()) -> TimeInterval? {
        guard hasPendingCharacterCountUpdate else { return nil }
        guard let lastEmitDate else { return 0 }
        let elapsed = now.timeIntervalSince(lastEmitDate)
        return max(0, minInterval - elapsed)
    }

    public mutating func reset() {
        lastEmitDate = nil
        lastEmittedBars = nil
        lastEmittedCharacterCount = 0
        latestCharacterCount = 0
        hasPendingCharacterCount = false
        history = Self.restBars
        smoothedLevel = 0
        hasReceivedAudioSample = false
    }

    public mutating func ingest(
        audioLevel: Float? = nil,
        characterCount: Int? = nil,
        now: Date = Date(),
        force: Bool = false
    ) -> VoxLiveActivityStreamUpdate? {
        if let audioLevel {
            hasReceivedAudioSample = true
            advanceWaveform(with: audioLevel)
        }

        if let characterCount {
            let clamped = max(0, characterCount)
            if clamped != latestCharacterCount {
                latestCharacterCount = clamped
            }
            hasPendingCharacterCount = (latestCharacterCount != lastEmittedCharacterCount)
        }

        let targetCount = latestCharacterCount
        let currentBars = shapedBars()
        let countChanged = targetCount != lastEmittedCharacterCount
        let barsChanged: Bool
        if audioLevel != nil || hasReceivedAudioSample {
            barsChanged = Self.barsSignificantlyChanged(
                previous: lastEmittedBars,
                current: currentBars,
                threshold: barChangeThreshold
            )
        } else {
            barsChanged = false
        }

        guard force || countChanged || barsChanged else {
            return nil
        }

        // 首次识别出有效字数时不受前一次纯音频节流窗口阻塞，让用户立刻看到采集进度反馈。
        let isFirstNonZeroCount = (lastEmittedCharacterCount == 0 && targetCount > 0)
        if !force && !isFirstNonZeroCount, let lastEmitDate, now.timeIntervalSince(lastEmitDate) < minInterval {
            return nil
        }

        lastEmitDate = now
        lastEmittedBars = currentBars
        lastEmittedCharacterCount = targetCount
        hasPendingCharacterCount = false
        return VoxLiveActivityStreamUpdate(audioBars: currentBars, characterCount: targetCount)
    }

    /// 在节流窗口结束后刷新被暂存的尾随字数更新（如说话停顿或精炼收尾无新事件到来时）。
    public mutating func flushPending(now: Date = Date(), force: Bool = false) -> VoxLiveActivityStreamUpdate? {
        guard hasPendingCharacterCountUpdate else { return nil }
        return ingest(audioLevel: nil, characterCount: nil, now: now, force: force)
    }

    /// 计算去除首尾与多余空白后的可见字符数（仅返回整型计数，不保留原文）。
    public static func nonWhitespaceCharacterCount(of text: String) -> Int {
        text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .count
    }

    private mutating func advanceWaveform(with rawLevel: Float) {
        let clamped = rawLevel.isFinite ? Double(min(1.0, max(0.0, rawLevel))) : 0.0
        // 轻微增益曲线让正常说话音量在 5 柱波形上更有呼吸感
        let boosted = pow(clamped, 0.72)
        smoothedLevel = smoothedLevel * 0.45 + boosted * 0.55
        let barValue = min(1.0, max(0.14, 0.16 + smoothedLevel * 0.84))
        history.append(barValue)
        if history.count > Self.barCount {
            history.removeFirst(history.count - Self.barCount)
        }
    }

    private func shapedBars() -> [Double] {
        // 中间柱权重略高，两侧略柔，保持对称声波轮廓并保留历史起伏
        let weights: [Double] = [0.76, 0.92, 1.0, 0.92, 0.76]
        return zip(history, weights).map { sample, weight in
            let scaled = 0.14 + (sample - 0.14) * weight
            return (min(1.0, max(0.14, scaled)) * 100).rounded() / 100
        }
    }

    private static func barsSignificantlyChanged(
        previous: [Double]?,
        current: [Double],
        threshold: Double
    ) -> Bool {
        guard let previous, previous.count == current.count else { return true }
        for (lhs, rhs) in zip(previous, current) where abs(lhs - rhs) >= threshold {
            return true
        }
        return false
    }
}

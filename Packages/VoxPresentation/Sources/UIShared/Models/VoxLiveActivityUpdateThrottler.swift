import Foundation

/// 灵动岛实时更新快照（纯值类型；文本仅在内存态传递，严禁写入日志或遥测）。
public struct VoxLiveActivityStreamUpdate: Equatable, Sendable {
    public let audioBars: [Double]
    public let previewText: String?

    public init(audioBars: [Double], previewText: String?) {
        self.audioBars = audioBars
        self.previewText = previewText
    }
}

/// 纯 Swift 节流器 + 5 柱波形采样器：合并高频音频电平与实时转写/润色文本，
/// 按 250ms–350ms 最小间隔且仅在发生实质变化时触发灵动岛更新，避免 ActivityKit 限流。
public struct VoxLiveActivityUpdateThrottler: Sendable {
    public static let barCount = 5
    public static let restBars: [Double] = [0.20, 0.30, 0.38, 0.30, 0.20]

    private let minInterval: TimeInterval
    private let barChangeThreshold: Double
    private let maxPreviewLength: Int

    private var lastEmitDate: Date?
    private var lastEmittedBars: [Double]?
    private var lastEmittedPreview: String?
    private var history: [Double]
    private var smoothedLevel: Double = 0
    private var hasReceivedAudioSample = false

    public init(
        minInterval: TimeInterval = 0.30,
        barChangeThreshold: Double = 0.06,
        maxPreviewLength: Int = 80
    ) {
        self.minInterval = max(0.05, minInterval)
        self.barChangeThreshold = max(0.01, barChangeThreshold)
        self.maxPreviewLength = max(12, maxPreviewLength)
        self.history = Self.restBars
    }

    public mutating func reset() {
        lastEmitDate = nil
        lastEmittedBars = nil
        lastEmittedPreview = nil
        history = Self.restBars
        smoothedLevel = 0
        hasReceivedAudioSample = false
    }

    public mutating func ingest(
        audioLevel: Float? = nil,
        previewText: String? = nil,
        now: Date = Date(),
        force: Bool = false
    ) -> VoxLiveActivityStreamUpdate? {
        if let audioLevel {
            hasReceivedAudioSample = true
            advanceWaveform(with: audioLevel)
        }

        let normalizedPreview: String?
        if let previewText {
            normalizedPreview = Self.sanitizePreview(previewText, maxLength: maxPreviewLength)
        } else {
            normalizedPreview = lastEmittedPreview
        }

        let currentBars = shapedBars()
        let previewChanged = normalizedPreview != lastEmittedPreview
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

        guard force || previewChanged || barsChanged else {
            return nil
        }

        // 首次识别出非空转写文字时不受前一次纯音频节流窗口阻塞，让用户立刻看到首句实时字幕。
        let isFirstNonEmptyPreview = (lastEmittedPreview == nil && normalizedPreview != nil)
        if !force && !isFirstNonEmptyPreview, let lastEmitDate, now.timeIntervalSince(lastEmitDate) < minInterval {
            return nil
        }

        lastEmitDate = now
        lastEmittedBars = currentBars
        lastEmittedPreview = normalizedPreview
        return VoxLiveActivityStreamUpdate(audioBars: currentBars, previewText: normalizedPreview)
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

    public static func sanitizePreview(_ text: String, maxLength: Int = 80) -> String? {
        let collapsed = text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength {
            return collapsed
        }
        return String(collapsed.prefix(max(1, maxLength - 1))) + "…"
    }
}

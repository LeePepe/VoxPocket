import SwiftUI

/// Six semantic aura phases aligned with `AtmosphereGlass` gem-tone palette (`#52BDB8`, `#578FE6`, `#9480E6`, `#57BD99`, `#38BDF8`, `#E67580`).
public enum VoxCaptureIslandPhase: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case listening
    case transcribing
    case refining
    case completedReceipt
    case todoFocusPinned
    case errorAlert

    public var primaryHex: String {
        switch self {
        case .listening:        "#52BDB8"
        case .transcribing:     "#578FE6"
        case .refining:         "#9480E6"
        case .completedReceipt: "#57BD99"
        case .todoFocusPinned:  "#38BDF8"
        case .errorAlert:       "#E67580"
        }
    }

    public var accentColor: Color {
        switch self {
        case .listening:
            Color(.sRGB, red: 0.32, green: 0.74, blue: 0.72, opacity: 1.0)
        case .transcribing:
            Color(.sRGB, red: 0.34, green: 0.56, blue: 0.90, opacity: 1.0)
        case .refining:
            Color(.sRGB, red: 0.58, green: 0.50, blue: 0.90, opacity: 1.0)
        case .completedReceipt:
            Color(.sRGB, red: 0.34, green: 0.74, blue: 0.60, opacity: 1.0)
        case .todoFocusPinned:
            Color(.sRGB, red: 0.22, green: 0.74, blue: 0.97, opacity: 1.0)
        case .errorAlert:
            Color(.sRGB, red: 0.90, green: 0.46, blue: 0.50, opacity: 1.0)
        }
    }

    public var symbolName: String {
        switch self {
        case .listening: "waveform"
        case .transcribing: "waveform.badge.magnifyingglass"
        case .refining: "sparkles"
        case .completedReceipt: "checkmark.circle.fill"
        case .todoFocusPinned: "timer"
        case .errorAlert: "exclamationmark.triangle.fill"
        }
    }

    public var localizedPhaseTitle: String {
        localizedTitle(for: .todo)
    }

    public func localizedTitle(for destination: VoxCaptureIslandDestination) -> String {
        switch self {
        case .listening:
            "正在聆听"
        case .transcribing:
            "转写中"
        case .refining:
            "润色中"
        case .completedReceipt:
            destination == .clipboard ? "已复制" : "已存入待办"
        case .todoFocusPinned:
            "焦点盯防"
        case .errorAlert:
            "录音中断"
        }
    }
}

/// Strong-typed capture destination so Dynamic Island never depends on fragile Chinese strings.
public enum VoxCaptureIslandDestination: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case clipboard = "text"
    case todo = "todo"

    public var badgeTitle: String {
        switch self {
        case .clipboard: "剪贴板"
        case .todo: "待办"
        }
    }

    public var legacyModeLabel: String {
        switch self {
        case .clipboard: "复制文字"
        case .todo: "存入待办"
        }
    }

    public var badgeSymbolName: String {
        switch self {
        case .clipboard: "doc.on.clipboard"
        case .todo: "checklist"
        }
    }

    /// 兼容旧版本未携带 `destination` 字段时，从既有 `mode` 字符串安全推断。
    public static func inferred(from rawMode: String) -> VoxCaptureIslandDestination {
        let normalized = rawMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "text" || normalized == "clipboard" || rawMode.contains("复制") || rawMode.contains("剪贴板") {
            return .clipboard
        }
        return .todo
    }
}

public struct VoxIslandSubtaskPayload: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public var title: String
    public var isCompleted: Bool

    public init(id: String = UUID().uuidString, title: String, isCompleted: Bool = false) {
        self.id = id
        self.title = String(title.prefix(28))
        self.isCompleted = isCompleted
    }
}

/// 跨平台可单测的灵动岛展示与文案映射器（纯值计算，不含日志/遥测）。
public enum VoxCaptureIslandDisplayMapper {
    public static let waveformBarCount = 5
    public static let maxLivePreviewLength = 80
    public static let maxClipboardSummaryLength = 60
    public static let defaultRestBars: [Double] = [0.22, 0.34, 0.42, 0.34, 0.22]

    public static func normalizedBars(_ rawBars: [Double]) -> [Double] {
        guard !rawBars.isEmpty else { return defaultRestBars }
        let clamped = rawBars.prefix(waveformBarCount).map { value -> Double in
            guard value.isFinite else { return 0.16 }
            return min(1.0, max(0.12, value))
        }
        if clamped.count == waveformBarCount {
            return clamped
        }
        let padding = Array(repeating: clamped.last ?? 0.22, count: waveformBarCount - clamped.count)
        return clamped + padding
    }

    public static func sanitizePreviewText(_ text: String?, maxLength: Int = maxLivePreviewLength) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        guard maxLength > 0 else { return nil }
        if collapsed.count <= maxLength {
            return collapsed
        }
        let prefixLength = max(1, maxLength - 1)
        return String(collapsed.prefix(prefixLength)) + "…"
    }

    public static func compactTrailingBadge(
        phase: VoxCaptureIslandPhase,
        destination: VoxCaptureIslandDestination,
        completedSubtasks: Int,
        totalSubtasks: Int
    ) -> String {
        switch phase {
        case .listening:
            return "REC"
        case .transcribing:
            return "转写"
        case .refining:
            return "润色"
        case .completedReceipt:
            return destination == .clipboard ? "已复制" : "已存入"
        case .todoFocusPinned:
            if destination == .todo && totalSubtasks > 0 {
                return "\(min(completedSubtasks, totalSubtasks))/\(totalSubtasks)"
            }
            return "待办"
        case .errorAlert:
            return "重试"
        }
    }

    /// Expanded 右上角（非录音态）文案：严禁在无子任务或非待办模式下误报 `0/1`。
    public static func expandedTrailingStatus(
        phase: VoxCaptureIslandPhase,
        destination: VoxCaptureIslandDestination,
        statusReceiptText: String?,
        completedSubtasks: Int,
        totalSubtasks: Int
    ) -> String {
        if let receipt = statusReceiptText?.trimmingCharacters(in: .whitespacesAndNewlines), !receipt.isEmpty {
            return receipt
        }
        switch phase {
        case .listening:
            return destination.badgeTitle
        case .transcribing:
            return "转写中"
        case .refining:
            return "润色中"
        case .completedReceipt:
            return destination == .clipboard ? "已复制到剪贴板" : "已存入待办"
        case .todoFocusPinned:
            if destination == .todo && totalSubtasks > 0 {
                return "\(min(completedSubtasks, totalSubtasks))/\(totalSubtasks)"
            }
            return destination.badgeTitle
        case .errorAlert:
            return "请重试"
        }
    }

    public static func defaultReceiptBanner(for destination: VoxCaptureIslandDestination) -> String {
        destination == .clipboard ? "已复制到剪贴板" : "已存入待办"
    }

    public static func primaryPreviewText(
        phase: VoxCaptureIslandPhase,
        destination: VoxCaptureIslandDestination,
        livePreviewText: String?,
        subtitle: String?,
        title: String
    ) -> String {
        if let preview = sanitizePreviewText(
            livePreviewText,
            maxLength: (phase == .completedReceipt && destination == .clipboard) ? maxClipboardSummaryLength : maxLivePreviewLength
        ) {
            return preview
        }
        if let subtitle = sanitizePreviewText(subtitle, maxLength: maxLivePreviewLength) {
            return subtitle
        }
        switch phase {
        case .listening:
            return "请开始说话…"
        case .transcribing:
            return "正在识别语音内容…"
        case .refining:
            return "正在整理润色文字…"
        case .completedReceipt:
            return destination == .clipboard ? "内容已写入系统剪贴板，可直接粘贴" : title
        case .todoFocusPinned:
            return title
        case .errorAlert:
            return title.isEmpty ? "未检测到有效语音，请重试" : title
        }
    }

    public static func formattedElapsed(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }
}

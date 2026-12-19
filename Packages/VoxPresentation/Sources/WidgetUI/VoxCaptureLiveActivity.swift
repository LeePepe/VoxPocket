import SwiftUI

#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import AppIntents
import WidgetKit

public struct VoxCaptureActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var mode: String
        public var destination: VoxCaptureIslandDestination
        public var elapsedSeconds: Int
        public var recordingStartedAt: Date?
        public var isRecording: Bool
        public var phase: VoxCaptureIslandPhase
        public var audioBars: [Double]
        public var livePreviewText: String?
        public var todoID: String?
        public var title: String
        public var subtitle: String?
        public var priorityBadge: String
        public var subtasks: [VoxIslandSubtaskPayload]
        public var completedSubtasks: Int
        public var totalSubtasks: Int
        public var statusReceiptText: String?

        public init(
            mode: String,
            destination: VoxCaptureIslandDestination? = nil,
            elapsedSeconds: Int = 0,
            recordingStartedAt: Date? = nil,
            isRecording: Bool = true,
            phase: VoxCaptureIslandPhase = .listening,
            audioBars: [Double] = VoxCaptureIslandDisplayMapper.defaultRestBars,
            livePreviewText: String? = nil,
            todoID: String? = nil,
            title: String = "正在聆听…",
            subtitle: String? = nil,
            priorityBadge: String = "P0",
            subtasks: [VoxIslandSubtaskPayload] = [],
            completedSubtasks: Int = 0,
            totalSubtasks: Int = 0,
            statusReceiptText: String? = nil
        ) {
            let resolvedDestination = destination ?? VoxCaptureIslandDestination.inferred(from: mode)
            self.mode = mode
            self.destination = resolvedDestination
            self.elapsedSeconds = max(0, elapsedSeconds)
            self.recordingStartedAt = recordingStartedAt
            self.isRecording = isRecording
            self.phase = phase
            self.audioBars = VoxCaptureIslandDisplayMapper.normalizedBars(audioBars)
            let previewLimit = (phase == .completedReceipt && resolvedDestination == .clipboard)
                ? VoxCaptureIslandDisplayMapper.maxClipboardSummaryLength
                : VoxCaptureIslandDisplayMapper.maxLivePreviewLength
            self.livePreviewText = VoxCaptureIslandDisplayMapper.sanitizePreviewText(
                livePreviewText,
                maxLength: previewLimit
            )
            self.todoID = todoID
            self.title = String(title.prefix(24))
            self.subtitle = subtitle.map { String($0.prefix(64)) }
            self.priorityBadge = priorityBadge
            self.subtasks = Array(subtasks.prefix(3))
            self.completedSubtasks = max(0, completedSubtasks)
            self.totalSubtasks = max(0, totalSubtasks)
            self.statusReceiptText = statusReceiptText
        }

        private enum CodingKeys: String, CodingKey {
            case mode, destination, elapsedSeconds, recordingStartedAt, isRecording, phase
            case audioBars, livePreviewText, todoID, title, subtitle, priorityBadge
            case subtasks, completedSubtasks, totalSubtasks, statusReceiptText
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let mode = try container.decode(String.self, forKey: .mode)
            let decodedDestination = try container.decodeIfPresent(VoxCaptureIslandDestination.self, forKey: .destination)
            let resolvedDestination = decodedDestination ?? VoxCaptureIslandDestination.inferred(from: mode)
            let elapsedSeconds = try container.decodeIfPresent(Int.self, forKey: .elapsedSeconds) ?? 0
            let recordingStartedAt = try container.decodeIfPresent(Date.self, forKey: .recordingStartedAt)
            let isRecording = try container.decodeIfPresent(Bool.self, forKey: .isRecording) ?? false
            let phase = try container.decodeIfPresent(VoxCaptureIslandPhase.self, forKey: .phase) ?? .listening
            let audioBars = try container.decodeIfPresent([Double].self, forKey: .audioBars)
                ?? VoxCaptureIslandDisplayMapper.defaultRestBars
            let livePreviewText = try container.decodeIfPresent(String.self, forKey: .livePreviewText)
            let todoID = try container.decodeIfPresent(String.self, forKey: .todoID)
            let title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
            let subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
            let priorityBadge = try container.decodeIfPresent(String.self, forKey: .priorityBadge) ?? "P0"
            let subtasks = try container.decodeIfPresent([VoxIslandSubtaskPayload].self, forKey: .subtasks) ?? []
            let completedSubtasks = try container.decodeIfPresent(Int.self, forKey: .completedSubtasks) ?? 0
            let totalSubtasks = try container.decodeIfPresent(Int.self, forKey: .totalSubtasks) ?? 0
            let statusReceiptText = try container.decodeIfPresent(String.self, forKey: .statusReceiptText)
            self.init(
                mode: mode,
                destination: resolvedDestination,
                elapsedSeconds: elapsedSeconds,
                recordingStartedAt: recordingStartedAt,
                isRecording: isRecording,
                phase: phase,
                audioBars: audioBars,
                livePreviewText: livePreviewText,
                todoID: todoID,
                title: title,
                subtitle: subtitle,
                priorityBadge: priorityBadge,
                subtasks: subtasks,
                completedSubtasks: completedSubtasks,
                totalSubtasks: totalSubtasks,
                statusReceiptText: statusReceiptText
            )
        }
    }

    public var sessionID: String
    public init(sessionID: String) { self.sessionID = sessionID }
}

@available(iOS 16.1, *)
public struct VoxCaptureLiveActivity: Widget {
    public init() {}

    public var body: some WidgetConfiguration {
        ActivityConfiguration(for: VoxCaptureActivityAttributes.self) { context in
            VoxCaptureLockScreenCard(state: context.state)
                .activityBackgroundTint(.black.opacity(0.90))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let accent = state.phase.accentColor
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VoxIslandExpandedLeadingHeader(state: state)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VoxIslandExpandedTrailingStatus(state: state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VoxIslandExpandedBottomBody(state: state)
                }
            } compactLeading: {
                VoxIslandCompactLeadingView(state: state)
            } compactTrailing: {
                VoxIslandCompactTrailingView(state: state)
            } minimal: {
                VoxIslandMinimalView(state: state, accent: accent)
            }
            .keylineTint(accent)
        }
    }

    public static let stopRecordingURL = URL(string: "voxpocket://stopRecording")!
}

// MARK: - Compact & Minimal Views

@available(iOS 16.1, *)
private struct VoxIslandCompactLeadingView: View {
    let state: VoxCaptureActivityAttributes.ContentState

    var body: some View {
        let accent = state.phase.accentColor
        if state.phase == .listening && state.isRecording {
            HStack(spacing: 3) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 6, height: 6)
                VoxIslandWaveformView(
                    bars: Array(state.audioBars.prefix(3)),
                    tint: accent,
                    barWidth: 2.5,
                    spacing: 1.5,
                    maxHeight: 13
                )
            }
            .padding(.leading, 2)
        } else {
            Image(systemName: state.phase.symbolName)
                .font(.caption.weight(.bold))
                .foregroundStyle(accent)
        }
    }
}

@available(iOS 16.1, *)
private struct VoxIslandCompactTrailingView: View {
    let state: VoxCaptureActivityAttributes.ContentState

    var body: some View {
        let accent = state.phase.accentColor
        if state.isRecording {
            VoxIslandLiveTimerText(
                startedAt: state.recordingStartedAt,
                fallbackSeconds: state.elapsedSeconds,
                font: .caption2.weight(.semibold).monospacedDigit(),
                color: accent
            )
            .frame(minWidth: 38, alignment: .trailing)
        } else {
            Text(
                VoxCaptureIslandDisplayMapper.compactTrailingBadge(
                    phase: state.phase,
                    destination: state.destination,
                    completedSubtasks: state.completedSubtasks,
                    totalSubtasks: state.totalSubtasks
                )
            )
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(accent)
            .lineLimit(1)
        }
    }
}

@available(iOS 16.1, *)
private struct VoxIslandMinimalView: View {
    let state: VoxCaptureActivityAttributes.ContentState
    let accent: Color

    var body: some View {
        if state.phase == .listening && state.isRecording {
            ZStack {
                Circle()
                    .fill(Color.red.opacity(0.24))
                    .frame(width: 14, height: 14)
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
            }
        } else {
            Image(systemName: state.phase.symbolName)
                .font(.caption2.weight(.bold))
                .foregroundStyle(accent)
        }
    }
}

// MARK: - Expanded Regions

@available(iOS 16.1, *)
private struct VoxIslandExpandedLeadingHeader: View {
    let state: VoxCaptureActivityAttributes.ContentState

    var body: some View {
        let accent = state.phase.accentColor
        HStack(spacing: 6) {
            if state.phase == .listening && state.isRecording {
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
            } else {
                Image(systemName: state.phase.symbolName)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(accent)
            }
            Text(state.phase.localizedTitle(for: state.destination))
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(state.destination.badgeTitle)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(accent.opacity(0.18), in: Capsule())
        }
    }
}

@available(iOS 16.1, *)
private struct VoxIslandExpandedTrailingStatus: View {
    let state: VoxCaptureActivityAttributes.ContentState

    var body: some View {
        let accent = state.phase.accentColor
        if state.isRecording {
            VoxIslandLiveTimerText(
                startedAt: state.recordingStartedAt,
                fallbackSeconds: state.elapsedSeconds,
                font: .headline.weight(.bold).monospacedDigit(),
                color: accent
            )
            .frame(minWidth: 50, alignment: .trailing)
        } else {
            Text(
                VoxCaptureIslandDisplayMapper.expandedTrailingStatus(
                    phase: state.phase,
                    destination: state.destination,
                    statusReceiptText: state.statusReceiptText,
                    completedSubtasks: state.completedSubtasks,
                    totalSubtasks: state.totalSubtasks
                )
            )
            .font(.caption.weight(.bold).monospacedDigit())
            .foregroundStyle(accent)
            .lineLimit(1)
        }
    }
}

@available(iOS 16.1, *)
private struct VoxIslandExpandedBottomBody: View {
    let state: VoxCaptureActivityAttributes.ContentState

    var body: some View {
        let accent = state.phase.accentColor
        let preview = VoxCaptureIslandDisplayMapper.primaryPreviewText(
            phase: state.phase,
            destination: state.destination,
            livePreviewText: state.livePreviewText,
            subtitle: state.subtitle,
            title: state.title
        )

        if state.isRecording {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VoxIslandWaveformView(
                        bars: state.audioBars,
                        tint: accent,
                        barWidth: 4,
                        spacing: 3,
                        maxHeight: 24
                    )
                    Text(preview)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(state.livePreviewText == nil ? .white.opacity(0.60) : .white)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Button(intent: CancelCaptureIntent()) {
                        Label("取消", systemImage: "xmark")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white.opacity(0.75))
                    .accessibilityLabel("取消录音")

                    Button(intent: FinishCaptureIntent()) {
                        Label("完成", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .accessibilityLabel("完成录音")
                }
            }
        } else if state.phase == .transcribing || state.phase == .refining {
            HStack(alignment: .center, spacing: 10) {
                VoxIslandWaveformView(
                    bars: state.phase == .transcribing ? [0.35, 0.72, 0.50, 0.80, 0.40] : [0.55, 0.42, 0.86, 0.62, 0.48],
                    tint: accent,
                    barWidth: 3.5,
                    spacing: 2.5,
                    maxHeight: 20
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(preview)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if state.phase == .errorAlert {
            HStack(spacing: 8) {
                Text(preview)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(intent: ToggleQuickCaptureIntent()) {
                    Label("重试", systemImage: "mic.fill")
                        .font(.caption.weight(.bold))
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
            }
        } else if state.destination == .clipboard || state.todoID == nil || (state.todoID?.isEmpty ?? true) {
            VStack(alignment: .leading, spacing: 4) {
                Text(preview)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(2)
                Text("已复制到系统剪贴板，可直接粘贴")
                    .font(.caption2)
                    .foregroundStyle(accent.opacity(0.92))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VoxIslandTodoInteractiveBody(state: state, accent: accent)
        }
    }
}

@available(iOS 16.1, *)
private struct VoxIslandTodoInteractiveBody: View {
    let state: VoxCaptureActivityAttributes.ContentState
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(state.title)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)

            if let desc = state.subtitle, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }

            if !state.subtasks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(state.subtasks) { sub in
                            Button(intent: TodoIslandActionIntent(actionKind: "subtask", todoID: state.todoID ?? "", subtaskID: sub.id)) {
                                HStack(spacing: 4) {
                                    Image(systemName: sub.isCompleted ? "checkmark.circle.fill" : "circle")
                                        .font(.caption2.weight(.bold))
                                    Text(sub.title)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.horizontal, -14)
            }

            if let todoID = state.todoID, !todoID.isEmpty {
                HStack(spacing: 8) {
                    Button(intent: ToggleQuickCaptureIntent()) {
                        Text("🎙️ 语音补录")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)

                    Button(intent: TodoIslandActionIntent(actionKind: "aiDoIt", todoID: todoID)) {
                        Text("✨ AI 直接做")
                            .font(.caption2.weight(.bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                }
            }
        }
    }
}

// MARK: - Lock Screen Banner Card

@available(iOS 16.1, *)
private struct VoxCaptureLockScreenCard: View {
    let state: VoxCaptureActivityAttributes.ContentState

    var body: some View {
        let accent = state.phase.accentColor
        let preview = VoxCaptureIslandDisplayMapper.primaryPreviewText(
            phase: state.phase,
            destination: state.destination,
            livePreviewText: state.livePreviewText,
            subtitle: state.subtitle,
            title: state.title
        )

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VoxIslandExpandedLeadingHeader(state: state)
                Spacer(minLength: 8)
                VoxIslandExpandedTrailingStatus(state: state)
            }

            if state.isRecording {
                HStack(alignment: .center, spacing: 10) {
                    VoxIslandWaveformView(
                        bars: state.audioBars,
                        tint: accent,
                        barWidth: 4,
                        spacing: 3,
                        maxHeight: 24
                    )
                    Text(preview)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(state.livePreviewText == nil ? .white.opacity(0.62) : .white)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Button(intent: CancelCaptureIntent()) {
                        Label("取消", systemImage: "xmark")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white.opacity(0.75))
                    .accessibilityLabel("取消录音")

                    Button(intent: FinishCaptureIntent()) {
                        Label("完成", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .accessibilityLabel("完成录音")
                }
            } else if let todoID = state.todoID, !todoID.isEmpty, state.destination == .todo, state.phase != .errorAlert {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.title.isEmpty ? state.mode : state.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(preview)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Button(intent: TodoIslandActionIntent(actionKind: "done", todoID: todoID)) {
                            Image(systemName: "circle")
                                .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(accent)

                        Button(intent: TodoIslandActionIntent(actionKind: "snooze15m", todoID: todoID)) {
                            Text("⏰ +15m")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                Text(preview)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
    }
}

// MARK: - Shared Live Activity Subviews

@available(iOS 16.1, *)
private struct VoxIslandLiveTimerText: View {
    let startedAt: Date?
    let fallbackSeconds: Int
    let font: Font
    let color: Color

    var body: some View {
        if let startedAt {
            Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
                .font(font)
                .foregroundStyle(color)
                .multilineTextAlignment(.trailing)
        } else {
            Text(VoxCaptureIslandDisplayMapper.formattedElapsed(fallbackSeconds))
                .font(font)
                .foregroundStyle(color)
                .contentTransition(.numericText())
        }
    }
}

@available(iOS 16.1, *)
private struct VoxIslandWaveformView: View {
    let bars: [Double]
    let tint: Color
    let barWidth: CGFloat
    let spacing: CGFloat
    let maxHeight: CGFloat

    var body: some View {
        let normalized = bars.isEmpty ? VoxCaptureIslandDisplayMapper.defaultRestBars : bars
        HStack(alignment: .center, spacing: spacing) {
            ForEach(Array(normalized.enumerated()), id: \.offset) { _, value in
                let clamped = min(1.0, max(0.14, value))
                Capsule(style: .continuous)
                    .fill(tint)
                    .frame(width: barWidth, height: max(4, maxHeight * CGFloat(clamped)))
            }
        }
        .frame(height: maxHeight, alignment: .center)
        .animation(.easeOut(duration: 0.22), value: normalized)
    }
}

// MARK: - Live Activity & Audio Recording Intents

@available(iOS 18.0, *)
public struct TodoIslandActionIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "灵动岛待办原位操作"
    public static let description = IntentDescription("在灵动岛上直接勾选子任务、一键完成、+15m 延后或顺延至习惯锚点")
    public static let openAppWhenRun: Bool = false
    public static let didRequestActionNotification = Notification.Name("vox.liveActivity.todoAction")
    @MainActor public static var performHandler: ((_ actionKind: String, _ todoID: String, _ subtaskID: String?) async -> Void)?

    @Parameter(title: "动作类型")
    public var actionKind: String

    @Parameter(title: "待办 ID")
    public var todoID: String

    @Parameter(title: "子任务 ID")
    public var subtaskID: String?

    public init() {
        self.actionKind = "done"
        self.todoID = ""
        self.subtaskID = nil
    }

    public init(actionKind: String, todoID: String, subtaskID: String? = nil) {
        self.actionKind = actionKind
        self.todoID = todoID
        self.subtaskID = subtaskID
    }

    @MainActor
    public func perform() async throws -> some IntentResult {
        if let handler = Self.performHandler {
            await handler(actionKind, todoID, subtaskID)
        } else {
            var info: [String: String] = ["actionKind": actionKind, "todoID": todoID]
            if let subtaskID {
                info["subtaskID"] = subtaskID
            }
            NotificationCenter.default.post(
                name: Self.didRequestActionNotification,
                object: nil,
                userInfo: info
            )
        }
        return .result()
    }
}

@available(iOS 18.0, *)
public struct ToggleQuickCaptureIntent: AudioRecordingIntent {
    public static let title: LocalizedStringResource = "快速录音 / 停止"
    public static let description = IntentDescription("无需打开 App，在后台启动或停止语音录入并联动灵动岛")
    public static let openAppWhenRun: Bool = false
    public static let didRequestToggleNotification = Notification.Name("vox.liveActivity.toggleCapture")
    @MainActor public static var performHandler: (() async -> Void)?

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        if let handler = Self.performHandler {
            await handler()
        } else {
            NotificationCenter.default.post(name: Self.didRequestToggleNotification, object: nil)
        }
        return .result()
    }
}

@available(iOS 18.0, *)
public struct FinishCaptureIntent: AudioRecordingIntent {
    public static let title: LocalizedStringResource = "完成录音"
    public static let description = IntentDescription("停止当前后台语音录入并保存结果")
    public static let openAppWhenRun: Bool = false
    public static let didRequestFinishNotification = Notification.Name("vox.liveActivity.finishCapture")
    @MainActor public static var performHandler: (() async -> Void)?

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        if let handler = Self.performHandler {
            await handler()
        } else {
            NotificationCenter.default.post(name: Self.didRequestFinishNotification, object: nil)
        }
        return .result()
    }
}

@available(iOS 18.0, *)
public struct CancelCaptureIntent: AudioRecordingIntent {
    public static let title: LocalizedStringResource = "取消录音"
    public static let description = IntentDescription("取消当前后台语音录入并收起灵动岛")
    public static let openAppWhenRun: Bool = false
    public static let didRequestCancelNotification = Notification.Name("vox.liveActivity.cancelCapture")
    @MainActor public static var performHandler: (() async -> Void)?

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        if let handler = Self.performHandler {
            await handler()
        } else {
            NotificationCenter.default.post(name: Self.didRequestCancelNotification, object: nil)
        }
        return .result()
    }
}
#endif

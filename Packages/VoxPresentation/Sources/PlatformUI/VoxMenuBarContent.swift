#if os(macOS)
import CoreModels
import SwiftUI

/// 只表示配置加载状态，不代替麦克风权限、快捷键注册或远端服务可用性检查。
public enum MenuBarConfigurationStatus: CaseIterable, Sendable {
    case loading, loaded, failed

    public var title: String {
        switch self {
        case .loading: "正在加载本机配置…"
        case .loaded: "配置已加载"
        case .failed: "本机配置需要检查"
        }
    }
}

/// 菜单展示留在 SPM；窗口、设置与应用生命周期由 App 壳通过闭包接线。
@MainActor
public struct VoxMenuBarContent: View {
    let configurationStatus: MenuBarConfigurationStatus
    let latestTiming: PipelineTimingRecord?
    let recentTimings: [PipelineTimingRecord]
    let onClearTimings: (() -> Void)?
    let onOpenMainWindow: (() -> Void)?
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    public init(
        configurationStatus: MenuBarConfigurationStatus,
        latestTiming: PipelineTimingRecord? = nil,
        recentTimings: [PipelineTimingRecord] = [],
        onClearTimings: (() -> Void)? = nil,
        onOpenMainWindow: (() -> Void)? = nil,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.configurationStatus = configurationStatus
        self.latestTiming = latestTiming ?? recentTimings.first
        self.recentTimings = recentTimings
        self.onClearTimings = onClearTimings
        self.onOpenMainWindow = onOpenMainWindow
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
    }

    public var body: some View {
        Text(configurationStatus.title)
            .accessibilityIdentifier("vox.menu.configuration")
        Divider()
        // 兼容迁移前的 App 壳；新的设置优先入口不传此动作。
        if let onOpenMainWindow {
            Button("打开主窗口…", action: onOpenMainWindow)
                .accessibilityIdentifier("vox.menu.openMainWindow")
        }
        Button("设置…", action: onOpenSettings)
            .keyboardShortcut(",", modifiers: .command)
            .accessibilityIdentifier("vox.menu.settings")
        Divider()
        Button("退出 VoxPocket", action: onQuit)
            .keyboardShortcut("q", modifiers: .command)
            .accessibilityIdentifier("vox.menu.quit")
        Divider()
        timingSection
    }

    @ViewBuilder
    private var timingSection: some View {
        if let latest = latestTiming {
            Text("最近一次 · \(latest.compactSummary)")
                .accessibilityIdentifier("vox.menu.timing.summary")
            Text(latest.asrDetailLine)
                .accessibilityIdentifier("vox.menu.timing.asr")
            Text(latest.refinementDetailLine)
                .accessibilityIdentifier("vox.menu.timing.refinement")
            if !recentTimings.isEmpty {
                Menu("历史耗时（最近 \(recentTimings.count) 次）") {
                    ForEach(recentTimings) { record in
                        Text(record.historyRowLabel(timeText: Self.formatTimestamp(record.timestamp)))
                    }
                    if let onClearTimings {
                        Divider()
                        Button("清空耗时记录", action: onClearTimings)
                            .accessibilityIdentifier("vox.menu.timing.clear")
                    }
                }
                .accessibilityIdentifier("vox.menu.timing.history")
            } else if let onClearTimings {
                Button("清空耗时记录", action: onClearTimings)
                    .accessibilityIdentifier("vox.menu.timing.clear")
            }
        } else {
            Text("最近耗时：暂无录音记录")
                .accessibilityIdentifier("vox.menu.timing.empty")
        }
    }

    static func formatTimestamp(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let second = components.second ?? 0
        return String(format: "%02d:%02d:%02d", hour, minute, second)
    }
}
#endif

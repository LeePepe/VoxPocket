#if os(macOS)
import AppKit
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

/// 菜单栏 Popover 控制中心快捷舱 + 双折线线性图视图。
/// 窗口、设置、自动精炼写入与应用生命周期均由 App 壳通过闭包接线；构造视图零副作用。
@MainActor
public struct VoxMenuBarContent: View {
    public static let popoverWidth: CGFloat = 332

    let configurationStatus: MenuBarConfigurationStatus
    let latestTiming: PipelineTimingRecord?
    let recentTimings: [PipelineTimingRecord]
    let isAutoRefinementEnabled: Bool
    let onToggleAutoRefinement: ((Bool) -> Void)?
    let activeASRLabel: String?
    let activeLLMLabel: String?
    let onClearTimings: (() -> Void)?
    let onOpenMainWindow: (() -> Void)?
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var selectedRecordID: UUID?
    @State private var isHistoryExpanded = false

    public init(
        configurationStatus: MenuBarConfigurationStatus,
        latestTiming: PipelineTimingRecord? = nil,
        recentTimings: [PipelineTimingRecord] = [],
        isAutoRefinementEnabled: Bool = true,
        onToggleAutoRefinement: ((Bool) -> Void)? = nil,
        activeASRLabel: String? = nil,
        activeLLMLabel: String? = nil,
        onClearTimings: (() -> Void)? = nil,
        onOpenMainWindow: (() -> Void)? = nil,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.configurationStatus = configurationStatus
        self.latestTiming = latestTiming ?? recentTimings.first
        self.recentTimings = recentTimings
        self.isAutoRefinementEnabled = isAutoRefinementEnabled
        self.onToggleAutoRefinement = onToggleAutoRefinement
        self.activeASRLabel = Self.sanitizedLabel(activeASRLabel)
        self.activeLLMLabel = Self.sanitizedLabel(activeLLMLabel)
        self.onClearTimings = onClearTimings
        self.onOpenMainWindow = onOpenMainWindow
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
    }

    private var samples: [MenuBarTimingSample] {
        MenuBarTimingChartModel.samples(latestTiming: latestTiming, recentTimings: recentTimings)
    }

    private var activeSample: MenuBarTimingSample? {
        MenuBarTimingChartModel.activeSample(in: samples, selectedID: selectedRecordID)
    }

    private var displayedASRLabel: String {
        activeASRLabel ?? latestTiming?.asrProviderLabel ?? "等待配置"
    }

    private var displayedLLMLabel: String {
        activeLLMLabel ?? latestTiming?.llmProviderLabel ?? "等待配置"
    }

    private var autoRefineSubtitle: String {
        if isAutoRefinementEnabled {
            if let llm = activeLLMLabel ?? latestTiming?.llmProviderLabel {
                return "已开启 · \(llm)"
            }
            return "已开启 · 智能润色"
        }
        return "已关闭 · 原文直出"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerSection
            if configurationStatus == .failed {
                failedConfigurationBanner
            }
            controlCenterRow
            timingChartCard
            footerActionsRow
        }
        .padding(12)
        .frame(width: Self.popoverWidth, alignment: .topLeading)
        .background(popoverBackground)
        .onChange(of: samples.map(\.id)) { _, ids in
            if let selectedRecordID, !ids.contains(selectedRecordID) {
                self.selectedRecordID = nil
            }
        }
    }

    // MARK: - 1. Header 顶栏

    private var headerSection: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(camelliaAccent)
                        .frame(width: 22, height: 22)
                    Image(systemName: configurationStatus == .failed ? "exclamationmark.triangle.fill" : "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Text("VoxPocket")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            configurationStatusPill
        }
    }

    private var configurationStatusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 6, height: 6)
            Text(configurationStatus.title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(statusTextColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule(style: .continuous).fill(statusPillBackground))
        .overlay(Capsule(style: .continuous).strokeBorder(statusPillBorder, lineWidth: contrastStrokeWidth))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(configurationStatus.title)
        .accessibilityIdentifier("vox.menu.configuration")
    }

    private var failedConfigurationBanner: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(dangerColor)
            Text("本机配置文件格式或权限异常，请打开设置检查。")
                .font(.system(size: 11))
                .foregroundStyle(dangerTextColor)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(dangerBannerBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(dangerColor.opacity(0.35), lineWidth: contrastStrokeWidth)
        )
        .accessibilityIdentifier("vox.menu.configuration.warning")
    }

    // MARK: - 2. 控制中心双卡（2 列等宽）

    private var controlCenterRow: some View {
        HStack(spacing: 8) {
            autoRefinementCard
            pipelineSummaryCard
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var autoRefinementCard: some View {
        Button {
            onToggleAutoRefinement?(!isAutoRefinementEnabled)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(isAutoRefinementEnabled ? camelliaAccent.opacity(0.16) : elevatedSurface)
                            .frame(width: 24, height: 24)
                        Image(systemName: isAutoRefinementEnabled ? "sparkles" : "text.alignleft")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isAutoRefinementEnabled ? camelliaAccent : .secondary)
                    }
                    Spacer(minLength: 4)
                    toggleTrackIndicator
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动精炼")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(autoRefineSubtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(cardSurface(highlighted: isAutoRefinementEnabled))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("vox.menu.autoRefine")
        .accessibilityLabel("自动精炼")
        .accessibilityValue(isAutoRefinementEnabled ? "已开启" : "已关闭")
    }

    private var toggleTrackIndicator: some View {
        Capsule(style: .continuous)
            .fill(isAutoRefinementEnabled ? camelliaAccent : toggleOffTrackColor)
            .frame(width: 28, height: 16)
            .overlay(alignment: isAutoRefinementEnabled ? .trailing : .leading) {
                Circle()
                    .fill(.white)
                    .frame(width: 12, height: 12)
                    .padding(2)
            }
            .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 1.0), value: isAutoRefinementEnabled)
    }

    private var pipelineSummaryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("当前链路")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 5) {
                providerLineRow(dotColor: asrLineColor, role: "识别", label: displayedASRLabel)
                providerLineRow(
                    dotColor: isAutoRefinementEnabled ? llmLineColor : .secondary.opacity(0.45),
                    role: "精炼",
                    label: isAutoRefinementEnabled ? displayedLLMLabel : "已关闭"
                )
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardSurface(highlighted: false))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vox.menu.pipeline")
    }

    private func providerLineRow(dotColor: Color, role: String, label: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(role)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 3. 双折线线性图 + 耗时卡

    private var timingChartCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let active = activeSample {
                timingCardHeader(for: active)
                VoxMenuBarDualLineChartView(
                    samples: samples,
                    activeSample: active,
                    colorScheme: colorScheme,
                    asrLineColor: asrLineColor,
                    llmLineColor: llmLineColor,
                    onSelectSample: { selectedRecordID = $0 }
                )
                timingDetailBadges(for: active.record)
                timingHistorySection
            } else {
                emptyTimingState
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface(highlighted: false))
    }

    private func timingCardHeader(for sample: MenuBarTimingSample) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("管道耗时趋势")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text("\(Self.formatTimestamp(sample.record.timestamp)) · \(sample.record.entryPoint.shortLabel)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Text("\(sample.id == samples.last?.id ? "最近一次" : "已选样本") · \(sample.record.compactSummary)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("vox.menu.timing.summary")
        }
    }

    private func timingDetailBadges(for record: PipelineTimingRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(asrLineColor).frame(width: 6, height: 6)
                Text(record.asrDetailLine)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .accessibilityIdentifier("vox.menu.timing.asr")
                Spacer(minLength: 0)
            }
            HStack(spacing: 5) {
                Circle()
                    .fill(record.refinementDurationMs == nil ? .secondary.opacity(0.45) : llmLineColor)
                    .frame(width: 6, height: 6)
                Text(record.refinementDetailLine)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .accessibilityIdentifier("vox.menu.timing.refinement")
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var timingHistorySection: some View {
        if !recentTimings.isEmpty {
            Divider().opacity(0.5)
            HStack(spacing: 6) {
                Button {
                    let toggleAction = { isHistoryExpanded.toggle() }
                    if reduceMotion {
                        toggleAction()
                    } else {
                        withAnimation(.spring(response: 0.24, dampingFraction: 1.0), toggleAction)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isHistoryExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("历史明细（最近 \(recentTimings.count) 次）")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("vox.menu.timing.history")

                Spacer(minLength: 4)

                if let onClearTimings {
                    Button("清空") {
                        selectedRecordID = nil
                        isHistoryExpanded = false
                        onClearTimings()
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("vox.menu.timing.clear")
                }
            }

            if isHistoryExpanded {
                historyRowsList
            }
        } else if let onClearTimings {
            Divider().opacity(0.5)
            HStack {
                Spacer()
                Button("清空", action: onClearTimings)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("vox.menu.timing.clear")
            }
        }
    }

    private var historyRowsList: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(recentTimings.prefix(MenuBarTimingChartModel.maxSampleCount))) { record in
                let isSelected = activeSample?.id == record.id
                Button {
                    selectedRecordID = record.id
                } label: {
                    HStack(spacing: 6) {
                        Text(Self.formatTimestamp(record.timestamp))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(record.entryPoint.shortLabel)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(isSelected ? camelliaAccent : .secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(isSelected ? camelliaAccent.opacity(0.14) : elevatedSurface)
                            )
                        Spacer(minLength: 4)
                        Text(record.compactSummary)
                            .font(.system(size: 10))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? elevatedSurface : .clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var emptyTimingState: some View {
        VStack(spacing: 6) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.secondary.opacity(0.75))
            Text("暂无录音耗时记录")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
            Text("按住快捷录音键完成一次转写后，此处将显示识别与精炼双折线趋势")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vox.menu.timing.empty")
    }

    // MARK: - 4. 底部操作条（3 键紧凑排布）

    private var footerActionsRow: some View {
        HStack(spacing: 8) {
            if let onOpenMainWindow {
                Button(action: onOpenMainWindow) {
                    Label("打开主窗口", systemImage: "macwindow")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(camelliaAccent))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("vox.menu.openMainWindow")
            }

            Button(action: onOpenSettings) {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape").font(.system(size: 11, weight: .medium))
                    Text("设置").font(.system(size: 11.5, weight: .medium))
                    Text("⌘,").font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                }
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(maxWidth: onOpenMainWindow == nil ? .infinity : nil)
                .frame(height: 30)
                .background(secondaryButtonBackground)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(",", modifiers: .command)
            .accessibilityIdentifier("vox.menu.settings")

            Button(action: onQuit) {
                Text("退出")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(secondaryButtonBackground)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("q", modifiers: .command)
            .accessibilityIdentifier("vox.menu.quit")
        }
    }

    // MARK: - Palette & Surfaces

    private var isDark: Bool { colorScheme == .dark }
    private var contrastStrokeWidth: CGFloat { colorSchemeContrast == .increased ? 1.25 : 0.75 }

    private var camelliaAccent: Color {
        isDark
            ? Color(.sRGB, red: 1.0, green: 107.0 / 255.0, blue: 122.0 / 255.0, opacity: 1.0)
            : Color(.sRGB, red: 244.0 / 255.0, green: 91.0 / 255.0, blue: 105.0 / 255.0, opacity: 1.0)
    }

    private var asrLineColor: Color {
        isDark
            ? Color(.sRGB, red: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0, opacity: 1.0)
            : Color(.sRGB, red: 2.0 / 255.0, green: 132.0 / 255.0, blue: 199.0 / 255.0, opacity: 1.0)
    }

    private var llmLineColor: Color {
        isDark
            ? Color(.sRGB, red: 167.0 / 255.0, green: 139.0 / 255.0, blue: 250.0 / 255.0, opacity: 1.0)
            : Color(.sRGB, red: 124.0 / 255.0, green: 58.0 / 255.0, blue: 237.0 / 255.0, opacity: 1.0)
    }

    private var dangerColor: Color {
        isDark
            ? Color(.sRGB, red: 1.0, green: 107.0 / 255.0, blue: 107.0 / 255.0, opacity: 1.0)
            : Color(.sRGB, red: 220.0 / 255.0, green: 38.0 / 255.0, blue: 38.0 / 255.0, opacity: 1.0)
    }

    private var dangerTextColor: Color {
        isDark
            ? Color(.sRGB, red: 1.0, green: 180.0 / 255.0, blue: 180.0 / 255.0, opacity: 1.0)
            : Color(.sRGB, red: 153.0 / 255.0, green: 27.0 / 255.0, blue: 27.0 / 255.0, opacity: 1.0)
    }

    private var dangerBannerBackground: Color {
        isDark
            ? Color(.sRGB, red: 60.0 / 255.0, green: 24.0 / 255.0, blue: 26.0 / 255.0, opacity: 1.0)
            : Color(.sRGB, red: 254.0 / 255.0, green: 242.0 / 255.0, blue: 242.0 / 255.0, opacity: 1.0)
    }

    private var statusDotColor: Color {
        switch configurationStatus {
        case .loading: return .orange
        case .loaded: return .green
        case .failed: return dangerColor
        }
    }

    private var statusTextColor: Color {
        switch configurationStatus {
        case .loading: return .secondary
        case .loaded: return .primary
        case .failed: return dangerTextColor
        }
    }

    private var statusPillBackground: Color {
        configurationStatus == .failed ? dangerBannerBackground : cardFillColor
    }

    private var statusPillBorder: Color {
        configurationStatus == .failed ? dangerColor.opacity(0.45) : cardBorderColor
    }

    private var popoverBackground: Color {
        if reduceTransparency {
            return isDark
                ? Color(.sRGB, red: 24.0 / 255.0, green: 25.0 / 255.0, blue: 30.0 / 255.0, opacity: 1.0)
                : Color(.sRGB, red: 245.0 / 255.0, green: 246.0 / 255.0, blue: 248.0 / 255.0, opacity: 1.0)
        }
        return isDark
            ? Color(.sRGB, red: 18.0 / 255.0, green: 20.0 / 255.0, blue: 25.0 / 255.0, opacity: 0.96)
            : Color(.sRGB, red: 247.0 / 255.0, green: 248.0 / 255.0, blue: 250.0 / 255.0, opacity: 0.96)
    }

    private var cardFillColor: Color {
        isDark
            ? Color(.sRGB, red: 28.0 / 255.0, green: 31.0 / 255.0, blue: 39.0 / 255.0, opacity: 1.0)
            : Color(.sRGB, red: 1.0, green: 1.0, blue: 1.0, opacity: 1.0)
    }

    private var elevatedSurface: Color {
        isDark
            ? Color(.sRGB, red: 39.0 / 255.0, green: 43.0 / 255.0, blue: 54.0 / 255.0, opacity: 1.0)
            : Color(.sRGB, red: 238.0 / 255.0, green: 240.0 / 255.0, blue: 244.0 / 255.0, opacity: 1.0)
    }

    private var cardBorderColor: Color {
        if colorSchemeContrast == .increased {
            return isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.24)
        }
        return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }

    private var toggleOffTrackColor: Color {
        isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.16)
    }

    private func cardSurface(highlighted: Bool) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(cardFillColor)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        highlighted ? camelliaAccent.opacity(isDark ? 0.45 : 0.35) : cardBorderColor,
                        lineWidth: contrastStrokeWidth
                    )
            )
    }

    private var secondaryButtonBackground: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(cardFillColor)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(cardBorderColor, lineWidth: contrastStrokeWidth)
            )
    }

    // MARK: - Helpers

    static func formatTimestamp(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let second = components.second ?? 0
        return String(format: "%02d:%02d:%02d", hour, minute, second)
    }

    private static func sanitizedLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
#endif

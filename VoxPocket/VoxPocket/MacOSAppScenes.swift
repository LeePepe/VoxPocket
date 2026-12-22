#if os(macOS)
import AppKit
import Combine
import CoreModels
import Foundation
import PlatformUI
import Preferences
import SwiftUI
import UIShared

/// App 壳只负责场景与生命周期接线；菜单和录音界面继续由 SPM 展示层提供。
@MainActor
struct MacOSAppScenes: Scene {
    @ObservedObject private var startup = AppStartup.shared
    @ObservedObject private var timingStore = AppPipelineTimingBridge.sharedStore
    @ObservedObject private var preferencesBridge = AppMenuBarPreferencesBridge.shared

    var body: some Scene {
        MenuBarExtra {
            MacOSMenuBarContent(
                startup: startup,
                timingStore: timingStore,
                preferencesBridge: preferencesBridge
            )
        } label: {
            Label("VoxPocket", systemImage: startup.phase == .failed ? "exclamationmark.triangle" : "waveform")
                .accessibilityIdentifier("vox.menuBar")
        }
        .menuBarExtraStyle(.window)

        Settings {
            AppStartupView { SettingsView() }
        }
        .restorationBehavior(.disabled)
    }
}

/// 在不提前构造 `ServiceContainer.shared` 的前提下，让 `MenuBarExtra` 共享同一份内存耗时 Store。
/// `ServiceContainer` 初始化时直接引用此 Store；菜单栏首次启动与配置失败场景均零服务副作用。
@MainActor
enum AppPipelineTimingBridge {
    static let sharedStore = PipelineTimingStore()
}

/// 轻量菜单栏偏好接线桥：订阅 `Preferences` 包解析的非敏感模型设置，并转发自动精炼开关写回，
/// 绝不提前触发 `ServiceContainer.shared` 初始化；配置就绪后与设置页通过通知双向同步。
@MainActor
final class AppMenuBarPreferencesBridge: ObservableObject {
    static let shared = AppMenuBarPreferencesBridge()

    @Published private(set) var isAutoRefinementEnabled: Bool
    @Published private(set) var fallbackASRLabel: String?
    @Published private(set) var fallbackLLMLabel: String?

    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private var observers: [NSObjectProtocol] = []

    init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        let initial = StageModelSettings.loadSynchronously(from: defaults)
        self.isAutoRefinementEnabled = initial.refinementEnabled
        let initialLabels = initial.preferredDisplayLabels
        self.fallbackASRLabel = initialLabels.asr
        self.fallbackLLMLabel = initialLabels.llm

        let names = [
            PreferencesNotification.stageModelsDidChange,
            PreferencesNotification.llmProviderDidChange,
            PreferencesNotification.openAICompatibleCredentialsDidChange,
        ]
        for name in names {
            let token = notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadFromDefaults()
                }
            }
            observers.append(token)
        }
    }

    func setAutoRefinementEnabled(_ enabled: Bool) {
        guard isAutoRefinementEnabled != enabled else { return }
        isAutoRefinementEnabled = enabled
        if let data = try? JSONEncoder().encode(enabled) {
            defaults.set(data, forKey: PreferencesKey.refinementEnabled.rawValue)
        }
        notificationCenter.post(name: PreferencesNotification.stageModelsDidChange, object: nil)
    }

    func reloadFromDefaults() {
        let current = StageModelSettings.loadSynchronously(from: defaults)
        if isAutoRefinementEnabled != current.refinementEnabled {
            isAutoRefinementEnabled = current.refinementEnabled
        }
        let labels = current.preferredDisplayLabels
        if fallbackASRLabel != labels.asr {
            fallbackASRLabel = labels.asr
        }
        if fallbackLLMLabel != labels.llm {
            fallbackLLMLabel = labels.llm
        }
    }
}

@MainActor
private struct MacOSMenuBarContent: View {
    @ObservedObject var startup: AppStartup
    @ObservedObject var timingStore: PipelineTimingStore
    @ObservedObject var preferencesBridge: AppMenuBarPreferencesBridge
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    private var configurationStatus: MenuBarConfigurationStatus {
        switch startup.phase {
        case .loading: .loading
        case .ready: .loaded
        case .failed: .failed
        }
    }

    var body: some View {
        VoxMenuBarContent(
            configurationStatus: configurationStatus,
            latestTiming: timingStore.latest,
            recentTimings: timingStore.recentRecords,
            isAutoRefinementEnabled: preferencesBridge.isAutoRefinementEnabled,
            onToggleAutoRefinement: { enabled in
                preferencesBridge.setAutoRefinementEnabled(enabled)
            },
            activeASRLabel: timingStore.activeASRLabel ?? preferencesBridge.fallbackASRLabel,
            activeLLMLabel: timingStore.activeLLMLabel ?? preferencesBridge.fallbackLLMLabel,
            onClearTimings: timingStore.recentRecords.isEmpty ? nil : { timingStore.clear() },
            onOpenMainWindow: {
                dismissMenuBarPopover()
                NotificationCenter.default.post(name: Notification.Name("vox.openFullPanel"), object: nil)
            },
            onOpenSettings: {
                dismissMenuBarPopover()
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )
    }

    private func dismissMenuBarPopover() {
        dismiss()
        if let keyWindow = NSApp.keyWindow, !keyWindow.styleMask.contains(.titled) {
            keyWindow.orderOut(nil)
        }
    }
}
#endif

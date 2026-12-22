#if os(macOS)
import AppKit
import Combine
import CoreModels
import Foundation
import PlatformUI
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

/// 轻量菜单栏偏好桥接：直接读写 `UserDefaults` 中的 `llm.refinementEnabled` 与非敏感链路偏好，
/// 绝不提前触发 `ServiceContainer.shared` 初始化；配置就绪后与设置页通过通知双向同步。
@MainActor
final class AppMenuBarPreferencesBridge: ObservableObject {
    static let shared = AppMenuBarPreferencesBridge()

    private static let refinementEnabledKey = "llm.refinementEnabled"
    private static let speechModelKey = "model.speech"
    private static let localASRModelKey = "model.localASR"
    private static let convergenceStrategyKey = "model.convergence"
    private static let realtimeStreamModelKey = "model.realtimeStreamModel"
    private static let llmProviderKey = "llm.provider"

    private static let stageModelsDidChangeNotification = Notification.Name("vox.preferences.stageModelsDidChange")
    private static let llmProviderDidChangeNotification = Notification.Name("vox.preferences.llmProviderDidChange")
    private static let openAICompatibleCredentialsDidChangeNotification = Notification.Name("vox.preferences.openAICompatibleCredentialsDidChange")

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
        self.isAutoRefinementEnabled = Self.decode(Bool.self, forKey: Self.refinementEnabledKey, defaults: defaults) ?? true
        let initialLabels = Self.resolveFallbackProviderLabels(defaults: defaults)
        self.fallbackASRLabel = initialLabels.asr
        self.fallbackLLMLabel = initialLabels.llm

        let names = [
            Self.stageModelsDidChangeNotification,
            Self.llmProviderDidChangeNotification,
            Self.openAICompatibleCredentialsDidChangeNotification,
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
            defaults.set(data, forKey: Self.refinementEnabledKey)
        }
        notificationCenter.post(name: Self.stageModelsDidChangeNotification, object: nil)
    }

    func reloadFromDefaults() {
        let nextEnabled = Self.decode(Bool.self, forKey: Self.refinementEnabledKey, defaults: defaults) ?? true
        if isAutoRefinementEnabled != nextEnabled {
            isAutoRefinementEnabled = nextEnabled
        }
        let labels = Self.resolveFallbackProviderLabels(defaults: defaults)
        if fallbackASRLabel != labels.asr {
            fallbackASRLabel = labels.asr
        }
        if fallbackLLMLabel != labels.llm {
            fallbackLLMLabel = labels.llm
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, forKey key: String, defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// 仅基于非敏感枚举 rawValue 解析兜底简称，绝不读取任何 URL、端口、Keychain 或环境变量。
    static func resolveFallbackProviderLabels(defaults: UserDefaults) -> (asr: String, llm: String) {
        let speech = decode(String.self, forKey: speechModelKey, defaults: defaults) ?? "realtime"
        let localASR = decode(String.self, forKey: localASRModelKey, defaults: defaults) ?? "appleSpeech"
        let convergence = decode(String.self, forKey: convergenceStrategyKey, defaults: defaults) ?? "cloudOnly"
        let streamModel = decode(String.self, forKey: realtimeStreamModelKey, defaults: defaults)
        let llmProvider = decode(String.self, forKey: llmProviderKey, defaults: defaults) ?? "azureFoundry"

        let asrLabel: String
        if convergence == "localOnly" || speech == "appleSpeech" {
            asrLabel = localASR == "whisperKit" ? "WhisperKit" : "Apple Speech"
        } else if speech == "batch" {
            asrLabel = "Azure Batch"
        } else {
            switch streamModel {
            case "volcengineSeedASR":
                asrLabel = "豆包 Seed-ASR"
            case "gptRealtime", "maiTranscribe2":
                asrLabel = "Azure Realtime"
            default:
                asrLabel = "实时语音识别"
            }
        }

        let llmLabel: String
        switch llmProvider {
        case "appleIntelligence":
            llmLabel = "Apple Intelligence"
        case "openAICompatible":
            llmLabel = "本地网关"
        default:
            llmLabel = "Azure Foundry"
        }

        return (asr: asrLabel, llm: llmLabel)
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

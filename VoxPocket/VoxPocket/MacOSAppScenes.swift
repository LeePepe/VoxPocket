#if os(macOS)
import AppKit
import CoreModels
import SwiftUI
import PlatformUI
import UIShared

/// App 壳只负责场景与生命周期接线；菜单和录音界面继续由 SPM 展示层提供。
@MainActor
struct MacOSAppScenes: Scene {
    @ObservedObject private var startup = AppStartup.shared
    @ObservedObject private var timingStore = AppPipelineTimingBridge.sharedStore

    var body: some Scene {
        MenuBarExtra {
            MacOSMenuBarContent(startup: startup, timingStore: timingStore)
        } label: {
            Label("VoxPocket", systemImage: startup.phase == .failed ? "exclamationmark.triangle" : "waveform")
                .accessibilityIdentifier("vox.menuBar")
        }
        .menuBarExtraStyle(.menu)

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

@MainActor
private struct MacOSMenuBarContent: View {
    @ObservedObject var startup: AppStartup
    @ObservedObject var timingStore: PipelineTimingStore
    @Environment(\.openSettings) private var openSettings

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
            onClearTimings: timingStore.recentRecords.isEmpty ? nil : { timingStore.clear() },
            onOpenMainWindow: {
                NotificationCenter.default.post(name: Notification.Name("vox.openFullPanel"), object: nil)
            },
            onOpenSettings: {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )
    }
}
#endif

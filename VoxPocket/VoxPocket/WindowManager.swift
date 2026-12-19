//
//  WindowManager.swift
//  VoxPocket
//
//  管理浮动窗口（NSPanel）的创建和显示
//

#if os(macOS)
import Foundation
import AppKit
import SwiftUI
import Combine
import UIShared
import PlatformAdapters
import PlatformUI
import LokiKit

/// 窗口类型
public enum WindowType: String, CaseIterable {
    case fullPanel = "FullPanel"
    case quickRecording = "QuickRecording"
}

/// 窗口管理器
///
/// 管理 VoxPocket 的浮动窗口实例。
@MainActor
public final class WindowManager: ObservableObject {

    // MARK: - 单例

    public static let shared = WindowManager()

    // MARK: - 属性

    private var windows: [WindowType: NSPanel] = [:]
    private var windowControllers: [WindowType: NSWindowController] = [:]
    private var viewModels: [WindowType: Any] = [:]
    private let logger: Logger = PrintLogger(subsystem: "WindowManager")
    private let quickRecordingPrewarmer = QuickRecordingViewPrewarmer()
    
    /// 窗口可见状态
    @Published public var windowVisibility: [WindowType: Bool] = [
        .fullPanel: false,
        .quickRecording: false
    ]

    // MARK: - 初始化

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let panel = self.windows[.quickRecording] else { return }
                self.positionQuickRecordingWindow(panel)
            }
        }
    }

    // MARK: - 窗口管理

    /// 启动后延迟准备纯视图，不创建录音 ViewModel 或活动会话。
    func scheduleQuickRecordingPrewarm() {
        quickRecordingPrewarmer.schedule()
    }

    /// 显示窗口
    public func showWindow(_ type: WindowType) {
        if type == .quickRecording { quickRecordingPrewarmer.cancelPending() }
        if let existingWindow = windows[type] {
            if type == .fullPanel,
               let hostingView = existingWindow.contentView as? NSHostingView<MacOSCleanSlateWorkspaceView> {
                let refreshed = ServiceContainer.shared.makeWorkspaceViewModel()
                viewModels[.fullPanel] = refreshed
                hostingView.rootView = MacOSCleanSlateWorkspaceView(viewModel: refreshed)
            }
            positionWindow(existingWindow, for: type)
            presentWindow(existingWindow, for: type)
            windowVisibility[type] = true
            autoResumeIfNeeded(type)
            logger.log(.debug, "Showing existing window", context: ["type": type.rawValue])
            return
        }

        let panel = createPanel(for: type)
        windows[type] = panel

        let controller = NSWindowController(window: panel)
        windowControllers[type] = controller

        positionWindow(panel, for: type)
        presentWindow(panel, for: type)
        windowVisibility[type] = true
        autoResumeIfNeeded(type)

        logger.log(.debug, "Created and showing window", context: ["type": type.rawValue])
    }

    private func presentWindow(_ panel: NSPanel, for type: WindowType) {
        switch type {
        case .fullPanel:
            panel.makeKeyAndOrderFront(nil)
        case .quickRecording:
            panel.orderFrontRegardless()
        }
    }

    private func positionWindow(_ panel: NSPanel, for type: WindowType) {
        switch type {
        case .fullPanel:
            panel.center()
        case .quickRecording:
            positionQuickRecordingWindow(panel)
        }
    }

    private func positionQuickRecordingWindow(_ panel: NSPanel) {
        let mouseLocation = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main else {
            panel.center()
            return
        }

        let placement = QuickRecordingPlacement(
            screenFrame: screen.frame, visibleFrame: screen.visibleFrame, cameraRect: cameraRect(on: screen)
        )
        (panel as? QuickRecordingPanel)?.placement = placement
        panel.setFrame(placement.panelFrame, display: true)
        if let viewModel = getQuickRecordingViewModel(),
           let hostingView = panel.contentView as? NSHostingView<QuickRecordingView> {
            hostingView.rootView = QuickRecordingView(viewModel: viewModel, placement: placement)
        }
    }

    /// NSScreen 的两翼区域给出摄像头真实横向范围，禁止用网页占位尺寸推断硬件。
    private func cameraRect(on screen: NSScreen) -> CGRect? {
        guard screen.safeAreaInsets.top > 0,
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else { return nil }
        return CGRect(x: left.maxX, y: screen.frame.maxY - screen.safeAreaInsets.top,
                      width: right.minX - left.maxX, height: screen.safeAreaInsets.top)
    }

    /// 面板唤起时自动开始录音
    private func autoResumeIfNeeded(_ type: WindowType) {
        guard type == .fullPanel else { return }
        guard let viewModel = viewModels[.fullPanel] as? RootViewModel<SessionListViewModel, EditorViewModel> else { return }
        guard !viewModel.editorState.isRecording else { return }
        Task {
            await viewModel.editorState.toggleRecording()
        }
    }

    /// 松手时仅隐藏视觉面板，后台终态关闭前保留模型，不触发 willClose 的录音取消。
    @discardableResult
    public func dismissQuickRecordingWindow() -> Bool {
        guard let panel = windows[.quickRecording], panel.isVisible else { return false }
        panel.orderOut(nil)
        windowVisibility[.quickRecording] = false
        return true
    }

    /// 隐藏窗口
    public func hideWindow(_ type: WindowType) {
        if type == .quickRecording {
            closeWindow(type)
            logger.log(.debug, "Hiding window", context: ["type": type.rawValue, "mode": "close"])
            return
        }

        guard let window = windows[type] else { return }
        window.orderOut(nil)
        windowVisibility[type] = false
        logger.log(.debug, "Hiding window", context: ["type": type.rawValue])
    }

    /// 切换窗口显示状态
    public func toggleWindow(_ type: WindowType) {
        if let window = windows[type], window.isVisible {
            hideWindow(type)
        } else {
            showWindow(type)
        }
    }

    /// 关闭并释放窗口
    public func closeWindow(_ type: WindowType) {
        guard let window = windows[type] else { return }
        window.close()
        windows.removeValue(forKey: type)
        windowControllers.removeValue(forKey: type)
        viewModels.removeValue(forKey: type)
        windowVisibility[type] = false
        logger.log(.debug, "Closed window", context: ["type": type.rawValue])
    }

    /// 获取窗口的 ViewModel
    public func getViewModel<T>(_ type: WindowType) -> T? {
        viewModels[type] as? T
    }

    /// 获取快速录音 ViewModel
    public func getQuickRecordingViewModel() -> QuickRecordingViewModel? {
        viewModels[.quickRecording] as? QuickRecordingViewModel
    }

    // MARK: - 窗口创建

    private func createPanel(for type: WindowType) -> NSPanel {
        switch type {
        case .fullPanel:
            return createFullPanel()
        case .quickRecording:
            return createQuickRecordingPanel()
        }
    }

    /// 创建完整面板窗口
    private func createFullPanel() -> NSPanel {
        let viewModel = ServiceContainer.shared.workspaceViewModel
        viewModels[.fullPanel] = viewModel

        let contentView = MacOSCleanSlateWorkspaceView(viewModel: viewModel)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        panel.title = "VoxPocket"
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenPrimary]
        panel.minSize = NSSize(width: 820, height: 520)

        let hostingView = NSHostingView(rootView: contentView)
        panel.contentView = hostingView

        // 窗口关闭时更新状态
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            self?.windowVisibility[.fullPanel] = false
        }

        return panel
    }

    /// 创建快速录音窗口
    private func createQuickRecordingPanel() -> NSPanel {
        let viewModel = ServiceContainer.shared.makeQuickRecordingViewModel()
        viewModels[.quickRecording] = viewModel

        let contentView = QuickRecordingView(viewModel: viewModel)

        let panel = QuickRecordingPanel(
            contentRect: NSRect(x: 0, y: 0, width: QuickRecordingLayout.panelWidth, height: QuickRecordingLayout.panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isFloatingPanel = true
        // 必须在 isFloatingPanel 之后设置 level：NSPanel.isFloatingPanel = true 会把 level 重置为 .floating (3)，
        // 导致 AppKit 将贴顶刘海浮窗推到菜单栏下方。
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false

        // 圆角和真实摄像头透明避让由 SwiftUI 根据屏幕布局处理。
        let hostingView = NSHostingView(rootView: contentView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        panel.contentView = hostingView

        // 窗口关闭时更新状态并清理
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            self?.windowVisibility[.quickRecording] = false
            // 仅在仍处于录音状态时取消，避免打断转录/优化流程
            // （refinement 完成后会自行调用 onComplete 关闭窗口）
            if let vm = self?.viewModels[.quickRecording] as? QuickRecordingViewModel {
                Task { @MainActor in
                    guard vm.recorderStatus == .listening else { return }
                    await vm.cancelRecording()
                }
            }
        }

        return panel
    }

    // MARK: - 快速录音专用方法

    /// 显示快速录音窗口并开始录音
    public func showQuickRecordingAndStart() async {
        showWindow(.quickRecording)

        if let viewModel = viewModels[.quickRecording] as? QuickRecordingViewModel {
            let accessibility = MacOSAccessibilityService.shared
            let application = accessibility.focusedApplicationIdentity()
            let context = await accessibility.focusedContextSnapshot()
            viewModel.setPressTimeApplication(application, context: context)
            await viewModel.startRecording()
        }
    }
}
#endif

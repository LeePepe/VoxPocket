import VoxKitBridge
//
//  AppDelegate.swift
//  VoxPocket
//
//  macOS 应用代理，管理全局快捷键和服务生命周期
//

#if os(macOS)
import Foundation
import AppKit
import Carbon
import CoreModels
import PlatformAdapters
import PlatformUI
import UIShared
import UseCases
import Preferences
import LokiKit
import VoxCore
import VoxSpeech

/// macOS 应用代理
///
/// 负责：
/// - 初始化全局服务
/// - 注册全局快捷键
/// - 管理窗口生命周期
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {

    // MARK: - 服务引用

    private var serviceContainer: ServiceContainer!
    private var windowManager: WindowManager!
    private var hotkeyService: (any GlobalHotkeyService)!
    private let preferences = UserDefaultsPreferencesStore.shared
    private let logger: Logger = PrintLogger(subsystem: "AppDelegate")
    private let productTelemetryNotificationCenter: NotificationCenter
    private let startup: AppStartup
    private let serviceContainerReference: ServiceContainer?
    private let windowManagerReference: WindowManager
    private let hotkeyServiceReference: any GlobalHotkeyService
    private let startupInitializePersistence: (@MainActor @Sendable () async -> Void)?
    private let startupScheduleQuickRecordingPrewarm: (@MainActor @Sendable () -> Void)?
    private let quickRecordTryStart: (@MainActor @Sendable (RecordingSource) -> Bool)?
    private let quickRecordActiveSource: (@MainActor @Sendable () -> RecordingSource?)?
    private let quickRecordEnd: (@MainActor @Sendable () -> Void)?
    private let quickRecordShowWindow: (@MainActor @Sendable () -> Void)?
    private let quickRecordViewModel: (@MainActor @Sendable () -> QuickRecordingViewModel?)?
    private let quickRecordHideWindow: (@MainActor @Sendable () -> Void)?
    private let quickRecordDismissWindow: (@MainActor @Sendable () -> Bool)?
    private let quickRecordSaveSession: (@MainActor @Sendable (String, String) async throws -> Void)?
    private let quickRecordTrack: (@MainActor @Sendable (String, [String: String]) -> Void)?
    var quickRecordEnsurePermissions: (@MainActor @Sendable (CaptureMode) async -> Bool)?
    var quickRecordHasMicPermission: (@MainActor @Sendable () -> Bool)?
    var quickRecordRequestMicPermission: (@MainActor @Sendable () async -> Bool)?
    var quickRecordHasSpeechPermission: (@MainActor @Sendable () -> Bool)?
    var quickRecordRequestSpeechPermission: (@MainActor @Sendable () async -> Bool)?
    var quickRecordRecognitionTimeout = QuickRecordingReleaseLifecycle.recognitionTimeout
    private(set) var activeQuickCaptureMode: CaptureMode = .text
    private var quickRecordingSession: QuickRecordingSession?
    private var activeLongPressToken: UUID?
    private var pendingPressTimeApplication: FocusedApplicationIdentity?
    private var pendingPressTimeContext: FocusedContextSnapshot?
    private struct QuickRecordingSession {
        let id: UUID
        let viewModel: QuickRecordingViewModel
        let releaseLifecycle: QuickRecordingReleaseLifecycle
        var completing = false
        var finishing = false
    }
    private var startupTask: Task<Void, Never>?
    private var resignActiveTask: Task<Void, Never>?
    private let launchStartedAt = ContinuousClock.now

    // DEBUG: 追踪 start/stop 调用次数
    private var quickRecordStartCount = 0
    private var quickRecordStopCount = 0

    public override init() {
        productTelemetryNotificationCenter = .default
        startup = .shared
        serviceContainerReference = nil
        windowManagerReference = .shared
        hotkeyServiceReference = MacOSGlobalHotkeyService.shared
        startupInitializePersistence = nil
        startupScheduleQuickRecordingPrewarm = nil
        quickRecordTryStart = nil
        quickRecordActiveSource = nil
        quickRecordEnd = nil
        quickRecordShowWindow = nil
        quickRecordViewModel = nil
        quickRecordHideWindow = nil
        quickRecordDismissWindow = nil
        quickRecordSaveSession = nil
        quickRecordTrack = nil
        super.init()
    }

    init(
        productTelemetryNotificationCenter: NotificationCenter,
        startup: AppStartup = .shared,
        serviceContainer: ServiceContainer? = nil,
        windowManager: WindowManager = .shared,
        hotkeyService: any GlobalHotkeyService = MacOSGlobalHotkeyService.shared,
        startupInitializePersistence: (@MainActor @Sendable () async -> Void)? = nil,
        startupScheduleQuickRecordingPrewarm: (@MainActor @Sendable () -> Void)? = nil,
        quickRecordTryStart: (@MainActor @Sendable (RecordingSource) -> Bool)? = nil,
        quickRecordActiveSource: (@MainActor @Sendable () -> RecordingSource?)? = nil,
        quickRecordEnd: (@MainActor @Sendable () -> Void)? = nil,
        quickRecordShowWindow: (@MainActor @Sendable () -> Void)? = nil,
        quickRecordViewModel: (@MainActor @Sendable () -> QuickRecordingViewModel?)? = nil,
        quickRecordHideWindow: (@MainActor @Sendable () -> Void)? = nil,
        quickRecordDismissWindow: (@MainActor @Sendable () -> Bool)? = nil,
        quickRecordSaveSession: (@MainActor @Sendable (String, String) async throws -> Void)? = nil,
        quickRecordTrack: (@MainActor @Sendable (String, [String: String]) -> Void)? = nil
    ) {
        self.productTelemetryNotificationCenter = productTelemetryNotificationCenter
        self.startup = startup
        serviceContainerReference = serviceContainer
        windowManagerReference = windowManager
        hotkeyServiceReference = hotkeyService
        self.startupInitializePersistence = startupInitializePersistence
        self.startupScheduleQuickRecordingPrewarm = startupScheduleQuickRecordingPrewarm
        self.quickRecordTryStart = quickRecordTryStart
        self.quickRecordActiveSource = quickRecordActiveSource
        self.quickRecordEnd = quickRecordEnd
        self.quickRecordShowWindow = quickRecordShowWindow
        self.quickRecordViewModel = quickRecordViewModel
        self.quickRecordHideWindow = quickRecordHideWindow
        self.quickRecordDismissWindow = quickRecordDismissWindow
        self.quickRecordSaveSession = quickRecordSaveSession
        self.quickRecordTrack = quickRecordTrack
        super.init()
    }

    // MARK: - NSApplicationDelegate

    public func applicationDidFinishLaunching(_ notification: Notification) {
        logger.debug("Application did finish launching")
        guard !activateExistingInstanceIfNeeded() else { return }
        scheduleStartup()
    }

    private func activateExistingInstanceIfNeeded() -> Bool {
        // 单实例保护：若已有 VoxPocket 实例在跑（例如已装的 /Applications 版 +
        // 从 Xcode DerivedData 启动的 Debug 版），激活已有实例并终止自己，
        // 避免两个实例都注册 Fn 全局热键导致按一次弹两个 panel。
        // 同一路径的实例由 Info.plist 的 LSMultipleInstancesProhibited 拦截；
        // 这段是不同路径 / 不同 build 场景的兜底。
        //
        // 例外：在 XCTest / SwiftPM 测试宿主下运行时不做单实例检查，
        // 否则测试宿主会被开发机上已跑着的 VoxPocket 误当作重复实例杀掉，
        // 导致 test runner 连接失败。
        let env = ProcessInfo.processInfo.environment
        let isMarkedUITestHost = env[ServiceContainer.uiTestHostEnvironmentKey] == "1"
            && ProcessInfo.processInfo.arguments.contains("--vox-ui-test-host")
        let isRunningTests = env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || isMarkedUITestHost
        if !isRunningTests,
           let bundleId = Bundle.main.bundleIdentifier,
           case .another(let pid) = SingleInstanceGuard.evaluateAndActivateExisting(bundleId: bundleId) {
            logger.log(.debug, "Another VoxPocket instance is running, activating it and quitting self", context: [
                "existing_pid": pid,
                "self_pid": ProcessInfo.processInfo.processIdentifier
            ])
            NSApp.terminate(nil)
            return true
        }
        return false
    }

    private func scheduleStartup() {
        // 启动系统事件循环后再等待配置；服务和快捷键都不能抢在配置之前初始化。
        startupTask = Task { @MainActor [weak self] in
            guard let self, await startup.prepare(), !Task.isCancelled else { return }
            setupServices()
            await serviceContainer.completeProductTelemetryStartup(startedAt: launchStartedAt)
            if let startupScheduleQuickRecordingPrewarm {
                startupScheduleQuickRecordingPrewarm()
            } else {
                windowManager.scheduleQuickRecordingPrewarm()
            }
            observePreferenceChanges()
            await registerHotkeys()
            // 主窗口已退出 macOS 主流程，存储仍须在后台初始化；磁盘打开不阻塞热键。
            if let startupInitializePersistence {
                await startupInitializePersistence()
            } else {
                await serviceContainer.initializePersistence()
            }
            logger.debug("Initialization complete")
        }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let muteGuard = serviceContainer?.systemAudioMuteGuard else { return .terminateNow }
        Task { @MainActor in
            await muteGuard.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    public func applicationWillTerminate(_ notification: Notification) {
        logger.debug("Application will terminate")
        startupTask?.cancel()

        // 注销所有快捷键
        hotkeyService?.unregisterAll()
    }

    public func applicationWillResignActive(_ notification: Notification) {
        guard let serviceContainer else { return }
        resignActiveTask = Task {
            await serviceContainer.productTelemetryApplicationWillResignActive()
        }
    }

    func waitForPendingStartup() async {
        await startupTask?.value
    }

    func waitForPendingProductTelemetryResignActive() async {
        await resignActiveTask?.value
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 保持应用运行，即使所有窗口关闭
        return false
    }

    // MARK: - 服务初始化

    private func setupServices() {
        serviceContainer = serviceContainerReference ?? ServiceContainer.shared
        windowManager = windowManagerReference
        hotkeyService = hotkeyServiceReference

        logger.debug("Services initialized")
    }

    // MARK: - 快捷键注册

    private func registerHotkeys() async {
        hotkeyService.unregister(HotkeyIdentifier.showPopover)
        hotkeyService.unregister(HotkeyIdentifier.toggleRecording)
        hotkeyService.unregister(HotkeyIdentifier.directToText)
        hotkeyService.unregister(HotkeyIdentifier.voiceToTodo)

        // 快捷键定义
        // F7: 显示/隐藏完整面板
        let showPanelHotkey = await preferences.getValue(
            for: .showPanelHotkey,
            default: Self.defaultShowPanelHotkey
        )
        let quickRecordHotkey = await resolvedQuickRecordHotkey()
        let directToTextHotkey = await preferences.getValue(
            for: .directToTextHotkey,
            default: Self.defaultDirectToTextHotkey
        )
        let voiceToTodoHotkey = await preferences.getValue(
            for: .voiceToTodoHotkey,
            default: Self.defaultVoiceToTodoHotkey
        )
        registerShowPanelHotkey(showPanelHotkey)
        registerQuickRecordHotkey(quickRecordHotkey)
        registerDirectToTextHotkey(directToTextHotkey)
        registerVoiceToTodoHotkey(voiceToTodoHotkey)
    }

    private func resolvedQuickRecordHotkey() async -> HotkeyDefinition {
        var hotkey = await preferences.getValue(
            for: .quickRecordHotkey,
            default: Self.defaultQuickRecordHotkey
        )
        if hotkey.keyCode == UInt16(kVK_F6), hotkey.modifiers == 0 {
            hotkey = Self.defaultQuickRecordHotkey
            await preferences.setValue(hotkey, for: .quickRecordHotkey)
        }
        return hotkey
    }

    private func registerShowPanelHotkey(_ hotkey: HotkeyDefinition) {
        do {
            try hotkeyService.register(hotkey) { [weak self] in
                Task { @MainActor in
                    self?.handleShowPanelHotkey()
                }
            }
            logger.log(.debug, "Registered show panel hotkey", context: [
                "identifier": HotkeyIdentifier.showPopover,
                "display": hotkey.displayString
            ])
        } catch {
            logger.log(.debug, "Failed to register show panel hotkey", context: [
                "identifier": HotkeyIdentifier.showPopover,
                "error": error.localizedDescription
            ])
        }
    }

    private func registerQuickRecordHotkey(_ hotkey: HotkeyDefinition) {
        hotkeyService.registerLongPress(
            hotkey,
            onPress: { [weak self] in
                await self?.handleLongPressQuickRecordStart(mode: .text)
            },
            onRelease: { [weak self] in
                await self?.handleQuickRecordStop()
            }
        )
        logger.log(.debug, "Registered quick record hotkey", context: [
            "identifier": HotkeyIdentifier.toggleRecording,
            "display": hotkey.displayString,
            "mode": "press_release"
        ])
    }

    private func handleLongPressQuickRecordStart(mode: CaptureMode = .text) async {
        // Register the pending press BEFORE any await so an early Fn-up invalidates startup.
        let pressToken = UUID()
        activeLongPressToken = pressToken
        pendingPressTimeApplication = serviceContainer?.accessibilityService.focusedApplicationIdentity()
        let capturedContext = await serviceContainer?.accessibilityService.focusedContextSnapshot()
        guard activeLongPressToken == pressToken else { return }
        pendingPressTimeContext = capturedContext
        guard await ensureQuickRecordingPermissions(mode: mode) else {
            if activeLongPressToken == pressToken { activeLongPressToken = nil }
            return
        }
        guard activeLongPressToken == pressToken else { return }
        if quickRecordingSession == nil {
            activeQuickCaptureMode = mode
            serviceContainer.activeSessionCaptureMode = mode
        }
        await handleQuickRecordStart()
        if activeLongPressToken == pressToken { activeLongPressToken = nil }
    }

    private func ensureQuickRecordingPermissions(mode: CaptureMode) async -> Bool {
        if let quickRecordEnsurePermissions {
            return await quickRecordEnsurePermissions(mode)
        }
        let hasCustomPermissionHooks = quickRecordHasMicPermission != nil
            || quickRecordRequestMicPermission != nil
            || quickRecordHasSpeechPermission != nil
            || quickRecordRequestSpeechPermission != nil
        #if DEBUG
        if !hasCustomPermissionHooks, quickRecordTryStart != nil { return true }
        #endif
        let hasMic = quickRecordHasMicPermission?() ?? serviceContainer.quickTranscriber.audioCaptureService.hasPermission
        let hasSpeech = quickRecordHasSpeechPermission?() ?? serviceContainer.quickTranscriber.hasSpeechPermission
        guard !hasMic || !hasSpeech else { return true }

        if !hasMic {
            if let quickRecordRequestMicPermission {
                _ = await quickRecordRequestMicPermission()
            } else {
                _ = await serviceContainer.quickTranscriber.audioCaptureService.requestPermission()
            }
        }
        if !hasSpeech {
            if let quickRecordRequestSpeechPermission {
                _ = await quickRecordRequestSpeechPermission()
            } else {
                _ = await serviceContainer.quickTranscriber.speechRecognitionService.requestPermission()
            }
        }
        return false
    }

    private func registerDirectToTextHotkey(_ hotkey: HotkeyDefinition) {
        hotkeyService.registerLongPress(
            hotkey,
            onPress: { [weak self] in
                await self?.handleLongPressQuickRecordStart(mode: .text)
            },
            onRelease: { [weak self] in
                await self?.handleQuickRecordStop()
            }
        )
    }

    private func registerVoiceToTodoHotkey(_ hotkey: HotkeyDefinition) {
        hotkeyService.registerLongPress(
            hotkey,
            onPress: { [weak self] in
                await self?.handleLongPressQuickRecordStart(mode: .todo)
            },
            onRelease: { [weak self] in
                await self?.handleQuickRecordStop()
            }
        )
    }

    private func observePreferenceChanges() {
        NotificationCenter.default.addObserver(
            forName: PreferencesNotification.hotkeysDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.registerHotkeys()
            }
        }
        NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.openFullPanel"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.windowManager.showWindow(.fullPanel)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    private static let defaultShowPanelHotkey = HotkeyDefinition(
        keyCode: UInt16(kVK_F7),
        modifiers: 0,
        identifier: HotkeyIdentifier.showPopover
    )

    private static let defaultQuickRecordHotkey = HotkeyDefinition(
        keyCode: UInt16(kVK_Function),
        modifiers: 0,
        identifier: HotkeyIdentifier.toggleRecording
    )

    static let defaultDirectToTextHotkey = HotkeyDefinition(
        keyCode: UInt16(kVK_Space),
        modifiers: UInt(optionKey),
        identifier: HotkeyIdentifier.directToText
    )

    static let defaultVoiceToTodoHotkey = HotkeyDefinition(
        keyCode: UInt16(kVK_Space),
        modifiers: UInt(optionKey | shiftKey),
        identifier: HotkeyIdentifier.voiceToTodo
    )

    // MARK: - 快捷键处理

    /// 处理显示面板快捷键
    private func handleShowPanelHotkey() {
        logger.debug("Show panel hotkey triggered")
        windowManager.toggleWindow(.fullPanel)
        if windowManager.windowVisibility[.fullPanel] == true {
            ProductTelemetryNotificationBoundary.postFullPanelOpened()
        }
    }

    // QUICK_RECORD_HANDLERS_BEGIN
    /// 处理快速录音开始（按下触发）
    private func handleQuickRecordStart() async {
        quickRecordStartCount += 1
        logger.log(.debug, "Quick record start triggered", context: ["call_count": quickRecordStartCount])
        guard claimQuickRecording() else { return }
        let pressTimeApplication = pendingPressTimeApplication
        pendingPressTimeApplication = nil
        let pressTimeContext = pendingPressTimeContext
        pendingPressTimeContext = nil
        showQuickRecordingWindow()
        guard let viewModel = currentQuickRecordingViewModel() else {
            closeQuickRecordingWindow()
            endQuickRecording()
            return
        }
        let session = QuickRecordingSession(
            id: UUID(), viewModel: viewModel,
            releaseLifecycle: QuickRecordingReleaseLifecycle(timeout: quickRecordRecognitionTimeout)
        )
        quickRecordingSession = session
        installQuickRecordingCallbacks(session)
        viewModel.setPressTimeApplication(pressTimeApplication, context: pressTimeContext)
        await viewModel.startRecording()
        if viewModel.recorderStatus == .error {
            finishQuickRecording(session.id)
            return
        }
        ProductTelemetryNotificationBoundary.postQuickRecordStarted(to: productTelemetryNotificationCenter)
        if viewModel.recorderStatus != .listening {
            ProductTelemetryNotificationBoundary.postQuickRecordStopped(to: productTelemetryNotificationCenter)
        }
        if session.releaseLifecycle.isReleased, viewModel.recorderStatus == .idle {
            finishQuickRecording(session.id)
        }
    }

    /// 处理快速录音结束（释放触发）
    private func handleQuickRecordStop() async {
        activeLongPressToken = nil
        pendingPressTimeApplication = nil
        pendingPressTimeContext = nil
        let releasedAt = ContinuousClock.now
        quickRecordStopCount += 1
        logger.log(.debug, "Quick record stop triggered", context: ["call_count": quickRecordStopCount])
        guard activeQuickRecordingSource() == .quickRecording,
              let session = quickRecordingSession, !session.releaseLifecycle.isReleased else { return }
        guard let viewModel = currentQuickRecordingViewModel(), viewModel === session.viewModel else {
            finishQuickRecording(session.id)
            return
        }
        let eligible = viewModel.prepareQuickRecordingRelease(at: releasedAt)
        let sessionID = session.id
        session.releaseLifecycle.release(at: releasedAt)
        trackQuickRecording(.quickRecordFnReleased, sessionID: sessionID)
        if !eligible {
            hideQuickRecordingPanel(sessionID)
        } else if quickRecordRecognitionTimeout != QuickRecordingReleaseLifecycle.recognitionTimeout {
            // App integration tests can independently probe the visual-only watchdog.
            session.releaseLifecycle.armWatchdog { [weak self] in self?.hideQuickRecordingPanel(sessionID) }
        }
        let stoppedDuringStartup = viewModel.isStartingRecording
        let wasListening = viewModel.recorderStatus == .listening
        await viewModel.stopRecording()
        if !stoppedDuringStartup, viewModel.recorderStatus == .idle || viewModel.recorderStatus == .error {
            finishQuickRecording(session.id)
        }
        if wasListening, viewModel.recorderStatus != .listening {
            ProductTelemetryNotificationBoundary.postQuickRecordStopped(to: productTelemetryNotificationCenter)
        }
    }

    private func installQuickRecordingCallbacks(_ session: QuickRecordingSession) {
        let sessionID = session.id
        session.viewModel.onComplete = { [weak self, weak viewModel = session.viewModel] finalText in
            guard let self, var current = self.quickRecordingSession,
                  current.id == sessionID, !current.completing, !current.finishing else { return }
            current.completing = true
            self.quickRecordingSession = current
            let rawText = viewModel?.rawTranscription ?? finalText
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishQuickRecording(sessionID) }
                try? await self.saveQuickRecording(rawText: rawText, finalText: finalText)
            }
        }
        session.viewModel.onReadyToDismissPanel = { [weak self] in self?.hideQuickRecordingPanel(sessionID) }
        session.viewModel.onNoResult = { [weak self] in
            guard let self, let current = self.quickRecordingSession,
                  current.id == sessionID, !current.completing, !current.finishing else { return }
            self.finishQuickRecording(sessionID)
        }
    }

    private func finishQuickRecording(_ sessionID: UUID) {
        guard var session = quickRecordingSession, session.id == sessionID else { return }
        if session.finishing {
            if !session.viewModel.hasPendingReleaseResources { closeQuickRecordingSession(sessionID) }
            return
        }
        session.finishing = true
        quickRecordingSession = session
        hideQuickRecordingPanel(sessionID)
        session.releaseLifecycle.cancel()
        guard session.viewModel.hasPendingReleaseResources else {
            closeQuickRecordingSession(sessionID)
            return
        }
        Task { @MainActor [weak self, model = session.viewModel] in
            await model.waitForReleaseResources()
            self?.closeQuickRecordingSession(sessionID)
        }
    }

    private func closeQuickRecordingSession(_ sessionID: UUID) {
        guard let session = quickRecordingSession, session.id == sessionID else { return }
        quickRecordingSession = nil
        session.viewModel.onRecognitionEnded = nil
        session.viewModel.onReadyToDismissPanel = nil
        session.viewModel.onComplete = nil
        session.viewModel.onNoResult = nil
        closeQuickRecordingWindow()
        endQuickRecording()
    }

    private func hideQuickRecordingPanel(_ sessionID: UUID) {
        guard let session = quickRecordingSession, session.id == sessionID,
              let milliseconds = session.releaseLifecycle.hide(dismiss: { dismissQuickRecordingWindow() }) else { return }
        trackQuickRecording(.quickRecordPanelClosed, sessionID: sessionID,
                            properties: ["duration_ms": String(milliseconds)])
    }

    private func claimQuickRecording() -> Bool {
        #if DEBUG
        if let quickRecordTryStart { return quickRecordTryStart(.quickRecording) }
        #endif
        return serviceContainer.tryStartRecording(source: .quickRecording)
    }

    private func activeQuickRecordingSource() -> RecordingSource? {
        #if DEBUG
        if let quickRecordActiveSource { return quickRecordActiveSource() }
        #endif
        return serviceContainer.activeRecordingSource
    }

    private func currentQuickRecordingViewModel() -> QuickRecordingViewModel? {
        #if DEBUG
        if let quickRecordViewModel { return quickRecordViewModel() }
        #endif
        return windowManager.getQuickRecordingViewModel()
    }

    private func showQuickRecordingWindow() {
        #if DEBUG
        if let quickRecordShowWindow { quickRecordShowWindow(); return }
        #endif
        windowManager.showWindow(.quickRecording)
    }

    private func dismissQuickRecordingWindow() -> Bool {
        #if DEBUG
        if let quickRecordDismissWindow { return quickRecordDismissWindow() }
        #endif
        return windowManager.dismissQuickRecordingWindow()
    }

    private func closeQuickRecordingWindow() {
        #if DEBUG
        if let quickRecordHideWindow { quickRecordHideWindow(); return }
        #endif
        windowManager.hideWindow(.quickRecording)
    }

    private func endQuickRecording() {
        #if DEBUG
        if let quickRecordEnd { quickRecordEnd(); return }
        #endif
        serviceContainer.endRecording()
    }

    private func saveQuickRecording(rawText: String, finalText: String) async throws {
        #if DEBUG
        if let quickRecordSaveSession { try await quickRecordSaveSession(rawText, finalText); return }
        #endif
        await serviceContainer.initializePersistence()
        try await serviceContainer.sessionUseCase.saveCompletedSession(
            title: nil, rawText: rawText, refinedText: finalText
        )
    }

    private func trackQuickRecording(
        _ event: VoxPocketTelemetryEventName,
        sessionID: UUID,
        properties: [String: String] = [:]
    ) {
        let metrics = properties.merging(["source": "quick", "session_id": sessionID.uuidString]) { _, fixed in fixed }
        #if DEBUG
        if let quickRecordTrack { quickRecordTrack(event.rawValue, metrics); return }
        #endif
        serviceContainer.telemetryService.track(name: event.rawValue, properties: metrics)
    }
    // QUICK_RECORD_HANDLERS_END
}
#endif

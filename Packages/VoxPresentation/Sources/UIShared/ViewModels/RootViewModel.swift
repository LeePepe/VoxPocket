import Foundation
import Combine
import CoreModels
import SwiftUI
import UseCases

/// 根视图 ViewModel
///
/// 组合 `SessionListViewState` 和 `EditorViewState`，管理导航与全局 UI 状态。
@MainActor
public final class RootViewModel<SL: SessionListViewState, E: EditorViewState>: ObservableObject, RootViewState {

    // MARK: - 子 ViewModel

    public let sessionListState: SL
    public let editorState: E

    // MARK: - Deep Link 路由

    private let deepLinkRouter: DeepLinkRouting?

    // MARK: - 导航状态

    @Published public var recorderStatus: RecorderStatus = .idle
    @Published public var isDrawerOpen: Bool = false
    @Published public var showRawSheet: Bool = false
    @Published public var navigationPath: [Route] = []
    @Published public private(set) var lastRequestedCaptureMode: CaptureMode = .text
    public var onStartRecordingInDefaultMode: (@MainActor () async -> Void)?
    public var onStartRecordingInMode: (@MainActor (CaptureMode) async -> Void)?
    public var onStopRecordingInMode: (@MainActor (CaptureMode) async -> Void)?
    public var onKeyboardSession: (@MainActor (KeyboardSessionAction) async -> Void)?

    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    public init(sessionListState: SL, editorState: E, deepLinkRouter: DeepLinkRouting? = nil) {
        self.sessionListState = sessionListState
        self.editorState = editorState
        self.deepLinkRouter = deepLinkRouter

        bindEditorState()
        bindSessionListState()
        bindDeepLinkRouter()
        loadHistoryOnLaunch()
    }

    private func bindEditorState() {
        // 将 Editor 的 isRecording/isRefining 映射到 RecorderStatus
        editorState.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateRecorderStatus()
            }
            .store(in: &cancellables)
    }

    private func bindSessionListState() {
        // 转发子 ViewModel 变更，驱动视图刷新
        sessionListState.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    private func updateRecorderStatus() {
        if editorState.isRecording {
            recorderStatus = .listening
        } else if editorState.isRefining {
            recorderStatus = .refining
        } else if editorState.errorMessage != nil {
            recorderStatus = .error
        } else {
            recorderStatus = .idle
        }
    }

    // MARK: - 操作

    public func deleteSession(_ id: UUID) {
        Task {
            await sessionListState.deleteSession(id)
        }
    }

    public func deleteAllSessions() {
        Task {
            await sessionListState.deleteAllSessions()
        }
    }

    public func selectSession(_ id: UUID) {
        Task {
            await sessionListState.selectSession(id)
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            isDrawerOpen = false
        }
    }

    public func navigateToMe() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            isDrawerOpen = false
        }
        navigationPath.append(.me)
    }

    public func toggleDrawer() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            isDrawerOpen.toggle()
        }
    }

    public func createNewSession() {
        Task {
            await sessionListState.createSession()
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            isDrawerOpen = false
        }
        navigationPath.removeAll()
    }

    private func bindDeepLinkRouter() {
        deepLinkRouter?.pendingActionPublisher
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] action in
                guard let self else { return }
                Task { await self.handleDeepLinkAction(action) }
            }
            .store(in: &cancellables)
    }

    func handleDeepLinkAction(_ action: DeepLinkAction) async {
        deepLinkRouter?.pendingAction = nil
        switch action {
        case .startRecording:
            if let onStartRecordingInDefaultMode {
                await onStartRecordingInDefaultMode()
            } else if let onStartRecordingInMode {
                lastRequestedCaptureMode = .text
                await onStartRecordingInMode(.text)
            } else {
                lastRequestedCaptureMode = .text
                await editorState.startRecording()
            }
        case .startRecordingInMode(let mode):
            lastRequestedCaptureMode = mode
            if let onStartRecordingInMode { await onStartRecordingInMode(mode) } else { await editorState.startRecording() }
        case .stopRecording:
            if let onStopRecordingInMode {
                await onStopRecordingInMode(lastRequestedCaptureMode)
            } else {
                await editorState.stopRecording()
            }
        case .newSession:
            createNewSession()
        case .openSession(let id):
            selectSession(id)
        case .keyboardSession(let sessionAction):
            if let onKeyboardSession {
                await onKeyboardSession(sessionAction)
            } else if sessionAction == .start {
                if let onStartRecordingInMode {
                    lastRequestedCaptureMode = .text
                    await onStartRecordingInMode(.text)
                } else {
                    await editorState.startRecording()
                }
            }
        }
    }

    private func loadHistoryOnLaunch() {
        Task {
            await sessionListState.loadSessions()
        }
    }
}

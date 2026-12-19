import XCTest
import CoreModels
import KeyboardIPC
import Synchronization
import UIShared
import UseCases
@testable import VoxPocket

@MainActor
final class KeyboardBridgeHostCoordinatorTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxpocket-keyboard-host-wiring-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    /// 验证 App 壳装配层：把 `VoxWorkspaceViewModel` 与 `DefaultKeyboardBridgeUseCase` 正确接线，
    /// 并且当主 App 已有私密录音进行时，键盘启动请求返回 nil 被拒绝，不会接管或泄露该次私密文本。
    func testAppShellWiringForwardsAuthorizedCaptureAndIsolatesActivePrivateCapture() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let signal = InMemoryHostWiringSignal()
        let warmManager = FakeHostWarmAudioManager()
        let editing = DefaultEditingUseCase()
        let workspace = VoxWorkspaceViewModel(
            useCase: FakeHostCaptureAndTodoUseCase(),
            editingUseCase: editing
        )

        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: {
                    await workspace.startCaptureAndWait(mode: .text)
                },
                stopCapture: {
                    await workspace.completeCapture(deviceSource: .iPhone)
                },
                cancelCapture: {
                    workspace.cancelCapture()
                },
                isRecording: {
                    workspace.isRecordingActive
                }
            )
        )
        let coordinator = KeyboardBridgeHostCoordinator(useCase: useCase)
        coordinator.start(observing: workspace)
        await useCase.flushPendingPersistence()

        // 1. Start a private in-app capture first.
        workspace.startCapture(mode: .text)
        XCTAssertTrue(workspace.isRecordingActive)

        // 2. Keyboard requests start via deep link while private capture is active:
        //    must be rejected (banner shown, phase = .error) and must NOT expose private text on completion.
        await coordinator.handleDeepLink(action: .start)
        XCTAssertTrue(coordinator.isKeyboardSessionBannerVisible)
        XCTAssertTrue(coordinator.isWarmSessionActive)

        try editing.replaceAll(with: "私密 App 内口述内容")
        await workspace.completeCapture(deviceSource: .iPhone)
        await useCase.flushPendingPersistence()

        let snapshotAfterPrivate = await store.readSnapshot()
        XCTAssertNotEqual(snapshotAfterPrivate?.phase, .readyToInsert)
        XCTAssertNil(snapshotAfterPrivate?.finalText)

        // 3. Now workspace is idle: keyboard deep link starts a fresh capture and delivers its text.
        await coordinator.handleDeepLink(action: .start)
        XCTAssertTrue(workspace.isRecordingActive)
        try editing.replaceAll(with: "键盘授权上屏文本")
        await workspace.completeCapture(deviceSource: .iPhone)
        await useCase.flushPendingPersistence()

        let snapshotAfterKeyboardOpt = await store.readSnapshot()
        let snapshotAfterKeyboard = try XCTUnwrap(snapshotAfterKeyboardOpt)
        XCTAssertEqual(snapshotAfterKeyboard.phase, .readyToInsert)
        XCTAssertEqual(snapshotAfterKeyboard.finalText, "键盘授权上屏文本")

        coordinator.dismissKeyboardSessionBanner()
        XCTAssertFalse(coordinator.isKeyboardSessionBannerVisible)

        coordinator.stop()
        XCTAssertFalse(coordinator.isWarmSessionActive)
    }
}

@MainActor
private final class FakeHostWarmAudioManager: KeyboardWarmAudioSessionManaging {
    private(set) var isWarmActive: Bool = false
    func activateWarmSession() { isWarmActive = true }
    func deactivateWarmSession() { isWarmActive = false }
}

private final class InMemoryHostWiringSignal: KeyboardNotificationSignaling, Sendable {
    private let state = Mutex<[UUID: (name: String, handler: @Sendable () -> Void)]>([:])
    func post(name: String) {
        let handlers = state.withLock { map in map.values.filter { $0.name == name }.map(\.handler) }
        for handler in handlers { handler() }
    }
    @discardableResult
    func observe(name: String, handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0[id] = (name, handler) }
        return id
    }
    func removeObserver(id: UUID) {
        _ = state.withLock { $0.removeValue(forKey: id) }
    }
}

private actor FakeHostCaptureAndTodoUseCase: VoiceCaptureAndTodoUseCase {
    private var captures: [VoiceCapture] = []
    private var todos: [VoiceTodo] = []
    func recordCompletedCapture(mode: CaptureMode, rawTranscript: String, refinedText: String, localAudioFileName: String?, durationSeconds: TimeInterval, deviceSource: DeviceSource) async throws -> (capture: VoiceCapture, todo: VoiceTodo?) {
        let capture = VoiceCapture(mode: mode, rawTranscript: rawTranscript, refinedText: refinedText, localAudioFileName: localAudioFileName, durationSeconds: durationSeconds, deviceSource: deviceSource, state: .completed)
        captures.append(capture)
        return (capture, nil)
    }
    func recordFailedCapture(mode: CaptureMode, stage: FailureStage, reason: String, rawTranscript: String, localAudioFileName: String?, durationSeconds: TimeInterval, deviceSource: DeviceSource) async throws -> VoiceCapture {
        VoiceCapture(mode: mode, rawTranscript: rawTranscript, state: .failed(stage: stage, reason: reason))
    }
    func retryCapture(id: UUID, targetMode: CaptureMode?) async throws -> (capture: VoiceCapture, todo: VoiceTodo?) { (captures[0], nil) }
    func convertCaptureToTodo(captureID: UUID) async throws -> VoiceTodo { VoiceTodo(title: "t") }
    func updateTodo(_ todo: VoiceTodo) async throws -> VoiceTodo { todo }
    func runTodoWithAI(todoID: UUID, project: ProjectBinding, template: AIRunnerTemplate) async throws -> VoiceTodo { VoiceTodo(title: "t") }
    func markTodoDone(todoID: UUID) async throws -> VoiceTodo { VoiceTodo(title: "t") }
    func deleteCapture(id: UUID) async throws {}
    func deleteTodo(id: UUID) async throws {}
    func fetchCaptures() async throws -> [VoiceCapture] { captures }
    func fetchTodos() async throws -> [VoiceTodo] { todos }
}

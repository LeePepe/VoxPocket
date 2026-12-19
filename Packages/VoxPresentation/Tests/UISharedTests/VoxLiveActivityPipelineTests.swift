import XCTest
import Combine
import CoreModels
import Preferences
import UseCases
@testable import UIShared

final class VoxLiveActivityPipelineTests: XCTestCase {
    func testThrottlerLimitsFrequencyAndEmitsOnMeaningfulWaveformOrCountChange() {
        var throttler = VoxLiveActivityUpdateThrottler(minInterval: 0.30, barChangeThreshold: 0.06)
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 零字数初始事件（如 clearLiveText()）不应空转消耗首个节流窗口
        XCTAssertNil(throttler.ingest(audioLevel: nil, characterCount: 0, now: t0))

        // 首次有声波与字数输入立即产出 5 柱波形与非敏感字数
        let first = throttler.ingest(audioLevel: 0.75, characterCount: 4, now: t0)
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.audioBars.count, 5)
        XCTAssertEqual(first?.characterCount, 4)

        // 在 300ms 间隔内的高频输入被节流吞并
        let suppressed = throttler.ingest(audioLevel: 0.90, characterCount: 10, now: t0.addingTimeInterval(0.10))
        XCTAssertNil(suppressed)

        // 超过 300ms 且波形/字数变化时合并发射
        let second = throttler.ingest(audioLevel: 0.90, characterCount: 10, now: t0.addingTimeInterval(0.35))
        XCTAssertNotNil(second)
        XCTAssertEqual(second?.characterCount, 10)

        // 超过 300ms 但无变化时不重复推送
        let duplicate = throttler.ingest(audioLevel: nil, characterCount: 10, now: t0.addingTimeInterval(0.80))
        XCTAssertNil(duplicate)
    }

    func testThrottlerRetainsSuppressedCharacterCountForSubsequentAudioOnlyOrTrailingFlush() {
        var throttler = VoxLiveActivityUpdateThrottler(minInterval: 0.30, barChangeThreshold: 0.06)
        let t0 = Date(timeIntervalSince1970: 2_000)

        let first = throttler.ingest(audioLevel: 0.5, characterCount: 2, now: t0)
        XCTAssertEqual(first?.characterCount, 2)
        XCTAssertFalse(throttler.hasPendingCharacterCountUpdate)

        // 100ms 后识别出更多字数，节流窗口内先抑制但必须暂存
        let suppressed = throttler.ingest(audioLevel: nil, characterCount: 8, now: t0.addingTimeInterval(0.10))
        XCTAssertNil(suppressed)
        XCTAssertTrue(throttler.hasPendingCharacterCountUpdate)
        XCTAssertEqual(throttler.remainingDelayForPendingUpdate(now: t0.addingTimeInterval(0.10)) ?? -1, 0.20, accuracy: 0.001)

        // 场景 A：窗口外仅收到音频电平事件（无新字数），仍必须带出暂存的 8 字
        let audioFollowUp = throttler.ingest(audioLevel: 0.5, characterCount: nil, now: t0.addingTimeInterval(0.35))
        XCTAssertEqual(audioFollowUp?.characterCount, 8)
        XCTAssertFalse(throttler.hasPendingCharacterCountUpdate)

        // 场景 B：再次在窗口内更新字数后保持静默，通过 flushPending 送出尾随更新
        let suppressedAgain = throttler.ingest(audioLevel: nil, characterCount: 15, now: t0.addingTimeInterval(0.45))
        XCTAssertNil(suppressedAgain)
        XCTAssertTrue(throttler.hasPendingCharacterCountUpdate)
        XCTAssertNil(throttler.flushPending(now: t0.addingTimeInterval(0.50)))
        let flushed = throttler.flushPending(now: t0.addingTimeInterval(0.70))
        XCTAssertEqual(flushed?.characterCount, 15)
        XCTAssertFalse(throttler.hasPendingCharacterCountUpdate)
    }

    @MainActor
    func testViewModelTrailingFlushDeliversSuppressedCharacterCountWhenSpeechPauses() async throws {
        final class CountCollector: @unchecked Sendable {
            // Sendable: mutated synchronously on MainActor via NotificationCenter main queue posts.
            var counts: [Int] = []
            var leakedSecret = false
        }

        let collector = CountCollector()
        let transcription = WorkspaceTranscriptionProbe()
        let vm = VoxWorkspaceViewModel(
            useCase: PipelineFakeUseCase(),
            preferencesStore: PipelineInMemoryPreferencesStore(),
            defaultCaptureMode: .text,
            transcriptionUseCase: transcription,
            editingUseCase: DefaultEditingUseCase()
        )
        let canary = "绝密语音正文CANARY"
        let token = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.liveStreamUpdated"),
            object: nil,
            queue: nil
        ) { note in
            if let count = note.userInfo?["characterCount"] as? Int {
                collector.counts.append(count)
            }
            if note.userInfo?.values.contains(where: { "\($0)".contains(canary) }) == true {
                collector.leakedSecret = true
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        _ = await vm.startCaptureAndWait(mode: .text)
        transcription.send("你好")
        transcription.send(canary)

        // 超过 300ms 节流窗口后，无需任何新事件，尾随 flush 自动送达最新字数且绝不泄露原文
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(collector.counts.last, canary.count)
        XCTAssertFalse(collector.leakedSecret)
        vm.cancelCapture()
    }

    @MainActor
    func testViewModelPostsMetricsOnlyClipboardReceiptWithoutLeakingTranscriptAndErrorAlertOnEmptySpeech() async throws {
        final class EventCollector: @unchecked Sendable {
            // Sendable: only mutated on MainActor via NotificationCenter main queue or synchronous MainActor posts.
            var startedDates: [Date] = []
            var streamCounts: [Int] = []
            var completedMode: String?
            var completedTitle: String?
            var completedCharCount: Int?
            var completedTotalSubtasks: Int?
            var failedReasons: [String] = []
            var leakedCanary = false

            func inspectForCanary(_ userInfo: [AnyHashable: Any]?, canary: String) {
                guard let userInfo else { return }
                for value in userInfo.values where "\(value)".contains(canary) {
                    leakedCanary = true
                }
            }
        }

        let canary = "PRIVATE_CANARY_SPEECH_TEXT_9912"
        let collector = EventCollector()
        let transcription = WorkspaceTranscriptionProbe()
        let editing = DefaultEditingUseCase()
        let useCase = PipelineFakeUseCase()
        var copied: [String] = []
        let vm = VoxWorkspaceViewModel(
            useCase: useCase,
            preferencesStore: PipelineInMemoryPreferencesStore(),
            defaultCaptureMode: .text,
            onCopyTextToClipboard: { copied.append($0) },
            transcriptionUseCase: transcription,
            editingUseCase: editing
        )

        let startToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.recordingStarted"),
            object: nil,
            queue: nil
        ) { note in
            collector.inspectForCanary(note.userInfo, canary: canary)
            if let startedAt = note.userInfo?["startedAt"] as? Date {
                collector.startedDates.append(startedAt)
            }
        }
        let streamToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.liveStreamUpdated"),
            object: nil,
            queue: nil
        ) { note in
            collector.inspectForCanary(note.userInfo, canary: canary)
            if let count = note.userInfo?["characterCount"] as? Int {
                collector.streamCounts.append(count)
            }
        }
        let phaseToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.phaseUpdated"),
            object: nil,
            queue: nil
        ) { note in
            collector.inspectForCanary(note.userInfo, canary: canary)
        }
        let completeToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.completedReceipt"),
            object: nil,
            queue: nil
        ) { note in
            collector.inspectForCanary(note.userInfo, canary: canary)
            collector.completedMode = note.userInfo?["mode"] as? String
            collector.completedTitle = note.userInfo?["title"] as? String
            collector.completedCharCount = note.userInfo?["characterCount"] as? Int
            collector.completedTotalSubtasks = note.userInfo?["totalSubtasks"] as? Int
        }
        let failToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.captureFailed"),
            object: nil,
            queue: nil
        ) { note in
            collector.inspectForCanary(note.userInfo, canary: canary)
            if let reason = note.userInfo?["reason"] as? String {
                collector.failedReasons.append(reason)
            }
        }
        defer {
            NotificationCenter.default.removeObserver(startToken)
            NotificationCenter.default.removeObserver(streamToken)
            NotificationCenter.default.removeObserver(phaseToken)
            NotificationCenter.default.removeObserver(completeToken)
            NotificationCenter.default.removeObserver(failToken)
        }

        // 1. 正常剪贴板录音链路：正文写入剪贴板，但 Live Activity 通知负载严禁携带任何转写/润色正文，仅传字数指标
        let startedID = await vm.startCaptureAndWait(mode: .text)
        XCTAssertNotNil(startedID)
        XCTAssertEqual(collector.startedDates.count, 1)

        transcription.send(canary)
        let drained = expectation(description: "Live text delivered")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertTrue(collector.streamCounts.contains(canary.count))

        let finalRefined = "\(canary)."
        try editing.replaceAll(with: finalRefined)
        await vm.completeCapture(deviceSource: .iPhone)
        XCTAssertEqual(copied, [finalRefined])
        XCTAssertEqual(collector.completedMode, CaptureMode.text.rawValue)
        XCTAssertEqual(collector.completedTitle, "已复制到剪贴板")
        XCTAssertEqual(collector.completedCharCount, finalRefined.count)
        XCTAssertEqual(collector.completedTotalSubtasks, 0)
        XCTAssertFalse(collector.leakedCanary, "Live Activity notifications must never leak transcript or refined text")

        // 2. Todo 录音链路：同样严禁把语音派生的待办标题写进 Live Activity 通知负载
        _ = await vm.startCaptureAndWait(mode: .todo)
        try editing.replaceAll(with: canary)
        await vm.completeCapture(deviceSource: .iPhone)
        XCTAssertEqual(collector.completedMode, CaptureMode.todo.rawValue)
        XCTAssertEqual(collector.completedTitle, "已存入待办")
        XCTAssertFalse(collector.leakedCanary, "Todo Live Activity receipt must never leak speech-derived title")

        // 3. 空语音链路：发出 captureFailed（驱动 .errorAlert）而非静默销毁
        _ = await vm.startCaptureAndWait(mode: .text)
        await vm.completeCapture(rawTranscript: "", refinedText: "", deviceSource: .iPhone)
        XCTAssertEqual(collector.failedReasons.last, "未检测到语音")
    }

    @MainActor
    func testStartCaptureAndWaitModeWaitsForUnderlyingRecordingStart() async {
        let gate = RecorderTestGate()
        let recording = ControlledRecordingUseCase(gate: gate)
        let vm = VoxWorkspaceViewModel(
            useCase: PipelineFakeUseCase(),
            preferencesStore: PipelineInMemoryPreferencesStore(),
            defaultCaptureMode: .todo,
            recordingUseCase: recording
        )

        let startTask = Task { await vm.startCaptureAndWait(mode: .text) }
        await gate.waitForEntries()
        XCTAssertEqual(recording.events, ["start-requested"])
        await gate.releaseNext()
        let startedID = await startTask.value
        XCTAssertNotNil(startedID)
        XCTAssertEqual(recording.events, ["start-requested", "started"])
        XCTAssertEqual(vm.captureState, .recording(mode: .text))
        vm.cancelCapture()
    }

    private actor PipelineFakeUseCase: VoiceCaptureAndTodoUseCase {
        private var captures: [VoiceCapture] = []
        private var todos: [VoiceTodo] = []
        func recordCompletedCapture(mode: CaptureMode, rawTranscript: String, refinedText: String, localAudioFileName: String?, durationSeconds: TimeInterval, deviceSource: DeviceSource) async throws -> (capture: VoiceCapture, todo: VoiceTodo?) {
            let capture = VoiceCapture(mode: mode, rawTranscript: rawTranscript, refinedText: refinedText, localAudioFileName: localAudioFileName, durationSeconds: durationSeconds, deviceSource: deviceSource, state: .completed)
            captures.append(capture)
            let todo = mode == .todo ? VoiceTodo(title: rawTranscript, taskPrompt: refinedText, rawTranscript: rawTranscript, projectKey: "VP", sourceCaptureID: capture.id) : nil
            if let todo { todos.append(todo) }
            return (capture, todo)
        }
        func recordFailedCapture(mode: CaptureMode, stage: FailureStage, reason: String, rawTranscript: String, localAudioFileName: String?, durationSeconds: TimeInterval, deviceSource: DeviceSource) async throws -> VoiceCapture {
            VoiceCapture(mode: mode, rawTranscript: rawTranscript, state: .failed(stage: stage, reason: reason))
        }
        func retryCapture(id: UUID, targetMode: CaptureMode?) async throws -> (capture: VoiceCapture, todo: VoiceTodo?) { (captures[0], todos.first) }
        func convertCaptureToTodo(captureID: UUID) async throws -> VoiceTodo { todos[0] }
        func updateTodo(_ todo: VoiceTodo) async throws -> VoiceTodo { todo }
        func runTodoWithAI(todoID: UUID, project: ProjectBinding, template: AIRunnerTemplate) async throws -> VoiceTodo { todos[0] }
        func markTodoDone(todoID: UUID) async throws -> VoiceTodo { todos[0] }
        func deleteCapture(id: UUID) async throws {}
        func deleteTodo(id: UUID) async throws {}
        func fetchCaptures() async throws -> [VoiceCapture] { captures }
        func fetchTodos() async throws -> [VoiceTodo] { todos }
    }

    private actor PipelineInMemoryPreferencesStore: PreferencesStore {
        private var storage: [PreferencesKey: Data] = [:]
        func getValue<T: Codable & Sendable>(for key: PreferencesKey) async -> T? {
            guard let data = storage[key] else { return nil }
            return try? JSONDecoder().decode(T.self, from: data)
        }
        func getValue<T: Codable & Sendable>(for key: PreferencesKey, default defaultValue: T) async -> T {
            if let existing: T = await getValue(for: key) { return existing }
            await setValue(defaultValue, for: key)
            return defaultValue
        }
        func setValue<T: Codable & Sendable>(_ value: T, for key: PreferencesKey) async {
            storage[key] = try? JSONEncoder().encode(value)
        }
        func removeValue(for key: PreferencesKey) async { storage.removeValue(forKey: key) }
    }
}

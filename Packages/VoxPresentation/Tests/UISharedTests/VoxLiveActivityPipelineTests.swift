import XCTest
import Combine
import CoreModels
import Preferences
import UseCases
@testable import UIShared

final class VoxLiveActivityPipelineTests: XCTestCase {
    func testThrottlerLimitsFrequencyAndEmitsOnMeaningfulWaveformOrTextChange() {
        var throttler = VoxLiveActivityUpdateThrottler(minInterval: 0.30, barChangeThreshold: 0.06, maxPreviewLength: 40)
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 空白初始文本（如 clearLiveText()）不应空转消耗首个节流窗口
        XCTAssertNil(throttler.ingest(audioLevel: nil, previewText: "", now: t0))

        // 首次有声波输入立即产出 5 柱波形
        let first = throttler.ingest(audioLevel: 0.75, previewText: "你好世界", now: t0)
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.audioBars.count, 5)
        XCTAssertEqual(first?.previewText, "你好世界")

        // 在 300ms 间隔内的高频输入被节流吞并
        let suppressed = throttler.ingest(audioLevel: 0.90, previewText: "你好世界，继续说话", now: t0.addingTimeInterval(0.10))
        XCTAssertNil(suppressed)

        // 超过 300ms 且文本/波形变化时合并发射
        let second = throttler.ingest(audioLevel: 0.90, previewText: "你好世界，继续说话", now: t0.addingTimeInterval(0.35))
        XCTAssertNotNil(second)
        XCTAssertEqual(second?.previewText, "你好世界，继续说话")

        // 超过 300ms 但无变化时不重复推送
        let duplicate = throttler.ingest(audioLevel: nil, previewText: "你好世界，继续说话", now: t0.addingTimeInterval(0.80))
        XCTAssertNil(duplicate)

        // 长文本自动截断至 maxPreviewLength
        let longText = String(repeating: "测", count: 60)
        let truncated = throttler.ingest(audioLevel: nil, previewText: longText, now: t0.addingTimeInterval(1.20))
        XCTAssertEqual(truncated?.previewText?.count, 40)
        XCTAssertTrue(truncated?.previewText?.hasSuffix("…") == true)
    }

    func testThrottlerRetainsSuppressedPreviewForSubsequentAudioOnlyOrTrailingFlush() {
        var throttler = VoxLiveActivityUpdateThrottler(minInterval: 0.30, barChangeThreshold: 0.06, maxPreviewLength: 80)
        let t0 = Date(timeIntervalSince1970: 2_000)

        let first = throttler.ingest(audioLevel: 0.5, previewText: "你好", now: t0)
        XCTAssertEqual(first?.previewText, "你好")
        XCTAssertFalse(throttler.hasPendingPreviewUpdate)

        // 100ms 后收到更完整的字幕，节流窗口内先抑制但必须暂存
        let suppressed = throttler.ingest(audioLevel: nil, previewText: "你好世界", now: t0.addingTimeInterval(0.10))
        XCTAssertNil(suppressed)
        XCTAssertTrue(throttler.hasPendingPreviewUpdate)
        XCTAssertEqual(throttler.remainingDelayForPendingPreview(now: t0.addingTimeInterval(0.10)) ?? -1, 0.20, accuracy: 0.001)

        // 场景 A：窗口外仅收到音频电平事件（无新文本），仍必须带出暂存的“你好世界”
        let audioFollowUp = throttler.ingest(audioLevel: 0.5, previewText: nil, now: t0.addingTimeInterval(0.35))
        XCTAssertEqual(audioFollowUp?.previewText, "你好世界")
        XCTAssertFalse(throttler.hasPendingPreviewUpdate)

        // 场景 B：再次在窗口内收到文本后保持静默（无后续音频或文本事件），通过 flushPending 送出尾随更新
        let suppressedAgain = throttler.ingest(audioLevel: nil, previewText: "你好世界，晚上好", now: t0.addingTimeInterval(0.45))
        XCTAssertNil(suppressedAgain)
        XCTAssertTrue(throttler.hasPendingPreviewUpdate)
        XCTAssertNil(throttler.flushPending(now: t0.addingTimeInterval(0.50)))
        let flushed = throttler.flushPending(now: t0.addingTimeInterval(0.70))
        XCTAssertEqual(flushed?.previewText, "你好世界，晚上好")
        XCTAssertFalse(throttler.hasPendingPreviewUpdate)
    }

    @MainActor
    func testViewModelTrailingFlushDeliversSuppressedLivePreviewWhenSpeechPauses() async throws {
        final class PreviewCollector: @unchecked Sendable {
            // Sendable: mutated synchronously on MainActor via NotificationCenter main queue posts.
            var previews: [String] = []
        }

        let collector = PreviewCollector()
        let transcription = WorkspaceTranscriptionProbe()
        let vm = VoxWorkspaceViewModel(
            useCase: PipelineFakeUseCase(),
            preferencesStore: PipelineInMemoryPreferencesStore(),
            defaultCaptureMode: .text,
            transcriptionUseCase: transcription,
            editingUseCase: DefaultEditingUseCase()
        )
        let token = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.liveStreamUpdated"),
            object: nil,
            queue: nil
        ) { note in
            if let preview = note.userInfo?["previewText"] as? String {
                collector.previews.append(preview)
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        _ = await vm.startCaptureAndWait(mode: .text)
        transcription.send("你好")
        transcription.send("你好世界")

        // 超过 300ms 节流窗口后，无需任何新事件，尾随 flush 自动送达“你好世界”
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(collector.previews.last, "你好世界")
        vm.cancelCapture()
    }

    @MainActor
    func testViewModelPostsLiveStreamPreviewClipboardReceiptAndErrorAlertOnEmptySpeech() async throws {
        final class EventCollector: @unchecked Sendable {
            // Sendable: only mutated on MainActor via NotificationCenter main queue or synchronous MainActor posts.
            var startedDates: [Date] = []
            var streamPreviews: [String] = []
            var completedMode: String?
            var completedTitle: String?
            var completedPreview: String?
            var completedTotalSubtasks: Int?
            var failedReasons: [String] = []
        }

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
            if let startedAt = note.userInfo?["startedAt"] as? Date {
                collector.startedDates.append(startedAt)
            }
        }
        let streamToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.liveStreamUpdated"),
            object: nil,
            queue: nil
        ) { note in
            if let preview = note.userInfo?["previewText"] as? String {
                collector.streamPreviews.append(preview)
            }
        }
        let completeToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.completedReceipt"),
            object: nil,
            queue: nil
        ) { note in
            collector.completedMode = note.userInfo?["mode"] as? String
            collector.completedTitle = note.userInfo?["title"] as? String
            collector.completedPreview = note.userInfo?["previewText"] as? String
            collector.completedTotalSubtasks = note.userInfo?["totalSubtasks"] as? Int
        }
        let failToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("vox.liveActivity.captureFailed"),
            object: nil,
            queue: nil
        ) { note in
            if let reason = note.userInfo?["reason"] as? String {
                collector.failedReasons.append(reason)
            }
        }
        defer {
            NotificationCenter.default.removeObserver(startToken)
            NotificationCenter.default.removeObserver(streamToken)
            NotificationCenter.default.removeObserver(completeToken)
            NotificationCenter.default.removeObserver(failToken)
        }

        // 1. 正常剪贴板录音链路：启动携带 startedAt，流式转写推送 previewText，完成携带剪贴板回执与摘要
        let started = await vm.startCaptureAndWait(mode: .text)
        XCTAssertTrue(started)
        XCTAssertEqual(collector.startedDates.count, 1)

        transcription.send("请帮我把这段语音整理复制到剪贴板")
        let drained = expectation(description: "Live text delivered")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertTrue(collector.streamPreviews.contains("请帮我把这段语音整理复制到剪贴板"))

        try editing.replaceAll(with: "请帮我把这段语音整理复制到剪贴板。")
        await vm.completeCapture(deviceSource: .iPhone)
        XCTAssertEqual(copied, ["请帮我把这段语音整理复制到剪贴板。"])
        XCTAssertEqual(collector.completedMode, CaptureMode.text.rawValue)
        XCTAssertEqual(collector.completedTitle, "已复制到剪贴板")
        XCTAssertEqual(collector.completedPreview, "请帮我把这段语音整理复制到剪贴板。")
        XCTAssertEqual(collector.completedTotalSubtasks, 0)

        // 2. 空语音链路：发出 captureFailed（驱动 .errorAlert）而非静默销毁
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
        let ok = await startTask.value
        XCTAssertTrue(ok)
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

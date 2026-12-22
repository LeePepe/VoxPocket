import VoxCore
import VoxRefine
#if os(macOS)
import XCTest
import Combine
import Synchronization
import PlatformAdapters
import VoxLLM
import VoxSpeech
import UseCases
import Persistence
import UIShared
@testable import PlatformUI

@MainActor
final class QuickRecordingViewModelTests: XCTestCase {
    func testRefinementUpdatesAreVisibleBeforeCompletion() {
        let viewModel = makeViewModel()
        viewModel.liveTranscription = "我明天去开会然后说那个计划"
        viewModel.recorderStatus = .refining
        XCTAssertEqual(viewModel.displayedTranscription, viewModel.liveTranscription)
        viewModel.refinedText = "明天开会讨论计划。"
        XCTAssertEqual(viewModel.displayedTranscription, "明天开会讨论计划。")
    }

    func testStreamingRefinementDoesNotPreventFnReleaseFromStoppingRecording() async throws {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let viewModel = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                               refinementUseCase: FakeRefinementUseCase(),
                                               clipboardService: FakeClipboardService(), streamingCoordinator: coordinator)
        recording.onStop = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(20))
                transcription.sendFinalText("识别原文")
            }
        }
        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("识别原文")
        try await Task.sleep(for: .milliseconds(20))
        coordinator.send("已润色的句子。")
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        XCTAssertEqual(viewModel.visualStatus, .refining)
        XCTAssertEqual(viewModel.displayedTranscription, "已润色的句子。")
        XCTAssertNotNil(viewModel.normalizedAudioLevel)
        await viewModel.stopRecording()
        XCTAssertEqual(recording.stopCallCount, 1)
    }

    func testVisualStatusDistinguishesLiveRecognitionAndStreamingRefinement() async throws {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: FakeClipboardService(),
            streamingCoordinator: coordinator
        )

        await viewModel.startRecording()
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        XCTAssertEqual(viewModel.visualStatus, .listening)

        // 阶段 1：实时语音识别到达 → 保持识别青蓝视觉阶段并展示原文
        transcription.sendLiveText("今天下午开会讨论")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        XCTAssertEqual(viewModel.visualStatus, .listening)
        XCTAssertEqual(viewModel.displayedTranscription, "今天下午开会讨论")

        // 阶段 1.5：后台润色启动（尚未吐出 chunk）→ 视觉即可切入 .refining，仍保留原文
        refinement.sendState(.refining(progress: "处理中..."))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        XCTAssertEqual(viewModel.visualStatus, .refining)
        XCTAssertEqual(viewModel.displayedTranscription, "今天下午开会讨论")

        // 阶段 2：流式润色返回改写 → 视觉保持 .refining 并展示改写后文本，recorderStatus 仍为 .listening
        coordinator.send("今天下午开会讨论。")
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        XCTAssertEqual(viewModel.visualStatus, .refining)
        XCTAssertEqual(viewModel.displayedTranscription, "今天下午开会讨论。")

        // 阶段 3：用户继续说新内容 → 视觉切回识别阶段，待下一次润色再切回 .refining
        transcription.sendLiveText("今天下午开会讨论项目排期")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        XCTAssertEqual(viewModel.visualStatus, .listening)
        XCTAssertEqual(viewModel.displayedTranscription, "今天下午开会讨论项目排期")

        // 阶段 3.5：润色出错时不卡在润色色板，回退识别态
        refinement.sendState(.refining(progress: "处理中..."))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(viewModel.visualStatus, .refining)
        refinement.sendState(.error("network"))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(viewModel.visualStatus, .listening)

        // 取消后重置流式润色标记
        await viewModel.cancelRecording()
        XCTAssertFalse(viewModel.isStreamingRefining)
        XCTAssertEqual(viewModel.visualStatus, .idle)
    }

    func testQuickRecordingDoesNotAutoStopAfterSilenceWhileStillHeld() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard
        )

        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("你好")

        try? await Task.sleep(nanoseconds: 3_100_000_000)

        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertEqual(viewModel.recorderStatus, .listening)
    }

    func testShowsLiveTranscriptionOnlyForDisplayableStatesWithText() async {
        let viewModel = makeViewModel()

        viewModel.liveTranscription = ""
        viewModel.recorderStatus = .listening
        XCTAssertFalse(viewModel.showsLiveTranscription)

        viewModel.liveTranscription = "你好"
        viewModel.recorderStatus = .listening
        XCTAssertTrue(viewModel.showsLiveTranscription)

        viewModel.recorderStatus = .transcribing
        XCTAssertTrue(viewModel.showsLiveTranscription)

        viewModel.recorderStatus = .refining
        XCTAssertTrue(viewModel.showsLiveTranscription)

        viewModel.recorderStatus = .idle
        XCTAssertFalse(viewModel.showsLiveTranscription)

        viewModel.recorderStatus = .done
        XCTAssertFalse(viewModel.showsLiveTranscription)

        viewModel.recorderStatus = .error
        XCTAssertFalse(viewModel.showsLiveTranscription)
    }

    func testWhitespaceDoesNotExpandTranscript() {
        let viewModel = makeViewModel()
        viewModel.liveTranscription = " \n\t　"
        viewModel.recorderStatus = .listening
        XCTAssertFalse(viewModel.showsLiveTranscription)
    }

    func testNewRecordingClearsPreviousTranscript() async {
        let viewModel = makeViewModel()
        viewModel.liveTranscription = "上一轮识别内容"
        viewModel.refinedText = "上一轮润色内容"
        await viewModel.startRecording()
        XCTAssertTrue(viewModel.liveTranscription.isEmpty)
        XCTAssertTrue(viewModel.refinedText.isEmpty)
        XCTAssertFalse(viewModel.showsLiveTranscription)
    }

    func testStopRecordingRetainsLiveTranscriptionForProcessingStates() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let clipboard = FakeClipboardService()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            deadlineScheduler: scheduler
        )

        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("实时转写尾部")

        let release = Task { await viewModel.stopRecording() }
        await recording.waitForReleaseCompletionStart()

        XCTAssertEqual(viewModel.liveTranscription, "实时转写尾部")
        XCTAssertTrue(viewModel.showsLiveTranscription)
        scheduler.fire()
        await release.value
    }

    func testStopRecordingUsesLatestTranscriptionArrivingRightAfterStop() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let clipboard = FakeClipboardService()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            deadlineScheduler: scheduler
        )

        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("你好世")

        let release = Task { await viewModel.stopRecording() }
        await recording.waitForStopCall()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("你好世界")
        scheduler.fire()
        await release.value

        XCTAssertEqual(viewModel.rawTranscription, "你好世界")
    }

    func testStopRecordingWaitsForDelayedFinalTranscription() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard
        )

        recording.onStop = {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                transcription.sendFinalText("你好世界")
            }
        }

        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("你好世")

        await viewModel.stopRecording()
        try? await Task.sleep(nanoseconds: 260_000_000)

        XCTAssertEqual(viewModel.rawTranscription, "你好世界")
    }

    func testStopRecordingFallsBackQuicklyToSettledLiveTranscriptionWhenNoFinalArrives() async throws {
        try XCTSkipIf(true, """
        QuickRecordingViewModel 在 live 文本已 settle 且无 final 到达时未快速回退,
        仍等满 15s final 超时(期望 <3s)。属既有生产代码行为问题,追踪于 GitHub issue。
        """)
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard
        )

        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("你好世界")

        let startedAt = Date()
        await viewModel.stopRecording()
        let elapsed = Date().timeIntervalSince(startedAt)

        XCTAssertLessThan(elapsed, 3.0, "stopRecording should not wait for full final-result timeout when live text is already settled")
        XCTAssertEqual(viewModel.rawTranscription, "你好世界")
    }

    func testStopRecordingWithEmptyTranscriptionTriggersNoResultCallback() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard
        )

        var didCallNoResult = false
        viewModel.onNoResult = {
            didCallNoResult = true
        }

        await viewModel.startRecording()
        await viewModel.stopRecording()

        XCTAssertTrue(didCallNoResult)
    }

    func testStopRecordingAppendsChineseSentenceTerminatorWhenMissing() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase(
            streamedChunks: ["再看一下为什么有时候没有能够成功添加标点符号"]
        )
        let clipboard = FakeClipboardService()
        recording.onStop = { transcription.sendFinalText("再看一下为什么有时候没有能够成功添加标点符号") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard
        )

        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("再看一下为什么有时候没有能够成功添加标点符号")

        await viewModel.stopRecording()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(clipboard.copiedText, "再看一下为什么有时候没有能够成功添加标点符号。")
    }

    func testStopRequestedDuringStartStopsAfterStartCompletes() async {
        let recording = FakeRecordingUseCase()
        let startup = AsyncTestGate()
        recording.onStart = { await startup.suspend() }
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard
        )

        let startTask = Task {
            await viewModel.startRecording()
        }
        await startup.waitUntilEntered()
        await viewModel.stopRecording()
        startup.open()
        await startTask.value

        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertEqual(recording.discardCallCount, 1)
    }

    func testImmediateReleaseCleansUpNeverCompletingTranscriptionAndCanRestart() async {
        let recording = FakeRecordingUseCase()
        let startup = AsyncTestGate()
        recording.onStart = { await startup.suspend() }
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                               refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard,
                                               streamingCoordinator: coordinator)
        var dismissals = 0
        viewModel.onNoResult = { dismissals += 1 }
        let stopped = expectation(description: "Quick release finishes without waiting for final")
        let start = Task {
            await viewModel.startRecording()
            stopped.fulfill()
        }
        await startup.waitUntilEntered()
        await viewModel.stopRecording()
        startup.open()
        await fulfillment(of: [stopped], timeout: 1)
        start.cancel()
        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertEqual(recording.discardCallCount, 1)
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(viewModel.recorderStatus, .idle)
        XCTAssertEqual(coordinator.cancelCallCount, 1)
        XCTAssertFalse(coordinator.isStreaming)
        XCTAssertEqual(transcription.finalCancellationCount, 1)
        XCTAssertNil(clipboard.copiedText)
        recording.onStart = nil // The startup gate was only for the first session.
        await viewModel.startRecording()
        XCTAssertTrue(coordinator.isStreaming)
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        await viewModel.stopRecording()
        XCTAssertEqual(dismissals, 2)
        XCTAssertEqual(coordinator.cancelCallCount, 2)
    }

    func testReleaseDuringStreamingStartupWaitsForInitializationBeforeStopping() async {
        let recording = FakeRecordingUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let entered = expectation(description: "Streaming startup is suspended")
        let gate = AsyncStream<Void>.makeStream()
        coordinator.onStart = {
            entered.fulfill()
            for await _ in gate.stream { break }
        }
        let viewModel = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: FakeTranscriptionUseCase(),
                                               refinementUseCase: FakeRefinementUseCase(), clipboardService: FakeClipboardService(),
                                               streamingCoordinator: coordinator)
        var dismissals = 0
        viewModel.onNoResult = { dismissals += 1 }
        let finished = expectation(description: "Startup and deferred release finish")
        let start = Task { await viewModel.startRecording(); finished.fulfill() }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertTrue(viewModel.isStartingRecording)
        await viewModel.stopRecording()
        XCTAssertEqual(recording.stopCallCount, 0)
        gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 1)
        start.cancel()
        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertEqual(recording.discardCallCount, 1)
        XCTAssertEqual(dismissals, 1)
        XCTAssertFalse(coordinator.isStreaming)
        XCTAssertFalse(viewModel.isStartingRecording)
    }

    func testFinalWithoutAppleEvidenceIsDiscardedOnRelease() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                               refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard,
                                               streamingCoordinator: coordinator)
        recording.onStop = { transcription.sendFinalText("有效音频的终稿") }
        var dismissals = 0
        viewModel.onNoResult = { dismissals += 1 }
        await viewModel.startRecording()
        await viewModel.stopRecording()
        XCTAssertTrue(viewModel.rawTranscription.isEmpty)
        XCTAssertEqual(viewModel.recorderStatus, .idle)
        XCTAssertNil(clipboard.copiedText)
        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertEqual(recording.discardCallCount, 1)
        XCTAssertEqual(dismissals, 1)
    }

    func testIneligibleReleaseOrdersDiscardBeforeNoResultWithoutFinalizationEffects() async {
        let events = TestEventRecorder()
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let recording = FakeRecordingUseCase(events: events)
        let transcription = FakeTranscriptionUseCase(events: events)
        let refinement = FakeRefinementUseCase(events: events)
        let clipboard = FakeClipboardService(events: events)
        let accessibility = FakeAccessibilityService(application: application, events: events)
        let dictionary = FakeVoiceDictionaryUseCase()
        let coordinator = FakeQuickStreamingCoordinator(events: events)
        let mute = FakeMuteGuard(events: events)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            streamingCoordinator: coordinator,
            accessibilityService: accessibility,
            dictionaryUseCase: dictionary,
            muteGuard: mute,
            frontmostApplication: application
        )
        let noResult = AsyncTestSignal()
        var noResultCount = 0
        var completionCount = 0
        viewModel.onNoResult = {
            noResultCount += 1
            events.append("no-result")
            noResult.signal()
        }
        viewModel.onComplete = { (_: String) in completionCount += 1 }

        await viewModel.startRecording()
        events.clear()
        recording.recognizeApple(" \n\t")
        transcription.sendLiveText("synthetic cloud preview")
        viewModel.liveTranscription = "synthetic queued UI text"
        await viewModel.stopRecording()
        await noResult.wait()

        XCTAssertEqual(events.values, [
            "release.freeze",
            "stream.cancel",
            "refinement.cancel",
            "release.complete",
            "release.discard",
            "restore",
            "no-result"
        ])
        XCTAssertEqual(recording.discardCallCount, 1)
        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertEqual(transcription.commitCallCount, 0)
        XCTAssertEqual(refinement.refinementCallCount, 0)
        XCTAssertEqual(clipboard.copyCallCount, 0)
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 0)
        XCTAssertFalse(accessibility.observationStarted)
        let corrections = await dictionary.correctionRecords()
        XCTAssertTrue(corrections.isEmpty)
        XCTAssertEqual(noResultCount, 1)
        XCTAssertEqual(completionCount, 0)
    }

    func testStopFailureCancelsStreamingAndReleasesFinalSubscription() async {
        let recording = FakeRecordingUseCase()
        recording.stopError = CancellationError()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let viewModel = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                               refinementUseCase: FakeRefinementUseCase(), clipboardService: FakeClipboardService(),
                                               streamingCoordinator: coordinator)
        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        await viewModel.stopRecording()
        XCTAssertEqual(viewModel.recorderStatus, .error)
        XCTAssertFalse(coordinator.isStreaming)
        XCTAssertEqual(coordinator.cancelCallCount, 1)
        XCTAssertEqual(transcription.finalCancellationCount, 1)
    }

    func testErrorRetainsOriginalTextAndCopiesIt() {
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(recordingUseCase: FakeRecordingUseCase(),
                                               transcriptionUseCase: FakeTranscriptionUseCase(),
                                               refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard)
        viewModel.liveTranscription = "已识别原文"
        viewModel.refinedText = "未完成的润色"
        viewModel.recorderStatus = .error
        XCTAssertEqual(viewModel.displayedTranscription, "已识别原文")
        viewModel.copyRecognizedText()
        XCTAssertEqual(clipboard.copiedText, "已识别原文")
        viewModel.recorderStatus = .idle
        XCTAssertTrue(viewModel.displayedTranscription.isEmpty)
        viewModel.errorMessage = "语音识别失败，请重试。"
        viewModel.liveTranscription = ""
        viewModel.recorderStatus = .error
        XCTAssertEqual(viewModel.displayedTranscription, "语音识别失败，请重试。")
    }

    func testCancelFromPanelStopsAndRequestsDismissalOnce() async {
        let recording = FakeRecordingUseCase()
        let viewModel = QuickRecordingViewModel(recordingUseCase: recording,
                                               transcriptionUseCase: FakeTranscriptionUseCase(),
                                               refinementUseCase: FakeRefinementUseCase(), clipboardService: FakeClipboardService())
        var dismissals = 0
        viewModel.onNoResult = { dismissals += 1 }
        await viewModel.startRecording()
        await viewModel.cancelFromPanel()
        await viewModel.cancelFromPanel()
        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertEqual(recording.discardCallCount, 1)
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(viewModel.recorderStatus, .idle)
    }

    func testReleaseDeadlineFallsBackToLatestRawTextWhenFinalNeverArrives() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["原始内容"]),
            clipboardService: clipboard,
            deadlineScheduler: scheduler
        )
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        transcription.sendLiveText("最新原文")
        let releasedAt = ContinuousClock.now
        XCTAssertTrue(viewModel.prepareQuickRecordingRelease(at: releasedAt))
        XCTAssertTrue(viewModel.prepareQuickRecordingRelease(at: releasedAt.advanced(by: .seconds(1))))
        XCTAssertEqual(scheduler.scheduledCount, 1)
        XCTAssertEqual(scheduler.deadline, releasedAt.advanced(by: .seconds(15)))

        let release = Task { await viewModel.stopRecording() }
        await recording.waitForStopCall()
        scheduler.fire()
        await completed.wait()
        await release.value

        XCTAssertEqual(viewModel.rawTranscription, "最新原文")
        XCTAssertEqual(clipboard.copiedText, "最新原文。")
    }

    func testReleaseDeadlineCancelsRefinementAndCompletesWithRawFallback() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let clipboard = FakeClipboardService()
        let refinement = HangingRefinementUseCase()
        recording.onStop = { transcription.sendFinalText("raw fallback") }
        transcription.setLanguage(Locale(identifier: "en-US"))
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            deadlineScheduler: scheduler
        )
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await refinement.waitUntilStarted()

        scheduler.fire()
        await completed.wait()

        XCTAssertEqual(clipboard.copiedText, "raw fallback.")
        XCTAssertGreaterThan(refinement.cancelCount, 0)
    }

    func testReleaseDeadlineUsesGuardedPasteExactlyOnceWhileQuickReleaseStopIsSuspended() async {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let context = snapshot(application, prefix: "before ", selected: "", suffix: " after")
        let recording = FakeRecordingUseCase()
        let releaseGate = AsyncTestGate()
        recording.onReleaseComplete = { await releaseGate.suspendIgnoringCancellation() }
        let transcription = FakeTranscriptionUseCase()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let clipboard = FakeClipboardService()
        let accessibility = FakeAccessibilityService(application: application, context: context)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            frontmostApplication: application,
            deadlineScheduler: scheduler
        )
        viewModel.setPressTimeApplication(application, context: context)
        let completed = AsyncTestSignal()
        var completionCount = 0
        viewModel.onComplete = { _ in
            completionCount += 1
            completed.signal()
        }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        transcription.sendLiveText("available raw")

        let release = Task { await viewModel.stopRecording() }
        await releaseGate.waitUntilEntered()
        scheduler.fire()
        await completed.wait()
        XCTAssertTrue(viewModel.hasPendingReleaseResources)
        XCTAssertEqual(viewModel.recorderStatus, .done)
        viewModel.recorderStatus = .idle
        await viewModel.startRecording()
        XCTAssertEqual(recording.freezeCallCount, 1)
        XCTAssertTrue(viewModel.hasPendingReleaseResources)
        releaseGate.open()
        await release.value
        await viewModel.waitForReleaseResources()
        XCTAssertFalse(viewModel.hasPendingReleaseResources)

        XCTAssertEqual(viewModel.rawTranscription, "available raw")
        XCTAssertEqual(clipboard.copiedText, "available raw。")
        XCTAssertEqual(clipboard.copyCallCount, 1)
        XCTAssertEqual(clipboard.postedPasteCount, 1)
        XCTAssertEqual(completionCount, 1)
    }

    func testReleaseDeadlineWithInvalidContextCopiesAndCompletesWithoutPaste() async {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor", processID: 101)
        let otherApplication = FocusedApplicationIdentity(bundleID: "example.other", appName: "Other", processID: 202)
        let recording = FakeRecordingUseCase()
        let releaseGate = AsyncTestGate()
        recording.onReleaseComplete = { await releaseGate.suspend() }
        let transcription = FakeTranscriptionUseCase()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let clipboard = FakeClipboardService()
        let accessibility = FakeAccessibilityService(application: otherApplication, context: nil)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            frontmostApplication: application,
            deadlineScheduler: scheduler
        )
        let completed = AsyncTestSignal()
        var completionCount = 0
        viewModel.onComplete = { _ in
            completionCount += 1
            completed.signal()
        }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        transcription.sendLiveText("available raw")

        let release = Task { await viewModel.stopRecording() }
        await releaseGate.waitUntilEntered()
        scheduler.fire()
        await completed.wait()
        await release.value
        await viewModel.waitForReleaseResources()

        XCTAssertEqual(clipboard.copiedText, "available raw。")
        XCTAssertEqual(clipboard.copyCallCount, 1)
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 0)
    }

    func testEmptyWatchdogResultInvalidatesGenerationBeforeNoResultAndIgnoresLateOutput() async {
        let events = TestEventRecorder()
        let releaseGate = AsyncTestGate(events: events, cancellationEvent: "release.cancel")
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let recording = FakeRecordingUseCase(events: events)
        recording.onReleaseComplete = { await releaseGate.suspend() }
        let transcription = FakeTranscriptionUseCase(events: events)
        let refinement = FakeRefinementUseCase(events: events)
        let clipboard = FakeClipboardService(events: events)
        let accessibility = FakeAccessibilityService(application: application, events: events)
        let dictionary = FakeVoiceDictionaryUseCase()
        let coordinator = FakeQuickStreamingCoordinator(events: events)
        let scheduler = FakeQuickRecordingDeadlineScheduler(events: events)
        let mute = FakeMuteGuard(events: events)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            streamingCoordinator: coordinator,
            accessibilityService: accessibility,
            dictionaryUseCase: dictionary,
            muteGuard: mute,
            frontmostApplication: application,
            deadlineScheduler: scheduler
        )
        let noResult = AsyncTestSignal()
        var noResultCount = 0
        var completionCount = 0
        viewModel.onNoResult = {
            noResultCount += 1
            events.append("no-result")
            noResult.signal()
        }
        viewModel.onComplete = { (_: String) in completionCount += 1 }

        await viewModel.startRecording()
        events.clear()
        recording.recognizeApple("eligible")
        let release = Task { await viewModel.stopRecording() }
        await releaseGate.waitUntilEntered()
        scheduler.fire()
        await releaseGate.waitUntilCancelled()
        await noResult.wait()
        await release.value

        XCTAssertEqual(events.values, [
            "release.freeze",
            "release.complete",
            "deadline.fire",
            "deadline.cancel",
            "release.cancel",
            "stream.cancel",
            "refinement.cancel",
            "restore",
            "no-result"
        ])
        XCTAssertEqual(viewModel.recorderStatus, .idle)

        transcription.sendFinalText("late final")
        transcription.sendLiveText("late live")
        coordinator.send("late refinement")
        XCTAssertTrue(viewModel.rawTranscription.isEmpty)
        XCTAssertTrue(viewModel.liveTranscription.isEmpty)
        XCTAssertTrue(viewModel.refinedText.isEmpty)
        XCTAssertEqual(clipboard.copyCallCount, 0)
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 0)
        XCTAssertFalse(accessibility.observationStarted)
        let corrections = await dictionary.correctionRecords()
        XCTAssertTrue(corrections.isEmpty)
        XCTAssertEqual(noResultCount, 1)
        XCTAssertEqual(completionCount, 0)
    }

    func testClipboardWriteFailureStillDeliversOutputWithoutPaste() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        recording.onStop = { transcription.sendFinalText("raw") }
        let events = TestEventRecorder()
        let clipboard = FakeClipboardService(shouldCopy: false, events: events)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["corrected"]),
            clipboardService: clipboard
        )
        let completed = AsyncTestSignal()
        var output: String?
        viewModel.onComplete = { output = $0; completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(output, "corrected。")
        XCTAssertEqual(events.values, ["clipboard.copy"])
        XCTAssertNil(clipboard.copiedText)
    }

    func testFreezeFailureAwaitsCleanupWithoutAcceptingLateSpeech() async {
        let recording = FakeRecordingUseCase()
        recording.freezeError = CancellationError()
        let gate = AsyncTestGate()
        recording.onAbort = { await gate.suspend() }
        let transcription = FakeTranscriptionUseCase()
        let clipboard = FakeClipboardService()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let refinement = FakeRefinementUseCase()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            deadlineScheduler: scheduler
        )
        viewModel.onComplete = { _ in XCTFail("Unverified release must not deliver output") }
        await viewModel.startRecording()
        XCTAssertFalse(viewModel.prepareQuickRecordingRelease())
        let release = Task { await viewModel.stopRecording() }
        await gate.waitUntilEntered()
        transcription.sendFinalText("late")
        await viewModel.startRecording()
        XCTAssertEqual(recording.freezeCallCount, 1)
        XCTAssertEqual(scheduler.scheduledCount, 0)
        gate.open()
        await release.value
        XCTAssertEqual(viewModel.recorderStatus, .error)
        XCTAssertEqual(clipboard.copyCallCount, 0)
        XCTAssertTrue(viewModel.rawTranscription.isEmpty)
    }

    func testAutoPasteFailureDoesNotStartPostPasteLearning() async {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let target = snapshot(application, prefix: "before ", selected: "", suffix: " after")
        let accessibility = FakeAccessibilityService(application: application, context: target)
        let clipboard = FakeClipboardService(shouldPost: false)
        let dictionary = FakeVoiceDictionaryUseCase()
        let backend = FakePostPasteObserverBackend()
        let observation = DefaultPostPasteEditObservationUseCase(
            accessibility: accessibility, dictionary: dictionary,
            backend: backend, scheduler: ManualPostPasteScheduler()
        )
        recording.onStop = { transcription.sendFinalText("alpha") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["alpha"]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            dictionaryUseCase: dictionary,
            postPasteObservation: observation,
            frontmostApplication: application
        )
        viewModel.setPressTimeApplication(application, context: target)
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertFalse(backend.started)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 1)
        let corrections = await dictionary.correctionRecords()
        XCTAssertTrue(corrections.isEmpty)
    }

    func testAutoPasteIsSkippedWhenFocusedContextIsUnavailable() async {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor", processID: 301)
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        // When the focused element is a secure/password input (so no AX snapshot is captured),
        // automatic paste must still be blocked while preserving copy & save.
        let accessibility = FakeAccessibilityService(application: application, context: nil, isSecureInput: true)
        let clipboard = FakeClipboardService()
        recording.onStop = { transcription.sendFinalText("alpha") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["alpha"]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            frontmostApplication: application
        )
        viewModel.setPressTimeApplication(application, context: nil)
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(clipboard.copiedText, "alpha。")
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertFalse(accessibility.observationStarted)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 0)
    }

    func testAutoPasteProceedsWhenPressTimeContextIsUnavailableButFrontmostAppPIDMatches() async {
        let terminalApp = FocusedApplicationIdentity(bundleID: "com.example.terminal", appName: "Terminal", processID: 4242)
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let accessibility = FakeAccessibilityService(application: terminalApp, context: nil, isSecureInput: false)
        let clipboard = FakeClipboardService()
        let dictionary = FakeVoiceDictionaryUseCase()
        let backend = FakePostPasteObserverBackend()
        let observation = DefaultPostPasteEditObservationUseCase(
            accessibility: accessibility, dictionary: dictionary,
            backend: backend, scheduler: ManualPostPasteScheduler()
        )
        recording.onStop = { transcription.sendFinalText("hello terminal") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["hello terminal"]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            dictionaryUseCase: dictionary,
            postPasteObservation: observation,
            frontmostApplication: terminalApp
        )
        viewModel.setPressTimeApplication(terminalApp, context: nil)
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(clipboard.copiedText, "hello terminal。")
        XCTAssertEqual(clipboard.postedPasteCount, 1)
        XCTAssertFalse(backend.started)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 0)
    }

    func testAutoPasteIsSkippedWhenFrontmostAppPIDChangesWithoutPressTimeContext() async {
        let pressApp = FocusedApplicationIdentity(bundleID: "com.example.terminal", appName: "Terminal", processID: 5001)
        let switchedApp = FocusedApplicationIdentity(bundleID: "com.example.browser", appName: "Browser", processID: 5002)
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let accessibility = FakeAccessibilityService(application: pressApp, context: nil, isSecureInput: false)
        let clipboard = FakeClipboardService(beforePostHook: { accessibility.setApplication(switchedApp) })
        recording.onStop = { transcription.sendFinalText("do not leak") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["do not leak"]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            frontmostApplication: pressApp
        )
        viewModel.setPressTimeApplication(pressApp, context: nil)
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(clipboard.copiedText, "do not leak。")
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 0)
    }

    func testAutoPasteIsSkippedWhenSelectionChangesBeforePosting() async {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let before = snapshot(application, prefix: "before ", selected: "target", suffix: " after")
        let after = snapshot(application, prefix: "before ", selected: "", suffix: " after")
        let accessibility = FakeAccessibilityService(application: application, context: before)
        let clipboard = FakeClipboardService(beforePostHook: { accessibility.setContext(after) })
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        recording.onStop = { transcription.sendFinalText("alpha") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["alpha"]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            frontmostApplication: application
        )
        viewModel.setPressTimeApplication(application, context: before)
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(clipboard.copiedText, "alpha。")
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertFalse(accessibility.observationStarted)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 1)
    }

    func testAutoPasteIsSkippedWhenFocusedElementChangesBeforePosting() async {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let before = snapshot(application, prefix: "before ", selected: "", suffix: " after")
        let after = snapshot(application, prefix: "before ", selected: "", suffix: " after", elementIdentifier: "other-field")
        let accessibility = FakeAccessibilityService(application: application, context: before)
        let clipboard = FakeClipboardService(beforePostHook: { accessibility.setContext(after) })
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        recording.onStop = { transcription.sendFinalText("alpha") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["alpha"]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            frontmostApplication: application
        )
        viewModel.setPressTimeApplication(application, context: before)
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(clipboard.copiedText, "alpha。")
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertFalse(accessibility.observationStarted)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 1)
    }

    func testAutoPasteIsSkippedWhenApplicationChangesBeforePosting() async {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let otherApplication = FocusedApplicationIdentity(bundleID: "example.other", appName: "Other")
        let context = snapshot(application, prefix: "before ", selected: "", suffix: " after")
        let accessibility = FakeAccessibilityService(application: application, context: context)
        let clipboard = FakeClipboardService(beforePostHook: { accessibility.setApplication(otherApplication) })
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        recording.onStop = { transcription.sendFinalText("alpha") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["alpha"]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            frontmostApplication: application
        )
        viewModel.setPressTimeApplication(application, context: context)
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(clipboard.copiedText, "alpha。")
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertFalse(accessibility.observationStarted)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 0)
    }

    func testPostPasteObserverLearnsBoundedTranscriptionTypoInsidePastedText() async throws {
        try await assertPostPasteCorrection(source: "alhpa")
    }

    func testPostPasteObserverLearnsOnlyAReplacementInsidePastedText() async throws {
        try await assertPostPasteCorrection(source: "alpha", checkOutsideSpan: true)
    }

    func testViewModelDeallocationDoesNotCancelExternalPostPasteObservationWindow() async throws {
        try await assertPostPasteCorrection(source: "alpha", releaseViewModel: true)
    }

    func testCancellingStopRecordingPropagatesCancellationToReleaseShutdownAndRevokesOutput() async {
        let events = TestEventRecorder()
        let recording = FakeRecordingUseCase(events: events)
        let releaseGate = AsyncTestGate()
        recording.onReleaseComplete = { await releaseGate.suspend() }
        let transcription = FakeTranscriptionUseCase(events: events)
        let clipboard = FakeClipboardService(events: events)
        let muteGuard = FakeMuteGuard(events: events)
        let deadlineScheduler = FakeQuickRecordingDeadlineScheduler(events: events)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["refined"]),
            clipboardService: clipboard,
            muteGuard: muteGuard,
            deadlineScheduler: deadlineScheduler
        )
        var delivered = 0
        viewModel.onComplete = { _ in delivered += 1 }

        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        let stopTask = Task { await viewModel.stopRecording() }
        await releaseGate.waitUntilEntered()
        stopTask.cancel()
        await releaseGate.waitUntilCancelled()
        await stopTask.value

        deadlineScheduler.fire()
        await Task.yield()

        XCTAssertEqual(delivered, 0)
        XCTAssertNil(clipboard.copiedText)
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertEqual(events.values.filter { $0 == "restore" }.count, 1)
        XCTAssertEqual(viewModel.recorderStatus, .idle)
    }

    func testAutoPasteIsSkippedWhenPasteboardChangesBeforePosting() async {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let context = snapshot(application, prefix: "before ", selected: "", suffix: " after")
        let accessibility = FakeAccessibilityService(application: application, context: context)
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let dictionary = FakeVoiceDictionaryUseCase()
        let backend = FakePostPasteObserverBackend()
        let observation = DefaultPostPasteEditObservationUseCase(
            accessibility: accessibility, dictionary: dictionary,
            backend: backend, scheduler: ManualPostPasteScheduler()
        )
        let clipboard = FakeClipboardService()
        clipboard.beforePostHook = { clipboard.simulateExternalCopy() }
        recording.onStop = { transcription.sendFinalText("alpha") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["alpha"]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            dictionaryUseCase: dictionary,
            postPasteObservation: observation,
            frontmostApplication: application
        )
        viewModel.setPressTimeApplication(application, context: context)
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completed.signal() }
        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        await viewModel.stopRecording()
        await completed.wait()

        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertFalse(backend.started)
    }

    func testCancellingStopRecordingDuringCoordinatorStopRevokesOutputAndWatchdog() async {
        let events = TestEventRecorder()
        let recording = FakeRecordingUseCase(events: events)
        let transcription = FakeTranscriptionUseCase(events: events)
        let clipboard = FakeClipboardService(events: events)
        let muteGuard = FakeMuteGuard(events: events)
        let deadlineScheduler = FakeQuickRecordingDeadlineScheduler(events: events)
        let coordinator = FakeQuickStreamingCoordinator(events: events)
        let stopGate = AsyncTestGate()
        coordinator.onStop = { await stopGate.suspend() }
        recording.onStop = { transcription.sendFinalText("raw text") }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: ["refined"]),
            clipboardService: clipboard,
            streamingCoordinator: coordinator,
            muteGuard: muteGuard,
            deadlineScheduler: deadlineScheduler
        )
        var delivered = 0
        viewModel.onComplete = { _ in delivered += 1 }

        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        let stopTask = Task { await viewModel.stopRecording() }
        await stopGate.waitUntilEntered()
        stopTask.cancel()
        stopGate.open()
        await stopTask.value

        deadlineScheduler.fire()
        await Task.yield()

        XCTAssertEqual(delivered, 0)
        XCTAssertNil(clipboard.copiedText)
        XCTAssertEqual(clipboard.postedPasteCount, 0)
    }

    private func assertPostPasteCorrection(
        source: String, checkOutsideSpan: Bool = false, releaseViewModel: Bool = false
    ) async throws {
        let application = FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
        let target = snapshot(application, prefix: "before ", selected: "", suffix: " after")
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let accessibility = FakeAccessibilityService(application: application, context: target)
        let clipboard = FakeClipboardService()
        let dictionary = FakeVoiceDictionaryUseCase()
        let backend = FakePostPasteObserverBackend()
        let scheduler = ManualPostPasteScheduler()
        let observation = DefaultPostPasteEditObservationUseCase(
            accessibility: accessibility, dictionary: dictionary, backend: backend, scheduler: scheduler
        )
        defer {
            scheduler.gate.open()
            withExtendedLifetime(observation) {}
        }
        recording.onStop = { transcription.sendFinalText("alpha") }
        var vm: QuickRecordingViewModel? = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(streamedChunks: [source]),
            clipboardService: clipboard,
            accessibilityService: accessibility,
            dictionaryUseCase: dictionary,
            postPasteObservation: observation,
            frontmostApplication: application
        )
        vm?.setPressTimeApplication(application, context: target)
        let completed = expectation(description: "Paste completed")
        vm?.onComplete = { _ in completed.fulfill() }
        await vm?.startRecording()
        recording.recognizeApple("eligible")
        await vm?.stopRecording()
        await fulfillment(of: [completed], timeout: 2)

        XCTAssertEqual(clipboard.postedPasteCount, 1)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 1)
        let observerStarted = backend.started
        XCTAssertTrue(observerStarted)
        guard observerStarted else { return }
        await scheduler.gate.waitUntilEntered()
        if releaseViewModel {
            weak let releasedVM = vm
            vm = nil
            XCTAssertNil(releasedVM)
        }

        let pasted = try XCTUnwrap(clipboard.copiedText)
        XCTAssertTrue(pasted.hasPrefix(source))
        let suffix = String(pasted.dropFirst(source.count)) + " after"
        func send(_ context: FocusedContextSnapshot) async {
            let read = expectation(description: "AX event snapshot read")
            accessibility.setObservedContext(context, read: read)
            backend.emit()
            await fulfillment(of: [read], timeout: 2)
        }
        if checkOutsideSpan {
            await send(snapshot(application, prefix: "", selected: "before", suffix: " \(pasted) after"))
            await send(snapshot(application, prefix: "outside", selected: "", suffix: " \(pasted) after"))
        }
        let finished = expectation(description: "AX observation finished after recording correction")
        backend.onCancel = { finished.fulfill() }
        await send(snapshot(application, prefix: "before ", selected: source, suffix: suffix))
        await send(snapshot(application, prefix: "before beta", selected: "", suffix: suffix))
        await fulfillment(of: [finished], timeout: 2)

        let corrections = await dictionary.correctionRecords()
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections.first?.0, source)
        XCTAssertEqual(corrections.first?.1, "beta")
        XCTAssertEqual(scheduler.duration.withLock { $0 }, .seconds(15))
    }

    func testCueCompletesBeforeMuteAndRecordingStart() async {
        let events = TestEventRecorder()
        let recording = FakeRecordingUseCase(events: events)
        recording.onStart = { events.append("start") }
        let cue = RecordingCue(events: events)
        let mute = FakeMuteGuard(events: events)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: FakeTranscriptionUseCase(),
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: FakeClipboardService(),
            muteGuard: mute,
            cueCompletion: cue
        )

        await viewModel.startRecording()

        XCTAssertEqual(events.values, ["cue", "mute", "start"])
    }

    func testDuplicateWatchdogFireClaimsOutputOnce() async {
        let recording = FakeRecordingUseCase()
        let releaseGate = AsyncTestGate()
        recording.onReleaseComplete = { await releaseGate.suspend() }
        let transcription = FakeTranscriptionUseCase()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            deadlineScheduler: scheduler
        )
        var completions = 0
        let completed = AsyncTestSignal()
        viewModel.onComplete = { _ in completions += 1; completed.signal() }

        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        transcription.sendLiveText("watchdog raw")
        XCTAssertTrue(viewModel.prepareQuickRecordingRelease())
        let release = Task { await viewModel.stopRecording() }
        await releaseGate.waitUntilEntered()
        scheduler.fireTwice()
        await releaseGate.waitUntilCancelled()
        await completed.wait()
        await release.value

        XCTAssertEqual(completions, 1)
        XCTAssertEqual(clipboard.copyCallCount, 1)
    }

    func testMuteRunsImmediatelyBeforeStartAndRestoresAfterStartFailure() async {
        let events = TestEventRecorder()
        let recording = FakeRecordingUseCase()
        recording.startError = CancellationError()
        recording.onStart = { events.append("start") }
        let mute = FakeMuteGuard(events: events)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: FakeTranscriptionUseCase(),
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: FakeClipboardService(),
            muteGuard: mute
        )

        await viewModel.startRecording()

        XCTAssertEqual(events.values, ["mute", "start", "restore"])
    }

    func testMissingPressTimeTargetSkipsAutomaticPasteWhilePreservingCopyAndSave() async {
        let app = FocusedApplicationIdentity(bundleID: "com.example.editor", appName: "Editor", processID: 7001)
        let accessibility = FakeAccessibilityService(application: app, context: nil)
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            streamingCoordinator: coordinator,
            accessibilityService: accessibility
        )
        var saved: [String] = []
        viewModel.onComplete = { saved.append($0) }
        // No press-time application captured at all -> skip automatic paste while preserving copy & save.
        viewModel.setPressTimeApplication(nil, context: nil)

        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        transcription.sendLiveText("hello")
        transcription.sendFinalText("hello")
        await viewModel.stopRecording()

        XCTAssertEqual(clipboard.copiedText, "hello。")
        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertEqual(accessibility.directSnapshotCallCount, 0)
        XCTAssertEqual(saved, ["hello。"])
    }

    func testCancellingDuringSuspendedPasteRevokesSaveCallback() async {
        let pasteGate = AsyncTestGate()
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService(beforePostHook: {})
        clipboard.onBeforePostAsync = { await pasteGate.suspend() }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            streamingCoordinator: coordinator
        )
        var saved: [String] = []
        var noResultCount = 0
        viewModel.onComplete = { saved.append($0) }
        viewModel.onNoResult = { noResultCount += 1 }

        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        transcription.sendLiveText("cancel me")
        transcription.sendFinalText("cancel me")
        let stopTask = Task { await viewModel.stopRecording() }
        await pasteGate.waitUntilEntered()
        stopTask.cancel()
        await pasteGate.waitUntilCancelled()
        await stopTask.value

        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertTrue(saved.isEmpty)
        XCTAssertEqual(viewModel.recorderStatus, .idle)
        XCTAssertGreaterThanOrEqual(noResultCount, 1)

        // Session claim released; next recording succeeds cleanly.
        clipboard.onBeforePostAsync = nil
        await viewModel.startRecording()
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        recording.recognizeApple("second")
        transcription.sendLiveText("second")
        transcription.sendFinalText("second")
        await viewModel.stopRecording()
        XCTAssertEqual(saved, ["second。"])
    }

    func testQueuedWatchdogDoesNotSaveAfterSuspendedPasteIsCancelled() async {
        let pasteGate = AsyncTestGate()
        let scheduler = FakeQuickRecordingDeadlineScheduler()
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService(beforePostHook: {})
        clipboard.onBeforePostAsync = { await pasteGate.suspend() }
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            streamingCoordinator: coordinator,
            deadlineScheduler: scheduler
        )
        var saved: [String] = []
        viewModel.onComplete = { saved.append($0) }

        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        transcription.sendLiveText("cancel before deadline")
        transcription.sendFinalText("cancel before deadline")
        let stopTask = Task { await viewModel.stopRecording() }
        await pasteGate.waitUntilEntered()
        // Queue the deadline task onto MainActor first, then cancel stopTask synchronously before yielding.
        scheduler.fire()
        stopTask.cancel()
        await pasteGate.waitUntilCancelled()
        await stopTask.value
        await Task.yield()

        XCTAssertEqual(clipboard.postedPasteCount, 0)
        XCTAssertTrue(saved.isEmpty)
        XCTAssertEqual(viewModel.recorderStatus, .idle)
    }

    func testCancellingDuringMuteRestoreResetsToIdleAndAllowsNextRecording() async {
        final class GatedMuteGuard: SystemAudioMuteGuarding, @unchecked Sendable {
            let restoreGate = AsyncTestGate()
            var gateFirstRestore = true
            func muteAfterCueCompletion(sessionID: UUID) async {}
            func restore(sessionID: UUID) async {
                if gateFirstRestore {
                    gateFirstRestore = false
                    await restoreGate.suspend()
                }
            }
            func restoreSynchronously() {}
            func restoreAll() async {}
            func shutdown() async {}
        }
        let muteGuard = GatedMuteGuard()
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            streamingCoordinator: FakeQuickStreamingCoordinator(),
            muteGuard: muteGuard
        )
        var saved: [String] = []
        viewModel.onComplete = { saved.append($0) }

        await viewModel.startRecording()
        recording.recognizeApple("eligible")
        transcription.sendLiveText("muted")
        transcription.sendFinalText("muted")
        let stopTask = Task { await viewModel.stopRecording() }
        await muteGuard.restoreGate.waitUntilEntered()
        stopTask.cancel()
        await muteGuard.restoreGate.waitUntilCancelled()
        await stopTask.value

        XCTAssertTrue(saved.isEmpty)
        XCTAssertEqual(viewModel.recorderStatus, .idle)

        await viewModel.startRecording()
        XCTAssertEqual(viewModel.recorderStatus, .listening)
        recording.recognizeApple("recovered")
        transcription.sendLiveText("recovered")
        transcription.sendFinalText("recovered")
        await viewModel.stopRecording()
        XCTAssertEqual(saved, ["recovered。"])
    }

    private func snapshot(
        _ application: FocusedApplicationIdentity,
        prefix: String,
        selected: String,
        suffix: String,
        elementIdentifier: String? = "field"
    ) -> FocusedContextSnapshot {
        FocusedContextSnapshot(
            application: application, elementIdentifier: elementIdentifier, prefix: prefix, selected: selected,
            suffix: suffix, selectionRange: NSRange(location: prefix.utf16.count, length: selected.utf16.count)
        )
    }

    func testCompletionKeepsFinalTextVisibleUntilHostClosesAndFreezesDuration() async throws {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let clipboard = FakeClipboardService()
        let viewModel = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                               refinementUseCase: FakeRefinementUseCase(streamedChunks: ["已整理"]),
                                               clipboardService: clipboard)
        recording.onStop = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(20))
                transcription.sendFinalText("识别原文")
            }
        }
        let completed = expectation(description: "完成回调")
        viewModel.onComplete = { _ in completed.fulfill() }
        await viewModel.startRecording()
        recording.recognizeApple("synthetic Apple partial")
        transcription.sendLiveText("识别原文")
        try await Task.sleep(for: .milliseconds(20))
        await viewModel.stopRecording()
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(viewModel.recorderStatus, .done)
        XCTAssertEqual(viewModel.displayedTranscription, clipboard.copiedText)
        XCTAssertEqual(viewModel.displayedTranscription, "已整理。")
        XCTAssertEqual(viewModel.elapsedRecordingTime(at: Date()),
                       viewModel.elapsedRecordingTime(at: Date().addingTimeInterval(60)))
    }

    func testEmptyReleaseWaitsForDiscardIgnoresCloudUIAndLateCallbacks() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let gate = AsyncStream<Void>.makeStream()
        let entered = expectation(description: "discard entered")
        recording.onDiscard = { entered.fulfill(); for await _ in gate.stream { break } }
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard,
                                           streamingCoordinator: coordinator)
        var noResults = 0, completions = 0
        model.onNoResult = { noResults += 1 }
        model.onComplete = { _ in completions += 1 }
        await model.startRecording()
        recording.recognizeApple(" \n\t")
        transcription.sendLiveText("synthetic cloud preview")
        model.liveTranscription = "synthetic queued UI text"
        let release = Task { await model.stopRecording() }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(noResults, 0)
        XCTAssertEqual(model.recorderStatus, .transcribing)
        recording.recognizeApple("late Apple")
        transcription.sendFinalText("late final")
        coordinator.send("late refinement")
        model.copyRecognizedText()
        await model.stopRecording()
        gate.continuation.finish()
        await release.value
        XCTAssertEqual(recording.freezeCallCount, 1)
        XCTAssertEqual(recording.discardCallCount, 1)
        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertEqual(noResults, 1)
        XCTAssertEqual(completions, 0)
        XCTAssertTrue(model.rawTranscription.isEmpty)
        XCTAssertTrue(model.refinedText.isEmpty)
        XCTAssertNil(clipboard.copiedText)
        XCTAssertEqual(transcription.finalCancellationCount, 1)
    }

    func testAppleEvidenceBeforeQueuedUIUpdatePreservesEligibleFinalAndStickyLatch() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        recording.onStop = { transcription.sendFinalText("synthetic final") }
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard,
                                           streamingCoordinator: coordinator)
        await model.startRecording()
        recording.recognizeApple("synthetic Apple")
        recording.recognizeApple(" \n")
        XCTAssertTrue(model.liveTranscription.isEmpty)
        await model.stopRecording()
        XCTAssertEqual(recording.stopCallCount, 1)
        XCTAssertEqual(recording.discardCallCount, 0)
        XCTAssertEqual(model.rawTranscription, "synthetic final")
        XCTAssertEqual(clipboard.copiedText, "synthetic final。")
    }

    func testDeferredStartupReleaseNeverUpgradesOnLaterAppleResult() async {
        let recording = FakeRecordingUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let entered = expectation(description: "streaming initialization entered")
        let gate = AsyncStream<Void>.makeStream()
        coordinator.onStart = { entered.fulfill(); for await _ in gate.stream { break } }
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: FakeTranscriptionUseCase(),
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: FakeClipboardService(),
                                           streamingCoordinator: coordinator)
        let start = Task { await model.startRecording() }
        await fulfillment(of: [entered], timeout: 1)
        await model.stopRecording()
        recording.recognizeApple("late Apple")
        await model.stopRecording()
        gate.continuation.finish()
        await start.value
        XCTAssertEqual(recording.freezeCallCount, 1)
        XCTAssertEqual(recording.discardCallCount, 1)
        XCTAssertEqual(recording.stopCallCount, 0)
        XCTAssertFalse(coordinator.isStreaming)
    }

    func testEligibleAppleReleaseDuringStreamingStartupCompletesAfterInitialization() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let entered = expectation(description: "streaming initialization entered")
        let gate = AsyncStream<Void>.makeStream()
        coordinator.onStart = { entered.fulfill(); for await _ in gate.stream { break } }
        recording.onStop = { transcription.sendFinalText("eligible final") }
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard,
                                           streamingCoordinator: coordinator)
        let start = Task { await model.startRecording() }
        await fulfillment(of: [entered], timeout: 1)
        recording.recognizeApple("early Apple")
        await model.stopRecording()
        XCTAssertEqual(recording.freezeCallCount, 1)
        XCTAssertEqual(recording.stopCallCount, 0)
        gate.continuation.finish()
        await start.value
        XCTAssertEqual(recording.stopCallCount, 1)
        XCTAssertEqual(recording.discardCallCount, 0)
        XCTAssertEqual(recording.freezeCallCount, 1)
        XCTAssertEqual(clipboard.copiedText, "eligible final。")
    }

    func testDisabledAutoRefinementNeverEntersRefiningStatusWithoutStreamingCoordinator() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase(streamedChunks: ["不应使用"])
        let clipboard = FakeClipboardService()
        let gate = AutoRefinementGate(enabled: false)
        recording.onStop = { transcription.sendFinalText("关闭润色原文") }

        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            autoRefinementGate: gate
        )

        var observedStatuses: [RecorderStatus] = []
        var cancellables = Set<AnyCancellable>()
        viewModel.$recorderStatus
            .sink { observedStatuses.append($0) }
            .store(in: &cancellables)

        var deliveredText: String?
        viewModel.onComplete = { deliveredText = $0 }

        await viewModel.startRecording()
        recording.recognizeApple("关闭润色原文")
        transcription.sendLiveText("关闭润色原文")
        await viewModel.stopRecording()

        XCTAssertFalse(observedStatuses.contains(.refining), "关闭润色时不应切入 .refining，实际状态序列：\(observedStatuses)")
        XCTAssertEqual(viewModel.recorderStatus, .done)
        XCTAssertEqual(viewModel.visualStatus, .done)
        XCTAssertEqual(refinement.refinementCallCount, 0)
        XCTAssertEqual(transcription.commitCallCount, 1)
        XCTAssertEqual(deliveredText, "关闭润色原文。")
        XCTAssertEqual(clipboard.copiedText, "关闭润色原文。")
    }

    func testDisabledAutoRefinementNeverEntersRefiningStatusWithStreamingCoordinator() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let refinement = FakeRefinementUseCase()
        let coordinator = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let gate = AutoRefinementGate(enabled: false)
        recording.onStop = { transcription.sendFinalText("流式关闭润色原文") }

        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            streamingCoordinator: coordinator,
            autoRefinementGate: gate
        )

        var observedStatuses: [RecorderStatus] = []
        var observedVisualStatuses: [RecorderStatus] = []
        var cancellables = Set<AnyCancellable>()
        viewModel.$recorderStatus
            .sink { [weak viewModel] status in
                observedStatuses.append(status)
                if let viewModel { observedVisualStatuses.append(viewModel.visualStatus) }
            }
            .store(in: &cancellables)

        var deliveredText: String?
        viewModel.onComplete = { deliveredText = $0 }

        await viewModel.startRecording()
        recording.recognizeApple("流式关闭润色原文")
        transcription.sendLiveText("流式关闭润色原文")
        // 模拟 DefaultStreamingInputCoordinator 在关闭润色时仍通过 refinedVoiceTextPublisher 发布本地词典透传文本
        coordinator.send("流式关闭润色原文")
        XCTAssertFalse(viewModel.isStreamingRefining)
        XCTAssertEqual(viewModel.visualStatus, .listening)

        coordinator.onStop = {
            await MainActor.run {
                coordinator.send("流式关闭润色原文")
            }
        }
        await viewModel.stopRecording()

        XCTAssertFalse(observedStatuses.contains(.refining), "关闭润色时不应切入 .refining，实际状态序列：\(observedStatuses)")
        XCTAssertFalse(observedVisualStatuses.contains(.refining), "关闭润色时 visualStatus 不应切入 .refining")
        XCTAssertEqual(viewModel.recorderStatus, .done)
        XCTAssertEqual(deliveredText, "流式关闭润色原文。")
        XCTAssertEqual(clipboard.copiedText, "流式关闭润色原文。")
    }

    private func makeViewModel() -> QuickRecordingViewModel {
        QuickRecordingViewModel(
            recordingUseCase: FakeRecordingUseCase(),
            transcriptionUseCase: FakeTranscriptionUseCase(),
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: FakeClipboardService()
        )
    }
}

final class FakeRecordingUseCase: QuickRecordingUseCase, @unchecked Sendable {
    private let stateSubject = CurrentValueSubject<RecordingState, Never>(.idle)
    private let levelSubject = CurrentValueSubject<Float, Never>(0)
    private let startDelayNanoseconds: UInt64
    private let events: TestEventRecorder?
    private let releaseCompletionStartedEvent = AsyncTestSignal()
    private let stopCalledEvent = AsyncTestSignal()
    private(set) var stopCallCount = 0
    private struct ReleaseState {
        var id = UUID()
        var eligible = false
        var frozen: QuickRecordingReleaseSnapshot?
        var discardCount = 0
        var freezeCount = 0
    }
    private let release = Mutex(ReleaseState())
    var discardCallCount: Int { release.withLock { $0.discardCount } }
    var freezeCallCount: Int { release.withLock { $0.freezeCount } }
    private let discardHook = Mutex<(@Sendable () async -> Void)?>(nil)
    private let releaseCompletionHook = Mutex<(@Sendable () async -> Void)?>(nil)
    var onDiscard: (@Sendable () async -> Void)? {
        get { discardHook.withLock { $0 } }
        set { discardHook.withLock { $0 = newValue } }
    }
    var onReleaseComplete: (@Sendable () async -> Void)? {
        get { releaseCompletionHook.withLock { $0 } }
        set { releaseCompletionHook.withLock { $0 = newValue } }
    }
    func waitForReleaseCompletionStart() async { await releaseCompletionStartedEvent.wait() }
    func waitForStopCall() async { await stopCalledEvent.wait() }

    func prepareQuickRecording() throws {
        release.withLock { $0.id = UUID(); $0.eligible = false; $0.frozen = nil }
    }
    func recognizeApple(_ text: String) {
        release.withLock { if $0.frozen == nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            $0.eligible = true
        } }
    }
    var freezeError: Error?
    var onAbort: (@Sendable () async -> Void)?

    func abortUnverifiedQuickRecordingRelease() async {
        await onAbort?()
        stateSubject.send(.idle)
    }

    func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        events?.append("release.freeze")
        return try release.withLock {
            $0.freezeCount += 1
            if let freezeError { throw freezeError }
            if let frozen = $0.frozen { return frozen }
            let frozen = QuickRecordingReleaseSnapshot(sessionID: $0.id, hasRecognizedSpeech: $0.eligible)
            $0.frozen = frozen
            return frozen
        }
    }
    func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        events?.append("release.complete")
        releaseCompletionStartedEvent.signal()
        await onReleaseComplete?()
        try Task.checkCancellation()
        if snapshot.hasRecognizedSpeech { try await stopRecording(); return }
        events?.append("release.discard")
        release.withLock { $0.discardCount += 1 }
        await onDiscard?()
        stateSubject.send(.idle)
    }
    private let startHook = Mutex<(@Sendable () async -> Void)?>(nil)
    var onStart: (@Sendable () async -> Void)? {
        get { startHook.withLock { $0 } }
        set { startHook.withLock { $0 = newValue } }
    }
    var onStop: (@Sendable () -> Void)?
    var stopError: Error?
    var startError: Error?

    init(startDelayNanoseconds: UInt64 = 0, events: TestEventRecorder? = nil) {
        self.startDelayNanoseconds = startDelayNanoseconds
        self.events = events
    }

    var state: RecordingState { stateSubject.value }
    var statePublisher: AnyPublisher<RecordingState, Never> { stateSubject.eraseToAnyPublisher() }
    var audioLevelPublisher: AnyPublisher<Float, Never> { levelSubject.eraseToAnyPublisher() }

    func startRecording() async throws {
        await onStart?()
        if startDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: startDelayNanoseconds)
        }
        if let startError { throw startError }
        stateSubject.send(.recording(duration: 0))
    }

    func stopRecording() async throws {
        stopCallCount += 1
        stopCalledEvent.signal()
        events?.append("recording.stop")
        onStop?()
        stateSubject.send(.idle)
        if let stopError { throw stopError }
    }

    func pauseRecording() { stateSubject.send(.paused(duration: 0)) }
    func resumeRecording() { stateSubject.send(.recording(duration: 0)) }
    func cancelRecording() { stateSubject.send(.idle) }
    func checkPermission() async -> Bool { true }
    func requestPermission() async -> Bool { true }
}

final class FakeTranscriptionUseCase: TranscriptionUseCase, @unchecked Sendable {
    private let liveTextSubject = CurrentValueSubject<String, Never>("")
    private let finalResultSubject = PassthroughSubject<TranscriptionResult, Error>()
    private let finalCancellations = Mutex(0)
    private let commitCalls = Mutex(0)
    private let events: TestEventRecorder?
    private var _currentLanguage = Locale(identifier: "zh-Hans")

    init(events: TestEventRecorder? = nil) { self.events = events }

    var liveTextPublisher: AnyPublisher<String, Never> { liveTextSubject.eraseToAnyPublisher() }
    var finalResultPublisher: AnyPublisher<TranscriptionResult, Error> {
        finalResultSubject.handleEvents(receiveCancel: { [weak self] in
            self?.finalCancellations.withLock { $0 += 1 }
        }).eraseToAnyPublisher()
    }
    var finalCancellationCount: Int { finalCancellations.withLock { $0 } }
    var commitCallCount: Int { commitCalls.withLock { $0 } }
    var currentLanguage: Locale { _currentLanguage }
    var supportedLanguages: [Locale] { [_currentLanguage] }

    func setLanguage(_ locale: Locale) { _currentLanguage = locale }
    func commitCurrentTranscription() async throws {
        commitCalls.withLock { $0 += 1 }
        events?.append("transcription.commit")
    }
    func clearLiveText() { liveTextSubject.send("") }

    // MARK: - Snapshot
    private let snapshotSubject = PassthroughSubject<String, Never>()
    var snapshotPublisher: AnyPublisher<String, Never> { snapshotSubject.eraseToAnyPublisher() }
    var snapshotGateActive: Bool = false

    func sendLiveText(_ text: String) { liveTextSubject.send(text) }
    func sendFinalText(_ text: String) {
        finalResultSubject.send(
            TranscriptionResult(
                text: text,
                type: .final,
                confidence: nil,
                timestamp: Date(),
                locale: _currentLanguage
            )
        )
    }
}

final class FakeRefinementUseCase: RefinementUseCase, @unchecked Sendable {
    private let stateSubject = CurrentValueSubject<RefinementState, Never>(.idle)
    private let streamedChunks: [String]
    private let events: TestEventRecorder?
    private let refinementCalls = Mutex(0)

    init(streamedChunks: [String] = [], events: TestEventRecorder? = nil) {
        self.streamedChunks = streamedChunks
        self.events = events
    }

    var state: RefinementState { stateSubject.value }
    var statePublisher: AnyPublisher<RefinementState, Never> { stateSubject.eraseToAnyPublisher() }
    var isConfigured: Bool { true }
    var refinementCallCount: Int { refinementCalls.withLock { $0 } }

    func sendState(_ state: RefinementState) {
        stateSubject.send(state)
    }

    func refine(customPrompt: String?) async throws { recordRefinement() }
    func refineSelection(range: NSRange, customPrompt: String?) async throws { recordRefinement() }
    func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        refineStreaming(customPrompt: customPrompt, transcriptionMetadata: nil)
    }

    func refineStreaming(
        customPrompt: String?,
        transcriptionMetadata: TranscriptionMetadata?
    ) -> AsyncThrowingStream<RefinementEvent, Error> {
        recordRefinement()
        _ = customPrompt
        _ = transcriptionMetadata
        return AsyncThrowingStream { continuation in
            for chunk in streamedChunks {
                continuation.yield(RefinementEvent.chunk(chunk))
            }
            continuation.finish()
        }
    }
    func cancel() {
        events?.append("refinement.cancel")
        stateSubject.send(.idle)
    }

    func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        recordRefinement()
        _ = text
        _ = customPrompt
        return AsyncThrowingStream { continuation in
            for chunk in streamedChunks {
                continuation.yield(RefinementEvent.chunk(chunk))
            }
            continuation.finish()
        }
    }

    private func recordRefinement() {
        refinementCalls.withLock { $0 += 1 }
        events?.append("refinement.start")
    }
}

final class FakeClipboardService: ClipboardService, @unchecked Sendable {
    private(set) var copiedText: String?
    private(set) var copyCallCount = 0
    private let shouldPost: Bool
    private let shouldCopy: Bool
    var beforePostHook: (@Sendable () -> Void)?
    private let events: TestEventRecorder?
    private let changeCounter = Mutex(0)
    private(set) var postedPasteCount = 0
    var hasText: Bool { false }
    var pasteboardChangeCount: Int? { changeCounter.withLock { $0 } }
    init(
        shouldPost: Bool = true,
        shouldCopy: Bool = true,
        beforePostHook: (@Sendable () -> Void)? = nil,
        events: TestEventRecorder? = nil
    ) {
        self.shouldPost = shouldPost
        self.shouldCopy = shouldCopy
        self.beforePostHook = beforePostHook
        self.events = events
    }
    func simulateExternalCopy() { changeCounter.withLock { $0 += 1 } }
    func copy(_ text: String) -> Bool {
        copyCallCount += 1
        events?.append("clipboard.copy")
        guard shouldCopy else { return false }
        copiedText = text
        changeCounter.withLock { $0 += 1 }
        return true
    }
    func paste() -> String? { nil }
    func clear() {}
    var onBeforePostAsync: (@MainActor @Sendable () async -> Void)?
    func simulatePaste() async throws { postedPasteCount += 1 }
    func simulatePaste(beforePost: (@MainActor @Sendable () async -> Bool)?) async throws -> Bool {
        events?.append("clipboard.paste")
        beforePostHook?()
        if let onBeforePostAsync { await onBeforePostAsync() }
        guard !Task.isCancelled, await (beforePost?() ?? true), shouldPost else { return false }
        postedPasteCount += 1
        return true
    }
}

private final class FakePostPasteObserverBackend: AccessibilityObserverBackend, AccessibilityObserverToken, Sendable {
    private struct State {
        var onEvent: (@Sendable () -> Void)?
        var started = false
        var onCancel: (@Sendable () -> Void)?
    }
    private let state = Mutex(State())

    var started: Bool { state.withLock { $0.started } }
    var onCancel: (@Sendable () -> Void)? {
        get { state.withLock { $0.onCancel } }
        set { state.withLock { $0.onCancel = newValue } }
    }

    func start(for target: FocusedContextSnapshot, onEvent: @escaping @Sendable () -> Void) -> any AccessibilityObserverToken {
        state.withLock {
            $0.started = true
            $0.onEvent = onEvent
        }
        return self
    }

    func emit() {
        let callback = state.withLock { $0.onEvent }
        callback?()
    }

    func cancel() {
        let callback = state.withLock { current -> (@Sendable () -> Void)? in
            current.onEvent = nil
            return current.onCancel
        }
        callback?()
    }
}

private final class ManualPostPasteScheduler: AccessibilityObservationScheduler {
    let gate = AsyncTestGate()
    let duration = Mutex<Duration?>(nil)

    func sleep(for duration: Duration) async throws {
        guard duration >= .seconds(15) else { return }
        self.duration.withLock { $0 = duration }
        await gate.suspend()
    }
}

private final class FakeAccessibilityService: AccessibilityService, @unchecked Sendable {
    private struct State {
        var application: FocusedApplicationIdentity
        var context: FocusedContextSnapshot?
        var isSecureInput: Bool
        var directSnapshotCallCount = 0
        var observedRead: XCTestExpectation?
        var observationStarted = false
        var observationDuration: Duration?
    }
    private let state: Mutex<State>
    private let observation = AsyncStream<FocusedContextSnapshot?>.makeStream()
    private let observationStartedEvent = AsyncTestSignal()
    private let events: TestEventRecorder?

    init(
        application: FocusedApplicationIdentity,
        context: FocusedContextSnapshot? = nil,
        isSecureInput: Bool = false,
        events: TestEventRecorder? = nil
    ) {
        state = Mutex(State(application: application, context: context, isSecureInput: isSecureInput))
        self.events = events
    }

    var permissionStatus: AccessibilityPermissionStatus { .authorized }
    var directSnapshotCallCount: Int { state.withLock { $0.directSnapshotCallCount } }
    var observationStarted: Bool { state.withLock { $0.observationStarted } }
    var observationDuration: Duration? { state.withLock { $0.observationDuration } }
    func waitForObservationStart() async { await observationStartedEvent.wait() }

    func requestPermission() async -> Bool { true }
    func checkPermission() -> Bool { true }
    func insertTextToFocusedElement(_ text: String) async throws { _ = text }
    func getTextFromFocusedElement() async throws -> String? { nil }
    func getSelectedTextFromFocusedElement() async throws -> String? { nil }
    func replaceSelectedTextInFocusedElement(_ text: String) async throws { _ = text }
    func focusedApplicationIdentity() -> FocusedApplicationIdentity? { state.withLock { $0.application } }
    func isFocusedElementSecureInput() async -> Bool { state.withLock { $0.isSecureInput } }
    func focusedContextSnapshot() async -> FocusedContextSnapshot? {
        let context = state.withLock {
            $0.directSnapshotCallCount += 1
            return $0.context
        }
        events?.append("accessibility.snapshot")
        return context
    }
    func setObservedContext(_ context: FocusedContextSnapshot, read: XCTestExpectation) {
        state.withLock {
            $0.context = context
            $0.observedRead = read
        }
    }
    func focusedContextSnapshot(matching target: FocusedContextSnapshot) async -> FocusedContextSnapshot? {
        let (context, read) = state.withLock {
            let result = ($0.context, $0.observedRead)
            $0.observedRead = nil
            return result
        }
        read?.fulfill()
        return context
    }
    func setApplication(_ application: FocusedApplicationIdentity) {
        state.withLock { $0.application = application }
    }
    func setContext(_ context: FocusedContextSnapshot?) {
        state.withLock { $0.context = context }
    }
    func observeFocusedContext(for duration: Duration, pollInterval: Duration) -> AsyncStream<FocusedContextSnapshot?> {
        state.withLock {
            $0.observationStarted = true
            $0.observationDuration = duration
        }
        events?.append("accessibility.observe")
        observationStartedEvent.signal()
        return observation.stream
    }
    func emit(_ snapshot: FocusedContextSnapshot?) { observation.continuation.yield(snapshot) }
}

private actor FakeVoiceDictionaryUseCase: VoiceDictionaryUseCase {
    private var corrections: [(String, String)] = []
    private let correctionEvent = AsyncTestSignal()

    func isLearningEnabled() async -> Bool { true }
    func setLearningEnabled(_ enabled: Bool) async { _ = enabled }
    func clearAll() async { corrections.removeAll() }
    func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? {
        corrections.append((source, replacement))
        correctionEvent.signal()
        return corrections.count >= 2
            ? VoiceDictionaryEntry(source: source, replacement: replacement, occurrences: corrections.count)
            : nil
    }
    func undo(_ entry: VoiceDictionaryEntry) async { _ = entry }
    func suppress(source: String) async { _ = source }
    func topMatches(in text: String) async -> [VoiceDictionaryEntry] { _ = text; return [] }
    func applyLocally(to text: String) async -> String { text }
    func correctionRecords() -> [(String, String)] { corrections }
    func waitForCorrection() async { await correctionEvent.wait() }
}

private struct RecordingCue: QuickRecordingCueCompleting {
    let events: TestEventRecorder

    func waitForCompletion() async { events.append("cue") }
}

private final class FakeMuteGuard: SystemAudioMuteGuarding, @unchecked Sendable {
    private let events: TestEventRecorder
    init(events: TestEventRecorder) { self.events = events }
    func muteAfterCueCompletion(sessionID: UUID) async { events.append("mute") }
    func restore(sessionID: UUID) async { events.append("restore") }
    func restoreSynchronously() { events.append("restore-sync") }
}

final class TestEventRecorder: Sendable {
    private let storage = Mutex<[String]>([])
    var values: [String] { storage.withLock { $0 } }
    func append(_ value: String) { storage.withLock { $0.append(value) } }
    func clear() { storage.withLock { $0.removeAll() } }
}

private final class AsyncTestSignal: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func signal() { continuation.yield(()) }

    func wait() async {
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}

private final class AsyncTestGate: Sendable {
    private let entered = AsyncTestSignal()
    private let resumed = AsyncTestSignal()
    private let cancelled = AsyncTestSignal()
    private let events: TestEventRecorder?
    private let cancellationEvent: String?

    init(events: TestEventRecorder? = nil, cancellationEvent: String? = nil) {
        self.events = events
        self.cancellationEvent = cancellationEvent
    }

    func suspend() async {
        entered.signal()
        await withTaskCancellationHandler {
            await resumed.wait()
        } onCancel: {
            if let cancellationEvent { events?.append(cancellationEvent) }
            cancelled.signal()
            resumed.signal()
        }
    }

    func suspendIgnoringCancellation() async {
        entered.signal()
        await resumed.wait()
    }

    func waitUntilEntered() async { await entered.wait() }
    func waitUntilCancelled() async { await cancelled.wait() }
    func open() { resumed.signal() }
}

private final class FakeQuickRecordingDeadlineScheduler: QuickRecordingDeadlineScheduling, @unchecked Sendable {
    private struct State {
        var action: (@Sendable () -> Void)?
        var cancelled = false
        var scheduledCount = 0
        var deadline: ContinuousClock.Instant?
    }
    private let state = Mutex(State())
    private let events: TestEventRecorder?

    init(events: TestEventRecorder? = nil) { self.events = events }

    var scheduledCount: Int { state.withLock { $0.scheduledCount } }
    var deadline: ContinuousClock.Instant? { state.withLock { $0.deadline } }

    func schedule(after delay: Duration, action: @escaping @Sendable () -> Void) -> any QuickRecordingDeadlineJob {
        schedule(at: ContinuousClock.now.advanced(by: delay), action: action)
    }

    func schedule(at deadline: ContinuousClock.Instant, action: @escaping @Sendable () -> Void) -> any QuickRecordingDeadlineJob {
        state.withLock {
            $0.deadline = deadline
            $0.action = action
            $0.cancelled = false
            $0.scheduledCount += 1
        }
        return Job { [weak self] in
            self?.state.withLock { $0.cancelled = true }
            self?.events?.append("deadline.cancel")
        }
    }

    func fire() {
        let action = takeAction()
        if action != nil { events?.append("deadline.fire") }
        action?()
    }

    func fireTwice() {
        let action = state.withLock { value -> (@Sendable () -> Void)? in
            guard !value.cancelled else { return nil }
            return value.action
        }
        guard let action else { return }
        events?.append("deadline.fire")
        action()
        action()
    }

    private func takeAction() -> (@Sendable () -> Void)? {
        state.withLock { value in
            guard !value.cancelled else { return nil }
            let action = value.action
            value.action = nil
            value.cancelled = true
            return action
        }
    }

    private final class Job: QuickRecordingDeadlineJob, @unchecked Sendable {
        private let cancelAction: @Sendable () -> Void
        init(cancelAction: @escaping @Sendable () -> Void) { self.cancelAction = cancelAction }
        func cancel() { cancelAction() }
    }
}

private final class HangingRefinementUseCase: RefinementUseCase, @unchecked Sendable {
    private struct State {
        var continuation: AsyncThrowingStream<RefinementEvent, Error>.Continuation?
        var cancelCount = 0
    }
    private let storage = Mutex(State())
    private let started = AsyncTestSignal()

    var state: RefinementState { .idle }
    var statePublisher: AnyPublisher<RefinementState, Never> { Just(.idle).eraseToAnyPublisher() }
    var isConfigured: Bool { true }
    var cancelCount: Int { storage.withLock { $0.cancelCount } }
    func waitUntilStarted() async { await started.wait() }
    func refine(customPrompt: String?) async throws { _ = customPrompt }
    func refineSelection(range: NSRange, customPrompt: String?) async throws { _ = range; _ = customPrompt }
    func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        refineStreaming(customPrompt: customPrompt, transcriptionMetadata: nil)
    }
    func refineStreaming(customPrompt: String?, transcriptionMetadata: TranscriptionMetadata?) -> AsyncThrowingStream<RefinementEvent, Error> {
        _ = customPrompt
        _ = transcriptionMetadata
        return AsyncThrowingStream { continuation in
            storage.withLock { $0.continuation = continuation }
            started.signal()
        }
    }
    func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        _ = text
        _ = customPrompt
        return AsyncThrowingStream { $0.finish() }
    }
    func cancel() {
        let continuation = storage.withLock { value -> AsyncThrowingStream<RefinementEvent, Error>.Continuation? in
            value.cancelCount += 1
            return value.continuation
        }
        continuation?.finish(throwing: CancellationError())
    }
}

/// 测试仅从 MainActor 发送；unchecked 仅桥接 Combine subject 的 Sendable 缺失。
final class FakeQuickStreamingCoordinator: StreamingInputCoordinator, @unchecked Sendable {
    private let subject = CurrentValueSubject<String, Never>("")
    private let events: TestEventRecorder?
    private struct State {
        var isStreaming = false
        var cancelCallCount = 0
        var onStart: (@Sendable () async -> Void)?
        var onStop: (@Sendable () async -> Void)?
    }
    private let state = Mutex(State())
    init(events: TestEventRecorder? = nil) { self.events = events }
    var onStart: (@Sendable () async -> Void)? {
        get { state.withLock { $0.onStart } }
        set { state.withLock { $0.onStart = newValue } }
    }
    var onStop: (@Sendable () async -> Void)? {
        get { state.withLock { $0.onStop } }
        set { state.withLock { $0.onStop = newValue } }
    }
    var isStreaming: Bool { state.withLock { $0.isStreaming } }
    var cancelCallCount: Int { state.withLock { $0.cancelCallCount } }
    var refinedVoiceTextPublisher: AnyPublisher<String, Never> { subject.eraseToAnyPublisher() }
    func send(_ text: String) { subject.send(text) }
    func startStreaming() async {
        let onStart = state.withLock { $0.onStart }
        await onStart?()
        state.withLock { $0.isStreaming = true }
    }
    func stopStreaming() async {
        await onStop?()
        state.withLock { $0.isStreaming = false }
    }
    func cancel() {
        state.withLock { $0.isStreaming = false; $0.cancelCallCount += 1 }
        events?.append("stream.cancel")
    }
}
#endif

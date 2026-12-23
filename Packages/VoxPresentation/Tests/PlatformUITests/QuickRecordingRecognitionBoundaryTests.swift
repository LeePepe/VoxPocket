#if os(macOS)
import Combine
import Foundation
import UIShared
import UseCases
import XCTest
@testable import PlatformUI

@MainActor
final class QuickRecordingRecognitionBoundaryTests: XCTestCase {
    func testFinalBeforeStartupReturnsSurvivesReleaseAndHidesBeforeStreamingStop() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let streaming = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let startupEntered = expectation(description: "startup suspended after early final")
        let stopEntered = expectation(description: "downstream streaming stop")
        let startupGate = AsyncStream<Void>.makeStream()
        let stopGate = AsyncStream<Void>.makeStream()
        recording.onStart = {
            recording.recognizeApple("synthetic Apple")
            transcription.sendFinalText("early provider final")
            startupEntered.fulfill()
            for await _ in startupGate.stream { break }
        }
        streaming.onStop = { stopEntered.fulfill(); for await _ in stopGate.stream { break } }
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard,
                                           streamingCoordinator: streaming)
        var boundaries = 0
        model.onRecognitionEnded = { boundaries += 1 }
        let start = Task { await model.startRecording() }
        await fulfillment(of: [startupEntered], timeout: 1)
        XCTAssertTrue(model.prepareQuickRecordingRelease())
        await model.stopRecording()
        XCTAssertEqual(boundaries, 0)
        XCTAssertEqual(recording.freezeCallCount, 1)
        XCTAssertEqual(recording.stopCallCount, 0)
        startupGate.continuation.finish()
        await fulfillment(of: [stopEntered], timeout: 1)
        XCTAssertEqual(model.rawTranscription, "early provider final")
        XCTAssertEqual(boundaries, 1)
        XCTAssertNil(clipboard.copiedText)
        stopGate.continuation.finish()
        await start.value
        XCTAssertEqual(clipboard.copiedText, "early provider final。")
        XCTAssertEqual(recording.stopCallCount, 1)
        XCTAssertEqual(recording.freezeCallCount, 1)
        await model.stopRecording()
        XCTAssertEqual(boundaries, 1)
    }

    func testReleaseWaitsForFinalThenNotifiesBeforeDownstreamStreamingWait() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let streaming = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let stopEntered = expectation(description: "streaming stop entered")
        let stopGate = AsyncStream<Void>.makeStream()
        streaming.onStop = { stopEntered.fulfill(); for await _ in stopGate.stream { break } }
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard,
                                           streamingCoordinator: streaming)
        var boundaries = 0
        model.onRecognitionEnded = { boundaries += 1 }
        await model.startRecording()
        recording.recognizeApple("Apple qualifies only")
        XCTAssertTrue(model.prepareQuickRecordingRelease())
        let release = Task { await model.stopRecording() }
        await recording.waitForStopCall()
        XCTAssertEqual(boundaries, 0)
        XCTAssertNil(clipboard.copiedText)
        transcription.sendFinalText("selected provider final")
        await fulfillment(of: [stopEntered], timeout: 1)
        XCTAssertEqual(boundaries, 1)
        XCTAssertEqual(model.rawTranscription, "selected provider final")
        XCTAssertNil(clipboard.copiedText)
        stopGate.continuation.finish()
        await release.value
        XCTAssertEqual(clipboard.copiedText, "selected provider final。")
        XCTAssertEqual(recording.discardCallCount, 0)
    }

    func testCancellationDuringFinalWaitNotifiesAndCannotProduceOutput() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let clipboard = FakeClipboardService()
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard)
        var boundaries = 0
        model.onRecognitionEnded = { boundaries += 1 }
        await model.startRecording()
        recording.recognizeApple("synthetic Apple")
        let release = Task { await model.stopRecording() }
        await recording.waitForStopCall()
        release.cancel()
        await release.value
        XCTAssertEqual(boundaries, 1)
        XCTAssertEqual(transcription.finalCancellationCount, 1)
        transcription.sendFinalText("late final")
        XCTAssertNil(clipboard.copiedText)
        XCTAssertTrue(model.rawTranscription.isEmpty)
    }

    func testDiscardCancelsEarlyCaptureAndNextSessionUsesFreshFinal() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let clipboard = FakeClipboardService()
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard,
                                           streamingCoordinator: FakeQuickStreamingCoordinator())
        await model.startRecording()
        transcription.sendFinalText("cloud alone cannot qualify")
        XCTAssertFalse(model.prepareQuickRecordingRelease())
        recording.recognizeApple("late Apple")
        await model.stopRecording()
        XCTAssertEqual(recording.discardCallCount, 1)
        XCTAssertNil(clipboard.copiedText)
        await model.startRecording()
        recording.recognizeApple("fresh Apple")
        transcription.sendFinalText("fresh final")
        await model.stopRecording()
        XCTAssertEqual(model.rawTranscription, "fresh final")
        XCTAssertEqual(clipboard.copiedText, "fresh final。")
        XCTAssertEqual(recording.stopCallCount, 1)
        XCTAssertEqual(recording.freezeCallCount, 2)
    }

    func testStopFailureEndsRecognitionOnceAndCancelsCapture() async {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let clipboard = FakeClipboardService()
        recording.stopError = CancellationError()
        let model = QuickRecordingViewModel(recordingUseCase: recording, transcriptionUseCase: transcription,
                                           refinementUseCase: FakeRefinementUseCase(), clipboardService: clipboard)
        var boundaries = 0
        model.onRecognitionEnded = { boundaries += 1 }
        await model.startRecording()
        recording.recognizeApple("synthetic Apple")
        await model.stopRecording()
        await model.stopRecording()
        XCTAssertEqual(boundaries, 1)
        XCTAssertEqual(transcription.finalCancellationCount, 1)
        XCTAssertNil(clipboard.copiedText)
    }

    func testWatchdogHidesOnlyAndIncludesRecognitionWaitInDuration() async {
        let lifecycle = QuickRecordingReleaseLifecycle(timeout: .milliseconds(20))
        let hidden = expectation(description: "watchdog hid")
        var dismissals = 0
        var milliseconds: Double?
        lifecycle.release()
        lifecycle.armWatchdog {
            milliseconds = lifecycle.hide { dismissals += 1; return true }
            hidden.fulfill()
        }
        XCTAssertTrue(lifecycle.isReleased)
        XCTAssertEqual(dismissals, 0)
        await fulfillment(of: [hidden], timeout: 1)
        XCTAssertEqual(dismissals, 1)
        XCTAssertGreaterThanOrEqual(milliseconds ?? -1, 20)
        XCTAssertNil(lifecycle.hide { dismissals += 1; return true })
        XCTAssertEqual(dismissals, 1)
    }

    func testHideRetriesAfterDismissalFailureAndRecordsClosureOnce() {
        let lifecycle = QuickRecordingReleaseLifecycle()
        var dismissals = 0
        lifecycle.release()

        XCTAssertNil(lifecycle.hide {
            dismissals += 1
            return false
        })
        XCTAssertEqual(dismissals, 1)

        XCTAssertNotNil(lifecycle.hide {
            dismissals += 1
            return true
        })
        XCTAssertEqual(dismissals, 2)

        XCTAssertNil(lifecycle.hide {
            dismissals += 1
            return true
        })
        XCTAssertEqual(dismissals, 2)
    }

    func testAutoRefinementEnabledKeepsPanelVisibleDuringRefiningUntilPasteCompletes() async throws {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let streaming = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let stopEntered = expectation(description: "streaming stop entered")
        let stopGate = AsyncStream<Void>.makeStream()
        streaming.onStop = { stopEntered.fulfill(); for await _ in stopGate.stream { break } }
        let model = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            streamingCoordinator: streaming,
            autoRefinementGate: AutoRefinementGate(enabled: true)
        )
        var recognitionBoundaries = 0
        var dismissBoundaries = 0
        model.onRecognitionEnded = { recognitionBoundaries += 1 }
        model.onReadyToDismissPanel = { dismissBoundaries += 1 }

        await model.startRecording()
        recording.recognizeApple("Apple qualifies")
        XCTAssertTrue(model.prepareQuickRecordingRelease())
        let release = Task { await model.stopRecording() }
        await recording.waitForStopCall()
        transcription.sendFinalText("原始转写")
        await fulfillment(of: [stopEntered], timeout: 1)

        // 识别已结束并切入 .refining，但精炼尚未完成，面板不得提前隐藏。
        XCTAssertEqual(recognitionBoundaries, 1)
        XCTAssertEqual(model.recorderStatus, .refining)
        XCTAssertEqual(dismissBoundaries, 0)

        stopGate.continuation.finish()
        await release.value

        XCTAssertEqual(clipboard.copiedText, "原始转写。")
        XCTAssertEqual(dismissBoundaries, 1)
    }

    func testAutoRefinementDisabledDismissesImmediatelyAtRecognitionBoundary() async throws {
        let recording = FakeRecordingUseCase()
        let transcription = FakeTranscriptionUseCase()
        let streaming = FakeQuickStreamingCoordinator()
        let clipboard = FakeClipboardService()
        let stopEntered = expectation(description: "streaming stop entered")
        let stopGate = AsyncStream<Void>.makeStream()
        streaming.onStop = { stopEntered.fulfill(); for await _ in stopGate.stream { break } }
        let model = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: FakeRefinementUseCase(),
            clipboardService: clipboard,
            streamingCoordinator: streaming,
            autoRefinementGate: AutoRefinementGate(enabled: false)
        )
        var dismissBoundaries = 0
        model.onReadyToDismissPanel = { dismissBoundaries += 1 }

        await model.startRecording()
        recording.recognizeApple("Apple qualifies")
        XCTAssertTrue(model.prepareQuickRecordingRelease())
        let release = Task { await model.stopRecording() }
        await recording.waitForStopCall()
        transcription.sendFinalText("跳过精炼原文")
        await fulfillment(of: [stopEntered], timeout: 1)

        // 关闭自动精炼时，识别结束即立刻通知隐藏面板，不等待后续收尾。
        XCTAssertEqual(dismissBoundaries, 1)

        stopGate.continuation.finish()
        await release.value
        XCTAssertEqual(dismissBoundaries, 1)
    }

    func testNormalHideCancelsWatchdogAndDoesNotDelayForBudget() async {
        let lifecycle = QuickRecordingReleaseLifecycle(timeout: .milliseconds(10))
        let deadline = expectation(description: "cancelled watchdog")
        deadline.isInverted = true
        lifecycle.release()
        lifecycle.armWatchdog { deadline.fulfill() }
        XCTAssertNotNil(lifecycle.hide { true })
        lifecycle.release()
        lifecycle.armWatchdog { deadline.fulfill() }
        await fulfillment(of: [deadline], timeout: 0.04)
    }

}
#endif

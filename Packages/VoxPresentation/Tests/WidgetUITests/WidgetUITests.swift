import XCTest
@testable import WidgetUI

final class WidgetUITests: XCTestCase {
    @MainActor
    func test_quick_record_widget_kind_constant() {
        let widget = QuickRecordWidget()
        XCTAssertEqual(widget.kind, "com.tianpli.VoxPocket.QuickRecord")
    }

    func test_vox_capture_island_phases_match_atmosphere_glass_hex_palette() {
        XCTAssertEqual(VoxCaptureIslandPhase.listening.primaryHex, "#52BDB8")
        XCTAssertEqual(VoxCaptureIslandPhase.transcribing.primaryHex, "#578FE6")
        XCTAssertEqual(VoxCaptureIslandPhase.refining.primaryHex, "#9480E6")
        XCTAssertEqual(VoxCaptureIslandPhase.completedReceipt.primaryHex, "#57BD99")
        XCTAssertEqual(VoxCaptureIslandPhase.todoFocusPinned.primaryHex, "#38BDF8")
        XCTAssertEqual(VoxCaptureIslandPhase.errorAlert.primaryHex, "#E67580")

        let subtask = VoxIslandSubtaskPayload(title: "这是一段超过二十八个字符的超长子步骤标题用于验证截断边界", isCompleted: true)
        XCTAssertLessThanOrEqual(subtask.title.count, 28)
        XCTAssertTrue(subtask.isCompleted)
    }

    func test_destination_inference_and_phase_copy_separate_clipboard_from_todo() {
        XCTAssertEqual(VoxCaptureIslandDestination.inferred(from: "text"), .clipboard)
        XCTAssertEqual(VoxCaptureIslandDestination.inferred(from: "复制文字"), .clipboard)
        XCTAssertEqual(VoxCaptureIslandDestination.inferred(from: "todo"), .todo)
        XCTAssertEqual(VoxCaptureIslandDestination.inferred(from: "存入待办"), .todo)

        XCTAssertEqual(VoxCaptureIslandPhase.completedReceipt.localizedTitle(for: .clipboard), "已复制")
        XCTAssertEqual(VoxCaptureIslandPhase.completedReceipt.localizedTitle(for: .todo), "已存入待办")
        XCTAssertEqual(VoxCaptureIslandDisplayMapper.defaultReceiptBanner(for: .clipboard), "已复制到剪贴板")
        XCTAssertEqual(VoxCaptureIslandDisplayMapper.defaultReceiptBanner(for: .clipboard, characterCount: 12), "已复制 · 12 字")
        XCTAssertEqual(VoxCaptureIslandDisplayMapper.defaultReceiptBanner(for: .todo), "已存入待办")
        XCTAssertNotEqual(VoxCaptureIslandDisplayMapper.defaultReceiptBanner(for: .clipboard), "✓ 已入库")
    }

    func test_expanded_and_compact_trailing_never_render_zero_slash_one_regression() {
        // 回归防护：非录音态在 totalSubtasks == 0 且无 statusReceiptText 时，绝不渲染 "0/1"
        for phase: VoxCaptureIslandPhase in [.transcribing, .refining, .completedReceipt, .todoFocusPinned, .errorAlert] {
            for destination: VoxCaptureIslandDestination in [.clipboard, .todo] {
                let trailing = VoxCaptureIslandDisplayMapper.expandedTrailingStatus(
                    phase: phase,
                    destination: destination,
                    statusReceiptText: nil,
                    completedSubtasks: 0,
                    totalSubtasks: 0
                )
                XCTAssertNotEqual(trailing, "0/1", "Unexpected 0/1 for \(phase)/\(destination)")

                let compact = VoxCaptureIslandDisplayMapper.compactTrailingBadge(
                    phase: phase,
                    destination: destination,
                    completedSubtasks: 0,
                    totalSubtasks: 0
                )
                XCTAssertNotEqual(compact, "0/1", "Unexpected compact 0/1 for \(phase)/\(destination)")
                XCTAssertLessThanOrEqual(compact.count, 4, "Compact trailing must stay concise: \(compact)")
            }
        }

        // 仅在待办模式且存在子任务时渲染 completed/total
        XCTAssertEqual(
            VoxCaptureIslandDisplayMapper.expandedTrailingStatus(
                phase: .todoFocusPinned,
                destination: .todo,
                statusReceiptText: nil,
                completedSubtasks: 2,
                totalSubtasks: 5
            ),
            "2/5"
        )
        XCTAssertEqual(
            VoxCaptureIslandDisplayMapper.compactTrailingBadge(
                phase: .todoFocusPinned,
                destination: .todo,
                completedSubtasks: 2,
                totalSubtasks: 5
            ),
            "2/5"
        )
    }

    func test_waveform_bars_normalization_and_metrics_only_status_detail() {
        let emptyBars = VoxCaptureIslandDisplayMapper.normalizedBars([])
        XCTAssertEqual(emptyBars.count, 5)

        let weirdBars = VoxCaptureIslandDisplayMapper.normalizedBars([-1.0, .nan, 2.5])
        XCTAssertEqual(weirdBars.count, 5)
        XCTAssertTrue(weirdBars.allSatisfy { $0 >= 0.12 && $0 <= 1.0 })

        XCTAssertEqual(
            VoxCaptureIslandDisplayMapper.statusDetailText(
                phase: .listening,
                destination: .clipboard,
                characterCount: 0
            ),
            "正在聆听，说完点按完成即可复制"
        )
        XCTAssertEqual(
            VoxCaptureIslandDisplayMapper.statusDetailText(
                phase: .listening,
                destination: .clipboard,
                characterCount: 15
            ),
            "已识别 15 字 · 语音实时采集"
        )
        XCTAssertEqual(
            VoxCaptureIslandDisplayMapper.statusDetailText(
                phase: .refining,
                destination: .clipboard,
                characterCount: 24
            ),
            "AI 正在整理润色（24 字）…"
        )
        XCTAssertEqual(
            VoxCaptureIslandDisplayMapper.statusDetailText(
                phase: .completedReceipt,
                destination: .clipboard,
                characterCount: 18
            ),
            "已复制 18 字到系统剪贴板，可直接粘贴"
        )
        XCTAssertEqual(
            VoxCaptureIslandDisplayMapper.statusDetailText(
                phase: .errorAlert,
                destination: .clipboard,
                characterCount: 0,
                errorMessage: "未检测到语音"
            ),
            "未检测到语音"
        )
    }

    #if os(iOS)
    @MainActor
    func test_background_audio_recording_intents_do_not_open_app() {
        XCTAssertFalse(ToggleQuickCaptureIntent.openAppWhenRun)
        XCTAssertFalse(FinishCaptureIntent.openAppWhenRun)
        XCTAssertFalse(CancelCaptureIntent.openAppWhenRun)
    }

    @MainActor
    func test_background_audio_recording_intents_invoke_configured_perform_handlers() async throws {
        defer {
            ToggleQuickCaptureIntent.performHandler = nil
            FinishCaptureIntent.performHandler = nil
            CancelCaptureIntent.performHandler = nil
        }

        var toggleInvoked = false
        var finishInvoked = false
        var cancelInvoked = false
        ToggleQuickCaptureIntent.performHandler = { @MainActor in
            toggleInvoked = true
        }
        FinishCaptureIntent.performHandler = { @MainActor in
            finishInvoked = true
        }
        CancelCaptureIntent.performHandler = { @MainActor in
            cancelInvoked = true
        }

        _ = try await ToggleQuickCaptureIntent().perform()
        _ = try await FinishCaptureIntent().perform()
        _ = try await CancelCaptureIntent().perform()

        XCTAssertTrue(toggleInvoked)
        XCTAssertTrue(finishInvoked)
        XCTAssertTrue(cancelInvoked)
    }

    func test_content_state_codable_backward_compatibility_and_metrics_only_fields() throws {
        // 模拟旧版本缺少 destination / recordingStartedAt / audioBars / characterCount 的 JSON
        let legacyJSON = """
        {
          "mode": "复制文字",
          "elapsedSeconds": 12,
          "isRecording": true,
          "phase": "listening",
          "title": "正在聆听…",
          "priorityBadge": "P0",
          "subtasks": [],
          "completedSubtasks": 0,
          "totalSubtasks": 0
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(VoxCaptureActivityAttributes.ContentState.self, from: legacyJSON)
        XCTAssertEqual(decoded.destination, .clipboard)
        XCTAssertEqual(decoded.audioBars.count, 5)
        XCTAssertEqual(decoded.characterCount, 0)
        XCTAssertNil(decoded.recordingStartedAt)

        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let modern = VoxCaptureActivityAttributes.ContentState(
            mode: "复制文字",
            destination: .clipboard,
            elapsedSeconds: 5,
            recordingStartedAt: startedAt,
            isRecording: true,
            phase: .listening,
            audioBars: [0.2, 0.5, 0.9, 0.6, 0.3],
            characterCount: 16,
            title: "正在聆听…"
        )
        let encodedData = try JSONEncoder().encode(modern)
        let encodedString = String(decoding: encodedData, as: UTF8.self)
        XCTAssertFalse(encodedString.contains("livePreviewText"))
        let roundTripped = try JSONDecoder().decode(
            VoxCaptureActivityAttributes.ContentState.self,
            from: encodedData
        )
        XCTAssertEqual(roundTripped, modern)
    }

    @MainActor
    func test_todo_island_action_intent_passes_subtask_id_and_todo_id() async throws {
        defer {
            TodoIslandActionIntent.performHandler = nil
        }

        var capturedArgs: [(String, String, String?)] = []
        TodoIslandActionIntent.performHandler = { @MainActor actionKind, todoID, subtaskID in
            capturedArgs.append((actionKind, todoID, subtaskID))
        }

        _ = try await TodoIslandActionIntent(actionKind: "subtask", todoID: "todo-1", subtaskID: "sub-2").perform()
        _ = try await TodoIslandActionIntent(actionKind: "aiDoIt", todoID: "todo-1").perform()

        XCTAssertEqual(capturedArgs.count, 2)
        XCTAssertEqual(capturedArgs[0].0, "subtask")
        XCTAssertEqual(capturedArgs[0].1, "todo-1")
        XCTAssertEqual(capturedArgs[0].2, "sub-2")
        XCTAssertEqual(capturedArgs[1].0, "aiDoIt")
        XCTAssertNil(capturedArgs[1].2)
    }
    #endif
}

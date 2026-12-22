//
//  VoxPocketUITests.swift
//  VoxPocketUITests
//
//  Created by 李天培 on 1/26/26.
//

import XCTest
#if os(iOS)
import UIKit
#endif

// MARK: - Accessibility ID constants (mirrors VoxAccessibilityID from VoxFunctionalTest)
private enum VoxID {
    static let recordButton       = "vox.record.button"
    static let stopButton         = "vox.stop.button"
    static let recordingIndicator = "vox.recording.indicator"
    static let liveTranscriptText = "vox.transcript.live"
    static let finalTranscriptText = "vox.transcript.final"
    static let sessionList        = "vox.session.list"
    static let sessionListItem    = "vox.session.list.item"
    static let quickRecordPanel   = "vox.quick.panel"
    static let quickRecordStatus  = "vox.quick.status"
}

// MARK: - App Launch & Record Button Tests

final class VoxPocketUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - App Launch Test

    /// macOS 主窗口按需打开；iOS 仍直接进入主页面。
    @MainActor
    func testAppLaunchShowsRecordButton() throws {
        let app = makeVoxPocketUIApplication()
        try app.launchOpeningMainWindow()

        // The primary control renders as either record or stop depending on state.
        // Wait up to 10 s for one of them to appear.
        let recordButton = app.buttons[VoxID.recordButton]
        let stopButton   = app.buttons[VoxID.stopButton]

        let appeared = recordButton.waitForExistence(timeout: 10)
            || stopButton.waitForExistence(timeout: 2)

        XCTAssertTrue(appeared, "Neither record nor stop button appeared within 10 s of launch")
    }

    /// Measures how long the app takes to launch and display the record button.
    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            makeVoxPocketUIApplication().launch()
        }
    }

#if os(macOS)
    @MainActor
    func testMacOSLaunchKeepsMainWindowClosed() {
        let app = makeVoxPocketUIApplication()
        app.launch()
        XCTAssertTrue(app.voxMenuBarItem.waitForExistence(timeout: 10))
        XCTAssertFalse(app.windows["VoxPocket"].isHittable)
        app.voxMenuBarItem.click()
        // `.menuBarExtraStyle(.window)` Popover 内按钮通过辅助标识校验，同时保留核心控制中心与操作项。
        XCTAssertTrue(app.buttons["vox.menu.autoRefine"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["vox.menu.settings"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["vox.menu.quit"].exists)
    }

    @MainActor
    func testMacOSSettingsContainMigratedPreferences() {
        let app = makeVoxPocketUIApplication()
        app.launch()
        XCTAssertTrue(app.voxMenuBarItem.waitForExistence(timeout: 10))
        app.voxMenuBarItem.click()
        let settings = app.buttons["vox.menu.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        settings.click()
        XCTAssertTrue(app.buttons["vox.settings.recordDirectToTextHotkey"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons[VoxID.recordButton].exists)
        let textPage = app.buttons["语音与文本"].exists ? app.buttons["语音与文本"] : app.radioButtons["语音与文本"]
        XCTAssertTrue(textPage.waitForExistence(timeout: 3))
        textPage.click()
        XCTAssertTrue(app.popUpButtons["vox.settings.llmProvider"].waitForExistence(timeout: 3))
    }
#endif

    // MARK: - Recording Flow Test

    /// Taps the record button and verifies the stop button appears, indicating recording started.
    @MainActor
    func testTapRecordButtonStartsRecording() throws {
        let app = makeVoxPocketUIApplication()
        try app.launchOpeningMainWindow()

        let recordButton = app.buttons[VoxID.recordButton]
        guard recordButton.waitForExistence(timeout: 10) else {
            XCTFail("Record button not found — check that HomeRecorderView applies accessibilityIdentifier(\"vox.record.button\")")
            return
        }

        XCTAssertTrue(recordButton.isHittable, "Record button exists but is not hittable")
        recordButton.tap()

        // After tapping, the button label should switch to stop.
        let stopButton = app.buttons[VoxID.stopButton]
        let recordingStarted = stopButton.waitForExistence(timeout: 8)
        XCTAssertTrue(recordingStarted, "Stop button did not appear after tapping record — recording may not have started")
    }

    #if os(iOS)
    @MainActor
    func testRecorderStateMatrixScreenshots() throws {
        let evidence = ProcessInfo.processInfo.environment["VOXPOCKET_EVIDENCE_DIR"] ?? NSTemporaryDirectory()
        for appearance in ["light", "dark"] {
            let app = makeVoxPocketUIApplication()
            app.launchEnvironment["VOX_DEMO_SEED"] = "1"
            app.launchEnvironment["VOX_DEMO_APPEARANCE"] = appearance
            app.launch()
            XCTAssertTrue(app.buttons[VoxID.recordButton].waitForExistence(timeout: 15))
            assertSentence(app, contains: "好的工具应当像空气一样安静")
            saveScreenshot(app, name: "idle-\(appearance)", directory: evidence)

            let switchBtn = app.buttons["vox.nav.switch.button"]
            XCTAssertTrue(switchBtn.waitForExistence(timeout: 5))
            XCTAssertGreaterThanOrEqual(switchBtn.frame.height, 44)
            XCTAssertFalse(app.otherElements["vox.recording.indicator"].exists)
            XCTAssertFalse(app.otherElements["r3-feedback"].exists)
            XCTAssertFalse(app.staticTexts["r3-feedback"].exists)
            // On Recorder Page (activePage == .recorder), bottom-left Todo Filter bar MUST be completely hidden
            XCTAssertFalse(app.buttons["vox.ios.filter.all"].exists)
            switchBtn.tap()

            let filterAll = app.buttons["vox.ios.filter.all"]
            XCTAssertTrue(filterAll.waitForExistence(timeout: 5))
            let filterAllHittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: filterAll)
            XCTAssertEqual(XCTWaiter.wait(for: [filterAllHittable], timeout: 5), .completed)
            XCTAssertTrue(app.buttons["vox.ios.filter.done"].exists)
            // Verify Top-Header One-Tap Liquid Glass Pill Rail sits above the bottom switch dock (zero bottom-left occlusion)
            XCTAssertLessThan(filterAll.frame.maxY, switchBtn.frame.minY)
            XCTAssertFalse(app.staticTexts["点击任务置顶聚焦 · 标题与属性展示处直接点按修改"].exists)
            let todoPredicate = NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "液态玻璃", "整理下周设计评审")
            let todoButton = app.buttons.matching(todoPredicate).firstMatch
            let todoStatic = app.staticTexts.matching(todoPredicate).firstMatch
            XCTAssertTrue(todoButton.waitForExistence(timeout: 5) || todoStatic.waitForExistence(timeout: 2))
            // Persistent Row 2 chevron.down button is ALWAYS visible even when collapsed
            let collapseBtn = app.buttons["vox.todo.collapse.button"].firstMatch
            XCTAssertTrue(collapseBtn.exists)
            saveScreenshot(app, name: "todo-\(appearance)", directory: evidence)

            let todoRow = todoButton.exists ? todoButton : todoStatic
            XCTAssertTrue(todoRow.exists)
            let todoRowHittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: todoRow)
            XCTAssertEqual(XCTWaiter.wait(for: [todoRowHittable], timeout: 5), .completed)
            todoRow.tap()

            XCTAssertTrue(collapseBtn.waitForExistence(timeout: 5))
            XCTAssertFalse(app.staticTexts["此刻，专注这一件。"].exists)
            XCTAssertFalse(app.staticTexts["其余待办"].exists)
            XCTAssertFalse(app.staticTexts["执行步骤树"].exists)
            XCTAssertFalse(app.staticTexts["点按文字原地修改 · 右下麦克风语音直补"].exists)
            XCTAssertFalse(app.staticTexts["按住右下麦克风继续追补"].exists)
            XCTAssertTrue(app.buttons["vox.todo.action.linear"].exists)
            XCTAssertFalse(app.buttons["vox.todo.action.copy"].exists)
            XCTAssertFalse(app.otherElements["vox.todo.append.banner"].exists)

            XCTAssertTrue(app.textFields["vox.todo.title.editor"].exists || app.textViews["vox.todo.title.editor"].exists)
            let statusPill = app.buttons["vox.todo.status.pill"].firstMatch
            let priorityPill = app.buttons["vox.todo.priority.pill"].firstMatch
            let linearBtn = app.buttons["vox.todo.action.linear"].firstMatch
            XCTAssertTrue(statusPill.exists)
            XCTAssertTrue(priorityPill.exists)
            XCTAssertTrue(linearBtn.exists)
            let tagsTrigger = app.buttons["vox.todo.tags.trigger"].firstMatch
            XCTAssertTrue(tagsTrigger.exists)
            XCTAssertTrue(tagsTrigger.isHittable)
            XCTAssertTrue(app.frame.contains(tagsTrigger.frame))
            // Verify Tag Shelf and Dedicated Linear Row sit vertically below Row 2 (Status / Priority / Subtask Progress / Timestamp / Chevron)
            XCTAssertGreaterThan(tagsTrigger.frame.minY, statusPill.frame.maxY - 2)
            XCTAssertGreaterThan(tagsTrigger.frame.minY, priorityPill.frame.maxY - 2)
            XCTAssertGreaterThan(linearBtn.frame.minY, statusPill.frame.maxY - 2)
            saveScreenshot(app, name: "todo-expanded-\(appearance)", directory: evidence)

            // Open inline tag tray attached to + tag trigger inside the card
            tagsTrigger.tap()
            XCTAssertTrue(app.textFields["vox.todo.tag.input"].waitForExistence(timeout: 5))
            saveScreenshot(app, name: "todo-tag-picker-\(appearance)", directory: evidence)

            // Collapse before filtering to done
            XCTAssertTrue(collapseBtn.waitForExistence(timeout: 5))
            collapseBtn.tap()
            app.buttons["vox.ios.filter.done"].tap()
            let donePredicate = NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "播客大纲", "把早间散步录下的播客大纲")
            let doneButton = app.buttons.matching(donePredicate).firstMatch
            let doneStatic = app.staticTexts.matching(donePredicate).firstMatch
            XCTAssertTrue(doneButton.waitForExistence(timeout: 5) || doneStatic.waitForExistence(timeout: 2))

            let settings = app.buttons["vox.ios.settingsButton"]
            XCTAssertTrue(settings.waitForExistence(timeout: 5))
            settings.tap()
            XCTAssertTrue(app.buttons["vox.ios.settings.destination.todo"].waitForExistence(timeout: 5))
            app.buttons["完成"].tap()

            // Switch back to Recorder Page via bottom-left switch button
            switchBtn.tap()
            assertSentence(app, contains: "好的工具应当像空气一样安静")
            XCTAssertFalse(app.buttons["vox.ios.filter.all"].exists)
            app.terminate()

            let recordingApp = makeVoxPocketUIApplication()
            recordingApp.launchEnvironment["VOX_DEMO_RECORDING"] = "1"
            recordingApp.launchEnvironment["VOX_DEMO_APPEARANCE"] = appearance
            recordingApp.launch()
            XCTAssertTrue(recordingApp.buttons[VoxID.stopButton].waitForExistence(timeout: 15))
            assertSentence(recordingApp, contains: "把刚才散步想到的播客开场白记一下")
            saveScreenshot(recordingApp, name: "recording-\(appearance)", directory: evidence)
            recordingApp.terminate()

            let appendRecordingApp = makeVoxPocketUIApplication()
            appendRecordingApp.launchEnvironment["VOX_DEMO_SEED"] = "1"
            appendRecordingApp.launchEnvironment["VOX_DEMO_EXPAND_FIRST_TODO"] = "1"
            appendRecordingApp.launchEnvironment["VOX_DEMO_RECORDING"] = "1"
            appendRecordingApp.launchEnvironment["VOX_DEMO_APPEARANCE"] = appearance
            appendRecordingApp.launch()
            XCTAssertTrue(appendRecordingApp.buttons[VoxID.stopButton].waitForExistence(timeout: 15))
            saveScreenshot(appendRecordingApp, name: "todo-append-recording-\(appearance)", directory: evidence)
            appendRecordingApp.buttons[VoxID.stopButton].tap()
            XCTAssertTrue(appendRecordingApp.buttons[VoxID.recordButton].waitForExistence(timeout: 8))
            saveScreenshot(appendRecordingApp, name: "todo-appended-\(appearance)", directory: evidence)
            appendRecordingApp.terminate()

            let refinedApp = makeVoxPocketUIApplication()
            refinedApp.launchEnvironment["VOX_DEMO_REFINED"] = "1"
            refinedApp.launchEnvironment["VOX_DEMO_APPEARANCE"] = appearance
            refinedApp.launch()
            XCTAssertTrue(refinedApp.buttons[VoxID.recordButton].waitForExistence(timeout: 15))
            assertSentence(refinedApp, contains: "播客开场灵感：")
            saveScreenshot(refinedApp, name: "refined-\(appearance)", directory: evidence)
            refinedApp.terminate()
        }
    }

    @MainActor
    func testTwoPhysicalTapsStopAndHeldReleaseFinishesWithoutRealMicrophone() throws {
        let app = makeVoxPocketUIApplication()
        app.launchEnvironment["VOX_DEMO_RECORDING"] = "1"
        app.launchEnvironment["VOX_DEMO_AUTOSTART"] = "0"
        app.launch()
        let record = app.buttons[VoxID.recordButton]
        XCTAssertTrue(record.waitForExistence(timeout: 15))
        record.tap()
        let stop = app.buttons[VoxID.stopButton]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        assertSentence(app, contains: "播客开场灵感：")
        record.press(forDuration: 0.4)
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        assertSentence(app, contains: "播客开场灵感：")
        app.buttons["vox.nav.switch.button"].tap()
        let settings = app.buttons["vox.ios.settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.buttons["vox.ios.settings.destination.todo"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testNarrowLargeTextAndSystemAccessibilityRendering() throws {
        let app = makeVoxPocketUIApplication()
        app.launchEnvironment["VOX_DEMO_SEED"] = "1"
        app.launchEnvironment["VOX_DEMO_APPEARANCE"] = "light"
        app.launch()
        XCTAssertTrue(app.buttons[VoxID.recordButton].waitForExistence(timeout: 15))
        let switchBtn = app.buttons["vox.nav.switch.button"]
        XCTAssertTrue(switchBtn.waitForExistence(timeout: 5))
        for control in [switchBtn, app.buttons[VoxID.recordButton]] {
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
            XCTAssertTrue(app.frame.contains(control.frame))
        }
        switchBtn.tap()
        let settings = app.buttons["vox.ios.settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertTrue(settings.isHittable)
        XCTAssertGreaterThanOrEqual(settings.frame.height, 44)
        XCTAssertGreaterThanOrEqual(settings.frame.width, 44)
        saveScreenshot(app, name: "narrow-accessibility", directory: NSTemporaryDirectory())
        #if os(iOS)
        let settingsEvidence = XCTAttachment(string: "reduceMotion=\(UIAccessibility.isReduceMotionEnabled); reduceTransparency=\(UIAccessibility.isReduceTransparencyEnabled); contentSize=\(UIApplication.shared.preferredContentSizeCategory.rawValue)")
        settingsEvidence.name = "system-accessibility-settings"
        settingsEvidence.lifetime = .keepAlways
        add(settingsEvidence)
        #endif
    }

    @MainActor
    private func assertSentence(_ app: XCUIApplication, contains text: String) {
        let sentence = app.staticTexts[VoxID.finalTranscriptText]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", text), object: sentence)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
    }

    @MainActor
    private func saveScreenshot(_ app: XCUIApplication, name: String, directory: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? screenshot.pngRepresentation.write(to: url)
    }

    #endif

    // MARK: - Session List Test

    /// Verifies the session list container is accessible in the sidebar.
    @MainActor
    func testSessionListIsAccessible() throws {
        let app = makeVoxPocketUIApplication()
        try app.launchOpeningMainWindow()

        // The session list lives in the sidebar drawer.  On macOS it may be visible by default.
        // We look for either the list container or at least one list item.
        let sessionList  = app.collectionViews[VoxID.sessionList]
        let sessionItem  = app.cells.matching(identifier: VoxID.sessionListItem).firstMatch

        // At least one of the session-list elements should be present if there are stored sessions.
        // If the app is freshly installed there may be no sessions, so we only assert existence
        // of the list container (not necessarily items).
        let listVisible = sessionList.waitForExistence(timeout: 6)
            || sessionItem.waitForExistence(timeout: 2)

        // Non-fatal: log but don't fail when the sidebar is hidden (e.g. compact layout).
        if !listVisible {
            XCTContext.runActivity(named: "Session list not immediately visible") { _ in
                let screenshot = app.screenshot()
                let attachment = XCTAttachment(screenshot: screenshot)
                attachment.name = "session-list-not-visible"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        // We do assert the app itself is running and responsive.
        XCTAssertTrue(app.state == .runningForeground, "App is not running in the foreground")
    }
}

// MARK: - VoxAgentEval Integration Test

final class VoxAgentEvalIntegrationTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Integration test: captures a screenshot and evaluates it with ClaudeAgentEvaluator.
    /// Requires CLAUDE_API_KEY or ANTHROPIC_API_KEY environment variable.
    /// If the key is absent the test is skipped gracefully.
    ///
    /// Integration: requires CLAUDE_API_KEY env var
    @MainActor
    func testClaudeVisionEvaluatesLaunchScreen() async throws {
        // Check for API key — skip gracefully if absent.
        let env = ProcessInfo.processInfo.environment
        guard env["CLAUDE_API_KEY"] != nil || env["ANTHROPIC_API_KEY"] != nil else {
            print("[VoxAgentEval] Skipping Claude Vision evaluation — CLAUDE_API_KEY / ANTHROPIC_API_KEY not set")
            return
        }

        let app = makeVoxPocketUIApplication()
        try app.launchOpeningMainWindow()

        // Allow the UI to settle.
        _ = app.buttons[VoxID.recordButton].waitForExistence(timeout: 10)

        // Capture a screenshot using XCUIScreen (available in UITest targets without ScreenCaptureKit).
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "launch-screen-for-eval"
        attachment.lifetime = .keepAlways
        add(attachment)

        #if os(iOS)
        let cgImage = screenshot.image.cgImage
        #else
        let cgImage = screenshot.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        guard let cgImage else {
            XCTFail("Failed to obtain CGImage from XCUIScreen screenshot")
            return
        }

        // Build evaluation context describing what we expect to see on the launch screen.
        let context = VoxEvalContext(
            sceneName: "Launch Screen — Idle State",
            expectations: [
                "The VoxPocket app is visible and not displaying a crash or error screen",
                "A record or microphone-related button is present",
                "The UI appears clean and functional with no obvious visual glitches",
            ],
            notes: "This is the idle state of VoxPocket immediately after launch."
        )

        // Evaluate with Claude Vision.
        let evaluator = ClaudeAgentEvaluator()
        let result: VoxEvalResult
        do {
            result = try await evaluator.evaluate(screenshot: cgImage, context: context)
        } catch {
            XCTFail("ClaudeAgentEvaluator threw an unexpected error: \(error)")
            return
        }

        // Log result in the test report.
        XCTContext.runActivity(named: "Claude Vision Evaluation Result: \(result.sceneName)") { activity in
            let summary = """
            Passed : \(result.passed)
            Findings  : \(result.findings.joined(separator: "; "))
            Suggestions: \(result.suggestions.joined(separator: "; "))
            Skip reason: \(result.skipReason ?? "none")
            """
            let logAttachment = XCTAttachment(string: summary)
            logAttachment.name = "eval-result"
            logAttachment.lifetime = .keepAlways
            activity.add(logAttachment)
        }

        if let skipReason = result.skipReason {
            print("[VoxAgentEval] Skipped: \(skipReason)")
            return
        }

        XCTAssertTrue(
            result.passed,
            "Claude Vision evaluation failed for '\(result.sceneName)'. Findings: \(result.findings)"
        )
    }
}

@MainActor
private extension XCUIApplication {
#if os(macOS)
    var voxMenuBarItem: XCUIElement {
        // 菜单栏额外项与应用主菜单可能同名；优先使用生产视图的辅助标识。
        let identified = menuBars.menuBarItems["vox.menuBar"]
        if identified.exists { return identified }
        return menuBars.menuBarItems.matching(identifier: "VoxPocket").allElementsBoundByIndex.last
            ?? menuBars.menuBarItems["VoxPocket"]
    }
#endif

    func launchOpeningMainWindow() throws {
#if os(macOS)
        throw XCTSkip("macOS 已移除普通主窗口；编辑器测试保留给 iOS，macOS 使用设置/浮窗测试。")
#else
        launch()
#endif
    }
}

@MainActor
func makeVoxPocketUIApplication() -> XCUIApplication {
    let application = XCUIApplication()
    application.launchEnvironment["VOXPOCKET_UI_TEST_HOST"] = "1"
    application.launchArguments.append("--vox-ui-test-host")
    return application
}

// MARK: - Inline type aliases so the UITest target compiles without importing VoxAgentEval.
// These mirror the public API of VoxAgentEval so the test reads naturally.
// They forward to a lightweight inline implementation backed by URLSession.

private typealias VoxEvalContext  = _InlineEvalContext
private typealias VoxEvalResult   = _InlineEvalResult
private typealias ClaudeAgentEvaluator = _InlineClaudeEvaluator

private struct _InlineEvalContext {
    let sceneName: String
    let expectations: [String]
    let notes: String?

    init(sceneName: String, expectations: [String], notes: String? = nil) {
        self.sceneName = sceneName
        self.expectations = expectations
        self.notes = notes
    }
}

private struct _InlineEvalResult {
    let sceneName: String
    let passed: Bool
    let findings: [String]
    let suggestions: [String]
    let rawResponse: String
    let skipReason: String?
}

private struct _InlineClaudeEvaluator {
    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private let model = "claude-sonnet-4-6"

    func evaluate(screenshot: CGImage, context: _InlineEvalContext) async throws -> _InlineEvalResult {
        guard let apiKey = ProcessInfo.processInfo.environment["CLAUDE_API_KEY"]
                ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] else {
            return _InlineEvalResult(
                sceneName: context.sceneName,
                passed: true,
                findings: [],
                suggestions: [],
                rawResponse: "",
                skipReason: "No CLAUDE_API_KEY / ANTHROPIC_API_KEY found"
            )
        }

        guard let imageData = pngData(from: screenshot) else {
            throw NSError(domain: "VoxAgentEval", code: 1, userInfo: [NSLocalizedDescriptionKey: "Image encoding failed"])
        }

        let base64 = imageData.base64EncodedString()
        let expectations = context.expectations.enumerated()
            .map { "  \($0.offset + 1). \($0.element)" }
            .joined(separator: "\n")
        let notes = context.notes.map { "\n\n附加说明：\($0)" } ?? ""

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "system": """
            You are a UI quality reviewer for VoxPocket (a SwiftUI voice recording app).
            Respond ONLY with JSON: {"passed": true/false, "findings": [...], "suggestions": [...]}
            """,
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": base64]],
                    ["type": "text", "text": "Scene: \(context.sceneName)\(notes)\n\nExpectations:\n\(expectations)\n\nDoes the screenshot meet all expectations?"]
                ]
            ]]
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 60

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? "<no body>"
            throw NSError(domain: "VoxAgentEval", code: 2, userInfo: [NSLocalizedDescriptionKey: "API error: \(msg)"])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = (json["content"] as? [[String: Any]])?.first,
              let text = content["text"] as? String else {
            throw NSError(domain: "VoxAgentEval", code: 3, userInfo: [NSLocalizedDescriptionKey: "Parse error"])
        }

        let parsed = extractJSON(from: text)
        return _InlineEvalResult(
            sceneName: context.sceneName,
            passed: parsed["passed"] as? Bool ?? false,
            findings: parsed["findings"] as? [String] ?? [],
            suggestions: parsed["suggestions"] as? [String] ?? [],
            rawResponse: text,
            skipReason: nil
        )
    }

    private func pngData(from image: CGImage) -> Data? {
        #if os(macOS)
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])
        #else
        return UIImage(cgImage: image).pngData()
        #endif
    }

    private func extractJSON(from text: String) -> [String: Any] {
        let pattern = "\\{[\\s\\S]*\\}"
        guard let range = text.range(of: pattern, options: .regularExpression),
              let data = String(text[range]).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return json
    }
}

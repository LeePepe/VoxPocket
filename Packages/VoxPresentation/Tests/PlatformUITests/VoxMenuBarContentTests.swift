#if os(macOS)
import CoreModels
import SwiftUI
import XCTest
@testable import PlatformUI

@MainActor
final class VoxMenuBarContentTests: XCTestCase {
    func testStatusDoesNotPromiseRecordingOrRemoteServiceReadiness() {
        XCTAssertEqual(MenuBarConfigurationStatus.loading.title, "正在加载本机配置…")
        XCTAssertEqual(MenuBarConfigurationStatus.loaded.title, "配置已加载")
        XCTAssertEqual(MenuBarConfigurationStatus.failed.title, "本机配置需要检查")
    }

    func testConstructingAnyMenuStateDoesNotRunInjectedActions() {
        for status in MenuBarConfigurationStatus.allCases {
            var actions: [String] = []
            let view = VoxMenuBarContent(configurationStatus: status,
                                         onOpenMainWindow: { actions.append("main") },
                                         onOpenSettings: { actions.append("settings") },
                                         onQuit: { actions.append("quit") })
            _ = view.body
            XCTAssertTrue(actions.isEmpty)
            // 配置失败不取消恢复入口；平台生命周期动作仍完全由宿主注入。
            view.onOpenMainWindow?()
            view.onOpenSettings()
            view.onQuit()
            XCTAssertEqual(actions, ["main", "settings", "quit"])
        }
    }

    func testSettingsOnlyMenuDoesNotHaveAMainWindowAction() {
        var actions: [String] = []
        let view = VoxMenuBarContent(configurationStatus: .failed,
                                     onOpenSettings: { actions.append("settings") },
                                     onQuit: { actions.append("quit") })
        XCTAssertNil(view.onOpenMainWindow)
        XCTAssertNil(view.latestTiming)
        XCTAssertTrue(view.recentTimings.isEmpty)
        _ = view.body
        XCTAssertTrue(actions.isEmpty)
        view.onOpenSettings()
        view.onQuit()
        XCTAssertEqual(actions, ["settings", "quit"])
    }

    func testMenuBarContentWithTimingRecordsAndSkippedRefinementAndClearAction() {
        let latest = PipelineTimingRecord(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            entryPoint: .quickRecording,
            asrDurationMs: 320,
            refinementDurationMs: 540,
            asrProviderLabel: "豆包 Seed-ASR",
            llmProviderLabel: "Azure Foundry"
        )
        let skipped = PipelineTimingRecord(
            timestamp: Date(timeIntervalSince1970: 1_699_999_900),
            entryPoint: .workspace,
            asrDurationMs: 1200,
            refinementDurationMs: nil,
            asrProviderLabel: "Apple Speech",
            llmProviderLabel: nil
        )
        var cleared = false
        let view = VoxMenuBarContent(
            configurationStatus: .loaded,
            recentTimings: [latest, skipped],
            onClearTimings: { cleared = true },
            onOpenMainWindow: {},
            onOpenSettings: {},
            onQuit: {}
        )
        XCTAssertEqual(view.latestTiming, latest)
        XCTAssertEqual(view.recentTimings, [latest, skipped])
        _ = view.body
        XCTAssertFalse(cleared)
        view.onClearTimings?()
        XCTAssertTrue(cleared)
        XCTAssertEqual(skipped.refinementDetailLine, "最近精炼：跳过")
        XCTAssertEqual(latest.compactSummary, "识别 320ms · 精炼 540ms")
    }
}
#endif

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
            var toggledValues: [Bool] = []
            let view = VoxMenuBarContent(
                configurationStatus: status,
                isAutoRefinementEnabled: true,
                onToggleAutoRefinement: { toggledValues.append($0) },
                activeASRLabel: "豆包 Seed-ASR",
                activeLLMLabel: "本地网关",
                onOpenMainWindow: { actions.append("main") },
                onOpenSettings: { actions.append("settings") },
                onQuit: { actions.append("quit") }
            )
            _ = view.body
            XCTAssertTrue(actions.isEmpty)
            XCTAssertTrue(toggledValues.isEmpty)
            // 配置失败不取消恢复入口；平台生命周期动作仍完全由宿主注入。
            view.onToggleAutoRefinement?(false)
            view.onOpenMainWindow?()
            view.onOpenSettings()
            view.onQuit()
            XCTAssertEqual(toggledValues, [false])
            XCTAssertEqual(actions, ["main", "settings", "quit"])
        }
    }

    func testSettingsOnlyMenuDoesNotHaveAMainWindowAction() {
        var actions: [String] = []
        let view = VoxMenuBarContent(
            configurationStatus: .failed,
            onOpenSettings: { actions.append("settings") },
            onQuit: { actions.append("quit") }
        )
        XCTAssertNil(view.onOpenMainWindow)
        XCTAssertNil(view.latestTiming)
        XCTAssertTrue(view.recentTimings.isEmpty)
        XCTAssertTrue(view.isAutoRefinementEnabled)
        XCTAssertNil(view.onToggleAutoRefinement)
        XCTAssertNil(view.activeASRLabel)
        XCTAssertNil(view.activeLLMLabel)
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
            isAutoRefinementEnabled: false,
            activeASRLabel: "  豆包 Seed-ASR  ",
            activeLLMLabel: "   ",
            onClearTimings: { cleared = true },
            onOpenMainWindow: {},
            onOpenSettings: {},
            onQuit: {}
        )
        XCTAssertEqual(view.latestTiming, latest)
        XCTAssertEqual(view.recentTimings, [latest, skipped])
        XCTAssertEqual(view.activeASRLabel, "豆包 Seed-ASR")
        XCTAssertNil(view.activeLLMLabel)
        XCTAssertFalse(view.isAutoRefinementEnabled)
        _ = view.body
        XCTAssertFalse(cleared)
        view.onClearTimings?()
        XCTAssertTrue(cleared)
        XCTAssertEqual(skipped.refinementDetailLine, "最近精炼：跳过")
        XCTAssertEqual(latest.compactSummary, "识别 320ms · 精炼 540ms")
    }

    func testChartModelOrdersChronologicallyCapsAtTenAndBreaksLineOnSkippedRefinement() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // 构造 12 条（newest-first），验证仅保留最新 10 条并按从早到晚排列，且 nil 精炼自然断线不补 0。
        let newestFirst: [PipelineTimingRecord] = (0..<12).map { offset in
            let isSkipped = (offset == 3 || offset == 4)
            return PipelineTimingRecord(
                timestamp: base.addingTimeInterval(TimeInterval(-offset * 30)),
                entryPoint: offset.isMultiple(of: 2) ? .quickRecording : .workspace,
                asrDurationMs: 200 + offset * 40,
                refinementDurationMs: isSkipped ? nil : (400 + offset * 20),
                asrProviderLabel: "豆包 Seed-ASR",
                llmProviderLabel: isSkipped ? nil : "本地网关"
            )
        }

        let samples = MenuBarTimingChartModel.samples(latestTiming: newestFirst.first, recentTimings: newestFirst)
        XCTAssertEqual(samples.count, 10)
        XCTAssertEqual(samples.first?.index, 0)
        XCTAssertEqual(samples.last?.index, 9)
        // 最右侧为最新一次（offset == 0），最左侧为倒数第 10 次（offset == 9）。
        XCTAssertEqual(samples.last?.record.id, newestFirst[0].id)
        XCTAssertEqual(samples.first?.record.id, newestFirst[9].id)

        // ASR 全量有值 -> 单条连续段（10 点）。
        let asrSegments = MenuBarTimingChartModel.asrSegments(from: samples)
        XCTAssertEqual(asrSegments.count, 1)
        XCTAssertEqual(asrSegments.first?.points.count, 10)

        // offset 3、4 对应 chronological index 6、5 -> 精炼折线自然拆为两段（index 0..4 共 5 点，index 7..9 共 3 点）。
        let refinementSegments = MenuBarTimingChartModel.refinementSegments(from: samples)
        XCTAssertEqual(refinementSegments.count, 2)
        XCTAssertEqual(refinementSegments[0].points.map(\.index), [0, 1, 2, 3, 4])
        XCTAssertEqual(refinementSegments[1].points.map(\.index), [7, 8, 9])
        XCTAssertTrue(refinementSegments.flatMap(\.points).allSatisfy { $0.refinementMs != nil })

        // 默认选中最右侧最新样本；显式选中时返回对应样本；未知 ID 回落最新样本。
        XCTAssertEqual(MenuBarTimingChartModel.activeSample(in: samples, selectedID: nil)?.id, newestFirst[0].id)
        XCTAssertEqual(
            MenuBarTimingChartModel.activeSample(in: samples, selectedID: newestFirst[3].id)?.id,
            newestFirst[3].id
        )
        XCTAssertEqual(MenuBarTimingChartModel.activeSample(in: samples, selectedID: UUID())?.id, newestFirst[0].id)

        let upperBound = MenuBarTimingChartModel.yAxisUpperBound(from: samples)
        XCTAssertGreaterThan(upperBound, 580)
        XCTAssertEqual(MenuBarTimingChartModel.yAxisTicks(upperBound: upperBound), [0, upperBound / 2, upperBound])
    }
}
#endif

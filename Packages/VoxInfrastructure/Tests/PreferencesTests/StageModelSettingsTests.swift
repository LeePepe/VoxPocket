import XCTest
@testable import Preferences

final class StageModelSettingsTests: XCTestCase {
    func testDefaultsAndLegacyRefinementMigration() async {
        let suite = "StageModelSettingsTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsPreferencesStore(defaults: defaults)
        let initial = await StageModelSettings.load(from: store)
        XCTAssertEqual(initial.speech, .realtime)
        XCTAssertEqual(initial.localASR, .appleSpeech)
        XCTAssertEqual(initial.convergence, .cloudOnly)
        XCTAssertEqual(initial.realtimeStreamModel, .maiTranscribe2)
        XCTAssertTrue(initial.refinementEnabled)
        XCTAssertEqual(initial.intent, .appleIntelligence)
        XCTAssertEqual(initial.tone, .appleIntelligence)
        XCTAssertTrue(initial.skipAnalysis)
        await store.setValue("appleIntelligence", for: .llmProvider)
        await store.setValue(false, for: .llmSkipContentAnalysis)
        await store.setValue(false, for: .refinementEnabled)
        await store.setValue("batch", for: .speechModel)
        await store.setValue("whisperKit", for: .localASRModel)
        await store.setValue("llmMerge", for: .convergenceStrategy)
        await store.setValue("azureFoundry", for: .intentModel)
        let restored = await StageModelSettings.load(from: store)
        XCTAssertEqual(restored.refinement, .appleIntelligence)
        XCTAssertFalse(restored.refinementEnabled)
        XCTAssertTrue(restored.skipAnalysis)
        XCTAssertEqual(restored.speech, .batch)
        XCTAssertEqual(restored.localASR, .whisperKit)
        XCTAssertEqual(restored.convergence, .llmMerge)
        XCTAssertEqual(restored.intent, .azureFoundry)
        XCTAssertEqual(restored.tone, .appleIntelligence)
    }

    func testDefaultStreamModelPrefersMAIAndFallsBackToGPTWhenOnlyGPTConfigured() {
        let empty = StageModelSettings()
        XCTAssertEqual(empty.effectiveRealtimeStreamModel(gptDefault: "", maiDefault: ""), .maiTranscribe2)
        XCTAssertEqual(empty.effectiveRealtimeStreamModel(gptDefault: "fixture-gpt", maiDefault: "fixture-mai"), .maiTranscribe2)
        XCTAssertEqual(empty.effectiveRealtimeStreamModel(gptDefault: "fixture-gpt", maiDefault: ""), .gptRealtime)
        let explicitGPT = StageModelSettings(realtimeStreamModel: .gptRealtime)
        XCTAssertEqual(explicitGPT.effectiveRealtimeStreamModel(gptDefault: "fixture-gpt", maiDefault: "fixture-mai"), .gptRealtime)
    }

    func testRealtimeDeploymentResolutionFollowsSelectedModelAndLegacyFallback() {
        let gpt = StageModelSettings(realtimeDeployment: "fixture-legacy", realtimeStreamModel: .gptRealtime,
                                     gptRealtimeDeployment: "fixture-gpt")
        XCTAssertEqual(gpt.resolvedRealtimeDeployment(gptDefault: "fixture-gpt-default", maiDefault: "fixture-mai"), "fixture-gpt")
        let mai = StageModelSettings(realtimeDeployment: "fixture-legacy", realtimeStreamModel: .maiTranscribe2,
                                     maiRealtimeDeployment: "fixture-mai")
        XCTAssertEqual(mai.resolvedRealtimeDeployment(gptDefault: "fixture-gpt", maiDefault: "fixture-mai-default"), "fixture-mai")
        let fallback = StageModelSettings(realtimeDeployment: "fixture-legacy", realtimeStreamModel: .maiTranscribe2)
        XCTAssertEqual(fallback.resolvedRealtimeDeployment(gptDefault: "fixture-gpt", maiDefault: ""), "fixture-legacy")
    }

    func testMissingStreamModelSelectsMAIWhenOnlyMAIDeploymentExists() async {
        let suite = "StageModelSettingsTests.StreamModel.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsPreferencesStore(defaults: defaults)
        await store.setValue("fixture-mai", for: .maiRealtimeDeployment)
        let settings = await StageModelSettings.load(from: store)
        XCTAssertEqual(settings.realtimeStreamModel, .maiTranscribe2)
    }

    func testDeploymentOverrideRejectsUnsafeOrOversizedValues() {
        for good in ["", "fixture-live", "live.v1_2"] { XCTAssertTrue(StageModelSettings.validDeploymentOverride(good)) }
        for bad in ["../secret", "https://example.invalid", "bad\n", "bad\r", " has spaces ", String(repeating: "a", count: 129)] {
            XCTAssertFalse(StageModelSettings.validDeploymentOverride(bad))
        }
    }

    func testPreferredDisplayLabelsAndSynchronousDefaultsLoadStayNonSensitive() async {
        let suite = "StageModelSettingsTests.DisplayLabels.\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let initial = StageModelSettings.loadSynchronously(from: UserDefaults(suiteName: suite)!)
        XCTAssertTrue(initial.refinementEnabled)
        XCTAssertEqual(initial.preferredDisplayLabels.asr, "实时语音识别")
        XCTAssertEqual(initial.preferredDisplayLabels.llm, "Azure Foundry")

        let store = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suite)!)
        await store.setValue(false, for: .refinementEnabled)
        await store.setValue(RealtimeStreamModelKind.volcengineSeedASR.rawValue, for: .realtimeStreamModel)
        await store.setValue(TextModelSelection.openAICompatible.rawValue, for: .llmProvider)

        let updated = StageModelSettings.loadSynchronously(from: UserDefaults(suiteName: suite)!)
        XCTAssertFalse(updated.refinementEnabled)
        XCTAssertEqual(updated.preferredDisplayLabels.asr, "豆包 Seed-ASR")
        XCTAssertEqual(updated.preferredDisplayLabels.llm, "本地网关")

        await store.setValue(ConvergenceStrategy.localOnly.rawValue, for: .convergenceStrategy)
        await store.setValue(LocalASRSelection.whisperKit.rawValue, for: .localASRModel)
        await store.setValue(TextModelSelection.appleIntelligence.rawValue, for: .llmProvider)

        let local = StageModelSettings.loadSynchronously(from: UserDefaults(suiteName: suite)!)
        XCTAssertEqual(local.preferredDisplayLabels.asr, "WhisperKit")
        XCTAssertEqual(local.preferredDisplayLabels.llm, "Apple Intelligence")
    }
}

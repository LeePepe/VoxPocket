import XCTest
import Preferences
import VoxKitBridge
import VoxWorkflow
@testable import VoxPocket

@MainActor
final class PipelineTimingLabelResolutionTests: XCTestCase {
    func testResolvesVolcengineSeedASRAndAzureFoundryLabels() {
        let settings = StageModelSettings(
            speech: .realtime,
            localASR: .appleSpeech,
            convergence: .cloudOnly,
            refinement: .azureFoundry,
            realtimeStreamModel: .volcengineSeedASR
        )
        let availability = ModelSettingsAvailability(
            batchConfigured: false,
            textConfigured: true,
            volcengineConfigured: true
        )
        let preset = StagePresetMapping.preset(
            settings: settings,
            batchConfigured: availability.batchConfigured,
            realtimeConfigured: false,
            azureTextConfigured: availability.textConfigured,
            volcengineConfigured: availability.volcengineConfigured
        )

        let labels = ServiceContainer.resolveProviderLabels(
            settings: settings,
            preset: preset,
            availability: availability
        )
        XCTAssertEqual(labels.asr, "豆包 Seed-ASR")
        XCTAssertEqual(labels.llm, "Azure Foundry")
    }

    func testResolvesAzureRealtimeAzureBatchWhisperKitAndAppleLabels() {
        let realtimeSettings = StageModelSettings(
            speech: .realtime,
            convergence: .cloudOnly,
            refinement: .appleIntelligence,
            realtimeStreamModel: .maiTranscribe2
        )
        let realtimeAvailability = ModelSettingsAvailability(
            batchConfigured: true,
            realtimeCredentialsConfigured: true,
            textConfigured: true,
            appleIntelligenceAvailable: true
        )
        let realtimePreset = StagePresetMapping.preset(
            settings: realtimeSettings,
            batchConfigured: true,
            realtimeConfigured: true,
            azureTextConfigured: true
        )
        let realtimeLabels = ServiceContainer.resolveProviderLabels(
            settings: realtimeSettings,
            preset: realtimePreset,
            availability: realtimeAvailability
        )
        XCTAssertEqual(realtimeLabels.asr, "Azure Realtime")
        XCTAssertEqual(realtimeLabels.llm, "Apple Intelligence")

        let batchSettings = StageModelSettings(
            speech: .batch,
            convergence: .cloudOnly,
            refinement: .azureFoundry
        )
        let batchPreset = StagePresetMapping.preset(
            settings: batchSettings,
            batchConfigured: true,
            realtimeConfigured: false,
            azureTextConfigured: true
        )
        let batchLabels = ServiceContainer.resolveProviderLabels(
            settings: batchSettings,
            preset: batchPreset,
            availability: realtimeAvailability
        )
        XCTAssertEqual(batchLabels.asr, "Azure Batch")
        XCTAssertEqual(batchLabels.llm, "Azure Foundry")

        let whisperSettings = StageModelSettings(
            speech: .appleSpeech,
            localASR: .whisperKit,
            convergence: .localOnly,
            refinement: .appleIntelligence
        )
        let whisperPreset = StagePresetMapping.preset(
            settings: whisperSettings,
            batchConfigured: false,
            realtimeConfigured: false,
            azureTextConfigured: false
        )
        let whisperLabels = ServiceContainer.resolveProviderLabels(
            settings: whisperSettings,
            preset: whisperPreset,
            availability: ModelSettingsAvailability()
        )
        XCTAssertEqual(whisperLabels.asr, "WhisperKit")
        XCTAssertEqual(whisperLabels.llm, "Apple Intelligence")

        let appleSettings = StageModelSettings(
            speech: .appleSpeech,
            localASR: .appleSpeech,
            convergence: .localOnly,
            refinement: .appleIntelligence
        )
        let appleLabels = ServiceContainer.resolveProviderLabels(
            settings: appleSettings,
            preset: whisperPreset,
            availability: ModelSettingsAvailability()
        )
        XCTAssertEqual(appleLabels.asr, "Apple Speech")
        XCTAssertEqual(appleLabels.llm, "Apple Intelligence")
    }
}

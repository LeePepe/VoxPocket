import XCTest
import Synchronization
import VoxCore
import VoxSpeech
import VoxLLM
import VoxRefine
import VoxWorkflow
import Preferences
@testable import VoxKitBridge

final class WorkflowPresetMappingTests: XCTestCase {
    func testConvergenceStrategyControlsLocalOnlyAndLLMMergerInPresets() {
        let localOnly = StagePresetMapping.exportedPipeline(
            settings: .init(speech: .realtime, convergence: .localOnly),
            batchConfigured: true, realtimeConfigured: true, azureTextConfigured: true
        )
        XCTAssertEqual(localOnly.speech, ["capture.microphone", "speech.apple"])
        XCTAssertFalse(localOnly.realtime)
        XCTAssertFalse(localOnly.merger)

        let cloudOnly = StagePresetMapping.exportedPipeline(
            settings: .init(speech: .realtime, convergence: .cloudOnly),
            batchConfigured: true, realtimeConfigured: true, azureTextConfigured: true
        )
        XCTAssertTrue(cloudOnly.realtime)
        XCTAssertFalse(cloudOnly.merger)

        let merged = StagePresetMapping.exportedPipeline(
            settings: .init(speech: .realtime, convergence: .llmMerge),
            batchConfigured: true, realtimeConfigured: true, azureTextConfigured: true
        )
        XCTAssertTrue(merged.realtime)
        XCTAssertTrue(merged.merger)

        let iosLocal = IOSPresetMapping(
            batchConfigured: true, realtimeConfigured: true, azureTextConfigured: true,
            speech: .realtime, convergence: .localOnly
        ).exportedPipeline()
        XCTAssertEqual(iosLocal.speech, ["capture.microphone", "speech.apple"])
        XCTAssertFalse(iosLocal.merger)

        let iosMerged = IOSPresetMapping(
            batchConfigured: true, realtimeConfigured: true, azureTextConfigured: true,
            speech: .realtime, convergence: .llmMerge
        ).exportedPipeline()
        XCTAssertTrue(iosMerged.realtime)
        XCTAssertTrue(iosMerged.merger)
    }

    func testWorkflowCoordinatorForwardsSpeechPermissionFromSource() {
        let source = QuickReleaseProbeSource()
        let combineCoordinator: any TranscriptionCoordinator = CombineTranscriptionCoordinator.wrap(source)
        let workflowCoordinator: any TranscriptionCoordinator = WorkflowTranscriptionCoordinator(source: source, preset: .default)
        source.speechPermissionGranted.withLock { $0 = false }
        XCTAssertFalse(combineCoordinator.hasSpeechPermission)
        XCTAssertFalse(workflowCoordinator.hasSpeechPermission)
        source.speechPermissionGranted.withLock { $0 = true }
        XCTAssertTrue(combineCoordinator.hasSpeechPermission)
        XCTAssertTrue(workflowCoordinator.hasSpeechPermission)
    }

    func testWorkflowCoordinatorPreservesQuickRecordingReleaseCapability() async throws {
        let source = QuickReleaseProbeSource()
        let coordinator: any TranscriptionCoordinator = WorkflowTranscriptionCoordinator(source: source, preset: .default)
        let release = try XCTUnwrap(coordinator as? any QuickRecordingReleaseControlling)
        try release.prepareQuickRecording()
        let snapshot = try release.freezeQuickRecordingRelease()
        XCTAssertEqual(snapshot, source.snapshot)
        try await release.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(source.calls.withLock { $0 }, ["prepare", "freeze", "complete"])
        XCTAssertEqual(source.completed.withLock { $0 }, snapshot)
    }

    func testMappedHybridGraphsExecuteAppleAndCloudWithRealtimeFallback() async throws {
        for speech in [SpeechModelSelection.batch, .realtime] {
            for realtimeFails in [false, true] {
                let preset = StagePresetMapping.preset(settings: .init(speech: speech),
                    batchConfigured: true, realtimeConfigured: true, azureTextConfigured: true)
                let registry = NodeRegistry()
                let calls = MappingProbeCalls()
                for kind in [NodeKindID.captureMicrophone, .speechApple, .speechAzureRealtime, .speechAzureBatch] {
                    let signature = try XCTUnwrap(registry.signature(for: kind))
                    registry.register(signature, handler: MappingProbeHandler(calls: calls, realtimeFails: realtimeFails))
                }
                let events = try await WorkflowRuntime(registry: registry).execute(preset.speech)
                let executed = calls.values
                XCTAssertTrue(executed.contains(.captureMicrophone))
                XCTAssertTrue(executed.contains(.speechApple))
                XCTAssertEqual(executed.contains(.speechAzureRealtime), speech == .realtime)
                XCTAssertEqual(executed.filter { $0 == .speechAzureBatch }.count,
                    speech == .batch || realtimeFails ? 1 : 0)
                let expected = speech == .realtime && !realtimeFails ? "speech.azure.realtime" : "speech.azure.batch"
                XCTAssertTrue(events.contains { if case .final(let value) = $0 { value.text == expected } else { false } })
                XCTAssertFalse(preset.exportedPipeline().merger)
            }
        }
    }

    @MainActor
    func testCancelledPreferenceRefreshCannotOverwriteLatestPresetOrRunner() async {
        let store = SuspendedMappingPreferences()
        let runner = RefineWorkflowRunner()
        var updates = 0
        let binding = IOSPresetPreferenceBinding(batchConfigured: true, azureTextConfigured: true,
            preferences: store, notificationCenter: NotificationCenter(), onPresetChange: { preset in
                updates += 1
                runner.configure(preset: preset, configuration: WorkflowExecutionConfiguration(), azureTextConfigured: true)
            })
        let latestUpdate = Task { @MainActor in
            await store.waitForSuspendedRead()
            await store.setValue(LLMProviderType.azureFoundry.rawValue, for: .llmProvider)
            binding.refresh()
            await binding.waitForPendingChanges()
            XCTAssertEqual(binding.currentProvider, .azureFoundry)
            XCTAssertTrue(runner.isContentAnalysisSkipped)
            await store.releaseStaleRead()
        }
        await binding.waitForPendingChanges()
        await latestUpdate.value
        XCTAssertEqual(updates, 1)
        XCTAssertEqual(binding.currentProvider, .azureFoundry)
        XCTAssertEqual(runner.currentProviderType, .azureFoundry)
        XCTAssertTrue(runner.isContentAnalysisSkipped)
        XCTAssertEqual(binding.preset, runner.activePreset)
    }

    func testStageMappingCoversSpeechAndAnalysisCombinations() {
        let speechSelections = SpeechModelSelection.allCases
        let textSelections = TextModelSelection.allCases
        for speech in speechSelections {
            for intent in textSelections {
                for tone in textSelections {
                    for skip in [false, true] {
                        let settings = StageModelSettings(speech: speech, intent: intent, tone: tone,
                            refinement: .azureFoundry, skipAnalysis: skip)
                        for batchConfigured in [false, true] {
                            for realtimeConfigured in [false, true] {
                                let pipeline = StagePresetMapping.exportedPipeline(settings: settings,
                                    batchConfigured: batchConfigured, realtimeConfigured: realtimeConfigured,
                                    azureTextConfigured: true)
                                let expectedSpeech: [String]
                                if speech == .appleSpeech || !batchConfigured {
                                    expectedSpeech = ["capture.microphone", "speech.apple"]
                                } else if speech == .realtime && realtimeConfigured {
                                    expectedSpeech = ["capture.microphone", "speech.apple", "speech.azure.realtime", "speech.azure.batch"]
                                } else {
                                    expectedSpeech = ["capture.microphone", "speech.apple", "speech.azure.batch"]
                                }
                                XCTAssertEqual(pipeline.speech, expectedSpeech)
                                XCTAssertEqual(pipeline.analysis["intent"], "skipped")
                                XCTAssertEqual(pipeline.analysis["entities"], "skipped")
                                XCTAssertEqual(pipeline.analysis["tags"], "skipped")
                                XCTAssertEqual(pipeline.analysis["params"], "skipped")
                                XCTAssertEqual(pipeline.analysis["tone"], "skipped")
                                XCTAssertEqual(pipeline.analysis["skip"], nil)
                                XCTAssertEqual(pipeline.refine, "azureFoundry")
                            }
                        }
                    }
                }
            }
        }
    }

    func testIOSMappingKeepsAzureProviderWhenTextConfigurationIsMissing() {
        let pipeline = IOSPresetMapping(batchConfigured: true, azureTextConfigured: false).exportedPipeline()
        XCTAssertEqual(pipeline.speech, ["capture.microphone", "speech.apple", "speech.azure.batch"])
        XCTAssertEqual(pipeline.refine, LLMProviderType.azureFoundry.rawValue)
        XCTAssertEqual(pipeline.configFailure, "textModelUnavailable")
        XCTAssertEqual(pipeline.analysis["intent"], "skipped")
        XCTAssertEqual(pipeline.analysis["tone"], "skipped")
        XCTAssertEqual(pipeline.analysis["entities"], "skipped")
        let realtimePipeline = IOSPresetMapping(
            batchConfigured: true,
            realtimeConfigured: true,
            azureTextConfigured: true,
            speech: .realtime
        ).exportedPipeline()
        XCTAssertEqual(realtimePipeline.speech, ["capture.microphone", "speech.apple", "speech.azure.realtime", "speech.azure.batch"])
        XCTAssertTrue(realtimePipeline.realtime)
        let localPipeline = IOSPresetMapping(
            batchConfigured: true,
            realtimeConfigured: true,
            azureTextConfigured: true,
            speech: .appleSpeech
        ).exportedPipeline()
        XCTAssertEqual(localPipeline.speech, ["capture.microphone", "speech.apple"])
    }

    @MainActor
    func testIOSPreferenceBindingRetainsProviderForInvalidValuesAndReappliesAnalysis() async {
        let suite = "WorkflowPresetMappingTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsPreferencesStore(defaults: defaults)
        let center = NotificationCenter()
        let runner = RefineWorkflowRunner(preset: .hybridAzure,
            configuration: WorkflowExecutionConfiguration(), azureTextConfigured: true)
        let binding = IOSPresetPreferenceBinding(batchConfigured: true, realtimeConfigured: true, azureTextConfigured: true,
            preferences: store, notificationCenter: center,
            onPresetChange: { preset in
                runner.configure(preset: preset, configuration: WorkflowExecutionConfiguration(), azureTextConfigured: true)
            })

        await binding.waitForPendingChanges()
        XCTAssertEqual(binding.currentProvider, .azureFoundry)
        XCTAssertTrue(runner.isContentAnalysisSkipped)
        await store.setValue(LLMProviderType.appleIntelligence.rawValue, for: .llmProvider)
        await store.setValue(SpeechModelSelection.realtime.rawValue, for: .speechModel)
        await store.setValue(true, for: .llmSkipContentAnalysis)
        center.post(name: PreferencesNotification.llmAnalysisSettingsDidChange, object: nil)
        await binding.waitForPendingChanges()
        XCTAssertEqual(binding.currentProvider, .appleIntelligence)
        XCTAssertEqual(binding.currentSpeech, .realtime)
        XCTAssertEqual(runner.currentProviderType, .appleIntelligence)
        XCTAssertTrue(runner.isContentAnalysisSkipped)
        let pipeline = binding.preset.exportedPipeline(batchConfigured: true, realtimeConfigured: true,
            azureTextConfigured: true)
        XCTAssertEqual(pipeline.speech, ["capture.microphone", "speech.apple", "speech.azure.realtime", "speech.azure.batch"])
        XCTAssertEqual(pipeline.analysis["entities"], "skipped")
        XCTAssertEqual(pipeline.analysis["intent"], "skipped")
        XCTAssertEqual(pipeline.analysis["tone"], "skipped")
        let entityNode = try! XCTUnwrap(binding.preset.refine.nodes.first { $0.id == "entities" })
        XCTAssertEqual(entityNode.params["analysis.entities.provider"], .string("appleIntelligence"))

        await store.setValue("invalid-provider", for: .llmProvider)
        center.post(name: PreferencesNotification.llmProviderDidChange, object: nil)
        await binding.waitForPendingChanges()
        XCTAssertEqual(binding.currentProvider, .appleIntelligence)

        let dynamicRunner = RefineWorkflowRunner(
            preset: .hybridAzure,
            configuration: WorkflowExecutionConfiguration(),
            azureTextConfigured: true
        )
        let dynamicBinding = IOSPresetPreferenceBinding(
            batchConfigured: true,
            realtimeCredentialsConfigured: true,
            azureTextConfigured: true,
            preferences: store,
            notificationCenter: center,
            onPresetChange: { preset in
                dynamicRunner.configure(preset: preset, configuration: WorkflowExecutionConfiguration(), azureTextConfigured: true)
            }
        )
        await dynamicBinding.waitForPendingChanges()
        await store.setValue("realtime", for: .speechModel)
        await store.setValue("custom-live", for: .realtimeDeployment)
        center.post(name: PreferencesNotification.stageModelsDidChange, object: nil)
        await dynamicBinding.waitForPendingChanges()
        XCTAssertEqual(dynamicBinding.currentRealtimeDeployment, "custom-live")
        XCTAssertEqual(
            dynamicBinding.preset.exportedPipeline(
                batchConfigured: true,
                realtimeConfigured: true,
                azureTextConfigured: true
            ).speech,
            ["capture.microphone", "speech.apple", "speech.azure.realtime", "speech.azure.batch"]
        )
        XCTAssertTrue(dynamicRunner.isContentAnalysisSkipped)
    }

    func testRunnerReportsUnavailableAzureConfigurationAndOwnsRuntimeState() async throws {
        let configuration = WorkflowExecutionConfiguration()
        let main = RefineWorkflowRunner(preset: .hybridAzure, configuration: configuration, azureTextConfigured: false)
        let quick = RefineWorkflowRunner(preset: .hybridAzure, configuration: configuration, azureTextConfigured: false)
        XCTAssertFalse(main.isConfigured)
        XCTAssertFalse(quick.isConfigured)
        XCTAssertNotIdentical(main, quick)
        do {
            _ = try await main.refine(RefinementRequest(text: "fixture"))
            XCTFail("Expected unavailable configuration")
        } catch let error as RefineWorkflowConfigurationError {
            XCTAssertEqual(error, .unavailable)
        }
    }

    func testVolcengineSeedASRPresetMappingWorksWithoutAzureBatchCredentials() {
        let settings = StageModelSettings(
            speech: .realtime,
            convergence: .cloudOnly,
            refinement: .appleIntelligence,
            realtimeStreamModel: .volcengineSeedASR
        )
        let stagePreset = StagePresetMapping.preset(
            settings: settings,
            batchConfigured: false,
            realtimeConfigured: false,
            azureTextConfigured: false,
            volcengineConfigured: true
        )
        XCTAssertEqual(stagePreset.id, Preset.hybridVolcengine.id)
        XCTAssertTrue(stagePreset.speech.nodes.contains { $0.kind == .speechVolcengineRealtime })
        XCTAssertFalse(stagePreset.speech.nodes.contains { $0.kind == .speechAzureBatch })

        let iosPreset = IOSPresetMapping.preset(
            batchConfigured: false,
            realtimeConfigured: false,
            volcengineConfigured: true,
            azureTextConfigured: false,
            speech: .realtime,
            streamModel: .volcengineSeedASR,
            convergence: .cloudOnly,
            provider: .appleIntelligence
        )
        XCTAssertEqual(iosPreset.id, Preset.hybridVolcengine.id)
        XCTAssertTrue(iosPreset.speech.nodes.contains { $0.kind == .speechVolcengineRealtime })

        // 当用户切回 localOnly 时不得走豆包云端节点。
        let localSettings = StageModelSettings(
            speech: .realtime,
            convergence: .localOnly,
            realtimeStreamModel: .volcengineSeedASR
        )
        let localPreset = StagePresetMapping.preset(
            settings: localSettings,
            batchConfigured: false,
            realtimeConfigured: false,
            azureTextConfigured: false,
            volcengineConfigured: true
        )
        XCTAssertFalse(localPreset.speech.nodes.contains { $0.kind == .speechVolcengineRealtime })
        XCTAssertEqual(localPreset.exportedPipeline(batchConfigured: false, realtimeConfigured: false, azureTextConfigured: false).speech,
                       ["capture.microphone", "speech.apple"])
    }

    @MainActor
    func testIOSPreferenceBindingRespondsToVolcengineCredentialNotifications() async {
        let suite = "WorkflowPresetMappingTests.Volcengine.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsPreferencesStore(defaults: defaults)
        await store.setValue(SpeechModelSelection.realtime.rawValue, for: .speechModel)
        await store.setValue(RealtimeStreamModelKind.volcengineSeedASR.rawValue, for: .realtimeStreamModel)
        let center = NotificationCenter()
        let volcengineReady = Mutex(false)
        let binding = IOSPresetPreferenceBinding(
            batchConfigured: false,
            realtimeConfigured: false,
            volcengineConfiguredProvider: { volcengineReady.withLock { $0 } },
            azureTextConfigured: false,
            preferences: store,
            notificationCenter: center
        )
        await binding.waitForPendingChanges()
        XCTAssertFalse(binding.preset.speech.nodes.contains { $0.kind == .speechVolcengineRealtime })

        volcengineReady.withLock { $0 = true }
        center.post(name: PreferencesNotification.volcengineCredentialsDidChange, object: nil)
        await binding.waitForPendingChanges()
        XCTAssertEqual(binding.currentStreamModel, .volcengineSeedASR)
        XCTAssertTrue(binding.preset.speech.nodes.contains { $0.kind == .speechVolcengineRealtime })
    }

    func testOpenAICompatiblePresetMappingAndRunnerConfigurationReadiness() async throws {
        let settings = StageModelSettings(
            speech: .realtime,
            convergence: .cloudOnly,
            refinement: .openAICompatible
        )
        let preset = StagePresetMapping.preset(
            settings: settings,
            batchConfigured: true,
            realtimeConfigured: true,
            azureTextConfigured: false,
            volcengineConfigured: false
        )
        XCTAssertTrue(preset.refine.nodes.contains { $0.kind == .llmOpenAICompatible })
        XCTAssertEqual(
            preset.exportedPipeline(batchConfigured: true, realtimeConfigured: true, azureTextConfigured: false).refine,
            LLMProviderType.openAICompatible.rawValue
        )

        // 未配置 OpenAI-compatible 网关时 runner 必须标记不可用并拒绝静默回退
        let unconfiguredRunner = RefineWorkflowRunner(
            preset: preset,
            configuration: WorkflowExecutionConfiguration(),
            azureTextConfigured: false
        )
        XCTAssertEqual(unconfiguredRunner.currentProviderType, .openAICompatible)
        XCTAssertFalse(unconfiguredRunner.isConfigured)
        do {
            _ = try await unconfiguredRunner.refine(RefinementRequest(text: "synthetic input"))
            XCTFail("Unconfigured openAICompatible must throw unavailable")
        } catch let error as RefineWorkflowConfigurationError {
            XCTAssertEqual(error, .unavailable)
        }

        // 注入有效 loopback OpenAI-compatible 配置（无 API Key）后立即就绪
        let compatConfig = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b",
            apiKey: nil
        )
        let configuredRunner = RefineWorkflowRunner(
            preset: preset,
            configuration: WorkflowExecutionConfiguration(openAICompatibleLLMConfig: compatConfig),
            azureTextConfigured: false
        )
        XCTAssertEqual(configuredRunner.currentProviderType, .openAICompatible)
        XCTAssertTrue(configuredRunner.isConfigured)

        // iOS preset mapping 同样将 refine 节点路由至 llmOpenAICompatible
        let iosPreset = IOSPresetMapping.preset(
            batchConfigured: false,
            realtimeConfigured: false,
            volcengineConfigured: true,
            azureTextConfigured: false,
            speech: .realtime,
            streamModel: .volcengineSeedASR,
            convergence: .cloudOnly,
            provider: .openAICompatible
        )
        XCTAssertTrue(iosPreset.refine.nodes.contains { $0.kind == .llmOpenAICompatible })
    }

    @MainActor
    func testIOSPreferenceBindingRespondsToOpenAICompatibleSelectionAndCredentialNotifications() async {
        let suite = "WorkflowPresetMappingTests.OpenAICompatible.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsPreferencesStore(defaults: defaults)
        await store.setValue(LLMProviderType.openAICompatible.rawValue, for: .llmProvider)
        let center = NotificationCenter()
        let openAIReady = Mutex(false)
        let runner = RefineWorkflowRunner(preset: .hybridAzure, configuration: WorkflowExecutionConfiguration(), azureTextConfigured: false)
        let binding = IOSPresetPreferenceBinding(
            batchConfigured: false,
            realtimeConfigured: false,
            azureTextConfigured: false,
            openAICompatibleConfiguredProvider: { openAIReady.withLock { $0 } },
            preferences: store,
            notificationCenter: center,
            onPresetChange: { preset in
                let isReady = openAIReady.withLock { $0 }
                let config = isReady
                    ? WorkflowExecutionConfiguration(openAICompatibleLLMConfig: OpenAICompatibleLLMConfig(
                        baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
                        model: "qwen3:4b"
                    ))
                    : WorkflowExecutionConfiguration()
                runner.configure(preset: preset, configuration: config, azureTextConfigured: false, openAICompatibleConfigured: isReady)
            }
        )
        await binding.waitForPendingChanges()
        XCTAssertEqual(binding.currentProvider, .openAICompatible)
        XCTAssertEqual(binding.currentSettings.refinement, .openAICompatible)
        XCTAssertEqual(runner.currentProviderType, .openAICompatible)
        XCTAssertFalse(runner.isConfigured)

        openAIReady.withLock { $0 = true }
        center.post(name: PreferencesNotification.openAICompatibleCredentialsDidChange, object: nil)
        await binding.waitForPendingChanges()
        XCTAssertEqual(runner.currentProviderType, .openAICompatible)
        XCTAssertTrue(runner.isConfigured)
    }
}

private struct MappingProbeHandler: WorkflowNodeHandler {
    let calls: MappingProbeCalls
    let realtimeFails: Bool

    func execute(context: WorkflowNodeContext) async throws -> WorkflowNodeValue {
        calls.append(context.node.kind)
        if context.node.kind == .speechAzureRealtime, realtimeFails { throw WorkflowRuntimeError.nodeFailed }
        if context.node.kind == .captureMicrophone { return .speechSession(MappingProbeSession()) }
        return .transcription(TranscriptionResult(text: context.node.kind.rawValue, type: .final))
    }
}

private final class MappingProbeCalls: Sendable {
    private let storage = Mutex<[NodeKindID]>([])
    func append(_ kind: NodeKindID) { storage.withLock { $0.append(kind) } }
    var values: [NodeKindID] { storage.withLock { $0 } }
}

private struct MappingProbeSession: SpeechSession {
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { AsyncThrowingStream { $0.finish() } }
    func pause() async {}
    func resume() async {}
    func stop() async {}
    func cancel() async {}
}

private final class QuickReleaseProbeSource: SpeechSessionSource, QuickRecordingReleaseControlling {
    let snapshot = QuickRecordingReleaseSnapshot(sessionID: UUID(), hasRecognizedSpeech: true)
    let calls = Mutex<[String]>([])
    let completed = Mutex<QuickRecordingReleaseSnapshot?>(nil)
    let speechPermissionGranted = Mutex<Bool>(true)
    var supportedLanguages: [Locale] { [] }
    var providerKind: ASRProviderType { .custom }
    var isActive: Bool { false }
    var hasMicrophonePermission: Bool { true }
    var hasSpeechPermission: Bool { speechPermissionGranted.withLock { $0 } }
    func requestMicrophonePermission() async -> Bool { true }
    func requestSpeechPermission() async -> Bool { true }
    func captureStates() -> AsyncStream<AudioCaptureState> { AsyncStream { $0.finish() } }
    func audioLevels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
    func startSession(language: Locale) async throws -> any SpeechSession { MappingProbeSession() }
    func prepareQuickRecording() throws { calls.withLock { $0.append("prepare") } }
    func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        calls.withLock { $0.append("freeze") }
        return snapshot
    }
    func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        calls.withLock { $0.append("complete") }
        completed.withLock { $0 = snapshot }
    }
}

private actor SuspendedMappingPreferences: PreferencesStore {
    private var provider = LLMProviderType.appleIntelligence.rawValue
    private var suspendNextSkip = true
    private var suspendedRead: CheckedContinuation<Bool, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func getValue<Value: Codable & Sendable>(for key: PreferencesKey) async -> Value? {
        key == .llmProvider ? provider as? Value : nil
    }

    func getValue<Value: Codable & Sendable>(for key: PreferencesKey, default defaultValue: Value) async -> Value {
        guard key == .llmSkipContentAnalysis else { return defaultValue }
        if suspendNextSkip {
            suspendNextSkip = false
            let skip = await withCheckedContinuation { continuation in
                suspendedRead = continuation
                observer?.resume()
                observer = nil
            }
            return (skip as? Value) ?? defaultValue
        }
        return (false as? Value) ?? defaultValue
    }

    func setValue<Value: Codable & Sendable>(_ value: Value, for key: PreferencesKey) async {
        if key == .llmProvider, let value = value as? String { provider = value }
    }

    func removeValue(for key: PreferencesKey) async {}

    func waitForSuspendedRead() async {
        if suspendedRead != nil { return }
        await withCheckedContinuation { observer = $0 }
    }

    func releaseStaleRead() {
        suspendedRead?.resume(returning: true)
        suspendedRead = nil
    }
}

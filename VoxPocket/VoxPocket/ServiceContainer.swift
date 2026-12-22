import VoxSpeechWhisperKit
//
//  ServiceContainer.swift
//  VoxPocket
//
//  依赖注入容器，管理所有共享服务和用例实例
//

import Foundation
import struct os.OSAllocatedUnfairLock
import SwiftUI
import SwiftData
import Combine
import VoxSpeech
import VoxKitBridge
import VoxCore
import VoxLLM
import VoxRefine
import VoxWorkflow
import VoxWorkflowWhisperKit
import UseCases
import CoreModels
import VoxNotificationKit
#if os(iOS)
import VoxPocketKit
#endif
import Persistence
import PlatformAdapters
import Preferences
import KeyboardIPC
import UIShared
import LokiKit
#if os(macOS)
import PlatformUI
#elseif os(iOS)
import UIKit
import WidgetUI
#if canImport(ActivityKit)
import ActivityKit
#endif
#endif

/// 服务容器
///
/// 集中管理所有服务和用例实例，避免重复创建。
/// 提供工厂方法创建 ViewModel。
@MainActor
public final class ServiceContainer: ObservableObject {
    internal let preferencesStore: any PreferencesStore
    private let logger: Logger
    private let sdk: SDKHostConfiguration
    private let isTestEnvironment: Bool
    private let persistenceStartup = AppPersistenceStartup()
    private var iosPresetPreferenceBinding: IOSPresetPreferenceBinding?
#if os(iOS)
    private var watchCaptureAssembly: WatchCaptureAppAssembly?
    #if canImport(ActivityKit)
    private var iosLiveActivityCoordinatorStorage: AnyObject?
    @available(iOS 16.2, *)
    private var iosLiveActivityCoordinator: IOSCaptureLiveActivityCoordinator {
        if let existing = iosLiveActivityCoordinatorStorage as? IOSCaptureLiveActivityCoordinator {
            return existing
        }
        let logger = self.logger
        let created = IOSCaptureLiveActivityCoordinator(onRequestError: { destinationRaw in
            logger.log(.warning, "Failed to request capture live activity", context: [
                "destination": destinationRaw
            ])
        })
        iosLiveActivityCoordinatorStorage = created
        return created
    }
    #endif
#endif

    // MARK: - 单例

    public static let shared = ServiceContainer()

    // MARK: - 基础服务

    /// 主转录器：Apple 实时预览，配置齐全时使用 Azure 文件转写终稿。
    public let transcriber: any TranscriptionCoordinator
    public let localModelLoadingObservable: (any ModelLoadingObservable)?
    public let refinementRunner: RefineWorkflowRunner
    public let autoRefinementGate: AutoRefinementGate
    /// 纯内存语音识别/精炼耗时环形缓冲（macOS 与 MenuBarExtra 共享，遵循宪法 IV 零文本红线）。
    public let pipelineTimingStore: PipelineTimingStore
    private var stageSettingsObserver: NSObjectProtocol?
#if os(macOS)
    private var llmProviderSettingsObserver: NSObjectProtocol?
    private var openAICompatibleSettingsObserver: NSObjectProtocol?
#endif
    private let primaryProviderLabelsBox: ProviderLabelBox
#if os(macOS)
    private let quickProviderLabelsBox: ProviderLabelBox
#endif

    // MARK: - Use Cases

    public let editingUseCase: DefaultEditingUseCase
    public let recordingUseCase: DefaultRecordingUseCase
    public let transcriptionUseCase: DefaultTranscriptionUseCase
    public let historyUseCase: DefaultHistoryUseCase
    public let refinementUseCase: DefaultRefinementUseCase
    public let streamingInputCoordinator: DefaultStreamingInputCoordinator

    /// 会话用例代理（启动时用内存实现，后台初始化后切换到 SwiftData）
    public let sessionUseCase: ProxySessionUseCase

    /// Clean-Slate 语音速记与 AI Todo 用例
    public let voiceCaptureRepository: DefaultVoiceCaptureRepository
    public let voiceTodoRepository: DefaultVoiceTodoRepository
    public let aiRunnerService: DefaultAIRunnerExecutionService
    public let timeAnchorLearner: AdaptiveTimeAnchorLearner
    public let notificationScheduler: VoxNotificationScheduler
    public let voiceCaptureAndTodoUseCase: DefaultVoiceCaptureAndTodoUseCase
    public private(set) lazy var workspaceViewModel: VoxWorkspaceViewModel = makeWorkspaceViewModel()
    public private(set) lazy var keyboardBridgeHostCoordinator: KeyboardBridgeHostCoordinator = makeKeyboardBridgeHostCoordinator()

    /// Deep Link 路由
    public let deepLinkRouter: DefaultDeepLinkRouter

    // MARK: - 共享自定义词表（macOS & iOS 双端装配 + CloudKit Private DB 同步）

    public let voiceDictionaryMatchingPolicy: DefaultVoiceDictionaryMatchingPolicy
    public let voiceDictionaryStore: VoiceDictionaryStore
    public let voiceDictionarySyncService: CloudKitVoiceDictionarySyncService
    public let voiceDictionaryHintsProvider: VoiceDictionaryHintsProvider
    public let voiceDictionaryUseCase: DefaultVoiceDictionaryUseCase

#if os(macOS)
    public let clipboardService: MacOSClipboardService
    public let accessibilityService: MacOSAccessibilityService
    public let hotkeyService: MacOSGlobalHotkeyService
    public let claudeInboxService: MacOSClaudeInboxService

    // MARK: - Quick Recording 独立服务栈

    /// 快速录音专用转录器（空闲时轻量，同一时刻只有一个可以录音）
    public let quickTranscriber: any TranscriptionCoordinator
    public let quickEditingUseCase: DefaultEditingUseCase
    public let quickRecordingUseCase: DefaultRecordingUseCase
    public let quickTranscriptionUseCase: DefaultTranscriptionUseCase
    public let quickRefinementUseCase: DefaultRefinementUseCase
    public let quickStreamingInputCoordinator: DefaultStreamingInputCoordinator
    public let quickRefinementRunner: RefineWorkflowRunner
    public let postPasteObservationUseCase: DefaultPostPasteEditObservationUseCase
    public let systemAudioMuteGuard: SystemAudioMuteGuard
#endif

    // MARK: - 遥测

    public let telemetryService: any TelemetryService
    private let telemetryCoordinator: TelemetryLifecycleCoordinator
    private let productTelemetryPreferences: ProductTelemetryPreferences
    private var productTelemetryInstrumentation: ProductTelemetryInstrumentation!
    private var pendingProductTelemetryRecordingCompletion: Task<Void, Never>?

    // MARK: - 状态跟踪

    /// 当前是否有录音正在进行
    @Published public var isRecordingActive: Bool = false

    /// 活动的录音源标识
    @Published public var activeRecordingSource: RecordingSource? = nil

    // MARK: - 初始化

    init(
        productTelemetryPreferences: ProductTelemetryPreferences = ProductTelemetryPreferences(),
        processEnvironment: [String: String]? = nil, processArguments: [String] = ProcessInfo.processInfo.arguments,
        preferencesStore: any PreferencesStore = UserDefaultsPreferencesStore.shared,
        llmNotificationCenter: NotificationCenter = .default,
        productTelemetryConfiguration: @escaping ProductTelemetryConfigurationProvider = { BlobTelemetryConfiguration() },
        productTelemetryBootstrapFactory: ProductTelemetryBootstrapFactory? = nil, productTelemetryNotificationCenter: NotificationCenter = .default,
        productTelemetryHostOverride: BlobTelemetryHostKind? = nil
    ) {
        self.preferencesStore = preferencesStore
        let environment = processEnvironment ?? LLMAppConfig.runtimeEnvironment
        VoxPocketLogging.start(); logger = PrintLogger(subsystem: "ServiceContainer")
        let telemetryCoordinator = Self.makeTelemetryService()
        self.telemetryCoordinator = telemetryCoordinator; telemetryService = telemetryCoordinator
        let sdk = SDKHostConfiguration(storageLocations: SDKHostConfiguration.storageLocations(),
            logger: LokiVoxLogger(logger: logger), telemetry: LokiVoxTelemetry(service: telemetryCoordinator),
            credentials: SDKHostConfiguration.credentials(environment: environment))
        self.sdk = sdk
        let productTelemetry = ProductTelemetryAssembly.make(
            preferences: productTelemetryPreferences, environment: processEnvironment ?? ProcessInfo.processInfo.environment, arguments: processArguments,
            configuration: productTelemetryConfiguration, bootstrapFactory: productTelemetryBootstrapFactory,
            notificationCenter: productTelemetryNotificationCenter, hostOverride: productTelemetryHostOverride, coordinator: telemetryCoordinator
        )
        self.productTelemetryPreferences = productTelemetry.preferences; productTelemetryInstrumentation = productTelemetry.instrumentation
        let isUITestHost = environment[Self.uiTestHostEnvironmentKey] == "1"
            || processArguments.contains("--vox-ui-test-host")
            || environment["VOX_DEMO_SEED"] == "1"
        let hostKind = Self.classifyBlobTelemetryHost(
            environment: processEnvironment ?? ProcessInfo.processInfo.environment,
            arguments: processArguments
        )
        let isTestEnv = isUITestHost || hostKind == .test
        self.isTestEnvironment = isTestEnv

        let dictionaryMatchingPolicy = VoiceDictionaryStore.defaultMatchingPolicy
        let dictionaryStore = isTestEnv ? VoiceDictionaryStore(fileURL: nil, matchingPolicy: dictionaryMatchingPolicy) : VoiceDictionaryStore.shared
        let dictionarySyncService: CloudKitVoiceDictionarySyncService = isTestEnv
            ? CloudKitVoiceDictionarySyncService(store: dictionaryStore, transport: NoopVoiceDictionaryCloudSyncTransport())
            : CloudKitVoiceDictionarySyncService.makeDefault(store: dictionaryStore)
        let dictionaryHintsProvider = VoiceDictionaryHintsProvider(
            initialEntries: [],
            cloudHotwordsEnabled: false,
            isCloudChannel: true
        )
        let dictionaryUseCase = DefaultVoiceDictionaryUseCase(
            store: dictionaryStore,
            preferences: preferencesStore,
            matchingPolicy: dictionaryMatchingPolicy,
            syncService: dictionarySyncService,
            hintsProvider: dictionaryHintsProvider
        )
        voiceDictionaryMatchingPolicy = dictionaryMatchingPolicy
        voiceDictionaryStore = dictionaryStore
        voiceDictionarySyncService = dictionarySyncService
        voiceDictionaryHintsProvider = dictionaryHintsProvider
        voiceDictionaryUseCase = dictionaryUseCase

        let azureConfig = Self.makeAzureFoundryConfig(environment: environment)
        let availability = StageModelRouting.availability(environment: environment)
        let gate = AutoRefinementGate(enabled: LLMAppConfig.initialStageModelSettings.refinementEnabled)
        autoRefinementGate = gate
        #if os(macOS)
        pipelineTimingStore = AppPipelineTimingBridge.sharedStore
        #else
        pipelineTimingStore = PipelineTimingStore()
        #endif
        let mergerFactory = Self.makeMergerFactory(environment: environment, availability: availability, sdk: sdk)
        #if os(macOS)
        let initialPreset = StagePresetMapping.preset(settings: LLMAppConfig.initialStageModelSettings,
            batchConfigured: availability.batchConfigured,
            realtimeConfigured: LLMAppConfig.realtimeTranscriptionConfig(
                environment: environment, settings: LLMAppConfig.initialStageModelSettings
            ) != nil,
            azureTextConfigured: availability.textConfigured,
            volcengineConfigured: availability.volcengineConfigured)
        #else
        let initialPreset = IOSPresetMapping.preset(
            batchConfigured: availability.batchConfigured,
            realtimeConfigured: LLMAppConfig.realtimeTranscriptionConfig(
                environment: environment, settings: LLMAppConfig.initialStageModelSettings
            ) != nil,
            volcengineConfigured: availability.volcengineConfigured,
            azureTextConfigured: availability.textConfigured,
            speech: LLMAppConfig.initialStageModelSettings.speech,
            streamModel: LLMAppConfig.initialStageModelSettings.effectiveRealtimeStreamModel(
                gptDefault: availability.gptRealtimeDeployment,
                maiDefault: availability.maiRealtimeDeployment,
                volcengineConfigured: availability.volcengineConfigured
            ),
            convergence: LLMAppConfig.initialStageModelSettings.convergence,
            provider: LLMProviderType(rawValue: LLMAppConfig.initialStageModelSettings.refinement.rawValue) ?? .azureFoundry,
            skipContentAnalysis: true
        )
        #endif
        let workflowConfiguration = Self.makeWorkflowConfiguration(
            environment: environment,
            settings: LLMAppConfig.initialStageModelSettings,
            sdk: sdk,
            hintsProvider: dictionaryHintsProvider
        )
        let primaryRefinementRunner = RefineWorkflowRunner(preset: initialPreset, configuration: workflowConfiguration,
                                                           azureTextConfigured: availability.textConfigured,
                                                           openAICompatibleConfigured: availability.openAICompatibleConfigured)
        refinementRunner = primaryRefinementRunner
        let initialLabels = Self.resolveProviderLabels(
            settings: LLMAppConfig.initialStageModelSettings,
            preset: initialPreset,
            availability: availability
        )
        pipelineTimingStore.updateActiveProviderLabels(asr: initialLabels.asr, llm: initialLabels.llm)
        #if os(macOS)
        quickRefinementRunner = RefineWorkflowRunner(preset: initialPreset, configuration: workflowConfiguration,
                                                     azureTextConfigured: availability.textConfigured,
                                                     openAICompatibleConfigured: availability.openAICompatibleConfigured)
        #endif
        let primaryLabelsBox = ProviderLabelBox(initial: initialLabels)
        let timingStoreRef = pipelineTimingStore
        (transcriber, localModelLoadingObservable) = Self.makePrimaryTranscriber(
            environment: environment,
            preferences: preferencesStore,
            presetID: LLMAppConfig.defaultPresetID,
            sdk: sdk,
            hintsProvider: dictionaryHintsProvider,
            onDeviceHintsProvider: dictionaryHintsProvider.onDeviceView(),
            mergerFactory: mergerFactory
        ) { [weak refinementRunner, gate, primaryLabelsBox, timingStoreRef] settings in
                gate.update(settings.refinementEnabled)
                let latestAvailability = StageModelRouting.availability(environment: environment)
                let realtimeReady = LLMAppConfig.realtimeTranscriptionConfig(
                    environment: environment, settings: settings
                ) != nil
                let effectiveStreamModel = settings.effectiveRealtimeStreamModel(
                    gptDefault: latestAvailability.gptRealtimeDeployment,
                    maiDefault: latestAvailability.maiRealtimeDeployment,
                    volcengineConfigured: latestAvailability.volcengineConfigured
                )
                var effectiveSettings = settings
                effectiveSettings.realtimeStreamModel = effectiveStreamModel
                #if os(macOS)
                let selected = StagePresetMapping.preset(settings: effectiveSettings,
                    batchConfigured: latestAvailability.batchConfigured,
                    realtimeConfigured: realtimeReady,
                    azureTextConfigured: latestAvailability.textConfigured,
                    volcengineConfigured: latestAvailability.volcengineConfigured)
                #else
                let selected = IOSPresetMapping.preset(
                    batchConfigured: latestAvailability.batchConfigured,
                    realtimeConfigured: realtimeReady,
                    volcengineConfigured: latestAvailability.volcengineConfigured,
                    azureTextConfigured: latestAvailability.textConfigured,
                    speech: settings.speech,
                    streamModel: effectiveStreamModel,
                    convergence: settings.convergence,
                    provider: LLMProviderType(rawValue: settings.refinement.rawValue) ?? .azureFoundry,
                    skipContentAnalysis: true
                )
                #endif
                let sessionConfig = Self.makeWorkflowConfiguration(
                    environment: environment,
                    settings: effectiveSettings,
                    sdk: sdk,
                    hintsProvider: dictionaryHintsProvider
                )
                refinementRunner?.configure(preset: selected, configuration: sessionConfig,
                                            azureTextConfigured: latestAvailability.textConfigured,
                                            openAICompatibleConfigured: latestAvailability.openAICompatibleConfigured)
                let resolved = Self.resolveProviderLabels(
                    settings: effectiveSettings,
                    preset: selected,
                    availability: latestAvailability
                )
                primaryLabelsBox.update(resolved)
                timingStoreRef.updateActiveProviderLabels(asr: resolved.asr, llm: resolved.llm)
            }
        self.primaryProviderLabelsBox = primaryLabelsBox
#if os(macOS)
        clipboardService = MacOSClipboardService.shared; accessibilityService = MacOSAccessibilityService.shared
        hotkeyService = MacOSGlobalHotkeyService.shared; claudeInboxService = MacOSClaudeInboxService.shared
#endif
        editingUseCase = DefaultEditingUseCase(); historyUseCase = DefaultHistoryUseCase(editing: editingUseCase); recordingUseCase = DefaultRecordingUseCase(coordinator: transcriber, telemetry: telemetryService)
        transcriptionUseCase = DefaultTranscriptionUseCase(coordinator: transcriber, editing: editingUseCase, telemetry: telemetryService)
        refinementUseCase = DefaultRefinementUseCase(
            runner: refinementRunner,
            editing: editingUseCase,
            telemetry: telemetryService,
            dictionaryUseCase: dictionaryUseCase
        )
        streamingInputCoordinator = DefaultStreamingInputCoordinator(
            editing: editingUseCase,
            transcription: transcriptionUseCase,
            refinement: refinementUseCase,
            dictionaryUseCase: dictionaryUseCase,
            autoRefinementGate: gate
        )
        let storageDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VoxPocket", isDirectory: true)
        voiceCaptureRepository = DefaultVoiceCaptureRepository(directoryURL: storageDirectory, cloudSync: UbiquitousKeyValueCloudSyncTransport())
        voiceTodoRepository = DefaultVoiceTodoRepository(directoryURL: storageDirectory, cloudSync: UbiquitousKeyValueCloudSyncTransport())
        aiRunnerService = DefaultAIRunnerExecutionService()
        let habitFileURL = storageDirectory?.appendingPathComponent("time-anchor-habits.json", isDirectory: false)
        let habitLearner = AdaptiveTimeAnchorLearner(store: FileHabitTimeAnchorStore(fileURL: habitFileURL))
        let localNotificationScheduler = VoxNotificationScheduler(
            timeAnchorLearner: habitLearner,
            center: isUITestHost ? InMemoryVoxNotificationCenter() : nil
        )
        timeAnchorLearner = habitLearner
        notificationScheduler = localNotificationScheduler
        let stage4Decomposer = DefaultOnDeviceAITodoDecomposer(fallbackCompletion: { [weak primaryRefinementRunner] instructions, prompt in
            guard let primaryRefinementRunner, primaryRefinementRunner.isConfigured else {
                throw RefineWorkflowConfigurationError.unavailable
            }
            let response = try await primaryRefinementRunner.refine(
                RefinementRequest(text: prompt, customPrompt: instructions)
            )
            return response.refinedText
        })
        let captureTodoUseCase = DefaultVoiceCaptureAndTodoUseCase(
            captures: voiceCaptureRepository,
            todos: voiceTodoRepository,
            extractor: DefaultVoiceTodoExtractor(aiDecomposer: stage4Decomposer, timeAnchorLearner: habitLearner),
            runner: aiRunnerService,
            notificationScheduler: localNotificationScheduler,
            telemetry: telemetryService
        )
        voiceCaptureAndTodoUseCase = captureTodoUseCase
        if !isUITestHost {
            Task {
                await localNotificationScheduler.registerCategories()
            }
        }
        let productTelemetryInstrumentation = self.productTelemetryInstrumentation!
        sessionUseCase = ProxySessionUseCase(
            backing: InMemorySessionUseCase()
        ) { _, _ in
            await productTelemetryInstrumentation.sessionDidComplete()
        }
        deepLinkRouter = DefaultDeepLinkRouter()
#if os(macOS)
        let quickLabelsBox = ProviderLabelBox(initial: initialLabels)
        quickTranscriber = Self.makeQuickTranscriber(
            environment: environment,
            preferences: preferencesStore,
            presetID: LLMAppConfig.defaultPresetID,
            sdk: sdk,
            hintsProvider: dictionaryHintsProvider,
            onDeviceHintsProvider: dictionaryHintsProvider.onDeviceView(),
            mergerFactory: mergerFactory
        ) { [weak quickRefinementRunner, gate, quickLabelsBox, timingStoreRef] settings in
                gate.update(settings.refinementEnabled)
                let latestAvailability = StageModelRouting.availability(environment: environment)
                var effectiveSettings = settings
                effectiveSettings.realtimeStreamModel = settings.effectiveRealtimeStreamModel(
                    gptDefault: latestAvailability.gptRealtimeDeployment,
                    maiDefault: latestAvailability.maiRealtimeDeployment,
                    volcengineConfigured: latestAvailability.volcengineConfigured
                )
                let selected = StagePresetMapping.preset(settings: effectiveSettings,
                    batchConfigured: latestAvailability.batchConfigured,
                    realtimeConfigured: LLMAppConfig.realtimeTranscriptionConfig(environment: environment,
                        settings: effectiveSettings) != nil,
                    azureTextConfigured: latestAvailability.textConfigured,
                    volcengineConfigured: latestAvailability.volcengineConfigured)
                let quickConfig = Self.makeWorkflowConfiguration(
                    environment: environment,
                    settings: effectiveSettings,
                    sdk: sdk,
                    hintsProvider: dictionaryHintsProvider
                )
                quickRefinementRunner?.configure(preset: selected, configuration: quickConfig,
                                                 azureTextConfigured: latestAvailability.textConfigured,
                                                 openAICompatibleConfigured: latestAvailability.openAICompatibleConfigured)
                let resolved = Self.resolveProviderLabels(
                    settings: effectiveSettings,
                    preset: selected,
                    availability: latestAvailability
                )
                quickLabelsBox.update(resolved)
                timingStoreRef.updateActiveProviderLabels(asr: resolved.asr, llm: resolved.llm)
            }; quickEditingUseCase = DefaultEditingUseCase()
        self.quickProviderLabelsBox = quickLabelsBox
        quickRecordingUseCase = DefaultRecordingUseCase(coordinator: quickTranscriber, telemetry: telemetryService); quickTranscriptionUseCase = DefaultTranscriptionUseCase(coordinator: quickTranscriber, editing: quickEditingUseCase, telemetry: telemetryService); quickRefinementUseCase = DefaultRefinementUseCase(runner: quickRefinementRunner, editing: quickEditingUseCase, telemetry: telemetryService, dictionaryUseCase: dictionaryUseCase)
        postPasteObservationUseCase = DefaultPostPasteEditObservationUseCase(
            accessibility: accessibilityService, dictionary: dictionaryUseCase
        )
        quickStreamingInputCoordinator = DefaultStreamingInputCoordinator(
            editing: quickEditingUseCase,
            transcription: quickTranscriptionUseCase,
            refinement: quickRefinementUseCase,
            dictionaryUseCase: dictionaryUseCase,
            autoRefinementGate: gate
        )
        systemAudioMuteGuard = SystemAudioMuteGuard.shared
#endif
        #if os(iOS)
        if let storageDirectory {
            let primaryRefinement = refinementRunner
            watchCaptureAssembly = WatchCaptureAppAssembly(useCase: captureTodoUseCase, captureRepository: voiceCaptureRepository,
                storageDirectory: storageDirectory, autoRefinementGate: gate, makeRefinement: {
                    primaryRefinement
                }, refresh: { [weak self] in self?.reloadWorkspaceViewModel() })
        }
        #endif
        finishInitialization(environment: environment, notificationCenter: llmNotificationCenter)
    }

    private func finishInitialization(environment: [String: String], notificationCenter: NotificationCenter) {
        let productTelemetryInstrumentation = self.productTelemetryInstrumentation!
        let captureTodoUseCase = self.voiceCaptureAndTodoUseCase
        let gate = self.autoRefinementGate
        let store = self.preferencesStore
        stageSettingsObserver = notificationCenter.addObserver(
            forName: PreferencesNotification.stageModelsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                let updated = await StageModelSettings.load(from: store)
                gate.update(updated.refinementEnabled)
                #if os(macOS)
                self?.reconfigureRefinementRunners(environment: environment, settings: updated)
                #endif
            }
        }
        #if os(macOS)
        llmProviderSettingsObserver = notificationCenter.addObserver(
            forName: PreferencesNotification.llmProviderDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                let updated = await StageModelSettings.load(from: store)
                self?.reconfigureRefinementRunners(environment: environment, settings: updated)
            }
        }
        openAICompatibleSettingsObserver = notificationCenter.addObserver(
            forName: PreferencesNotification.openAICompatibleCredentialsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                let updated = await StageModelSettings.load(from: store)
                self?.reconfigureRefinementRunners(environment: environment, settings: updated)
            }
        }
        let captureDeviceSource: DeviceSource = .mac
        #else
        let captureDeviceSource: DeviceSource = .iPhone
        let availability = StageModelRouting.availability(environment: environment)
        let realtimeConfigured = LLMAppConfig.realtimeTranscriptionConfig(
            environment: environment, settings: LLMAppConfig.initialStageModelSettings
        ) != nil
        let sdk = self.sdk
        let runner = refinementRunner
        var bindingRef: IOSPresetPreferenceBinding?
        let dictionaryHintsProvider = self.voiceDictionaryHintsProvider
        let primaryLabelsBox = self.primaryProviderLabelsBox
        let binding = IOSPresetPreferenceBinding(batchConfigured: availability.batchConfigured,
            realtimeConfigured: realtimeConfigured,
            realtimeCredentialsConfigured: availability.realtimeCredentialsConfigured,
            defaultRealtimeDeployment: availability.realtimeDeployment,
            defaultGPTRealtimeDeployment: availability.gptRealtimeDeployment,
            defaultMAIRealtimeDeployment: availability.maiRealtimeDeployment,
            volcengineConfigured: availability.volcengineConfigured,
            volcengineConfiguredProvider: {
                LLMAppConfig.volcengineRealtimeTranscriptionConfig(environment: environment) != nil
            },
            azureTextConfigured: availability.textConfigured,
            openAICompatibleConfigured: availability.openAICompatibleConfigured,
            openAICompatibleConfiguredProvider: {
                LLMAppConfig.openAICompatibleLLMConfig(environment: environment) != nil
            },
            preferences: preferencesStore,
            notificationCenter: notificationCenter, logger: sdk.logger,
            onPresetChange: { preset in
                let latestAvailability = StageModelRouting.availability(environment: environment)
                let currentSettings = bindingRef?.currentSettings ?? LLMAppConfig.initialStageModelSettings
                let config = Self.makeWorkflowConfiguration(
                    environment: environment,
                    settings: currentSettings,
                    sdk: sdk,
                    hintsProvider: dictionaryHintsProvider
                )
                runner.configure(preset: preset, configuration: config,
                                 azureTextConfigured: latestAvailability.textConfigured,
                                 openAICompatibleConfigured: latestAvailability.openAICompatibleConfigured)
                primaryLabelsBox.update(Self.resolveProviderLabels(
                    settings: currentSettings,
                    preset: preset,
                    availability: latestAvailability
                ))
            })
        bindingRef = binding
        iosPresetPreferenceBinding = binding
        setupIOSLiveActivityAndIntentObservers(notificationCenter: notificationCenter)
        if !isTestEnvironment {
            keyboardBridgeHostCoordinator.start(observing: workspaceViewModel)
        }
        watchCaptureAssembly?.start { [weak self] in
            guard await AppStartup.shared.prepare(), let self else { return false }
            return await self.initializePersistence()
        }
        #endif
        sessionUseCase.onCompletedSession = { [weak self] rawText, refinedText in
            await productTelemetryInstrumentation.sessionDidComplete()
            let mode = await MainActor.run { self?.activeSessionCaptureMode ?? .text }
            _ = try? await captureTodoUseCase.recordCompletedCapture(
                mode: mode, rawTranscript: rawText, refinedText: refinedText,
                localAudioFileName: nil, durationSeconds: 0, deviceSource: captureDeviceSource
            )
            await MainActor.run {
                self?.reloadWorkspaceViewModel()
                if mode == .todo {
                    NotificationCenter.default.post(name: Notification.Name("vox.openFullPanel"), object: nil)
                }
            }
        }
        let dictionaryUseCase = self.voiceDictionaryUseCase
        let isTestEnv = self.isTestEnvironment
        Task {
            await dictionaryUseCase.refreshHintsSnapshot()
            if !isTestEnv {
                _ = await dictionaryUseCase.syncNow()
            }
        }
        logger.debug("Initialized")
    }

    private func reconfigureRefinementRunners(
        environment: [String: String],
        settings: StageModelSettings
    ) {
        let latestAvailability = StageModelRouting.availability(environment: environment)
        let realtimeReady = LLMAppConfig.realtimeTranscriptionConfig(
            environment: environment, settings: settings
        ) != nil
        var effectiveSettings = settings
        effectiveSettings.realtimeStreamModel = settings.effectiveRealtimeStreamModel(
            gptDefault: latestAvailability.gptRealtimeDeployment,
            maiDefault: latestAvailability.maiRealtimeDeployment,
            volcengineConfigured: latestAvailability.volcengineConfigured
        )
        #if os(macOS)
        let selected = StagePresetMapping.preset(
            settings: effectiveSettings,
            batchConfigured: latestAvailability.batchConfigured,
            realtimeConfigured: realtimeReady,
            azureTextConfigured: latestAvailability.textConfigured,
            volcengineConfigured: latestAvailability.volcengineConfigured
        )
        #else
        let selected = IOSPresetMapping.preset(
            batchConfigured: latestAvailability.batchConfigured,
            realtimeConfigured: realtimeReady,
            volcengineConfigured: latestAvailability.volcengineConfigured,
            azureTextConfigured: latestAvailability.textConfigured,
            speech: settings.speech,
            streamModel: effectiveSettings.realtimeStreamModel,
            convergence: settings.convergence,
            provider: LLMProviderType(rawValue: settings.refinement.rawValue) ?? .azureFoundry,
            skipContentAnalysis: true
        )
        #endif
        let sessionConfig = Self.makeWorkflowConfiguration(
            environment: environment,
            settings: effectiveSettings,
            sdk: sdk,
            hintsProvider: voiceDictionaryHintsProvider
        )
        let labels = Self.resolveProviderLabels(
            settings: effectiveSettings,
            preset: selected,
            availability: latestAvailability
        )
        refinementRunner.configure(
            preset: selected,
            configuration: sessionConfig,
            azureTextConfigured: latestAvailability.textConfigured,
            openAICompatibleConfigured: latestAvailability.openAICompatibleConfigured
        )
        primaryProviderLabelsBox.update(labels)
        pipelineTimingStore.updateActiveProviderLabels(asr: labels.asr, llm: labels.llm)
        #if os(macOS)
        quickRefinementRunner.configure(
            preset: selected,
            configuration: sessionConfig,
            azureTextConfigured: latestAvailability.textConfigured,
            openAICompatibleConfigured: latestAvailability.openAICompatibleConfigured
        )
        quickProviderLabelsBox.update(labels)
        #endif
    }

    static func makeMergerFactory(
        environment: [String: String],
        availability: ModelSettingsAvailability,
        sdk: SDKHostConfiguration,
        appleIntelligenceAvailable: @escaping StageModelRouting.AppleIntelligenceAvailabilityCheck = StageModelRouting.defaultAppleIntelligenceAvailable
    ) -> StageModelRouting.MergerFactory {
        StageModelRouting.makeMergerFactory(
            environment: environment,
            availability: availability,
            sdk: sdk,
            azureFoundryConfigProvider: { env in Self.makeAzureFoundryConfig(environment: env) },
            openAICompatibleConfigProvider: { env in LLMAppConfig.openAICompatibleLLMConfig(environment: env) },
            appleIntelligenceAvailable: appleIntelligenceAvailable
        )
    }

    private static func makePrimaryTranscriber(
        environment: [String: String], preferences: any PreferencesStore,
        presetID: String, sdk: SDKHostConfiguration,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        onDeviceHintsProvider: (any RecognitionHintsProviding)? = nil,
        mergerFactory: StageModelRouting.MergerFactory? = nil,
        beforeSession: (@MainActor @Sendable (StageModelSettings) -> Void)? = nil
    ) -> (any TranscriptionCoordinator, (any ModelLoadingObservable)?) {
        let localHints = onDeviceHintsProvider ?? hintsProvider
        #if os(macOS)
        let wrapped = makeTranscriber(
            environment: environment,
            preferences: preferences,
            presetID: presetID,
            sdk: sdk,
            hintsProvider: hintsProvider,
            onDeviceHintsProvider: localHints,
            mergerFactory: mergerFactory,
            beforeSession: beforeSession
        )
        #else
        let wrapped: WorkflowTranscriptionCoordinator
        if presetID == "hybrid.azure" {
            let availability = StageModelRouting.availability(environment: environment)
            let preset = Self.preset(for: presetID, availability: availability, environment: environment)
            let core = StageModelRouting.makeTranscriber(
                environment: environment,
                preferences: preferences,
                sdk: sdk,
                hintsProvider: hintsProvider,
                onDeviceHintsProvider: localHints,
                beforeSession: beforeSession,
                mergerFactory: mergerFactory
            )
            wrapped = WorkflowTranscriptionCoordinator(source: core, preset: preset)
        } else {
            wrapped = makeTranscriber(
                environment: environment,
                preferences: preferences,
                presetID: presetID,
                sdk: sdk,
                hintsProvider: hintsProvider,
                onDeviceHintsProvider: localHints,
                mergerFactory: mergerFactory,
                beforeSession: beforeSession
            )
        }
        #endif
        if let source = (wrapped.core as? any ModelLoadingStateProviding)
            ?? (wrapped.core as? LoadingFallbackTranscriptionCoordinator)?.primaryModelLoadingSource {
            return (wrapped, CombineModelLoadingObservable(source: source))
        }
        return (wrapped, nil)
    }

    func waitForPendingLLMPreferenceChanges() async { await iosPresetPreferenceBinding?.waitForPendingChanges() }

    static func makeTranscriber(
        preloadOnStart: Bool = true, environment: [String: String]? = nil,
        preferences: any PreferencesStore = UserDefaultsPreferencesStore.shared,
        presetID: String = LLMAppConfig.defaultPresetID, sdk: SDKHostConfiguration? = nil,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        onDeviceHintsProvider: (any RecognitionHintsProviding)? = nil,
        mergerFactory: StageModelRouting.MergerFactory? = nil,
        beforeSession: (@MainActor @Sendable (StageModelSettings) -> Void)? = nil
    ) -> WorkflowTranscriptionCoordinator {
        let environment = environment ?? LLMAppConfig.runtimeEnvironment
        let sdk = sdk ?? SDKHostConfiguration(storageLocations: SDKHostConfiguration.storageLocations(),
            logger: LokiVoxLogger(logger: PrintLogger(subsystem: "ServiceContainer")),
            telemetry: NoopVoxTelemetry(), credentials: SDKHostConfiguration.credentials(environment: environment))
        let localHints = onDeviceHintsProvider ?? hintsProvider
        let availability = StageModelRouting.availability(environment: environment)
        let preset = Self.preset(for: presetID, availability: availability, environment: environment)
        let autoDetect = LLMAppConfig.initialStageModelSettings.autoDetectLanguage
        let core: any SpeechSessionSource
        switch presetID {
        case "local.whisperkit":
            core = LoadingFallbackTranscriptionCoordinator(
                primary: WhisperKitTranscriber(
                    config: LocalWhisperKitConfig(preloadOnStart: preloadOnStart, autoDetectLanguage: autoDetect),
                    logger: sdk.logger, telemetry: sdk.telemetry, storageLocations: sdk.storageLocations),
                fallback: AppleSpeechTranscriber(logger: sdk.logger, hintsProvider: localHints, storageLocations: sdk.storageLocations))
        case "hybrid.volcengine":
            if let config = LLMAppConfig.volcengineRealtimeTranscriptionConfig(
                environment: environment,
                autoDetectLanguage: autoDetect
            ) {
                core = VolcengineHybridTranscriber(
                    config: config,
                    enableAppleSpeechFallback: true,
                    logger: sdk.logger,
                    hintsProvider: hintsProvider,
                    storageLocations: sdk.storageLocations
                )
            } else {
                core = AppleSpeechTranscriber(logger: sdk.logger, hintsProvider: localHints, storageLocations: sdk.storageLocations)
            }
        case "hybrid.azure":
            #if os(macOS)
            core = StageModelRouting.makeTranscriber(
                environment: environment,
                preferences: preferences,
                sdk: sdk,
                hintsProvider: hintsProvider,
                onDeviceHintsProvider: localHints,
                beforeSession: beforeSession,
                mergerFactory: mergerFactory
            )
            #else
            core = makeIOSHybridSource(
                environment: environment,
                settings: LLMAppConfig.initialStageModelSettings,
                sdk: sdk,
                hintsProvider: hintsProvider,
                onDeviceHintsProvider: localHints
            )
            #endif
        case "azure.whisper":
            if let config = LLMAppConfig.transcriptionConfig(environment: environment) {
                core = AzureWhisperTranscriber(
                    config: config,
                    logger: sdk.logger,
                    hintsProvider: hintsProvider,
                    storageLocations: sdk.storageLocations
                )
            } else {
                core = AppleSpeechTranscriber(logger: sdk.logger, hintsProvider: localHints, storageLocations: sdk.storageLocations)
            }
        case "hybrid.local":
            let provider = Self.makeAzureFoundryConfig(environment: environment).map {
                AzureFoundryProvider(config: $0, logger: sdk.logger)
            }
            core = makeHybridLocalWhisperTranscriber(
                preloadOnStart: preloadOnStart,
                autoDetectLanguage: autoDetect,
                merger: provider.map { LLMTranscriptionMerger(provider: $0, logger: sdk.logger) },
                hintsProvider: localHints,
                sdk: sdk
            )
        case "apple.speech":
            core = AppleSpeechTranscriber(logger: sdk.logger, hintsProvider: localHints, storageLocations: sdk.storageLocations)
        default:
            core = AppleSpeechTranscriber(logger: sdk.logger, hintsProvider: localHints, storageLocations: sdk.storageLocations)
        }
        return WorkflowTranscriptionCoordinator(source: core, preset: preset)
    }

    static func makeQuickTranscriber(
        environment: [String: String]? = nil,
        preferences: any PreferencesStore = UserDefaultsPreferencesStore.shared,
        presetID: String = LLMAppConfig.defaultPresetID,
        sdk: SDKHostConfiguration? = nil,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        onDeviceHintsProvider: (any RecognitionHintsProviding)? = nil,
        mergerFactory: StageModelRouting.MergerFactory? = nil,
        beforeSession: (@MainActor @Sendable (StageModelSettings) -> Void)? = nil
    ) -> WorkflowTranscriptionCoordinator {
        makeTranscriber(
            environment: environment,
            preferences: preferences,
            presetID: presetID,
            sdk: sdk,
            hintsProvider: hintsProvider,
            onDeviceHintsProvider: onDeviceHintsProvider,
            mergerFactory: mergerFactory,
            beforeSession: beforeSession
        )
    }

    static func makeIOSHybridTranscriber(
        environment: [String: String],
        deploymentOverride: String = "",
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider()
    ) -> WorkflowTranscriptionCoordinator {
        let sdk = SDKHostConfiguration(storageLocations: SDKHostConfiguration.storageLocations(),
            logger: LokiVoxLogger(logger: PrintLogger(subsystem: "ServiceContainer")),
            telemetry: NoopVoxTelemetry(), credentials: SDKHostConfiguration.credentials(environment: environment))
        return WorkflowTranscriptionCoordinator(
            source: makeIOSHybridSource(
                environment: environment,
                settings: StageModelSettings(realtimeDeployment: deploymentOverride),
                sdk: sdk,
                hintsProvider: hintsProvider,
                onDeviceHintsProvider: hintsProvider
            ),
            preset: .hybridAzure
        )
    }

    private static func makeIOSHybridSource(
        environment: [String: String],
        settings: StageModelSettings? = nil,
        deploymentOverride: String = "",
        sdk: SDKHostConfiguration,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        onDeviceHintsProvider: (any RecognitionHintsProviding)? = nil
    ) -> any SpeechSessionSource {
        let localHints = onDeviceHintsProvider ?? hintsProvider
        var settings = settings ?? LLMAppConfig.initialStageModelSettings
        if !deploymentOverride.isEmpty {
            settings.realtimeDeployment = deploymentOverride
        }
        let availability = StageModelRouting.availability(environment: environment)
        let effectiveStreamModel = settings.effectiveRealtimeStreamModel(
            gptDefault: availability.gptRealtimeDeployment,
            maiDefault: availability.maiRealtimeDeployment,
            volcengineConfigured: availability.volcengineConfigured
        )
        if settings.convergence != .localOnly,
           settings.speech == .realtime,
           effectiveStreamModel == .volcengineSeedASR,
           let volcengineConfig = LLMAppConfig.volcengineRealtimeTranscriptionConfig(
               environment: environment,
               autoDetectLanguage: settings.autoDetectLanguage
           ) {
            return VolcengineHybridTranscriber(
                config: volcengineConfig,
                enableAppleSpeechFallback: true,
                logger: sdk.logger,
                hintsProvider: hintsProvider,
                storageLocations: sdk.storageLocations
            )
        }
        if settings.speech != .appleSpeech, let config = LLMAppConfig.transcriptionConfig(environment: environment) {
            let realtimeConfig = (settings.speech == .batch)
                ? nil
                : LLMAppConfig.realtimeTranscriptionConfig(environment: environment, settings: settings)
            return HybridWhisperTranscriber(
                whisperConfig: config,
                realtimeConfig: realtimeConfig,
                logger: sdk.logger,
                hintsProvider: hintsProvider,
                storageLocations: sdk.storageLocations
            )
        }
        PrintLogger(subsystem: "ServiceContainer").warning("Azure transcription configuration missing; actual_provider=appleSpeech")
        return AppleSpeechTranscriber(logger: sdk.logger, hintsProvider: localHints, storageLocations: sdk.storageLocations)
    }

    private static func makeHybridLocalWhisperTranscriber(
        preloadOnStart: Bool,
        autoDetectLanguage: Bool = true,
        merger: (any TranscriptionMerger)?,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        sdk: SDKHostConfiguration
    ) -> HybridLocalWhisperTranscriber {
        HybridLocalWhisperTranscriber(
            config: LocalWhisperKitConfig(preloadOnStart: preloadOnStart, autoDetectLanguage: autoDetectLanguage),
            logger: sdk.logger,
            merger: merger,
            hintsProvider: hintsProvider,
            storageLocations: sdk.storageLocations
        )
    }

    private static func preset(for presetID: String, availability: ModelSettingsAvailability,
                               environment: [String: String]) -> Preset {
        switch presetID {
        case "apple.speech": return .appleSpeech
        case "local.whisperkit": return .localWhisperKit
        case "hybrid.local": return .hybridLocal
        case "hybrid.volcengine": return .hybridVolcengine
        case "azure.whisper": return .hybridAzure.overriding(["speech": "azureWhisper"])
        default:
            #if os(macOS)
            return StagePresetMapping.preset(settings: LLMAppConfig.initialStageModelSettings,
                batchConfigured: availability.batchConfigured,
                realtimeConfigured: LLMAppConfig.realtimeTranscriptionConfig(
                    environment: environment, settings: LLMAppConfig.initialStageModelSettings) != nil,
                azureTextConfigured: availability.textConfigured,
                volcengineConfigured: availability.volcengineConfigured)
            #else
            return IOSPresetMapping.preset(batchConfigured: availability.batchConfigured,
                realtimeConfigured: LLMAppConfig.realtimeTranscriptionConfig(
                    environment: environment, settings: LLMAppConfig.initialStageModelSettings) != nil,
                volcengineConfigured: availability.volcengineConfigured,
                azureTextConfigured: availability.textConfigured,
                speech: LLMAppConfig.initialStageModelSettings.speech,
                streamModel: LLMAppConfig.initialStageModelSettings.effectiveRealtimeStreamModel(
                    gptDefault: availability.gptRealtimeDeployment,
                    maiDefault: availability.maiRealtimeDeployment,
                    volcengineConfigured: availability.volcengineConfigured
                ),
                convergence: LLMAppConfig.initialStageModelSettings.convergence,
                provider: LLMProviderType(rawValue: LLMAppConfig.initialStageModelSettings.refinement.rawValue) ?? .azureFoundry,
                skipContentAnalysis: true)
            #endif
        }
    }

    private static func makeWorkflowConfiguration(
        environment: [String: String],
        settings: StageModelSettings? = nil,
        deploymentOverride: String = "",
        sdk: SDKHostConfiguration,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider()
    ) -> WorkflowExecutionConfiguration {
        let realtimeConfig: AzureRealtimeTranscriptionConfig?
        if let settings {
            realtimeConfig = LLMAppConfig.realtimeTranscriptionConfig(environment: environment, settings: settings)
        } else {
            realtimeConfig = LLMAppConfig.realtimeTranscriptionConfig(
                environment: environment, deploymentOverride: deploymentOverride
            )
        }
        let volcengineConfig = LLMAppConfig.volcengineRealtimeTranscriptionConfig(
            environment: environment,
            autoDetectLanguage: settings?.autoDetectLanguage ?? LLMAppConfig.initialStageModelSettings.autoDetectLanguage
        )
        let openAICompatibleConfig = LLMAppConfig.openAICompatibleLLMConfig(environment: environment)
        return WorkflowExecutionConfiguration(
            azureFoundryConfig: makeAzureFoundryConfig(environment: environment),
            openAICompatibleLLMConfig: openAICompatibleConfig,
            whisperConfig: LLMAppConfig.transcriptionConfig(environment: environment),
            realtimeConfig: realtimeConfig,
            volcengineRealtimeConfig: volcengineConfig,
            hintsProvider: hintsProvider,
            logger: sdk.logger,
            telemetry: sdk.telemetry,
            storageLocations: sdk.storageLocations
        )
    }

    static func makeAzureFoundryConfig(environment: [String: String]) -> LLMProviderConfig? {
        guard let deployment = makeAzureFoundryDeployment(environment: environment) else {
            // Azure 缺配置时明确失败，不静默调用 Apple 精炼。
            return LLMProviderConfig(providerType: .azureFoundry, modelIdentifier: LLMAppConfig.azureModelIdentifier(environment: environment))
        }
        return deployment.providerConfig
    }

    static func makeProviderConfig(
        _ provider: LLMProviderType, environment: [String: String]
    ) -> (LLMProviderConfig, Int) {
        var options: [String: String] = LLMAppConfig.analysisOptions()
        let modelIdentifier: String
        let apiKey: Credential?
        let baseURL: URL?
        switch provider {
        case .azureFoundry:
            if let deployment = Self.makeAzureFoundryDeployment(environment: environment) {
                modelIdentifier = deployment.model
                apiKey = deployment.apiKey
                baseURL = deployment.endpoint
                options["azure.api_version"] = deployment.apiVersion
                options["azure.auth_mode"] = deployment.authMode.rawValue
                options["azure.max_tokens"] = String(deployment.maxTokens)
                options["azure.top_p"] = String(deployment.topP)
                options["azure.presence_penalty"] = String(deployment.presencePenalty)
                options["azure.api_style"] = deployment.apiStyle.rawValue
                options["azure.reasoning_effort"] = deployment.reasoningEffort
            } else {
                modelIdentifier = LLMAppConfig.azureModelIdentifier(environment: environment)
                apiKey = nil
                baseURL = LLMAppConfig.azureEndpoint(environment: environment)
                options["azure.api_version"] = LLMAppConfig.azureAPIVersion
            }
        case .openAICompatible:
            if let compat = LLMAppConfig.openAICompatibleLLMConfig(environment: environment) {
                modelIdentifier = compat.model
                apiKey = compat.effectiveAPIKey
                baseURL = compat.baseURL
            } else {
                modelIdentifier = ""
                apiKey = nil
                baseURL = nil
            }
        default:
            modelIdentifier = "apple-intelligence"
            apiKey = nil
            baseURL = nil
        }
        let config = LLMProviderConfig(
            providerType: provider,
            apiKey: apiKey,
            baseURL: baseURL,
            modelIdentifier: modelIdentifier,
            options: options
        )
        return (config, options.count)
    }

    private static func makeAzureFoundryDeployment(environment: [String: String]) -> AzureFoundryDeployment? {
        guard let apiKey = LLMAppConfig.refinementAPIKey(environment: environment), !apiKey.isEmpty,
              let endpoint = LLMAppConfig.azureEndpoint(environment: environment) else {
            return nil
        }

        // Foundry 配置入口：在这里设置模型、URL、鉴权模式和 API Key
        return AzureFoundryDeployment(
            name: "default",
            endpoint: endpoint,
            model: LLMAppConfig.azureModelIdentifier(environment: environment),
            apiKey: Credential(rawValue: apiKey),
            apiVersion: LLMAppConfig.azureAPIVersion,
            authMode: LLMAppConfig.azureAuthMode,
            apiStyle: LLMAppConfig.azureAPIStyle,
            reasoningEffort: "none"
        )
    }

    // MARK: - 遥测工厂

    /// 创建遥测服务
    ///
    /// Debug 默认连接本地 Docker Loki（`http://localhost:3100/loki/api/v1/push`）。
    /// Release 须通过 `LOKI_ENDPOINT` 环境变量显式指定，否则回退到 Noop。
    /// 可通过 `LOKI_TOKEN` 提供 Bearer token（Grafana Cloud）。
    private static func makeTelemetryService() -> TelemetryLifecycleCoordinator {
        let env = ProcessInfo.processInfo.environment

        let endpoint: URL
        if let urlString = env["LOKI_ENDPOINT"], let url = URL(string: urlString) {
            endpoint = url
        } else {
            #if DEBUG
            endpoint = URL(string: "http://localhost:3100/loki/api/v1/push")!
            #else
            return TelemetryLifecycleCoordinator(isEnabled: false) {
                NoopTelemetryService()
            }
            #endif
        }

        var labels: [String: String] = ["app": "VoxPocket"]
        #if DEBUG
        labels["env"] = "development"
        #else
        labels["env"] = "production"
        #endif
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            labels["version"] = version
        }

        let authToken = env["LOKI_TOKEN"]
        return TelemetryLifecycleCoordinator {
            LokiTelemetryService(
                endpoint: endpoint,
                appLabels: labels,
                authToken: authToken
            )
        }
    }

    static let uiTestHostEnvironmentKey = "VOXPOCKET_UI_TEST_HOST"

    static func classifyBlobTelemetryHost(
        environment: [String: String],
        arguments: [String]
    ) -> BlobTelemetryHostKind {
        if environment[uiTestHostEnvironmentKey] == "1"
            && arguments.contains("--vox-ui-test-host") {
            return .test
        }
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil {
            return .test
        }
        return .interactiveApplication
    }

    static var blobTelemetryStoreDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoxPocket", isDirectory: true)
            .appendingPathComponent("ProductTelemetry", isDirectory: true)
    }

    func completeProductTelemetryStartup(startedAt: ContinuousClock.Instant) async {
        await productTelemetryInstrumentation.completeStartup(startedAt: startedAt)
    }

    func waitForPendingProductTelemetryStartupCompletion() async {
        await productTelemetryInstrumentation.waitForPendingStartupCompletion()
    }

    func recordProductAction(_ action: BlobProductAction) {
        productTelemetryInstrumentation.record(action)
    }

    func productTelemetryApplicationWillResignActive() async {
        await productTelemetryInstrumentation.applicationWillResignActive()
    }

    func waitForPendingProductTelemetryConsentChange() async {
        await productTelemetryInstrumentation.waitForPendingConsentChange()
    }

    // MARK: - 延迟持久化初始化

    /// 延迟初始化 SwiftData 持久化层
    ///
    /// 后台启动与保存入口共享同一初始化；数据库打开不占用主线程。
    @discardableResult
    public func initializePersistence() async -> Bool {
        let ready = await persistenceStartup.prepare { [self] in
            let repository = try await Self.makeSessionRepository()
            let swiftDataUseCase = DefaultSessionUseCase(repository: repository, telemetry: telemetryService)
            await sessionUseCase.switchBacking(to: swiftDataUseCase)
            logger.debug("SwiftData persistence initialized")
        }
        if !ready {
            logger.error("Session persistence could not be initialized")
        }
        return ready
    }

    nonisolated private static func makeSessionRepository() async throws -> SwiftDataSessionRepository {
        try await Task.detached(priority: .utility) {
            let schema = Schema([SessionRecord.self])
            let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false, cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: [config])
            return SwiftDataSessionRepository(container: container)
        }.value
    }

    // MARK: - ViewModel 工厂方法

    /// 创建完整面板的 EditorViewModel
    public func makeEditorViewModel() -> EditorViewModel {
#if os(macOS)
        let clipboard: ClipboardService? = MacOSClipboardService.shared
        let inbox: (any ClaudeInboxService)? = MacOSClaudeInboxService.shared
#else
        let clipboard: ClipboardService? = nil
        let inbox: (any ClaudeInboxService)? = nil
#endif
        return EditorViewModel(
            recording: recordingUseCase,
            transcription: transcriptionUseCase,
            editing: editingUseCase,
            history: historyUseCase,
            refinement: refinementUseCase,
            clipboard: clipboard,
            session: sessionUseCase,
            inbox: inbox,
            streamingCoordinator: streamingInputCoordinator,
            autoRefinementGate: autoRefinementGate
        )
    }

    /// 创建完整面板的 RootViewModel
    public func makeRootViewModel() -> RootViewModel<SessionListViewModel, EditorViewModel> {
        let editor = makeEditorViewModel()
        let sessionList = SessionListViewModel(sessionUseCase: sessionUseCase)
        let root = RootViewModel(sessionListState: sessionList, editorState: editor, deepLinkRouter: deepLinkRouter)
        #if os(iOS)
        root.onStartRecordingInDefaultMode = { [weak self] in
            self?.workspaceViewModel.startCaptureInPreferredMode()
        }
        #endif
        root.onStartRecordingInMode = { [weak self, weak editor] mode in
            self?.workspaceViewModel.selectedCaptureMode = mode
            if mode == .todo {
                self?.workspaceViewModel.startCapture(mode: .todo)
            } else {
                #if os(iOS)
                self?.workspaceViewModel.startCapture(mode: .text)
                #else
                await editor?.startRecording()
                #endif
            }
        }
        root.onStopRecordingInMode = { [weak self, weak editor] mode in
            if mode == .todo || self?.workspaceViewModel.isRecordingActive == true {
                #if os(iOS)
                await self?.workspaceViewModel.completeCapture(deviceSource: .iPhone)
                #else
                await self?.workspaceViewModel.completeCapture()
                #endif
            } else {
                await editor?.stopRecording()
            }
        }
        root.onKeyboardSession = { [weak self] sessionAction in
            await self?.handleKeyboardSessionDeepLink(action: sessionAction)
        }
        return root
    }

    public func makeKeyboardBridgeHostCoordinator() -> KeyboardBridgeHostCoordinator {
        #if os(iOS)
        let warmManager: any KeyboardWarmAudioSessionManaging = IOSKeyboardWarmAudioSessionManager()
        let deviceSource: DeviceSource = .iPhone
        #else
        let warmManager: any KeyboardWarmAudioSessionManaging = NoopKeyboardWarmAudioSessionManager()
        let deviceSource: DeviceSource = .mac
        #endif
        let store: KeyboardIPCStore = isTestEnvironment
            ? KeyboardIPCStore(directoryURL: nil)
            : .appGroupStore()
        let notifications: any KeyboardNotificationSignaling = isTestEnvironment
            ? NoopKeyboardNotificationSignal()
            : DarwinNotificationBridge.shared
        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: notifications,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: { [weak self] in
                    guard let self else { return nil }
                    await self.initializePersistence()
                    return await self.workspaceViewModel.startCaptureAndWait(mode: .text)
                },
                stopCapture: { [weak self] in
                    guard let self else { return }
                    await self.workspaceViewModel.completeCapture(deviceSource: deviceSource)
                },
                cancelCapture: { [weak self] in
                    self?.workspaceViewModel.cancelCapture()
                },
                isRecording: { [weak self] in
                    self?.workspaceViewModel.isRecordingActive ?? false
                }
            )
        )
        return KeyboardBridgeHostCoordinator(useCase: useCase)
    }

    public func handleKeyboardSessionDeepLink(action: KeyboardSessionAction) async {
        await initializePersistence()
        await keyboardBridgeHostCoordinator.handleDeepLink(action: action)
    }

    public var activeSessionCaptureMode: CaptureMode = .text {
        didSet {
            workspaceViewModel.selectedCaptureMode = activeSessionCaptureMode
        }
    }

    public func reloadWorkspaceViewModel() {
        Task { await workspaceViewModel.reload() }
    }

    /// 供 Action Button (`StartRecordingIntent` / `DictateToClipboardIntent`)、Widget (`ToggleQuickCaptureIntent`) 与灵动岛后台一键启停录音（不跳进主 App）。
    /// - Parameter forcedMode: 非空时强制覆盖本次录音去向（例如 `DictateToClipboardIntent` 强制 `.text` 复制到剪贴板），且不改写用户全局默认偏好。
    public func toggleQuickCaptureFromIntent(forcedMode: CaptureMode? = nil) async {
        await initializePersistence()
        #if os(iOS)
        let source: DeviceSource = .iPhone
        #else
        let source: DeviceSource = .mac
        #endif
        if workspaceViewModel.isRecordingActive {
            await workspaceViewModel.completeCapture(deviceSource: source)
        } else {
            let targetMode: CaptureMode
            if let forcedMode {
                targetMode = forcedMode
            } else {
                targetMode = await preferencesStore.getValue(
                    for: .iosQuickCaptureDestination,
                    default: .todo
                )
            }
            if let startedID = await workspaceViewModel.startCaptureAndWait(mode: targetMode), targetMode == .text {
                keyboardBridgeHostCoordinator.authorizeExternalTextCaptureIfKeyboardPresent(captureID: startedID)
            }
        }
    }

#if os(iOS)
    private func setupIOSLiveActivityAndIntentObservers(notificationCenter: NotificationCenter) {
        notificationCenter.addObserver(
            forName: ToggleQuickCaptureIntent.didRequestToggleNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.toggleQuickCaptureFromIntent()
            }
        }
        notificationCenter.addObserver(
            forName: FinishCaptureIntent.didRequestFinishNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.workspaceViewModel.isRecordingActive else { return }
                await self.workspaceViewModel.completeCapture(deviceSource: .iPhone)
            }
        }
        notificationCenter.addObserver(
            forName: CancelCaptureIntent.didRequestCancelNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.workspaceViewModel.cancelCapture()
            }
        }
        notificationCenter.addObserver(
            forName: Notification.Name("vox.liveActivity.recordingStarted"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let modeRaw = (note.userInfo?["mode"] as? String) ?? CaptureMode.todo.rawValue
            let startedAt = (note.userInfo?["startedAt"] as? Date) ?? Date()
            MainActor.assumeIsolated {
                self?.startIOSCaptureLiveActivity(modeRaw: modeRaw, startedAt: startedAt)
            }
        }
        notificationCenter.addObserver(
            forName: Notification.Name("vox.liveActivity.liveStreamUpdated"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let modeRaw = (note.userInfo?["mode"] as? String) ?? CaptureMode.todo.rawValue
            let seconds = (note.userInfo?["seconds"] as? Int) ?? 0
            let startedAt = note.userInfo?["startedAt"] as? Date
            let audioBars = (note.userInfo?["audioBars"] as? [Double]) ?? VoxCaptureIslandDisplayMapper.defaultRestBars
            let characterCount = (note.userInfo?["characterCount"] as? Int) ?? 0
            MainActor.assumeIsolated {
                self?.updateIOSCaptureLiveActivityStream(
                    modeRaw: modeRaw,
                    elapsedSeconds: seconds,
                    startedAt: startedAt,
                    audioBars: audioBars,
                    characterCount: characterCount
                )
            }
        }
        notificationCenter.addObserver(
            forName: Notification.Name("vox.liveActivity.phaseUpdated"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let phaseRaw = (note.userInfo?["phase"] as? String) ?? "transcribing"
            let modeRaw = (note.userInfo?["mode"] as? String) ?? CaptureMode.todo.rawValue
            let title = (note.userInfo?["title"] as? String) ?? "处理中…"
            let characterCount = (note.userInfo?["characterCount"] as? Int) ?? 0
            MainActor.assumeIsolated {
                self?.transitionIOSCaptureLiveActivityPhase(
                    phaseRaw: phaseRaw,
                    modeRaw: modeRaw,
                    title: title,
                    characterCount: characterCount
                )
            }
        }
        notificationCenter.addObserver(
            forName: Notification.Name("vox.liveActivity.completedReceipt"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let modeRaw = (note.userInfo?["mode"] as? String) ?? CaptureMode.todo.rawValue
            let todoID = note.userInfo?["todoID"] as? String
            let priority = (note.userInfo?["priority"] as? String) ?? "P0"
            let completedSubtasks = (note.userInfo?["completedSubtasks"] as? Int) ?? 0
            let totalSubtasks = (note.userInfo?["totalSubtasks"] as? Int) ?? 0
            let characterCount = (note.userInfo?["characterCount"] as? Int) ?? 0
            MainActor.assumeIsolated {
                self?.completeIOSCaptureLiveActivityWithReceipt(
                    modeRaw: modeRaw,
                    todoID: todoID,
                    priority: priority,
                    completedSubtasks: completedSubtasks,
                    totalSubtasks: totalSubtasks,
                    characterCount: characterCount
                )
            }
        }
        notificationCenter.addObserver(
            forName: Notification.Name("vox.liveActivity.captureFailed"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let modeRaw = (note.userInfo?["mode"] as? String) ?? CaptureMode.todo.rawValue
            let reason = (note.userInfo?["reason"] as? String) ?? "未检测到语音"
            MainActor.assumeIsolated {
                self?.failIOSCaptureLiveActivity(modeRaw: modeRaw, reason: reason)
            }
        }
        notificationCenter.addObserver(
            forName: TodoIslandActionIntent.didRequestActionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let actionKind = (note.userInfo?["actionKind"] as? String) ?? "done"
            let todoIDStr = (note.userInfo?["todoID"] as? String) ?? ""
            let subtaskIDStr = note.userInfo?["subtaskID"] as? String
            Task { @MainActor in
                await self?.handleTodoIslandAction(actionKind: actionKind, todoIDString: todoIDStr, subtaskIDString: subtaskIDStr)
            }
        }
        notificationCenter.addObserver(
            forName: Notification.Name("vox.liveActivity.captureAborted"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endIOSCaptureLiveActivities()
            }
        }
    }

    private func startIOSCaptureLiveActivity(modeRaw: String, startedAt: Date) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        iosLiveActivityCoordinator.start(modeRaw: modeRaw, startedAt: startedAt)
        #endif
    }

    private func updateIOSCaptureLiveActivityStream(
        modeRaw: String,
        elapsedSeconds: Int,
        startedAt: Date?,
        audioBars: [Double],
        characterCount: Int
    ) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        iosLiveActivityCoordinator.updateStream(
            modeRaw: modeRaw,
            elapsedSeconds: elapsedSeconds,
            startedAt: startedAt,
            audioBars: audioBars,
            characterCount: characterCount
        )
        #endif
    }

    private func transitionIOSCaptureLiveActivityPhase(
        phaseRaw: String,
        modeRaw: String,
        title: String,
        characterCount: Int
    ) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        iosLiveActivityCoordinator.transitionPhase(
            phaseRaw: phaseRaw,
            modeRaw: modeRaw,
            title: title,
            characterCount: characterCount
        )
        #endif
    }

    private func completeIOSCaptureLiveActivityWithReceipt(
        modeRaw: String,
        todoID: String?,
        priority: String,
        completedSubtasks: Int,
        totalSubtasks: Int,
        characterCount: Int
    ) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        iosLiveActivityCoordinator.completeWithReceipt(
            modeRaw: modeRaw,
            todoID: todoID,
            priority: priority,
            completedSubtasks: completedSubtasks,
            totalSubtasks: totalSubtasks,
            characterCount: characterCount
        )
        #endif
    }

    private func failIOSCaptureLiveActivity(modeRaw: String, reason: String) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        iosLiveActivityCoordinator.fail(modeRaw: modeRaw, reason: reason)
        #endif
    }

    private func endIOSCaptureLiveActivities() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        iosLiveActivityCoordinator.abort()
        #endif
    }
#endif

    public func handleTodoIslandAction(
        actionKind: String,
        todoIDString: String,
        subtaskIDString: String? = nil
    ) async {
        guard let todoID = UUID(uuidString: todoIDString) else { return }
        switch actionKind {
        case "subtask":
            guard let todo = workspaceViewModel.todos.first(where: { $0.id == todoID }) else { return }
            let targetSubtask: VoiceTodoSubtask? = {
                if let subStr = subtaskIDString,
                   let subUUID = UUID(uuidString: subStr),
                   let matched = todo.subtasks.first(where: { $0.id == subUUID }) {
                    return matched
                }
                return todo.subtasks.first(where: { !$0.isCompleted })
            }()
            if let targetSubtask {
                workspaceViewModel.toggleTodoSubtask(todoID: todoID, subtaskID: targetSubtask.id)
                let delta = targetSubtask.isCompleted ? -1 : 1
                let newCompleted = max(0, todo.subtasks.filter(\.isCompleted).count + delta)
                let total = max(1, todo.subtasks.count)
                #if os(iOS) && canImport(ActivityKit)
                if #available(iOS 16.2, *) {
                    // 遵守宪法 IV 隐私红线：ActivityKit 仅更新非敏感完成进度，不透出语音派生的待办/子任务原文。
                    let updatedContent = ActivityContent(
                        state: VoxCaptureActivityAttributes.ContentState(
                            mode: "存入待办",
                            destination: .todo,
                            elapsedSeconds: 0,
                            isRecording: false,
                            phase: newCompleted >= total ? .completedReceipt : .todoFocusPinned,
                            todoID: todoIDString,
                            title: newCompleted >= total ? "已完成待办" : "待办进行中",
                            subtitle: nil,
                            priorityBadge: todo.priority.rawValue,
                            subtasks: [],
                            completedSubtasks: newCompleted,
                            totalSubtasks: total,
                            statusReceiptText: "进度 \(newCompleted)/\(total)"
                        ),
                        staleDate: nil
                    )
                    for activity in Activity<VoxCaptureActivityAttributes>.activities {
                        await activity.update(updatedContent)
                    }
                }
                #endif
            }
        case "done":
            workspaceViewModel.toggleTodoDone(todoID)
            #if os(iOS) && canImport(ActivityKit)
            if #available(iOS 16.2, *) {
                let doneContent = ActivityContent(
                    state: VoxCaptureActivityAttributes.ContentState(
                        mode: "存入待办",
                        destination: .todo,
                        elapsedSeconds: 0,
                        isRecording: false,
                        phase: .completedReceipt,
                        todoID: todoIDString,
                        title: "已完成待办",
                        statusReceiptText: "✓ 已完成"
                    ),
                    staleDate: nil
                )
                for activity in Activity<VoxCaptureActivityAttributes>.activities {
                    await activity.update(doneContent)
                    await activity.end(doneContent, dismissalPolicy: .after(.now.addingTimeInterval(2.0)))
                }
            }
            #endif
        case "snooze15m":
            workspaceViewModel.shiftTodoReminderByMinutes(todoID: todoID, deltaMinutes: 15)
            #if os(iOS) && canImport(ActivityKit)
            if #available(iOS 16.2, *) {
                for activity in Activity<VoxCaptureActivityAttributes>.activities {
                    var nextState = activity.content.state
                    nextState.statusReceiptText = "⏰ +15m"
                    await activity.update(ActivityContent(state: nextState, staleDate: Date().addingTimeInterval(15 * 60)))
                }
            }
            #endif
        case "deferMorning":
            workspaceViewModel.assignTodoHabitSlot(todoID: todoID, slotRawValue: "morning")
            #if os(iOS) && canImport(ActivityKit)
            if #available(iOS 16.2, *) {
                for activity in Activity<VoxCaptureActivityAttributes>.activities {
                    var nextState = activity.content.state
                    nextState.statusReceiptText = "🌙 明早 08:35"
                    let content = ActivityContent(state: nextState, staleDate: nil)
                    await activity.update(content)
                    await activity.end(content, dismissalPolicy: .after(.now.addingTimeInterval(2.5)))
                }
            }
            #endif
        case "aiDoIt":
            workspaceViewModel.dispatchTodoToICloudAI(todoID)
            #if os(iOS) && canImport(ActivityKit)
            if #available(iOS 16.2, *) {
                for activity in Activity<VoxCaptureActivityAttributes>.activities {
                    var nextState = activity.content.state
                    nextState.statusReceiptText = "☁️ 已上传 iCloud"
                    await activity.update(ActivityContent(state: nextState, staleDate: nil))
                }
            }
            #endif
        default:
            break
        }
    }

    static func makeVolcengineCredentialsActions(
        environment: [String: String]? = nil,
        credentialStore: (any VolcengineCredentialStore)? = nil
    ) -> VolcengineCredentialsActions {
        let resolveEnvironment: @MainActor @Sendable () -> [String: String] = {
            environment ?? LLMAppConfig.runtimeEnvironment
        }
        return VolcengineCredentialsActions(
            save: { credentials in
                try await LLMAppConfig.saveVolcengineCredentials(credentials, credentialStore: credentialStore)
                return await MainActor.run {
                    StageModelRouting.availability(environment: resolveEnvironment(), credentialStore: credentialStore)
                }
            },
            clear: {
                try await LLMAppConfig.clearVolcengineCredentials(credentialStore: credentialStore)
                return await MainActor.run {
                    StageModelRouting.availability(environment: resolveEnvironment(), credentialStore: credentialStore)
                }
            },
            refreshAvailability: {
                await LLMAppConfig.refreshVolcengineCredentialsCache(credentialStore: credentialStore)
                return await MainActor.run {
                    StageModelRouting.availability(environment: resolveEnvironment(), credentialStore: credentialStore)
                }
            }
        )
    }

    static func makeOpenAICompatibleCredentialsActions(
        environment: [String: String]? = nil,
        credentialStore: (any OpenAICompatibleLLMCredentialStore)? = nil
    ) -> OpenAICompatibleCredentialsActions {
        let resolveEnvironment: @MainActor @Sendable () -> [String: String] = {
            environment ?? LLMAppConfig.runtimeEnvironment
        }
        return OpenAICompatibleCredentialsActions(
            save: { credentials in
                try await LLMAppConfig.saveOpenAICompatibleCredentials(credentials, credentialStore: credentialStore)
                return await MainActor.run {
                    StageModelRouting.availability(
                        environment: resolveEnvironment(),
                        openAICompatibleCredentialStore: credentialStore
                    )
                }
            },
            clear: {
                try await LLMAppConfig.clearOpenAICompatibleCredentials(credentialStore: credentialStore)
                return await MainActor.run {
                    StageModelRouting.availability(
                        environment: resolveEnvironment(),
                        openAICompatibleCredentialStore: credentialStore
                    )
                }
            },
            refreshAvailability: {
                await LLMAppConfig.refreshOpenAICompatibleCredentialsCache(credentialStore: credentialStore)
                return await MainActor.run {
                    StageModelRouting.availability(
                        environment: resolveEnvironment(),
                        openAICompatibleCredentialStore: credentialStore
                    )
                }
            }
        )
    }

    public func makeWorkspaceViewModel() -> VoxWorkspaceViewModel {
        #if os(iOS)
        let defaultMode: CaptureMode = .todo
        let copyHandler: (@MainActor @Sendable (String) -> Void)? = { text in
            UIPasteboard.general.string = text
        }
        #else
        let defaultMode: CaptureMode = .text
        let copyHandler: (@MainActor @Sendable (String) -> Void)? = { text in
            MacOSClipboardService.shared.copy(text)
        }
        #endif
        let primaryLabelsBox = self.primaryProviderLabelsBox
        return VoxWorkspaceViewModel(
            useCase: voiceCaptureAndTodoUseCase,
            preferencesStore: preferencesStore,
            defaultCaptureMode: defaultMode,
            modelSettingsAvailability: StageModelRouting.availability(environment: LLMAppConfig.runtimeEnvironment),
            volcengineCredentialsActions: Self.makeVolcengineCredentialsActions(),
            openAICompatibleCredentialsActions: Self.makeOpenAICompatibleCredentialsActions(),
            onCopyTextToClipboard: copyHandler,
            recordingUseCase: recordingUseCase,
            transcriptionUseCase: transcriptionUseCase,
            editingUseCase: editingUseCase,
            refinementUseCase: refinementUseCase,
            autoRefinementGate: autoRefinementGate,
            dictionaryUseCase: voiceDictionaryUseCase,
            timingStore: pipelineTimingStore,
            providerLabelsProvider: { primaryLabelsBox.current }
        )
    }

    /// 创建快速录音的 ViewModel（使用独立服务栈，不影响主编辑器状态）
#if os(macOS)
    public func makeQuickRecordingViewModel() -> QuickRecordingViewModel {
        let quickLabelsBox = self.quickProviderLabelsBox
        return QuickRecordingViewModel(
            recordingUseCase: quickRecordingUseCase,
            transcriptionUseCase: quickTranscriptionUseCase,
            refinementUseCase: quickRefinementUseCase,
            clipboardService: clipboardService,
            streamingCoordinator: quickStreamingInputCoordinator,
            autoRefinementGate: autoRefinementGate,
            telemetryService: telemetryService,
            accessibilityService: accessibilityService,
            dictionaryUseCase: voiceDictionaryUseCase,
            postPasteObservation: postPasteObservationUseCase,
            muteGuard: systemAudioMuteGuard,
            timingStore: pipelineTimingStore,
            providerLabelsProvider: { quickLabelsBox.current }
        )
    }
#endif

    // MARK: - 录音状态管理

    /// 尝试开始录音
    /// - Parameter source: 录音来源
    /// - Returns: 是否成功开始
    public func tryStartRecording(source: RecordingSource) -> Bool {
        guard !isRecordingActive else {
            logger.log(.debug, "Recording request rejected because another source is active", context: [
                "active_source": activeRecordingSource?.rawValue ?? "unknown",
                "requested_source": source.rawValue
            ])
            return false
        }

        isRecordingActive = true
        activeRecordingSource = source
        logger.log(.debug, "Recording started", context: [
            "source": source.rawValue
        ])
        telemetryService.track(
            name: VoxPocketTelemetryEventName.recordingStarted.rawValue,
            properties: ["source": source.rawValue]
        )
        return true
    }

    /// 结束录音
    public func endRecording() {
        isRecordingActive = false
        activeRecordingSource = nil
        logger.debug("Recording ended")
        let svc = telemetryService
        Task { await svc.flush() }
        let productTelemetryInstrumentation = productTelemetryInstrumentation!
        pendingProductTelemetryRecordingCompletion = Task {
            await productTelemetryInstrumentation.recordingDidComplete()
        }
    }

    func waitForPendingProductTelemetryRecordingCompletion() async {
        await pendingProductTelemetryRecordingCompletion?.value
    }

    /// 将当前会话的路由设置解析为非敏感的 ASR / LLM 提供商展示简称（严禁包含任何 URL 或凭据）。
    static func resolveProviderLabels(
        settings: StageModelSettings,
        preset: Preset,
        availability: ModelSettingsAvailability
    ) -> (asr: String, llm: String) {
        let asr: String
        if preset.speech.nodes.contains(where: { $0.kind == .speechVolcengineRealtime }) {
            asr = "豆包 Seed-ASR"
        } else if preset.speech.nodes.contains(where: { $0.kind == .speechAzureRealtime }) {
            asr = "Azure Realtime"
        } else if preset.speech.nodes.contains(where: { $0.kind == .speechAzureBatch }) {
            asr = "Azure Batch"
        } else if settings.localASR == .whisperKit {
            asr = "WhisperKit"
        } else {
            asr = "Apple Speech"
        }
        let llm: String
        if preset.refine.nodes.contains(where: { $0.kind == NodeKindID.llmOpenAICompatible }) {
            llm = availability.openAICompatibleIsLoopback ? "本地网关" : "OpenAI 兼容"
        } else if preset.refine.nodes.contains(where: { $0.kind == NodeKindID.llmAzure }), availability.textConfigured {
            llm = "Azure Foundry"
        } else if preset.refine.nodes.contains(where: { $0.kind == NodeKindID.llmApple }) {
            llm = "Apple Intelligence"
        } else {
            switch settings.refinement {
            case .appleIntelligence:
                llm = "Apple Intelligence"
            case .azureFoundry:
                llm = "Azure Foundry"
            case .openAICompatible:
                llm = availability.openAICompatibleIsLoopback ? "本地网关" : "OpenAI 兼容"
            }
        }
        return (asr: asr, llm: llm)
    }

    @MainActor
    private final class ProviderLabelBox {
        private(set) var current: (asr: String?, llm: String?)

        init(initial: (asr: String, llm: String)) {
            current = (initial.asr, initial.llm)
        }

        func update(_ next: (asr: String, llm: String)) {
            current = (next.asr, next.llm)
        }
    }

    func waitForPendingProductTelemetrySessionCompletion() async {
        await productTelemetryInstrumentation.waitForPendingSessionCompletion()
    }
}

// MARK: - 录音来源

public enum RecordingSource: String {
    case fullPanel = "FullPanel"
    case quickRecording = "QuickRecording"
    case mainWindow = "MainWindow"
}

// MARK: - 会话用例代理

private struct ProxySessionState: @unchecked Sendable {
    var backing: any SessionUseCase
    var onCompletedSession: @Sendable (String, String) async -> Void
    var sessionsSubscription: AnyCancellable?
    var currentSessionSubscription: AnyCancellable?
}

/// 可热切换底层实现的 SessionUseCase 代理
///
/// 启动时使用 InMemorySessionUseCase，UI 就绪后切换到 SwiftData 实现。
/// 所有 ViewModel 持有此代理的引用，切换时自动生效。
// SAFETY: Sendable: Combine subjects/cancellables and backing SessionUseCase reference are guarded by OSAllocatedUnfairLock<ProxySessionState>.
public final class ProxySessionUseCase: SessionUseCase, @unchecked Sendable {

    private let state: OSAllocatedUnfairLock<ProxySessionState>
    private let sessionsRelay = CurrentValueSubject<[Session], Error>([])
    private let currentSessionRelay = CurrentValueSubject<Session?, Never>(nil)

    var onCompletedSession: @Sendable (String, String) async -> Void {
        get { state.withLock { $0.onCompletedSession } }
        set { state.withLock { $0.onCompletedSession = newValue } }
    }

    init(
        backing: SessionUseCase,
        onCompletedSession: @escaping @Sendable (String, String) async -> Void = { _, _ in }
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: ProxySessionState(
                backing: backing,
                onCompletedSession: onCompletedSession
            )
        )
        rebindPublisher()
    }

    /// 切换底层实现并迁移已暂存的会话数据
    func switchBacking(to newBacking: SessionUseCase) async {
        let oldBacking = state.withLock { $0.backing }
        let pendingSessions = (try? await oldBacking.fetchAllSessions()) ?? []
        let activeSession = oldBacking.currentSession

        if !pendingSessions.isEmpty || activeSession != nil {
            let existingSessions = (try? await newBacking.fetchAllSessions()) ?? []
            var existingKeys = Set(
                existingSessions.map { "\($0.title)\u{0}\($0.rawText)\u{0}\($0.refinedText)" }
            )
            var existingIDs = Set(existingSessions.map(\.id))

            // 按时间升序迁移，使最新会话在 newBacking 中保持排在最前
            for session in pendingSessions.reversed() {
                let key = "\(session.title)\u{0}\(session.rawText)\u{0}\(session.refinedText)"
                guard !existingIDs.contains(session.id), !existingKeys.contains(key) else { continue }
                if !session.rawText.isEmpty || !session.refinedText.isEmpty {
                    let migrated = try? await newBacking.saveCompletedSession(
                        title: session.title.isEmpty ? nil : session.title,
                        rawText: session.rawText,
                        refinedText: session.refinedText
                    )
                    if let migrated {
                        existingIDs.insert(migrated.id)
                    }
                } else {
                    let migrated = try? await newBacking.createSession(
                        title: session.title.isEmpty ? nil : session.title
                    )
                    if let migrated {
                        existingIDs.insert(migrated.id)
                    }
                }
                existingKeys.insert(key)
            }

            if let activeSession {
                let activeKey = "\(activeSession.title)\u{0}\(activeSession.rawText)\u{0}\(activeSession.refinedText)"
                if !existingIDs.contains(activeSession.id), !existingKeys.contains(activeKey) {
                    if !activeSession.rawText.isEmpty || !activeSession.refinedText.isEmpty {
                        _ = try? await newBacking.saveCompletedSession(
                            title: activeSession.title.isEmpty ? nil : activeSession.title,
                            rawText: activeSession.rawText,
                            refinedText: activeSession.refinedText
                        )
                    } else {
                        _ = try? await newBacking.createSession(
                            title: activeSession.title.isEmpty ? nil : activeSession.title
                        )
                    }
                }
            }
        }

        state.withLock { $0.backing = newBacking }
        rebindPublisher()
        // 等待数据加载完成，确保 UI 及时刷新
        _ = try? await fetchAllSessions()
    }

    private func rebindPublisher() {
        state.withLock { state in
            state.sessionsSubscription = state.backing.sessionsPublisher
                .sink(
                    receiveCompletion: { [weak self] completion in
                        self?.sessionsRelay.send(completion: completion)
                    },
                    receiveValue: { [weak self] sessions in
                        self?.sessionsRelay.send(sessions)
                    }
                )

            state.currentSessionSubscription = state.backing.currentSessionPublisher
                .sink { [weak self] session in
                    self?.currentSessionRelay.send(session)
                }
        }
    }

    // MARK: - SessionUseCase 转发

    public var currentSession: Session? { currentSessionRelay.value }

    public var currentSessionPublisher: AnyPublisher<Session?, Never> {
        currentSessionRelay.eraseToAnyPublisher()
    }

    public var sessionsPublisher: AnyPublisher<[Session], Error> {
        sessionsRelay.eraseToAnyPublisher()
    }

    public func createSession(title: String?) async throws -> Session {
        let currentBacking = state.withLock { $0.backing }
        return try await currentBacking.createSession(title: title)
    }

    public func loadSession(_ id: UUID) async throws {
        let currentBacking = state.withLock { $0.backing }
        try await currentBacking.loadSession(id)
    }

    public func saveCurrentSession() async throws {
        let currentBacking = state.withLock { $0.backing }
        try await currentBacking.saveCurrentSession()
    }

    public func fetchAllSessions() async throws -> [Session] {
        let currentBacking = state.withLock { $0.backing }
        return try await currentBacking.fetchAllSessions()
    }

    public func deleteSession(_ id: UUID) async throws {
        let currentBacking = state.withLock { $0.backing }
        try await currentBacking.deleteSession(id)
    }

    public func updateSessionTitle(_ id: UUID, title: String) async throws {
        let currentBacking = state.withLock { $0.backing }
        try await currentBacking.updateSessionTitle(id, title: title)
    }

    public func closeCurrentSession() async throws {
        let currentBacking = state.withLock { $0.backing }
        try await currentBacking.closeCurrentSession()
    }

    @discardableResult
    public func saveCompletedSession(title: String?, rawText: String, refinedText: String) async throws -> Session {
        let currentBacking = state.withLock { $0.backing }
        let session = try await currentBacking.saveCompletedSession(
            title: title,
            rawText: rawText,
            refinedText: refinedText
        )
        let callback = state.withLock { $0.onCompletedSession }
        await callback(rawText, refinedText)
        return session
    }
}

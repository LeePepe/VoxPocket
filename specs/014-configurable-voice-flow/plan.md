# Implementation Plan: Configurable Local/Cloud Voice Flow (`014`)

## Architecture & Layer Impact

严格遵守自下而上的单向依赖（宪法 II）：

`VoxInfrastructure (Preferences → VoxKitBridge)` → `VoxApplication (UseCases)` → `VoxPresentation (UIShared)` → `VoxPocketApp (App Shell)`

不触碰 `VoxDomain`（纯领域模型无外部依赖）和 `VoxKit` 外部依赖锁定（`exact: "0.2.0"`）。

---

## Task Breakdown

### Task 1: `VoxInfrastructure / Preferences` — 四段 Flow 偏好模型与默认 MAI-Transcribe-2
- **文件**：
  - `Packages/VoxInfrastructure/Sources/Preferences/PreferencesStore.swift`
    - 新增 `PreferencesKey`：
      - `localASRModel = "model.localASR"`
      - `convergenceStrategy = "model.convergence"`
      - `refinementEnabled = "llm.refinementEnabled"`
  - `Packages/VoxInfrastructure/Sources/Preferences/StageModelSettings.swift`
    - 新增 `LocalASRSelection`：`appleSpeech`（默认）、`whisperKit`
    - 新增 `ConvergenceStrategy`：`cloudOnly`（默认）、`localOnly`、`llmMerge`
    - `StageModelSettings` 新增字段（带默认值以保持已有调用方源码兼容）：
      - `localASR: LocalASRSelection = .appleSpeech`
      - `convergence: ConvergenceStrategy = .cloudOnly`
      - `refinementEnabled: Bool = true`
    - 默认 `realtimeStreamModel` 调整为 **`.maiTranscribe2`**；当 `hasExplicitRealtimeStreamModel == false` 时：
      - 若 `mai` 部署（用户覆盖或环境默认）非空 → `.maiTranscribe2`；
      - 否则若 `gpt` 部署非空 → 自动兼容 `.gptRealtime`；
      - 两者均为空 → 默认 `.maiTranscribe2`。
    - `StageModelSettings.load(from:)` 向后兼容旧 UserDefaults，缺失新键时使用安全默认值。
- **测试**：
  - `Packages/VoxInfrastructure/Tests/PreferencesTests/StageModelSettingsTests.swift`：覆盖默认配置（Apple 本地 + MAI-Transcribe-2 云端 + `cloudOnly` + `refinementEnabled == true`）、向后兼容旧偏好、GPT-only 兼容回退、显式切换优先级。
- **验证**：`scripts/verify --layer VoxInfrastructure`

### Task 2: `VoxInfrastructure / VoxKitBridge` — Preset 路由映射与 iOS 偏好绑定对齐
- **文件**：
  - `Packages/VoxInfrastructure/Sources/VoxKitBridge/WorkflowPresetMapping.swift`
    - **只向 `VoxKit 0.2.0` 的 `Preset.overriding` 传入已支持的键**（`"speech"`、`"speech.merger"`、`"analysis.*"`、`"refine.provider"`），不传未定义键：
      - `StagePresetMapping.preset(...)`：
        - 当 `settings.convergence == .localOnly` 或 `settings.speech == .appleSpeech` 或 `!batchConfigured` 时，`speech = "appleSpeech"`、`speech.merger = "false"`；
        - 当云端启用时，`speech = (settings.speech == .realtime && realtimeConfigured) ? "realtime" : "batch"`，且 `speech.merger = (settings.convergence == .llmMerge) ? "true" : "false"`。
      - `IOSPresetMapping.preset(...)`：
        - 增加默认参数 `convergence: ConvergenceStrategy = .cloudOnly`（保持已有调用方兼容）；
        - 同步上述 `localOnly` / `llmMerge` 解析逻辑。
      - `IOSPresetPreferenceBinding`：
        - 默认 `currentStreamModel` 改为 `.maiTranscribe2`；
        - 增加 `currentLocalASR`、`currentConvergence`、`currentRefinementEnabled` 状态并在 `load()` / `stageModelsDidChange` 时同步，传递 `convergence` 给 `IOSPresetMapping.preset(...)`。
    - **Golden 回归兼容说明**：默认 `StageModelSettings()` 下 `convergence == .cloudOnly`（`speech.merger == "false"`），与既有 `golden_b_macos.json`（192 行）和 `golden_b_ios.json`（232 行）完全一致，无需削弱或破坏任何现有矩阵覆盖；新增测试专门覆盖 `localOnly` 与 `llmMerge`。
- **测试**：
  - `Packages/VoxInfrastructure/Tests/VoxKitBridgeTests/` 新增测试覆盖 `StagePresetMapping` & `IOSPresetMapping` 在 `cloudOnly` / `localOnly` / `llmMerge` 下的 `WorkflowPipelineSnapshot`（含 `merger == true/false` 与 `speech` 节点列表），以及 `IOSPresetPreferenceBinding` 同步。
- **验证**：`scripts/verify --layer VoxInfrastructure`

### Task 3: `VoxApplication / UseCases` — 全链路大模型优化开关（`Mutex<Bool>` 并发安全门控）
- **文件**：
  - `Packages/VoxApplication/Sources/UseCases/RefinementGate.swift`（新小文件，遵守 Constitution III）：
    - 定义 `public final class AutoRefinementGate: Sendable`，内部使用 `Mutex<Bool>`（来自 `Synchronization`）保存实时开关状态，提供 `isEnabled: Bool` 和 `update(_ enabled: Bool)`，无阻塞、无数据竞争。
  - `Packages/VoxApplication/Sources/UseCases/DefaultStreamingInputCoordinator.swift`：
    - 注入可选 `autoRefinementGate: AutoRefinementGate`（默认 `AutoRefinementGate(enabled: true)`，不破坏现有构造器与测试）；
    - 在 `schedule(_:session:)` 与 `refine(_:generation:)` 中判断 `autoRefinementGate.isEnabled`：若为 `false`，直接短路跳过 `refinementUseCase.refineText(...)`，仅应用本地词典纠偏并发布原文本快照，避免录音过程中与结束后发出任何 LLM 请求。
  - 确保 Presentation/App 侧所有不经过 `DefaultStreamingInputCoordinator` 的自动精炼入口统一检查同一 `AutoRefinementGate`（见 Task 4 & Task 5）：
    - `VoxWorkspaceViewModel.completeCapture`（iOS + macOS Clean-Slate 主路径）
    - `EditorViewModel.autoRefine()`（当 `streamingCoordinator == nil`）
    - `QuickRecordingViewModel.finishEligibleRecording` / `performRefinement()`（当 `streamingCoordinator == nil`）
    - `WatchCaptureAppAssembly`（通过 `ServiceContainer` 共享同一个 `autoRefinementGate`）
    - 用户手动触发带自定义 Prompt 的精炼（`refine(customPrompt:)`）不受自动开关限制，保持可用。
- **测试**：
  - `Packages/VoxApplication/Tests/UseCasesTests/` 补充 `AutoRefinementGate` 并发测试与 `DefaultStreamingInputCoordinator` 关闭自动精炼时的短路测试（断言零 LLM 调用且原文/词典结果保留）。
- **验证**：`scripts/verify --layer VoxApplication`

### Task 4: `VoxPocketApp` — 组合根路由、LLM Merger 注入、Python Harness 与启动回归
- **文件**：
  - `VoxPocket/VoxPocket/LLMAppConfig.swift`：
    - 对齐 `realtimeTranscriptionConfig(environment:)` 无 `streamModel` 分支的默认顺序：`AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT` → `AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT` → `AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT`（MAI 优先于 GPT，与 `StageModelSettings` 保持一致）。
  - `VoxPocket/VoxPocket/StageModelRouting.swift`：
    - 引入 `import VoxSpeechWhisperKit`；
    - `prepareSession(settings:environment:beforeSession:sdk:mergerFactory:)`（`mergerFactory` 默认 `nil` 兼容既有测试）严格按 Spec 矩阵组装：
      - 当 `settings.convergence == .localOnly` 或云端不可用（`!availability.batchConfigured` 或 `settings.speech == .appleSpeech`）：
        - `settings.localASR == .whisperKit` → `HybridLocalWhisperTranscriber(config: LocalWhisperKitConfig(preloadOnStart: false), logger: sdk.logger, storageLocations: sdk.storageLocations)`（显式 `preloadOnStart: false`，避免测试与 `ServiceContainer.init()` 提前触发模型下载，首次录音时按需后台加载）
        - 否则 → `AppleSpeechTranscriber(logger: sdk.logger, storageLocations: sdk.storageLocations)`
      - 同步更新 `StageModelRouting.resolvedSpeechModel(settings:environment:)`：当 `settings.convergence == .localOnly` 时返回 `.appleSpeech`（与 `prepareSession` 本地路由一致）。
      - 当云端启用（`cloudOnly` 或 `llmMerge`）：
        - `realtime` 由 `LLMAppConfig.realtimeTranscriptionConfig(environment:settings:)` 解析（默认 MAI-Transcribe-2）；
        - 仅当 `settings.convergence == .llmMerge` 时通过 `mergerFactory?(settings)` 构造 `LLMTranscriptionMerger`（内部严格校验 `availability.textConfigured` 或端侧 `AppleIntelligenceProvider` 可用，绝不在 Azure Key 缺失时注入坏 Merger）；`cloudOnly` 时 `merger = nil`；
        - 返回 `HybridWhisperTranscriber(whisperConfig: batch, realtimeConfig: realtime, logger: sdk.logger, merger: merger, storageLocations: sdk.storageLocations)`。
    - 动态切换 `WhisperKit` 说明：在 `StageModelRouting` 与设置页状态中显式说明动态切换本地 WhisperKit 时首次录音会在后台加载模型，期间仍由 Apple Speech 提供实时预览（不阻塞主线程）。
  - `VoxPocket/VoxPocket/ServiceContainer.swift`、`WatchCaptureAppAssembly.swift`、`SpeechURLWatchTranscriber.swift`：
    - 创建共享 `autoRefinementGate = AutoRefinementGate(enabled: LLMAppConfig.initialStageModelSettings.refinementEnabled)`，注入到 `streamingInputCoordinator`、`quickStreamingInputCoordinator`、`EditorViewModel`、`QuickRecordingViewModel`、`VoxWorkspaceViewModel`，并经由 `WatchCaptureAppAssembly` 透传至 `SpeechURLWatchTranscriber`（当 `!autoRefinementGate.isEnabled` 时跳过 `refinement.refine(...)`）；
    - 更新 `ServiceContainer.swift` 中 iOS `#else` 下的全部三处 `IOSPresetMapping.preset(...)` 调用（`initialPreset`、`makePrimaryTranscriber` 的 `beforeSession`、`preset(for:availability:environment:)`），全部显式透传 `convergence:` 参数，防止录音启动时将用户选择的 `.localOnly` / `.llmMerge` 重置回 `.cloudOnly`；
    - 在 `beforeSession` 和 `PreferencesNotification.stageModelsDidChange` 时同步 `autoRefinementGate.update(settings.refinementEnabled)`；
    - 修复 macOS `quickTranscriber` 的 `beforeSession`，使其同步刷新 `sessionConfig = Self.makeWorkflowConfiguration(environment: environment, settings: settings, sdk: sdk)`，确保快捷录音切换 GPT/MAI 实时模型时生效；
    - 为 `StageModelRouting` 注入受可用性门控的 `mergerFactory`。
  - **Python 路由测试 Harness 同步**：
    - `scripts/tests/test_golden_routing.py` 与 `scripts/tests/test_realtime_config.py`：在合成的 `Package.swift` 中为 `VoxPocket` 和 `VoxPocketTests` target 添加 `.product(name: "VoxSpeechWhisperKit", package: "VoxKit")`，确保 `--explicit-target-dependency-import-check error` 编译通过。
- **测试**：
  - `VoxPocket/VoxPocketTests/RealtimeTranscriberConfigurationTests.swift`（覆盖 MAI-Transcribe-2 默认优先、GPT-only 兼容、localOnly 路由到 AppleSpeech / WhisperKit、llmMerge 注入与无文本配置安全降级）
  - `VoxPocket/VoxPocketTests/GoldenRoutingTests.swift`（验证既有 macOS/iOS Golden 全绿）
- **验证**：`python3 scripts/tests/test_golden_routing.py`、`scripts/verify`

### Task 5: `VoxPresentation / UIShared` — macOS / iOS 四段 Flow 设置界面与自动精炼门控接入
- **文件**：
  - `Packages/VoxPresentation/Sources/UIShared/ViewModels/LLMProviderSettingsViewModel.swift`：
    - 新增 `@Published` 状态与异步保存方法：`localASR: LocalASRSelection`、`convergenceStrategy: ConvergenceStrategy`、`refinementEnabled: Bool`；
    - `realtimeStreamModel` 默认 `.maiTranscribe2`；
    - 修正 `speechStatus` 与 `hasSpeechWarning`：
      - `convergenceStrategy == .localOnly` 时不因云端未配置报警告；
      - `localASR == .whisperKit` 且云端活跃时清晰说明 WhisperKit 仅用于「仅用本地」或云端未配置场景，云端已配置时的实时预览与运行时失败兜底由 Apple Speech 承担；
      - `refinementEnabled == false` 且 `convergenceStrategy != .llmMerge` 时不展示文本云端未配置告警。
  - `Packages/VoxPresentation/Sources/UIShared/ViewModels/VoxWorkspaceViewModel.swift`、`EditorViewModel.swift`、`Packages/VoxPresentation/Sources/PlatformUI/QuickRecordingViewModel.swift`：
    - 接收可选 `autoRefinementGate: AutoRefinementGate`（默认开启），在 `completeCapture` / `autoRefine` / `finishEligibleRecording` / `performRefinement` 中尊重 `autoRefinementGate.isEnabled`。
  - `Packages/VoxPresentation/Sources/UIShared/Views/MacOSSettingsView.swift`、`IOSCleanSlateWorkspaceView.swift`、`MeRootView.swift`：
    - 分段展示：本地模型（Apple Speech / WhisperKit）、云端模型（默认 MAI-Transcribe-2 / GPT 流式 / 整段批量）、多路汇聚策略（默认仅用云端 / 仅用本地 / LLM 合并）、大模型优化开关（关闭时禁用精炼模型与分析配置）；
    - `IOSWorkspaceSettingsSheet` 监听 `PreferencesNotification.stageModelsDidChange` 保持同步。
- **测试**：
  - `Packages/VoxPresentation/Tests/UISharedTests/LLMProviderSettingsViewModelTests.swift`（默认 MAI-Transcribe-2、Apple 本地、`cloudOnly`、`refinementEnabled` 开关、告警边界）
  - `Packages/VoxPresentation/Tests/UISharedTests/MacOSSettingsViewTests.swift`
  - `VoxWorkspaceViewModel` / `QuickRecordingViewModel` 自动精炼关闭短路测试
- **验证**：`scripts/verify --layer VoxPresentation`

---

## Follow-up (Out of Scope for This PR)
- **Task 6（`VoxKit` SDK 独立仓库后续版本）**：
  1. 新增 `MAIFastTranscriber`（对接 Azure Speech Fast Transcription `/speechtotext/transcriptions:transcribe?api-version=2025-10-15`，支持 `MAI-Transcribe-2.5`、`transcribeStyle`、`phraseList`）；
  2. 新增支持本地 `WhisperKit` / `SenseVoice` 与云端同帧并发及运行时失败兜底的双轨协调器；
  3. 在 `VoxKit` 发布包含上述能力的新版本后，再于 `VoxPocket` 升级依赖版本并开放批量 MAI-Transcribe-2.5 与 WhisperKit 云端并发选项。

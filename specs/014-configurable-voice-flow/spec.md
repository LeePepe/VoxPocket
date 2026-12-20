# 可配置本地/云端并行语音转写与大模型优化 Flow

## 目标

将 VoxPocket 的语音转写与文本优化升级为四段可配置 Flow，同时满足：

1. **本地 + 云端可配置**：
   - 本地轨支持选择 **Apple Speech**（默认）或 **本地大模型（WhisperKit）**；
   - 云端轨支持选择 **实时流式**（默认微软 **MAI-Transcribe-2**，可选 GPT 流式）、**云端整段批量**，或通过「仅用本地识别」关闭云端语音识别请求；
   - 实时流式失败时自动降级到云端整段，云端不可用时自动兜底本地轨。
2. **多路汇聚策略用户可选（默认仅用云端）**：
   - **仅用云端（`cloudOnly`，默认）**：录音时本地 Apple Speech 提供实时预览与静音检测，终稿只采用云端结果；云端未配置时按所选本地 ASR 轨运行（`Apple Speech` 或 `WhisperKit`），云端已配置但单次请求失败时由 `HybridWhisperTranscriber` 内部固定兜底 `Apple Speech`；
   - **仅用本地识别（`localOnly`）**：仅关闭云端语音识别请求，按所选本地 ASR 模型运行（`Apple Speech` 或本地 `WhisperKit`）；大模型文本优化由下方「启用大模型优化」开关及所选文本模型独立控制（如需完全零云端外发，可同时关闭大模型优化或将文本模型切至 Apple Intelligence）；
   - **LLM 双路合并（`llmMerge`）**：同时保留本地轨与云端轨结果，交由 `LLMTranscriptionMerger` 交叉纠错合并（文本 LLM 不可用时安全回退仅用云端）。
3. **大模型优化用户可选**：
   - 支持独立的「启用大模型优化」开关（`refinementEnabled`，默认开启）；
   - 关闭时，所有自动精炼链路（实时流式精炼、macOS 快捷录音、主编辑器自动精炼、macOS/iOS Clean-Slate 语音速记及 Watch 收件箱链路）均跳过 LLM 调用，直接输出汇聚后的转写文本；用户手动点击指定 Prompt 精炼仍可用；
   - 开启时可分别配置前置分析开关与意图、语气、精炼阶段的模型（Apple Intelligence 或 Azure Foundry）。

## VoxKit 0.2.0 能力边界与运行矩阵

在当前锁定的 `VoxKit 0.2.0` 下，显式定义并向用户清晰呈现实际生效矩阵（不静默降级）：

| 汇聚策略 (`convergence`) | 本地模型 (`localASR`) | 云端可用 | 实际运行协调器 | 说明 |
| :--- | :--- | :---: | :--- | :--- |
| `cloudOnly`（默认） | `appleSpeech` / `whisperKit` | 是 | `HybridWhisperTranscriber`（`merger = nil`） | Apple Speech 实时预览 + 云端 Realtime（默认 MAI-Transcribe-2）/ Batch 终稿；当用户选择 `whisperKit` 且云端已配置时，设置页明确提示「WhisperKit 仅在『仅用本地』或云端未配置时生效，云端已配置时的实时预览与运行时失败兜底仍由 Apple Speech 承担」 |
| `cloudOnly`（默认） | `appleSpeech` | 否 | `AppleSpeechTranscriber` | 云端未配置时回退 Apple Speech |
| `cloudOnly`（默认） | `whisperKit` | 否 | `HybridLocalWhisperTranscriber` | 云端未配置时回退本地 WhisperKit |
| `localOnly` | `appleSpeech` | 任意 | `AppleSpeechTranscriber` | 仅本地语音识别（不发起云端 ASR 请求；大模型优化独立控制） |
| `localOnly` | `whisperKit` | 任意 | `HybridLocalWhisperTranscriber` | 仅本地 WhisperKit 语音识别（不发起云端 ASR 请求；大模型优化独立控制） |
| `llmMerge` | `appleSpeech` / `whisperKit` | 是 | `HybridWhisperTranscriber`（注入 `LLMTranscriptionMerger`） | Apple Speech 与云端双路结果交由已配置的文本 LLM 合并；文本 LLM 未配置时安全回退 `merger = nil` 并提示 |
| `llmMerge` | 任意 | 否 | 回退本地轨（按 `localASR`） | 云端未配置时自动回退本地 |

> 注：在当前锁定的 `VoxKit 0.2.0` 中，`HybridWhisperTranscriber` 的本地轨固定为 Apple Speech，不支持「WhisperKit + 云端」同帧并发或运行时失败切 WhisperKit 兜底；真正的 WhisperKit + 云端并行协调器以及 `MAI-Transcribe-2.5` Azure Speech Fast Transcription REST 批量引擎，均作为独立后续任务在 `VoxKit` 仓库完成并随后续版本升级引入，不在本批次破坏 SDK 边界。

## 默认配置

- 本地模型：`Apple Speech`（`localASR = .appleSpeech`）
- 云端模型：实时流式（`speech = .realtime`），默认流式模型为微软 **`MAI-Transcribe-2`**（当未显式指定且仅配置 GPT 实时部署时，自动兼容回退至 `.gptRealtime`）
- 多路汇聚策略：`仅用云端`（`convergence = .cloudOnly`）
- 大模型优化：`开启`（`refinementEnabled = true`，精炼默认 `Azure Foundry`，前置分析 `intent`/`tone` 默认 `Apple Intelligence`）

## 非敏感配置、并发与隐私红线

- 所有新增模型选择项均为非敏感偏好，持久化到 `UserDefaultsPreferencesStore`；任何 endpoint、API Key 仍只来自沙箱 `config.private.json` 或环境变量，严禁进入偏好、日志或遥测（宪法 V）。
- 严禁将录音音频、转写原文或精炼文本写入日志或遥测负载（宪法 IV）。
- `refinementEnabled` 的跨线程读取使用 `Mutex<Bool>`（`Synchronization`）维护只读快照，在启动、`beforeSession` 及 `PreferencesNotification.stageModelsDidChange` 时更新，严禁主线程阻塞或非受保护可变状态（宪法 III）。
- 不修改 `VoxKit` 远程精确版本（当前随 main 锁定为 `exact: "0.2.0"`），不提交本地 package override。

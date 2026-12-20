# iPhone 灵动岛实时录音 UI 与快捷剪贴板体验优化（Phase 1）

- **日期**：2026-12-19
- **状态**：实施计划（Phase 1）
- **目标**：打通 iPhone 上「Action Button / 快捷方式 / Widget / 控制中心 -> 灵动岛实时录音可视化与进度反馈 -> AI 转写/润色 -> 复制到剪贴板」完整闭环，并修复现有灵动岛的 `0/1` 误显、`.text` 文案误报为待办、后台启动竞态与冷启动 Intent 丢失等问题；全程严守宪法 IV 隐私红线（ActivityKit `ContentState` 仅携带计时、波形、阶段与字数等非敏感指标，绝不透出用户转写/精炼/剪贴板正文）。

---

## 1. 问题诊断与设计原则

1. **实时感不足与掉帧**：
   - 旧实现每秒由 `VoxWorkspaceViewModel.startElapsedTimer()` 手动推送 `elapsedSeconds` 且每次覆盖 `title = "正在聆听…"`，无法展示真实人声波形与采集进度。
   - **方案**：在 `VoxCaptureActivityAttributes.ContentState` 引入 `recordingStartedAt: Date?`（驱动系统原生 `Text(timerInterval: start...Date.distantFuture, countsDown: false)` 零推送跳秒）、5 柱归一化波形 `audioBars: [Double]` 与非敏感字数指标 `characterCount: Int`；主 App 侧通过纯 Swift 节流器 `VoxLiveActivityUpdateThrottler` 按 300ms 最小间隔合并推送音频波形与字数变化（并在窗口结束后自动尾随 flush），避免触发 ActivityKit 限流，亦不依赖 WidgetKit 中难以稳定高频运行的 `TimelineView(.animation)`。
2. **严守宪法 IV 隐私边界（绝不向 ActivityKit 传正文）**：
   - 宪法 IV 规定用户语音、实时/终稿转写与润色文本只能停留在 App 沙箱、配对 Watch 或内嵌键盘扩展 App Group 沙箱内，ActivityKit 并不在该豁免范围内。
   - **方案**：`ContentState` 及 Live Activity 通知负载彻底移除任何转写/润色/剪贴板正文片段，仅展示非敏感的阶段标题（`正在聆听` / `转写中` / `润色中` / `已复制`）、5 柱音频波形、原生计时器与字数计数（如 `已识别 12 字`、`已复制 18 字到系统剪贴板，可直接粘贴`）；正文内容严格保留在主 App 与系统剪贴板中。
3. **模式耦合与文案/进度误报**：
   - 旧实现通过中文字符串区分模式、`.completedReceipt` 统一写死 `"已存入待办"` / `"✓ 已入库"`，且非录音态在 `statusReceiptText == nil && totalSubtasks == 0` 时错误渲染 `0/1`。
   - **方案**：引入强类型枚举 `VoxCaptureIslandDestination`（`.clipboard` / `.todo`，带向后兼容解码默认值与旧中文 `mode` 字符串回退）。在 `.clipboard` 模式下，完成态明确展示「已复制」/「已复制 · N 字」；子任务进度 `completed/total` 仅在 `.todo && totalSubtasks > 0` 时渲染。
4. **iOS 平台、音频会话边界与灵动岛停留时机**：
   - iOS 不允许 App 强行永久锁定灵动岛展开态，但可在关键终态节点传入 `AlertConfiguration` 触发系统级展开横幅提示。
   - **音频边界红线**：录音启动（`.listening`）时严禁使用带系统提示音的 `AlertConfiguration`，避免把系统提示音录进麦克风或打断 `AVAudioSession`；在完成回执（`.completedReceipt`）与错误提示（`.errorAlert`）传 `AlertConfiguration`（文案仅含状态与字数，不含正文）。
   - **灵动岛收起时机**：`ActivityUIDismissalPolicy.after` 仅控制锁屏卡片保留时间，调用 `end` 会立即从灵动岛移除活动。因此 `IOSCaptureLiveActivityCoordinator` 在剪贴板完成回执 / 错误提示态下先保持活动处于完成/错误态短暂展示（默认 5 秒 / 4 秒，由 generation 守护且可被新一轮 `start` 或 `abort` 立即取消），窗口期满后再调用 `endAll(..., dismissalPolicy: .immediate)` 收起，并设置 `staleDate` 作为后台挂起兜底。
5. **后台启动竞态、串行生命周期与剪贴板直达快捷指令**：
   - `toggleQuickCaptureFromIntent(forcedMode:)` 改为 `await workspaceViewModel.startCaptureAndWait(mode: ...)`。
   - `IOSCaptureLiveActivityCoordinator` 按提交顺序串行化全部 ActivityKit 操作，并在 `await endAllExistingImmediately()` 挂起点前后校验 `generation` 与 `isListeningGenerationActive`，彻底杜绝取消/完成后残留幽灵录音卡片。
   - 新增 `CancelCaptureIntent: AudioRecordingIntent`，并在 `VoxPocketApp.init` 注入 `CancelCaptureIntent.performHandler` 与 `TodoIslandActionIntent.performHandler`。
   - 保留 `StartRecordingIntent` 既有行为，新增 `DictateToClipboardIntent: AudioRecordingIntent`（注册为 `VoxPocketShortcuts` 第 2 条 `AppShortcut`），强制以 `.text`（剪贴板）模式启停且不覆盖全局默认偏好。

---

## 2. 分层改动清单（严守宪法 II 依赖方向）

| Layer | 文件 | 职责与改动 |
|---|---|---|
| `VoxPresentation` (`WidgetUI`) | `Packages/VoxPresentation/Sources/WidgetUI/VoxCaptureLiveActivityModel.swift`（新增，跨平台可单测） | 定义 `VoxCaptureIslandDestination`、`VoxCaptureIslandDisplayMapper`（纯函数：阶段标题、Compact Trailing 短标签、子任务进度可见性、状态与字数文案、5 柱波形归一化、`.text` vs `.todo` 文案区分与 `0/1` 防护）。 |
| `VoxPresentation` (`WidgetUI`) | `Packages/VoxPresentation/Sources/WidgetUI/VoxCaptureLiveActivity.swift` | 升级 `ContentState`（向后兼容 `Codable`/`Hashable`/`Sendable`：`destination`、`recordingStartedAt`、`audioBars`、`characterCount`，不含任何转写正文）；重构 Compact / Expanded / Lock Screen 视图；新增 `CancelCaptureIntent`。 |
| `VoxPresentation` (`UIShared`) | `Packages/VoxPresentation/Sources/UIShared/Models/VoxLiveActivityUpdateThrottler.swift`（新增） | 纯 Swift 节流与 5 柱平滑波形采样器（300ms 最小间隔，波形与字数变更去重 + 尾随 flush，不保留原文）。 |
| `VoxPresentation` (`UIShared`) | `Packages/VoxPresentation/Sources/UIShared/ViewModels/VoxWorkspaceViewModel.swift` | 新增 `startCaptureAndWait(mode:)`；接入 `VoxLiveActivityUpdateThrottler` 推送录音波形与非敏感字数进度；区分用户主动取消（`captureAborted`）与空语音/失败（`captureFailed` -> `.errorAlert`）；完成回执仅传 `characterCount`。 |
| `VoxPocketApp` | `VoxPocket/VoxPocket/IOSCaptureLiveActivityCoordinator.swift`（新增） | 串行 + generation 校验的 ActivityKit 生命周期协调器，隔离平台客户端便于单测；管理剪贴板回执/错误提示的灵动岛短暂保留窗口与取消语义。 |
| `VoxPocketApp` | `VoxPocket/VoxPocket/Intents/StartRecordingIntent.swift` | 保留 `StartRecordingIntent`，新增 `DictateToClipboardIntent`（强制 `.text` 模式）并注册到 `VoxPocketShortcuts`。 |
| `VoxPocketApp` | `VoxPocket/VoxPocket/VoxPocketApp.swift` | 注入 `CancelCaptureIntent.performHandler` 与 `TodoIslandActionIntent.performHandler`。 |
| `VoxPocketApp` | `VoxPocket/VoxPocket/ServiceContainer.swift` | `toggleQuickCaptureFromIntent(forcedMode:)` 支持模式覆盖并 `await startCaptureAndWait(mode:)`；通过 `IOSCaptureLiveActivityCoordinator` 转发全部 Live Activity 生命周期事件。 |
| Tests | `WidgetUITests.swift`、`VoxLiveActivityPipelineTests.swift`、`IOSCaptureLiveActivityCoordinatorTests.swift`、`VoxPocketTests.swift` | 覆盖模型编解码兼容、`.text`/`.todo` 展示映射、`0/1` 回归、无正文隐私边界、波形与字数节流/尾随 flush、异步清理竞态、灵动岛短暂回执窗口、`.errorAlert` 路径、`CancelCaptureIntent` 与 `DictateToClipboardIntent`。 |

---

## 3. 宪法红线核查

- **宪法 I（不可变性）**：`ContentState`、波形采样与展示映射均为值类型纯计算。
- **宪法 II（层方向）**：`WidgetUI` 零外部/下层依赖；`UIShared` 不反向依赖 App 壳；`VoxPocketApp` 仅做组装与 ActivityKit 平台接线。
- **宪法 III（并发安全）**：ViewModel、Coordinator 与 Intent `perform` 全量 `@MainActor`，无主线程阻塞，符合 Swift 6.2 strict concurrency。
- **宪法 IV（隐私红线）**：转写/精炼/剪贴板正文严格停留在主 App 沙箱与系统剪贴板内，不进入日志、遥测或 ActivityKit `ContentState`（ActivityKit 仅传递计时、波形、阶段与字数等指标）。
- **宪法 V（密钥卫生）**：不触碰凭据或私有配置。

---

## 4. 验证门禁

1. `scripts/verify` 与 `scripts/verify --policy`
2. `cd VoxPocket && xcodegen generate --spec project.yml` + iOS generic build 与 iOS Simulator `build-for-testing`
3. 推送分支并确认 GitHub CI 全部必需 checks（含 `codex-review`、`App target`、`App unit tests`、`App unit tests (iOS)`、`SPM *`、`Lint & policy`）全绿后合入 `main`。

# iPhone 灵动岛实时录音 UI 与快捷剪贴板体验优化（Phase 1）

- **日期**：2026-12-19
- **状态**：实施计划（Phase 1）
- **目标**：打通 iPhone 上「Action Button / 快捷方式 / Widget / 控制中心 -> 灵动岛实时录音可视化与转写预览 -> AI 转写/润色 -> 复制到剪贴板」完整闭环，并修复现有灵动岛的 `0/1` 误显、`.text` 文案误报为待办、后台启动竞态与冷启动 Intent 丢失等问题。

---

## 1. 问题诊断与设计原则

1. **实时感不足与掉帧**：
   - 旧实现每秒由 `VoxWorkspaceViewModel.startElapsedTimer()` 手动推送 `elapsedSeconds` 且每次覆盖 `title = "正在聆听…"`，无法展示真实人声波形与流式转写。
   - **方案**：在 `VoxCaptureActivityAttributes.ContentState` 引入 `recordingStartedAt: Date?`（驱动系统原生 `Text(timerInterval: start...Date.distantFuture, countsDown: false)` 零推送跳秒）、5 柱归一化波形 `audioBars: [Double]` 与截断实时预览 `livePreviewText: String?`；主 App 侧通过纯 Swift 节流器 `VoxCaptureLiveActivityThrottler` 按 300ms 最小间隔合并推送音频波形与文本变化，避免触发 ActivityKit 限流，亦不依赖 WidgetKit 中难以稳定高频运行的 `TimelineView(.animation)`。
2. **模式耦合与文案/进度误报**：
   - 旧实现通过中文字符串区分模式、`.completedReceipt` 统一写死 `"已存入待办"` / `"✓ 已入库"`，且非录音态在 `statusReceiptText == nil && totalSubtasks == 0` 时错误渲染 `0/1`。
   - **方案**：引入强类型枚举 `VoxCaptureIslandDestination`（`.clipboard` / `.todo`，带向后兼容解码默认值与旧中文 `mode` 字符串回退）。在 `.clipboard` 模式下，完成态明确展示「已复制」/「已复制到剪贴板」及已复制内容摘要；子任务进度 `completed/total` 仅在 `.todo && totalSubtasks > 0` 时渲染。
3. **iOS 平台与音频会话边界**：
   - iOS 不允许 App 强行永久锁定灵动岛展开态，但可在关键终态节点传入 `AlertConfiguration` 触发系统级展开横幅提示。
   - **音频边界红线**：录音启动（`.listening`）时严禁使用带系统提示音的 `AlertConfiguration`，避免把系统提示音录进麦克风或打断 `AVAudioSession`；优先在完成回执（`.completedReceipt`）与错误提示（`.errorAlert`）传 `AlertConfiguration`，开始态依靠高辨识度 Compact 脉冲指示 + 原生计时器 + Expanded/锁屏完整波形与取消/完成按钮呈现。
4. **后台启动竞态、取消入口与剪贴板直达快捷指令**：
   - 旧 `toggleQuickCaptureFromIntent()` 调用 fire-and-forget 的 `startCapture(mode:)`，`AudioRecordingIntent.perform()` 可能在音频会话真正就绪前返回。改为 `await workspaceViewModel.startCaptureAndWait(mode: ...)`。
   - 新增 `CancelCaptureIntent: AudioRecordingIntent`（灵动岛展开态/锁屏一键取消误触录音），并在 `VoxPocketApp.init` 同步注入 `CancelCaptureIntent.performHandler` 与此前遗漏的 `TodoIslandActionIntent.performHandler`。
   - 保留 `StartRecordingIntent` 既有行为，新增 `DictateToClipboardIntent: AudioRecordingIntent`（注册为 `VoxPocketShortcuts` 第 2 条 `AppShortcut`），强制以 `.text`（剪贴板）模式启停并写入 `UIPasteboard.general.string`。
5. **激活 `.errorAlert` 态与可靠收起策略**：
   - 录音为空或转写/润色失败时，不再静默 `.immediate` 销毁灵动岛，而是更新为 `.errorAlert`（如「未检测到语音」）并伴随 `AlertConfiguration`，通过 `.after(Date().addingTimeInterval(...))` dismissalPolicy 优雅收起，避免后台 `Task.sleep` 被系统挂起导致灵动岛僵死。

---

## 2. 分层改动清单（严守宪法 II 依赖方向）

| Layer | 文件 | 职责与改动 |
|---|---|---|
| `VoxPresentation` (`WidgetUI`) | `Packages/VoxPresentation/Sources/WidgetUI/VoxCaptureLiveActivityModel.swift`（新增，跨平台可单测） | 定义 `VoxCaptureIslandDestination`、`VoxCaptureIslandDisplayMapper`（纯函数：阶段标题、Compact Trailing 短标签、子任务进度可见性、预览/摘要截断、5 柱波形归一化、`.text` vs `.todo` 文案区分与 `0/1` 防护），可在 macOS `swift test` 下完整单测。 |
| `VoxPresentation` (`WidgetUI`) | `Packages/VoxPresentation/Sources/WidgetUI/VoxCaptureLiveActivity.swift` | 升级 `ContentState`（向后兼容 `Codable`/`Hashable`/`Sendable`：`destination`、`recordingStartedAt`、`audioBars`、`livePreviewText`）；重构 Compact / Expanded / Lock Screen 视图（红点/波形缩略、原生 `Text(timerInterval:)`、5 柱动态波形、实时转写预览、取消+完成按钮、修复 `0/1` 与剪贴板文案）；新增 `CancelCaptureIntent`。 |
| `VoxPresentation` (`UIShared`) | `Packages/VoxPresentation/Sources/UIShared/Models/VoxLiveActivityUpdateThrottler.swift`（新增） | 纯 Swift 节流与 5 柱平滑波形采样器（250–350ms 最小间隔，电平量化与文本变更去重，不含任何日志/遥测）。 |
| `VoxPresentation` (`UIShared`) | `Packages/VoxPresentation/Sources/UIShared/ViewModels/VoxWorkspaceViewModel.swift` | 新增 `startCaptureAndWait(mode:)`；接入 `VoxLiveActivityUpdateThrottler` 推送录音波形与实时转写/流式润色预览；区分用户主动取消（`captureAborted`）与空语音/失败（`captureFailed` -> `.errorAlert`）；完成回执附带 `previewText`（绝不写日志）。 |
| `VoxPocketApp` | `VoxPocket/VoxPocket/Intents/StartRecordingIntent.swift` | 保留 `StartRecordingIntent`，新增 `DictateToClipboardIntent`（强制 `.text` 模式）并注册到 `VoxPocketShortcuts`。 |
| `VoxPocketApp` | `VoxPocket/VoxPocket/VoxPocketApp.swift` | 注入 `CancelCaptureIntent.performHandler` 与 `TodoIslandActionIntent.performHandler`。 |
| `VoxPocketApp` | `VoxPocket/VoxPocket/ServiceContainer.swift` | `toggleQuickCaptureFromIntent(forcedMode:)` 支持模式覆盖并 `await startCaptureAndWait(mode:)`；重构 `*IOSCaptureLiveActivity*`：启动前清理残留旧 Activity、维护活跃状态、接入波形/预览节流更新、完成态 `.after(+6s)` 与 `AlertConfiguration`、错误态 `.errorAlert` + `.after(+4s)` 与 `AlertConfiguration`。 |
| Tests | `WidgetUITests.swift`、`VoxLiveActivityPipelineTests.swift`（新增）、`VoxWorkspaceContractTests.swift`、`VoxPocketTests.swift` | 覆盖模型编解码兼容、`.text`/`.todo` 展示映射、`0/1` 回归、波形与节流策略、`.errorAlert` 路径、`CancelCaptureIntent`、`DictateToClipboardIntent` 与 `toggleQuickCaptureFromIntent(forcedMode:)`。 |

---

## 3. 宪法红线核查

- **宪法 I（不可变性）**：`ContentState`、波形采样与展示映射均为值类型纯计算。
- **宪法 II（层方向）**：`WidgetUI` 零外部/下层依赖；`UIShared` 不反向依赖 App 壳；`VoxPocketApp` 仅做组装与 ActivityKit 平台接线。
- **宪法 III（并发安全）**：ViewModel 与 Intent `perform` 全量 `@MainActor`，无主线程阻塞，符合 Swift 6.2 strict concurrency。
- **宪法 IV（隐私红线）**：`livePreviewText` / 转写 / 润色文本仅在内存态传给本地 UI 与本地 Live Activity，严禁写入任何日志或遥测字段，通过 `no_transcript_in_logs` 检查。
- **宪法 V（密钥卫生）**：不触碰凭据或私有配置。

---

## 4. 验证门禁

1. `scripts/verify` 与 `scripts/verify --policy`
2. `scripts/verify --app-unit-tests` 与 `scripts/verify --app-unit-tests-ios`
3. `cd VoxPocket && xcodegen generate --spec project.yml` + iOS generic `xcodebuild`
4. `ruby scripts/tests/test_testflight_packaging.rb`
5. 推送分支并开 PR，监控 GitHub CI 必需 checks（含 `codex-review`）全部绿灯后执行 squash merge。

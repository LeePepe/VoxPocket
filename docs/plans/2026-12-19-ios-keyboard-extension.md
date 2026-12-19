# iPhone 自定义语音键盘扩展（Custom Keyboard Extension · Phase 2）设计方案

Last-Reviewed: 2026-12-19

## 1. 目标与范围

实现 `VoxPocketKeyboardExtension`（`com.leepepe.voxpocket.keyboard`），让用户在微信、备忘录、Safari 等任意第三方 iOS App 中切换到 VoxPocket 语音键盘后，以**极简纯语音面板**触发录音、查看实时转写/润色状态，并通过 `textDocumentProxy.insertText(...)` 直接把最终文本上屏至当前输入框光标处。

## 2. 架构与层边界（遵循宪法 I–VI）

```
VoxPocketKeyboardExtension (VoxPocketKeyboard/**)   ← 薄 UI 壳（~48MB 内存限制）
  └─▶ KeyboardIPC (Packages/VoxInfrastructure)      ← 零重依赖：仅依赖 Foundation / Darwin CoreFoundation

VoxPocket (VoxPocket/VoxPocket/**)                  ← 主 App 壳：薄接线 KeyboardBridgeHostCoordinator + IOSKeyboardWarmAudioSessionManager
  ├─▶ KeyboardIPC (Packages/VoxInfrastructure)      ← actor KeyboardIPCStore + 非续期 deliveryCreatedAt TTL
  ├─▶ UseCases (Packages/VoxApplication)            ← DeepLinkAction.keyboardSession + DefaultKeyboardBridgeUseCase（按 captureID 授权/状态机/TTL 清理）
  └─▶ UIShared (Packages/VoxPresentation)           ← VoxWorkspaceViewModel + 设置引导
```

- **宪法 I（不可变值类型）**：`KeyboardBridgeSnapshot`、`KeyboardBridgeCommand`、`KeyboardBridgeConstants`、`KeyboardSessionAction` 全部为不可变 `struct`/`enum` + `Codable, Equatable, Sendable`。
- **宪法 II（单向依赖与轻量化）**：`KeyboardIPC` 作为 `Packages/VoxInfrastructure` 的独立轻量 target（dependencies 为空，**不依赖** `VoxKit`、`WhisperKit`、`LokiKit`、`VoxPresentation`），因此 `VoxPocketKeyboardExtension` 链接体积与常驻内存极小，避免超过 iOS Keyboard Extension ~48MB 内存限制。
- **宪法 III（并发安全）**：`DarwinNotificationBridge` 使用 `Mutex<State>`（`Synchronization`）守护回调注册表，所有 UI / Coordinator 为 `@MainActor`，磁盘读写通过轻量原子文件并在非阻塞路径上处理。
- **宪法 IV（隐私红线）**：
  - 绝不向任何日志或遥测打印 `previewText`、`finalText`、`transcript`、`refined`、`displayText` 或音频数据。
  - `config.private.json` 与所有模型凭据严格留在主 App 沙箱；键盘扩展只通过 App Group 接收状态快照与已交付文本。
  - 最终交付文本在键盘消费 `ackDelivery(deliveryID)` 或超过 TTL（默认 120s）后立即从 App Group 快照中清除。
- **宪法 V / VI（边界校验）**：快照与命令 JSON 读写校验 schema 版本、数组长度与字段上限，解码异常 fail-safe 回退为 `.idle` 或忽略，不崩溃。

## 3. 跨进程 IPC 与双层保活状态机

### 3.1 常量与 App Group
- App Group：`group.com.leepepe.voxpocket`（统一定义在 `KeyboardBridgeConstants.appGroupIdentifier`）
- 共享目录：`<AppGroupContainer>/KeyboardBridge/`（单测可注入任意临时目录 URL）
- 共享文件（均用 `.atomic` 写入）：
  - `snapshot.json`：主 App → 键盘（状态、5 柱音频电平、预览文本、待上屏文本、`deliveryID`、`hostHeartbeatAt`、`updatedAt`）
  - `command.json`：键盘 → 主 App（`id`、`kind`、`sentAt`）
- Darwin Notifications：
  - `com.leepepe.voxpocket.keyboard.stateChanged`（主 App → 键盘）
  - `com.leepepe.voxpocket.keyboard.command`（键盘 → 主 App）

### 3.2 幂等消费协议
- 主 App 完成 `.text` 捕获（包括键盘触发与 Action Button / 灵动岛触发的 `.text` 捕获）后，生成新的 `deliveryID = UUID()`，写入 `phase = .readyToInsert` 与 `finalText`，并发送 `stateChanged`。
- 键盘收到 `phase == .readyToInsert` 且 `deliveryID != lastConsumedDeliveryID` 且 `finalText` 非空时：
  1. 调用 `textDocumentProxy.insertText(finalText)`；
  2. 记录 `lastConsumedDeliveryID = deliveryID`；
  3. 立即发送 `ackDelivery(deliveryID)` 给主 App，并在键盘 UI 短时展示「✓ 已直接输入」；
  4. 主 App 收到 `ackDelivery` 后，将快照清回 `.idle` 并清空 `finalText` / `previewText`（保护隐私）。

### 3.3 双层开麦策略
1. **已保活（零跳转无缝开麦）**：
   - 键盘点击录音时，先检查 `snapshot.hostHeartbeatAt` 是否新鲜（≤ 8s）或发送 `ping` 等待 ≤ 300ms 内的心跳刷新；
   - 主 App 响应后，键盘直接发 `startRecording`，主 App 在后台音频保活会话上立即调用 `startCapture(mode: .text)` 并实时同步状态与 5 柱波形；
   - 再次点击发送 `stopRecording`，主 App 完成 ASR + 润色并写回 `readyToInsert`，键盘直接 `insertText` 上屏。
2. **未保活 / 冷启动（首跳主 App 建连）**：
   - 若 ping 超时（> 300ms 无响应），键盘通过 `UIResponder` 链安全调用 `openURL(voxpocket://keyboardSession?action=start)` 唤起主 App；
   - 主 App 的 `DeepLinkRouter` 解析为 `.keyboardSession(.start)`，`KeyboardBridgeHostCoordinator` 激活后台保活音频会话（默认 10 分钟无操作自动释放省电）、启动 `.text` 录音、刷新心跳，并在主 App 顶部展示醒目引导横幅：「键盘语音会话已开启，请点左上角返回原 App 继续」。

## 4. 工程、Entitlements 与 Fastlane 签名配置

- `VoxPocket/project.yml`：
  - 主 App 新增 iOS 条件化 entitlements（`CODE_SIGN_ENTITLEMENTS[sdk=iphoneos*]` / `[sdk=iphonesimulator*]` -> `VoxPocket/VoxPocket-iOS.entitlements`，含 `com.apple.security.application-groups: [group.com.leepepe.voxpocket]`），保留 macOS 原有 `ENABLE_APP_SANDBOX` / `ENABLE_INCOMING_NETWORK_CONNECTIONS` 构建设置链路，零破坏 macOS build。
  - 新增 `VoxPocketKeyboardExtension` target（`type: app-extension`, `platform: iOS`, `com.leepepe.voxpocket.keyboard`），仅在 `VoxPocket` 依赖中以 `platformFilter: iOS` 挂载，不进入 `VoxPocket` scheme 的直接 `build.targets`。
  - Release 签名采用 `Manual` + `Apple Distribution` + `$(VOXPOCKET_KEYBOARD_PROFILE_SPECIFIER)`。
- `fastlane/Fastfile` & `scripts/tests/test_testflight_packaging.rb` & `scripts/tests/test_watch_signing.py`：
  - 增加 `KEYBOARD_IDENTIFIER = "com.leepepe.voxpocket.keyboard"`、`VOXPOCKET_KEYBOARD_PROFILE_SPECIFIER` 映射与幂等 Bundle ID 注册，保证 Ruby / Python 打包测试全绿。
- `VoxPocket/tech-context.md` 与 `Packages/VoxInfrastructure/tech-context.md`：
  - `VoxPocket/tech-context.md` 的 `owns:` 增加 `VoxPocketKeyboard/**`。
  - `Packages/VoxInfrastructure/tech-context.md` 的 `roles:` 与 `targets:` 增加 `KeyboardIPC`。

## 5. 测试与验收门禁

1. `KeyboardIPCTests`（`Packages/VoxInfrastructure`）：快照/命令原子读写、损坏文件安全降级、TTL 清理、幂等消费防重复插入、心跳新鲜度判断、电平归一化。
2. `UseCasesTests`（`Packages/VoxApplication`）：`DeepLinkRouter` 解析 `voxpocket://keyboardSession?action=start|warm` 与既有路由回归。
3. `VoxPocketTests`（App unit tests，macOS + iOS Simulator）：`KeyboardBridgeHostCoordinator` 收到 `ping`/`startRecording`/`stopRecording`/`cancelRecording`/`ackDelivery` 状态流转与交付幂等清理。
4. 门禁全绿：`scripts/verify`、`scripts/verify --app-unit-tests`、`scripts/verify --app-unit-tests-ios`、`xcodebuild` iOS generic + macOS build、`ruby scripts/tests/test_testflight_packaging.rb`。

## 6. Independent Review Record

- **Reviewer check**: Verified against Constitution I–VI, layer direction (`KeyboardIPC` zero-heavy-dep target in `VoxInfrastructure`), macOS build isolation (`platformFilter: iOS` + SDK-conditional iOS entitlements so macOS keeps `ENABLE_INCOMING_NETWORK_CONNECTIONS` auto-entitlements), privacy redline (no transcript/finalText logging, post-ack snapshot purge), and `scripts/tests/test_testflight_packaging.rb` / `test_watch_signing.py` signing invariants.
- **Status**: `APPROVED` (0 CRITICAL, 0 MEDIUM findings).

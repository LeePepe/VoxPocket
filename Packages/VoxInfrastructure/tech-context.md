---
layer: VoxInfrastructure
role: SDK 桥接 · 持久化 · 平台适配 · 偏好 —— 宿主适配层
owns: [Packages/VoxInfrastructure/**]
depends_on: [VoxDomain]
gate: {build: "swift build --package-path Packages/VoxInfrastructure --explicit-target-dependency-import-check error", test: "swift test --package-path Packages/VoxInfrastructure --explicit-target-dependency-import-check error"}
red_lines:
  - 只能依赖 VoxDomain(+ 外部 LokiKit、VoxKit);禁止 import VoxApplication/VoxPresentation(宪法 II)
  - API key/secret 优先来自环境变量;已配置云端凭据(含 Azure/Volcengine)可读取受保护沙箱私密配置或经 App 壳注入设备本地 Keychain 凭据,不进源码/UserDefaults/App Group/日志/安装包,启动校验(宪法 V)
  - 转写文本/音频/精炼内容/自定义词表正文禁止写入日志或遥测负载,遥测只带指标;词表仅可同步至本人 CloudKit Private DB 及经开关发往已配置 ASR/LLM(宪法 IV)
  - 端点/资源标识来自 config/env,禁止硬编码 Microsoft/Azure 标识(宪法 V)
  - 主线程禁止阻塞调用(Thread.sleep/同步 I/O);流式用 AsyncThrowingStream(宪法 III)
roles:
  Types:   [TranscriptionCoordinator, AudioCaptureService, SpeechRecognitionService, ModelLoadingObservable, MultiRecognizerTranscriber]
  Config:  [Preferences]
  Repo:    [Persistence, PlatformAdapters, KeyboardIPC]
  Service: [VoxKitBridge]
test: swift test --package-path Packages/VoxInfrastructure --explicit-target-dependency-import-check error
targets: [VoxKitBridge, Persistence, PlatformAdapters, Preferences, KeyboardIPC]
Last-Reviewed: 2026-12-20
---

# VoxInfrastructure Tech Context

## 职责
基础设施/宿主适配层。语音与 LLM 实现及其测试已迁至独立 VoxKit SDK:
- **VoxKitBridge**:typed SDK 日志/遥测到 LokiKit 的适配器、宿主凭据快照，`Combine/` 下的 App-owned 协议和 public async session 包装器，以及 `WorkflowPresetMapping.swift` 中的 Stage/iOS preset 映射、偏好绑定、转录协调器和精炼 workflow runner。
- **Persistence**:SwiftData 会话存储(`SessionRepository` / `SwiftDataSessionRepository`)。
- **PlatformAdapters**:macOS 系统集成(Clipboard / Accessibility / GlobalHotkey / ClaudeInbox),
  每个都有跨平台协议 + `MacOS*` 实现。
- **Preferences**:用户偏好,无依赖。
- **KeyboardIPC**:零重依赖的跨进程键盘扩展桥接（App Group 原子快照/指令读写、`DarwinNotificationBridge`、幂等消费状态机），供 iOS Keyboard Extension 与主 App 共同链接，不引入 `VoxKit`/`LokiKit` 以满足扩展内存上限。

## 依赖
- **仓库内**:`VoxDomain`(CoreModels/TextHistory)。
- **外部**:`LokiKit` 与 `VoxKit`(`LeePepe/VoxKit`, exact `0.2.0`)(`LeePepe/shared-telemetry`,SwiftPM 远程依赖 `exact: "0.2.0"`,遥测/日志)。
  LokiKit 与 VoxKit 不进 `depends_on`(它不在本仓库,防腐脚本只校验本地 layer)。

## 约束 / 红线投影
- **secrets**:环境变量优先；已配置云端模型凭据（含 Azure、Volcengine）可从沙箱 `config.private.json` 加载或由 App 壳从设备本地 Keychain 注入（不同步 iCloud、测试禁用真实 Keychain），安全边界见宪法 V。
- **私密配置**:Preferences 的异步加载器负责限长读取、权限/HTTPS/部署名校验和不含正文的错误；app 壳在创建服务之前加载一次。配置不进 UserDefaults，也不修改进程全局环境。
- **隐私**:遥测事件只带 duration/count/source/session_id,**绝不带内容**。
- **供应商卫生**:无硬编码 Azure/Microsoft 标识;端点走 config。

## 层内轴
`Types(Combine 协议)` ← `Config(Preferences)` ← `Repo(Persistence/PlatformAdapters)`
← `Service(VoxKitBridge)`。低角色不得 import 高角色。

## 测试注意
`swift test` 会一起编译本包所有 test target;某个 target 的既有失败会阻塞其他 target 运行
(见 `VoxPocket/tech-context.md` 的测试说明)。定位单类用 `--filter`。
`VoxKitBridgeTests` 覆盖 Combine/Loki 适配、preset 映射、偏好通知保持规则与 runner 配置失败边界；SDK golden (a)(c)
与语音/LLM 单元测试属于 VoxKit。私密基准测试只消费 public SDK API，默认跳过真实识别。

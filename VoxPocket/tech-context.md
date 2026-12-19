---
layer: VoxPocketApp
role: Xcode App 壳 —— 入口、ServiceContainer 组装、平台场景、Widget 扩展与交付配置
owns: [VoxPocket/**, VoxPocketWidget/**, VoxPocketWatch/**, VoxPocketKeyboard/**]
depends_on: [VoxDomain, VoxInfrastructure, VoxApplication, VoxPresentation, VoxNotificationKit, VoxPocketKit]
gate:
  app-python: python3 scripts/ci/run_repository_tests.py app-python --timeout 600
red_lines:
  - 只做组装与平台接线;业务逻辑放进对应 Packages layer(宪法 II)
  - 私密模型配置只在沙箱运行时读取,不进 Git、日志或安装包;只提交凭据为空的模板(宪法 V)
  - 转写/精炼文本与音频不进日志或遥测负载(宪法 IV)
  - project.yml 是 Xcode 工程的唯一事实源;改 target 配置必须同步 project.yml
  - 交付只经 TestFlight(testflight.yml);本地不自动生成、安装或替换交付 build
---

# VoxPocketApp Tech Context

## 职责
`VoxPocket/VoxPocket/`:App 入口(`VoxPocketApp`、`AppDelegate`)、`@MainActor` 单例 DI 容器
`ServiceContainer`、macOS 场景与 `WindowManager` 浮窗、启动、遥测生命周期协调与私密配置加载。
`VoxPocket/project.yml`(XcodeGen)生成 `VoxPocket.xcodeproj`;`VoxPocketWidget/` 是仅 iOS 的 Widget 扩展。

## 依赖
- **仓库内**:通过 `VoxPresentation` 的 `UIShared`/`PlatformUI`/`WidgetUI` 产品,并直接 import
  `VoxInfrastructure`(VoxKitBridge/Persistence/PlatformAdapters/Preferences)、
    `VoxApplication`(UseCases)与 `VoxDomain`(CoreModels)的模块。
- **外部**:`LokiKit` 由 SwiftPM 按 shared-telemetry 远程依赖 `exact: "0.2.0"` 解析，`VoxKit` 由 SwiftPM 按 `LeePepe/VoxKit` exact `0.1.1` 解析；
  `AppleUITesting`(`UITestingBridge`)放在仓库同级目录,CI 由 `scripts/ci/fetch-external-deps.sh` 按固定 SHA 取出。

## ServiceContainer 初始化顺序
`ServiceContainer.init()` 在主线程同步执行:Logger + 遥测 facade → preset 转录器(`LLMAppConfig.defaultPresetID`)
与各栈独立的 `RefineWorkflowRunner` → macOS 平台服务 → UseCases(Editing → Recording → Transcription → Refinement)
→ `ProxySessionUseCase` 先用 `InMemorySessionUseCase`,首帧后 `initializePersistence()` 热切到
`SwiftDataSessionUseCase` → macOS 独立的快捷录音栈(与主编辑器隔离,防状态串扰)。

`TelemetryLifecycleCoordinator` 是 app-lifetime `TelemetryService` facade。它在专用串行非主线程
executor 上惰性构造选定的 Loki/Noop provider，按 admission 顺序执行所有底层 `track`/`flush`，
并让没有中间 operation 的相邻 flush 调用加入同一个底层 flush；`LokiLogSink` 仍由独立日志路径拥有。

## 门禁
- 本地/CI `gate`:通过 root discovery CLI `app-python` (`python3 scripts/ci/run_repository_tests.py app-python --timeout 600`) 执行门禁。该 runner 对 `scripts/tests/test_*.py` 执行确定性排序与自动发现，直接运行每一个匹配的 Python 回归测试文件（包含既有的全部 8 个 baseline 回归脚本与未来新增脚本），每个文件保留 600 秒的有限外层超时，且在未发现任何测试文件或任一测试失败/超时时 fail-closed 退出非 0，防止空跑或静默遗漏，替代原先逐项手工注册的 6 项单文件命令。
- CI 额外执行 `xcodebuild` 全量构建:macOS 与 iOS generic(`App target`,required),
  以及 iOS 模拟器 build/test(`iOS simulator`,non-required)。本地不跑 xcodebuild
  (`RUN_HEAVY=1 scripts/verify` 可显式开启 macOS 构建)。
- 测试注意:`swift test` 会一起编译一个包的所有 test target,某个 target 的既有失败会阻塞其他 target;
  定位单类用 `--filter`。

Phase 2: SDKHostConfiguration injects host storage; ServiceContainer consumes VoxKit products
through the App-owned VoxKitBridge Combine wrappers. Golden routing (b) stays in App tests.

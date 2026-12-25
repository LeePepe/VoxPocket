---
layer: VoxPresentation
role: SwiftUI 视图与 ViewModel —— 展示层,驱动录音/编辑/精炼的用户界面
owns: [Packages/VoxPresentation/**]
depends_on: [VoxDomain, VoxInfrastructure, VoxApplication]
gate:
  build:
    command: "swift build --package-path Packages/VoxPresentation --explicit-target-dependency-import-check error"
    kind: build
    mode: both
  test:
    command: 'swift test --package-path Packages/VoxPresentation --explicit-target-dependency-import-check error --filter "^(UISharedTests|PlatformUITests|WidgetUITests)\."'
    kind: test
    mode: both
  test-rendering:
    command: 'swift test --package-path Packages/VoxPresentation --explicit-target-dependency-import-check error --filter "^(UISharedRenderingTests|PlatformUIRenderingTests)\."'
    kind: test
    mode: ci
red_lines:
  - 可依赖下层四包 VoxDomain/VoxInfrastructure/VoxApplication(+ 外部 LokiKit、VoxKit);除 App 组装壳外不得被任何 layer 依赖(宪法 II)
  - 所有 ViewModel 与 UI 代码 @MainActor;禁止主线程阻塞调用(宪法 III)
  - 转写/精炼文本是用户敏感数据,禁止写入日志或遥测负载(宪法 IV)
  - ViewState 契约用协议;@Published 驱动 SwiftUI,状态更新走不可变副本(宪法 I)
roles:
  Types:   [ViewStates, Models, DesignSystem]
  Runtime: [ViewModels, Snackbar]
  UI:      [Views, Components, VoxTodoPreviewHost]
test: swift test --package-path Packages/VoxPresentation --explicit-target-dependency-import-check error --filter ^(UISharedTests|PlatformUITests|WidgetUITests)\.
targets: [UIShared, PlatformUI, WidgetUI, VoxTodoPreviewHost]
---

# VoxPresentation Tech Context

## 职责
展示层。三个 target:
- **UIShared**:跨平台 ViewModel / Components / DesignSystem / ViewStates / Snackbar / Views。
  `EditorViewModel`(2.5s 静音自动停)、`ViewState` 协议、`@Published` 驱动。
- **PlatformUI**:平台特定视图(iOS/macOS),依赖 UIShared。
- **WidgetUI**:独立无依赖。

## 依赖
- **仓库内**:`VoxDomain` + `VoxInfrastructure`(VoxKitBridge/平台适配/偏好) + `VoxApplication`(UseCases)。
- **外部**:`LokiKit`(遥测) + `VoxKit`(`LeePepe/VoxKit`, exact `0.2.3`)。

## 约束 / 红线投影
- **@MainActor**:全部 ViewModel 与 UI。
- **隐私**:UI 层持有用户文本用于展示;绝不落日志/遥测。
- **状态**:`ViewState` 协议定义 view-model 契约;`@Published` 更新走不可变值。
- **阶段配色**:`DesignSystem/AtmosphereGlass.swift` 是主 UI 和快捷浮窗共用的纯颜色／位置／明暗参数模型；主窗口由 `BackgroundAtmosphere` 绘制不透明实底、光团与材质，快捷录音浮窗由 `QuickRecordingPhaseSurface` 以 macOS 26 原生 `.glassEffect(.regular, in: shape)` + 轻度可读性保护托底 + 阶段色洗绘制透明玻璃表面（减少透明度/增强对比度时回退至 `AtmosphereGlass.baseColor` 一致实底）。`QuickRecordingColors` 按系统外观派生可读前景，不强制深色；阶段色、底材和转场参数只维护一份。浮窗电平使用事件更新，不增加连续刷新时间轴。

## 层内轴
`Types(ViewStates/Models/DesignSystem)` ← `Runtime(ViewModels/Snackbar)` ← `UI(Views/Components)`。
`DesignSystem`(token,Types 角色)不得 import `Views`;`Views` 依赖 token 合法。

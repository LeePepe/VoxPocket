# VoxPocket Saber UI & 6-State Redesign Specification (`design.md`)

- **Feature ID**: `013-ios-todo-redesign`
- **Version**: `3.0 (Saber 9-Row Recipe + Clear Camellia Rose #F45B69 + 360° Full-Rim Siri BorderBeam)`
- **Upstream Spec**: `specs/013-ios-todo-redesign/spec.md`
- **Owner Approved Layer 1 Variant**: `r7/v01` (`Clear Camellia Rose #F45B69` over 90% neutral Titanium/Obsidian base + 360° clockwise constant-arc-length Siri full-rim `BorderBeam`)
- **Design Lead Skill**: `my-designer` (`L0 -> L1 -> L2`) + `design-studio`

---

## 1. Phase 0 · Saber 9-Row Prompt Recipe

- **WHAT**: Single primary job & focal P0 hierarchy per viewport — unified voice-to-artifact and Todo workspace where streaming speech (`MAI-Transcribe-2` / `GPT` / `Apple Speech`), reversible Patch checkpoints, and in-place expandable Todos coexist on a single scrollable canvas (`NavigationStack` with `BottomDock` on iOS; `NavigationSplitView` with `TopBar` and `Inspector` on macOS).
- **STYLE**: Quiet Glass. Ref A (composition/proportion): Braun TP1 tactile acoustic instrument proportions and Dieter Rams ordered grid. Ref B (texture/color): Apple Titanium Silver neutral surfaces (`#F7F8FA` / `#090A0D`) paired with Clear Camellia Rose (`#F45B69` / `#FF6B7A`, 96% brightness `+White Tint` with zero black/gray mud) and 360° full-rim clockwise Siri luminous spectrum for active recording/refining. Conflict Pre-Check: Ref A governs layout composition and spatial hierarchy while Ref B governs surface material and color tokens only; no conflict between composition vs surface/color.
- **LAYOUT**: 8pt/16pt/24pt 3-tier Gestalt spacing rhythm; platform-diverged navigation (`NavigationSplitView` and `TopBar` on macOS desktop vs `NavigationStack` and `BottomDock` on iOS mobile); scrollable canvas with L2 Card Peek preserving full Hero and card geometry (`<=40%` dead space under `default` persona).
- **TYPE**: Semantic `Headline` / `Body` / `Label` hierarchy (`type scale: 1.25`, `60ch` body measure, `line-height: 1.5`) using UI-agnostic system semantic typography (`.title2`, `.headline`, `.body`, `.footnote`, `.caption` + `.monospacedDigit()`), with explicit zero truncation and zero AABB overlap (`truncation == 0`, `overlap == 0`).
- **COLOR**: True 60-30-10 Material Separation Rule (`60:30:10`):
  - **60% Canvas** (0% accent tint): Light `#F7F8FA` (Titanium Mist White) / Dark `#090A0D` (Obsidian Carbon).
  - **30% Structure** (independent non-accent secondary material): Light `#FFFFFF` card & `#EEF0F4` elevated track with `#14151A` charcoal ink / Dark `#13151B` card & `#1D2029` elevated track with `#9499A6` stone secondary.
  - **10% Single Accent** (P0 only): Light `#F45B69` (Clear Camellia Rose, solid `#FFF0F2` pill tint) / Dark `#FF6B7A` (Luminous Camellia, solid `#2A161A` pill tint).
  - **WCAG AA Contrast**: body contrast `>= 4.5:1` (`#14151A` on `#F7F8FA` = `16.8:1`), large text contrast `>= 3.0:1` (`3.5:1` large UI/accent tokens).
- **SURFACE**: Content Layer (`Z=0`) uses solid borderless luminance tiers (`L0 Canvas -> L1 Structure -> L2 Elevated`); Functional Layer (`Z=1`) restricts Liquid Glass (`.glassEffect(.regular.interactive(), in: .capsule)`) strictly to the floating bottom capture dock and macOS notch island, plus a 360° clockwise constant-arc-length (`ds/dt = L/T`) Siri multicolor `BorderBeam` (`ismnoiet/border-beam-ios` algorithm) active only during `listening`, `transcribing`, and `refining`.
- **MOTION**: Pose and state change driven by critically damped spring (`response: 0.26, dampingFraction: 1.0`, micro-interaction timing `180ms`, reveal timing `550ms`, stagger timing `70ms`, `2 signature motions` max); high-frequency filter/tab switches run at `0ms`; respects `prefers-reduced-motion` / `accessibilityReduceMotion` by freezing perimeter beam rotation to a static luminous rim and crossfading layout changes.
- **INTERACTION**: Direct Manipulation First on the object (tap card to expand in place via `TodoExpandRevealLayout + .clipped()`, tap `[原文 #1 ⇄ Diff #2 ⇄ 精炼 #3]` checkpoint nodes directly on the transcript card, tap destination capsule in the dock to toggle `存入待办 ⇄ 复制文字`). Interactive controls declare `Default`, `Active`, and `Disabled` discoverability states.
- **CONSTRAINTS**: Local refinement and workspace unification governed by the `Preserve` boundary list below, Negative DOM/View Assertions, and Obsolete Test Manifest.

---

## 2. Preserve Boundary List ("Protect what already works")

- **Preserve**:
  1. `QuickRecordingIslandOutline` camera notch cutout geometry, `QuickRecordingLayout` dimensions, and `vox.quick.panel` / `vox.quick.status` / `vox.quick.cancel` accessibility identifiers in `Packages/VoxPresentation/Sources/PlatformUI/QuickRecordingView.swift`.
  2. `IOSTodoExpandableCard` persistent 2-row header (`DC-016`: Row 1 title + timestamp + chevron; Row 2 status + priority + reminder + progress ring) and `TodoExpandRevealLayout` clipped drawer in `Packages/VoxPresentation/Sources/UIShared/Views/IOSCleanSlateWorkspaceView.swift`.
  3. `RecorderButton` press/long-press gesture state machine (`RecorderGestureController`) and `vox.record.button` / `vox.stop.button` / `vox.session.list` accessibility identifiers.
  4. `MacAIOrderAutoPickupService` and `ICloudAIExecutionOrder` live status streaming in `MacOSCleanSlateWorkspaceView.swift`.

---

## 3. Categorized Atomic Dual-Variants (`Variant A/B`) & `2+1+1` (`v01..v04`) Composite Reuse

| Category | Component | `Variant A` (Selected for `v01`) | `Variant B` (Alternative) |
|---|---|---|---|
| **1. Phase Border Beam** | `VoxSiriBorderBeam` | **360° Full-Rim Constant Arc-Length Halo** (`arc = 1.0`, clockwise `.leftToRight`, warm Siri spectrum for `listening`, cool Apple Intelligence aurora for `refining`) | **Single 52% Comet Tail** (`arc = 0.52`, clockwise `.leftToRight`) |
| **2. Voice Artifact Stage** | `VoxActiveArtifactCard` | **Inline Streaming & Stephen Few 2.5s VAD Bullet Bar** (solid committed text + dashed partial text + 3-layer 2.5s auto-stop bullet bar + checkpoint pills) | **Compact Tape Header** (single-line ticker with collapsible diff tray) |
| **3. Capture Dock** | `VoxLiquidGlassCaptureDock` | **Unified Single-Row Capsule Dock** (left destination toggle `存入待办 ⇄ 复制文字` + center 5-bar waveform + right Camellia Rose record button) | **Split Dual-Pill Dock** (separate page switch button + trailing record button) |

- **Composite Screen Variants (`v01..v04` in `handoff/voxpocket-saber-states/r7`)**:
  - `v01` (Owner Selected): `VoxSiriBorderBeam (Variant A)` + `VoxActiveArtifactCard (Variant A)` + `VoxLiquidGlassCaptureDock (Variant A)` with **Clear Camellia Rose (`#F45B69`)** over `#F7F8FA` / `#090A0D`.
  - `v02`: Sunlit Peach Coral (`#FF6B57`) palette variant.
  - `v03`: Sakura Blossom (`#F06292`) palette variant.
  - `v04`: Apple Music Punch (`#FA4D56`) palette variant.

---

## 4. 4-State Async Continuity & 6-State Capture Semiotics Matrix

1. **4-State Async Continuity (`Loading != Empty != Error != Stale-While-Revalidate`)**:
   - **Initial `Loading`**: Calm inline progress indicator only when zero cached items exist (`vox.startup.loading`).
   - **True `Empty`**: `ContentUnavailableView` with clear filter-reset button (`vox.ios.filter.resetEmpty`) or voice capture prompt when `todos.isEmpty`.
   - **Actionable `Error`**: Inline recovery banner (`vox.capture.retry`) preserving 100% of captured raw transcript (`rawTranscript`) with one-tap local model retry or direct save-to-Todo.
   - **`Stale-While-Revalidate`**: Keep existing `filteredTodos` and `filteredCaptures` visible and interactive during iCloud KVS / `AIExecutionStatusReport` background sync; never wipe populated lists to flash a full-screen spinner.
2. **6-State Capture Visual Semiotics**:
   - `idle`: 360° `VoxSiriBorderBeam` inactive (`opacity = 0`, timeline paused); quiet 60-30-10 neutral canvas.
   - `listening`: 360° clockwise (`direction = +1`) Siri Warm Spectrum (`Cyan -> Violet -> Camellia Rose -> Warm Orange -> Gold`) at constant perimeter speed `v = L / 2.2s`; live dashed partial text + Stephen Few 2.5s VAD silence bullet bar.
   - `transcribing`: 360° clockwise full-spectrum fast sweep (`1.35s` lap) anchoring segment punctuation.
   - `refining`: 360° clockwise Apple Intelligence Cool Aurora Spectrum (`Mint -> Sky Cyan -> Electric Blue -> Deep Violet -> Orchid -> Blossom Pink`) with `24pt` soft inner Gaussian glow.
   - `done`: Emerald aurora confirmation pulse (`0.6s` fade out to `idle`) + deterministic receipt pill (`已存入待办` / `已复制到剪贴板`).
   - `error`: Soft coral warning rim + inline recovery strip with zero data loss.

---

## 5. 3-Column Motion Spec Table & Looping 4-Tuple

| Motion / Transition | `目的` (Purpose Verb) | `可取消性` (Mid-Flight Cancellability & Live-Velocity Catch) | `Reduce Motion 替代表现` (Non-Displacement Fallback) |
|---|---|---|---|
| **360° Siri Full-Rim BorderBeam** | `causality` — distinguishes active `listening` (warm Siri spectrum) from `refining` (cool Intelligence aurora) along true perimeter arc-length $s \in [0, L)$ | Immediately cancellable on state change; phase accumulator (`BeamClock`) adjusts speed smoothly without jumping | Pauses `TimelineView` (`paused: true`) and renders a static `0.15` phase multicolor border highlight |
| **Todo Card In-Place Expand (`TodoExpandRevealLayout`)** | `orientation` — reveals description, tag shelf, and subtasks directly inside the tapped card (`180ms` `AppTheme.snappySpring`) | Re-tapping mid-flight reverses `TodoExpandRevealLayout(progress:)` from current interpolated height | Instant `0ms` height reveal with `140ms` opacity crossfade |
| **Filter / Tab / Checkpoint Switch** | `direct-manipulation feedback` — high-frequency (`>20/day`) category and checkpoint switching | `0ms` instant state commit with zero input lockout | `0ms` instant state commit |

- **Looping Animation 4-Tuple (`VoxSiriBorderBeam` & `VoxWaveform`)**:
  - `[频率, 幅度, 持续时间, 关闭方式]`: `[0.43 Hz (2.3s per lap), 2.2pt rim + 18pt inner glow, bounded to active capture/refining session (~3–30s), immediately stops on tap stop/cancel or 2.5s VAD auto-stop]`.

---

## 6. In-App Tunable Tokens (`Expose -> Tune -> Save -> Lock in`)

| Token | Default | Min..Max Range | Locked Output |
|---|---|---|---|
| `snappySpringResponse` | `0.26` | `0.15..0.40` | `0.26s` critically damped micro-interaction spring |
| `snappySpringDamping` | `1.00` | `0.75..1.00` | `1.00` zero-bounce crisp settle |
| `siriBeamRotateDuration` | `2.30` | `1.20..4.00` | `2.30s` clockwise full-rim perimeter lap |
| `siriBeamGlowReach` | `18.0` | `8.0..28.0` | `18.0pt` Gaussian inner glow reach |
| `cardCornerRadius` | `16.0` | `12.0..24.0` | `16.0pt` continuous squircle radius |

---

## 7. Negative DOM/View Assertions

- `AtmosphereBlobFullScreenTintSoup.count == 0` (`!exists`: full-screen 5-blob saturated background wash is replaced by clean 60% `#F7F8FA`/`#090A0D` canvas in `RecorderBackdrop`, keeping ambient wash <= 0.08 in idle).
- `UnclippedMoveTopSnackbarOverlap.count == 0` (`!exists`: `.transition(.move(edge: .top))` without `.clipped()` in `SnackbarOverlayView.swift` is replaced by opacity + subtle scale transition inside a clipped container).
- `HardcodedPreviewDeviceFrame390x844.count == 0` (`!exists`: hardcoded `.frame(width: 390, height: 844)` in `IOSCleanSlateWorkspaceView.swift` `#Preview` blocks is removed).
- `CJKRoundedOrMonospacedFontDesignMisuse.count == 0` (`!exists`: `design: .rounded` and `design: .monospaced` on CJK text literals in `MeRootView.swift` and `MacOSCleanSlateWorkspaceView.swift` are replaced with semantic typography tokens + `.monospacedDigit()`).

---

## Obsolete Test Manifest

- `Packages/VoxPresentation/Tests/UISharedTests/VoxWorkspaceContractTests.swift:672` (`testIOSCleanSlateWorkspaceViewAndFourUpSwiftUIPreviewsRenderOnMacOS`): updated `RecorderBackdrop.atmosphereOpacity` assertions to match the 60-30-10 clean canvas contract (`0.03`/`0.04` idle, `0.18`/`0.14` active) while `VoxSiriBorderBeam` carries the 360° phase spectrum.
- `VoxPocket/VoxPocketUITests/VoxPocketUITests.swift:41` (`testRecordAndStopButtons`): preserved `vox.record.button`, `vox.stop.button`, and `vox.session.list` identifiers across unified workspace views.


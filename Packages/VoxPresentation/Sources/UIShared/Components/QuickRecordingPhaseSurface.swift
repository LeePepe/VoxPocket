#if os(macOS)
import SwiftUI

/// 快捷录音浮窗专用的 macOS 26 原生 Liquid Glass 阶段表面。
///
/// 与主窗口实底 `BackgroundAtmosphere` 共享同一套 `AtmosphereGlass` 阶段配色与转场节奏，
/// 但浮窗壳体移除底层 `alpha = 1.0` 实色遮挡，改由原生 `.glassEffect(.regular, in: shape)` 提供
/// 真实桌面/窗口透视折射，并在玻璃内叠加轻度可读性保护托底与半透明阶段色洗；
/// 减少透明度或增强对比度模式下回退为 `AtmosphereGlass.baseColor` 不透明实底。
@MainActor
public struct QuickRecordingPhaseSurface<GlassShape: Shape>: View {
    private let status: RecorderStatus
    private let audioLevel: Double?
    private let shape: GlassShape
    private let forceOpaqueFallback: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    public init(
        status: RecorderStatus,
        audioLevel: Double? = nil,
        shape: GlassShape,
        forceOpaqueFallback: Bool = false
    ) {
        self.status = status
        self.audioLevel = audioLevel
        self.shape = shape
        self.forceOpaqueFallback = forceOpaqueFallback
    }

    private var allowsLiquidGlass: Bool {
        !forceOpaqueFallback && AtmosphereGlass.allowsAtmosphere(
            reduceTransparency: reduceTransparency,
            increasedContrast: contrast == .increased
        )
    }

    private var breath: Double {
        guard !reduceMotion else { return 0 }
        return QuickRecordingColors.energy(status: status, audioLevel: audioLevel)
    }

    public var body: some View {
        ZStack {
            if allowsLiquidGlass {
                Color.clear
                    .glassEffect(
                        .regular.tint(QuickRecordingColors.panelGlassTint(for: status, colorScheme: colorScheme)),
                        in: shape
                    )
                shape.fill(QuickRecordingColors.panelScrim(for: colorScheme))
                AnimatableAtmosphereGlassPlate(
                    rgbVector: AtmosphereRGBVector(status: status),
                    breath: breath,
                    opacity: QuickRecordingColors.panelWashOpacity(for: colorScheme, energy: breath)
                )
                .clipShape(shape)
            } else {
                shape.fill(AtmosphereGlass.baseColor(for: colorScheme))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: AtmosphereGlass.transitionDuration), value: status)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

public extension QuickRecordingPhaseSurface where GlassShape == Rectangle {
    init(status: RecorderStatus, audioLevel: Double? = nil, forceOpaqueFallback: Bool = false) {
        self.init(status: status, audioLevel: audioLevel, shape: Rectangle(), forceOpaqueFallback: forceOpaqueFallback)
    }
}

#endif

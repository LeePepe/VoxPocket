#if os(macOS)
import SwiftUI

/// 浮窗与主 UI 共用外观和阶段色；图标按外观派生可读前景，不另建阶段色库。
public enum QuickRecordingColors {
    public static var neutrals: Neutrals { neutrals(for: .light) }
    public static var primary: PrimaryPalette { primary(for: .light) }
    public static let success = AtmosphereGlass.colors(for: .done)[0]
    public static let danger = AtmosphereGlass.colors(for: .error)[0]
    public static let transcribing = AtmosphereGlass.colors(for: .transcribing)[0]
    public static let refining = AtmosphereGlass.colors(for: .refining)[0]
    public static let transitionDuration = AtmosphereGlass.transitionDuration

    public static func neutrals(for scheme: ColorScheme) -> Neutrals {
        Neutral.slate.palette(isDark: scheme == .dark)
    }

    public static func primary(for scheme: ColorScheme) -> PrimaryPalette {
        makePrimaryPalette(seed: Theme.current(scheme).palette.accentPrimary, isDark: scheme == .dark)
    }

    public static func background(for scheme: ColorScheme) -> Color {
        AtmosphereGlass.baseColor(for: scheme)
    }

    /// 快捷浮窗原生 Liquid Glass 的轻度可读性保护托底（半透明，维持真实屏幕透视）。
    public static func panelScrim(for scheme: ColorScheme) -> Color {
        AtmosphereGlass.baseColor(for: scheme).opacity(AtmosphereGlass.panelScrimOpacity(for: scheme))
    }

    /// 快捷浮窗 Liquid Glass `.tint(...)` 的阶段柔和染色。
    public static func panelGlassTint(for status: RecorderStatus, colorScheme: ColorScheme = .light) -> Color {
        let seed = AtmosphereGlass.colors(for: status)[0]
        return seed.opacity(AtmosphereGlass.panelTintOpacity(for: colorScheme, status: status))
    }

    /// 快捷浮窗在原生 Liquid Glass 内的阶段光团色洗不透明度。
    public static func panelWashOpacity(for scheme: ColorScheme, energy: Double) -> Double {
        AtmosphereGlass.panelWashOpacity(for: scheme, energy: energy)
    }

    public static func status(_ status: RecorderStatus, colorScheme: ColorScheme = .light) -> Color {
        guard status != .idle else { return neutrals(for: colorScheme).text1 }
        let seed = AtmosphereGlass.colors(for: status)[0]
        guard colorScheme == .light else { return seed }
        let (hue, saturation, brightness) = hsbComponents(seed)
        return Color(hue: hue, saturation: min(1, saturation + 0.1), brightness: brightness * 0.45)
    }

    /// 透明 Liquid Glass 背板上的文字轻微光晕阴影，避免在纯白网页或深色 IDE 透视下字淡发虚。
    public static func textLegibilityShadow(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.38)
    }

    /// 取主 UI 的左上、色心与右上光团，缩成浮窗的横向柔光。
    public static func atmosphere(_ status: RecorderStatus) -> [Color] {
        let colors = AtmosphereGlass.colors(for: status)
        return [colors[0], colors[4], colors[1]]
    }

    public static func rim(_ status: RecorderStatus, colorScheme: ColorScheme = .light) -> [Color] {
        let colors = atmosphere(status)
        let strength = status == .idle ? 0.24 : 0.64
        let neutralStrength = colorScheme == .dark ? 0.55 : 0.72
        return [
            colors[0].opacity(strength),
            neutrals(for: colorScheme).border.opacity(neutralStrength),
            colors[2].opacity(strength),
            colors[1].opacity(strength)
        ]
    }

    public static func energy(status: RecorderStatus, audioLevel: Double?) -> Double {
        guard status == .listening, let audioLevel, audioLevel.isFinite else { return 0 }
        return min(1, max(0, audioLevel))
    }

    public static func allowsAtmosphere(reduceTransparency: Bool, increasedContrast: Bool) -> Bool {
        AtmosphereGlass.allowsAtmosphere(reduceTransparency: reduceTransparency, increasedContrast: increasedContrast)
    }
}
#endif

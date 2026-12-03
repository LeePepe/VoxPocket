import SwiftUI

/// 360° 满环顺时针恒定弧长 Siri 多彩流光边框（源自 `ismnoiet/border-beam-ios` 的 `perimeterParam` 与 `boundaryPoint(s, hs, r)` 弧长积分原理）。
///
/// - 严格按圆角矩形真实周长 $L = 4(w-2r) + 4(h-2r) + 2\pi r$ 匀速推进，彻底消除中心角速度 $d\theta/dt$ 在长边/胶囊上的忽快忽慢畸变。
/// - 全程顺时针（`.leftToRight`），通过高明度零黑灰（`+White Tint`）Siri 暖彩光谱与 Apple Intelligence 冷极光光谱区分收音与 AI 润色阶段。
/// - 尊重 `accessibilityReduceMotion`：开启减少动态效果时暂停时间轴并展示静态多彩高光边，Idle 待命态 0 GPU 消耗。
@MainActor
public struct VoxSiriBorderBeamModifier: ViewModifier {
    let status: RecorderStatus
    let cornerRadius: CGFloat
    let lineWidth: CGFloat
    let glowRadius: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var startDate = Date()

    public init(
        status: RecorderStatus,
        cornerRadius: CGFloat = 22,
        lineWidth: CGFloat = 2.2,
        glowRadius: CGFloat = 14
    ) {
        self.status = status
        self.cornerRadius = cornerRadius
        self.lineWidth = lineWidth
        self.glowRadius = glowRadius
    }

    public static func isActive(for status: RecorderStatus) -> Bool {
        switch status {
        case .listening, .transcribing, .refining, .error:
            return true
        case .idle, .done:
            return false
        }
    }

    public static func lapDuration(for status: RecorderStatus) -> TimeInterval {
        switch status {
        case .listening: return 2.3
        case .transcribing: return 1.4
        case .refining: return 2.5
        case .error: return 3.6
        case .idle, .done: return 2.8
        }
    }

    /// 100% 满明度零黑灰（+White Tint）多彩闭合环路色板
    public static func siriSpectrum(for status: RecorderStatus) -> [(r: Double, g: Double, b: Double)] {
        switch status {
        case .listening:
            // Siri 暖彩五色闭合光谱（水晶青 -> 鸢尾紫 -> 冰透山茶粉红 #F45B69 -> 晨曦珊瑚 #FF6B57 -> 暖香槟金）
            return [
                (0.00, 0.83, 1.00),
                (0.56, 0.41, 1.00),
                (0.957, 0.357, 0.412),
                (1.00, 0.42, 0.34),
                (1.00, 0.82, 0.25),
                (0.00, 0.83, 1.00)
            ]
        case .transcribing:
            // 七彩高速收束闭合光谱
            return [
                (0.22, 0.60, 1.00),
                (0.00, 0.88, 0.94),
                (0.19, 0.89, 0.56),
                (1.00, 0.83, 0.25),
                (1.00, 0.52, 0.28),
                (0.957, 0.357, 0.412),
                (0.22, 0.60, 1.00)
            ]
        case .refining:
            // Apple Intelligence 冷极光六色闭合光谱（薄荷青 -> 天空青 -> 电光蓝 -> 紫罗兰 -> 霓虹洋红 -> 樱花粉）
            return [
                (0.19, 0.91, 0.72),
                (0.00, 0.83, 1.00),
                (0.28, 0.58, 1.00),
                (0.64, 0.40, 1.00),
                (0.96, 0.36, 1.00),
                (0.96, 0.41, 0.61),
                (0.19, 0.91, 0.72)
            ]
        case .error:
            // 清透暖珀山茶警示闭合光谱
            return [
                (1.00, 0.69, 0.22),
                (0.957, 0.357, 0.412),
                (1.00, 0.28, 0.48),
                (1.00, 0.61, 0.66),
                (1.00, 0.69, 0.22)
            ]
        case .idle, .done:
            return [
                (0.13, 0.85, 0.60),
                (0.22, 0.82, 1.00),
                (0.13, 0.85, 0.60)
            ]
        }
    }

    /// 按圆角矩形真实周长 $L$ 计算弧长参数 $s \in [0, L)$ 对应的边界点坐标（与 `BorderBeam.metal` 的 `boundaryPoint` 完全一致）
    nonisolated public static func boundaryPoint(distance sRaw: CGFloat, size: CGSize, cornerRadius: CGFloat) -> CGPoint {
        let hx = size.width * 0.5
        let hy = size.height * 0.5
        let r = min(cornerRadius, min(hx, hy))
        let ihx = max(hx - r, 0)
        let ihy = max(hy - r, 0)
        let q = CGFloat.pi * r * 0.5
        let totalL = 4 * ihx + 4 * ihy + 4 * q
        guard totalL > 0.001 else { return CGPoint(x: hx, y: hy) }

        var s = sRaw - totalL * floor(sRaw / totalL)
        let cx = hx
        let cy = hy

        if s < ihy { return CGPoint(x: cx + hx, y: cy + s) }
        s -= ihy
        if s < q {
            let a = s / max(r, 0.001)
            return CGPoint(x: cx + ihx + r * cos(a), y: cy + ihy + r * sin(a))
        }
        s -= q
        if s < 2 * ihx { return CGPoint(x: cx + ihx - s, y: cy + hy) }
        s -= 2 * ihx
        if s < q {
            let a = CGFloat.pi * 0.5 + s / max(r, 0.001)
            return CGPoint(x: cx - ihx + r * cos(a), y: cy + ihy + r * sin(a))
        }
        s -= q
        if s < 2 * ihy { return CGPoint(x: cx - hx, y: cy + ihy - s) }
        s -= 2 * ihy
        if s < q {
            let a = CGFloat.pi + s / max(r, 0.001)
            return CGPoint(x: cx - ihx + r * cos(a), y: cy - ihy + r * sin(a))
        }
        s -= q
        if s < 2 * ihx { return CGPoint(x: cx - ihx + s, y: cy - hy) }
        s -= 2 * ihx
        if s < q {
            let a = CGFloat.pi * 1.5 + s / max(r, 0.001)
            return CGPoint(x: cx + ihx + r * cos(a), y: cy - ihy + r * sin(a))
        }
        s -= q
        return CGPoint(x: cx + hx, y: cy - ihy + s)
    }

    nonisolated private static func sampleColor(
        palette: [(r: Double, g: Double, b: Double)],
        t: Double,
        opacity: Double = 1.0
    ) -> Color {
        let n = palette.count
        guard n > 1 else {
            let c = palette.first ?? (1, 1, 1)
            return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: opacity)
        }
        let clamped = max(0.0, min(1.0, t)) * Double(n - 1)
        let idx = min(Int(floor(clamped)), n - 2)
        let frac = clamped - Double(idx)
        let a = palette[idx]
        let b = palette[idx + 1]
        return Color(
            .sRGB,
            red: a.r + (b.r - a.r) * frac,
            green: a.g + (b.g - a.g) * frac,
            blue: a.b + (b.b - a.b) * frac,
            opacity: opacity
        )
    }

    public func body(content: Content) -> some View {
        let active = Self.isActive(for: status)
        let duration = Self.lapDuration(for: status)
        let palette = Self.siriSpectrum(for: status)

        content.overlay {
            if active {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { timeline in
                    let elapsed = reduceMotion ? 0.15 * duration : timeline.date.timeIntervalSince(startDate)
                    // 顺时针（+1）恒定周长相位
                    let phase = elapsed / max(duration, 0.2) - floor(elapsed / max(duration, 0.2))

                    Canvas { context, size in
                        let hx = size.width * 0.5
                        let hy = size.height * 0.5
                        let r = min(cornerRadius, min(hx, hy))
                        let ihx = max(hx - r, 0)
                        let ihy = max(hy - r, 0)
                        let totalL = 4 * ihx + 4 * ihy + 2 * CGFloat.pi * r
                        guard totalL > 4 else { return }

                        // 1. 柔和向内高斯光晕球链（Screen 滤色混合，绝不发黑发脏）
                        var glowCtx = context
                        glowCtx.blendMode = .screen
                        let blobCount = 28
                        let blobAlpha = colorScheme == .dark ? 0.22 : 0.14
                        for k in 0..<blobCount {
                            let t = Double(k) / Double(blobCount)
                            let sp = CGFloat((t + phase).truncatingRemainder(dividingBy: 1.0))
                            let pt = Self.boundaryPoint(distance: sp * totalL, size: size, cornerRadius: r)
                            let color = Self.sampleColor(palette: palette, t: t, opacity: blobAlpha)
                            let rect = CGRect(
                                x: pt.x - glowRadius,
                                y: pt.y - glowRadius,
                                width: glowRadius * 2,
                                height: glowRadius * 2
                            )
                            glowCtx.fill(
                                Path(ellipseIn: rect),
                                with: .radialGradient(
                                    Gradient(colors: [color, color.opacity(0.0)]),
                                    center: pt,
                                    startRadius: 0,
                                    endRadius: glowRadius
                                )
                            )
                        }

                        // 2. 360° 满环无断点顺时针锐利流光边线
                        let segments = 56
                        for i in 0..<segments {
                            let t0 = Double(i) / Double(segments)
                            let t1 = Double(i + 1) / Double(segments)
                            let tm = (t0 + t1) * 0.5
                            let s0 = CGFloat((t0 + phase).truncatingRemainder(dividingBy: 1.0)) * totalL
                            let s1 = CGFloat((t1 + phase).truncatingRemainder(dividingBy: 1.0)) * totalL
                            let p0 = Self.boundaryPoint(distance: s0, size: size, cornerRadius: r)
                            let p1 = Self.boundaryPoint(distance: s1, size: size, cornerRadius: r)
                            var segPath = Path()
                            segPath.move(to: p0)
                            segPath.addLine(to: p1)
                            context.stroke(
                                segPath,
                                with: .color(Self.sampleColor(palette: palette, t: tm, opacity: 0.95)),
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                            )
                        }
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: active)
    }
}

public extension View {
    /// 为卡片或胶囊附加 360° 满环顺时针恒定弧长 Siri 多彩流光边框。
    func voxSiriBorderBeam(
        status: RecorderStatus,
        cornerRadius: CGFloat = 22,
        lineWidth: CGFloat = 2.2,
        glowRadius: CGFloat = 14
    ) -> some View {
        modifier(
            VoxSiriBorderBeamModifier(
                status: status,
                cornerRadius: cornerRadius,
                lineWidth: lineWidth,
                glowRadius: glowRadius
            )
        )
    }
}

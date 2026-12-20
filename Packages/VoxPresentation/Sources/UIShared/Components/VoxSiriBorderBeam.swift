import SwiftUI

private struct BeamBoundarySegment {
    let start: CGPoint
    let end: CGPoint
    let center: CGPoint?
    let radius: CGFloat
    let startAngle: CGFloat
    let angleDelta: CGFloat

    nonisolated init(start: CGPoint, end: CGPoint, center: CGPoint?, radius: CGFloat, startAngle: CGFloat, angleDelta: CGFloat) {
        self.start = start
        self.end = end
        self.center = center
        self.radius = radius
        self.startAngle = startAngle
        self.angleDelta = angleDelta
    }

    nonisolated var length: CGFloat {
        if center != nil { return abs(angleDelta) * radius }
        return hypot(end.x - start.x, end.y - start.y)
    }

    nonisolated func point(at distance: CGFloat) -> CGPoint {
        let progress = min(1, max(0, distance / max(length, 0.001)))
        if let center {
            let angle = startAngle + angleDelta * progress
            return CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
        }
        return CGPoint(x: start.x + (end.x - start.x) * progress,
                       y: start.y + (end.y - start.y) * progress)
    }
}

/// 360° 满环顺时针恒定弧长 Siri 多彩流光边框（源自 `ismnoiet/border-beam-ios` 的 `perimeterParam` 与 `boundaryPoint(s, hs, r)` 弧长积分原理）。
///
/// - 严格按圆角矩形真实周长 $L = 4(w-2r) + 4(h-2r) + 2\pi r$ 匀速推进，彻底消除中心角速度 $d\theta/dt$ 在长边/胶囊上的忽快忽慢畸变。
/// - 全程顺时针（`.leftToRight`），通过高明度零黑灰（`+White Tint`）Siri 暖彩光谱与 Apple Intelligence 冷极光光谱区分收音与 AI 润色阶段。
/// - 尊重 `accessibilityReduceMotion`：开启减少动态效果时暂停时间轴并展示静态多彩高光边，Idle 待命态 0 GPU 消耗。
@MainActor
public struct VoxSiriBorderBeamModifier: ViewModifier {
    let status: RecorderStatus
    let cornerRadius: CGFloat
    let topCornerRadius: CGFloat?
    let cameraSize: CGSize?
    let lineWidth: CGFloat
    let glowRadius: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme
    @State private var startDate = Date()

    public init(
        status: RecorderStatus,
        cornerRadius: CGFloat = 22,
        topCornerRadius: CGFloat? = nil,
        cameraSize: CGSize? = nil,
        lineWidth: CGFloat = 2.2,
        glowRadius: CGFloat = 14
    ) {
        self.status = status
        self.cornerRadius = cornerRadius
        self.topCornerRadius = topCornerRadius
        self.cameraSize = cameraSize
        self.lineWidth = lineWidth
        self.glowRadius = glowRadius
    }

    public static func isActive(
        for status: RecorderStatus,
        reduceTransparency: Bool = false,
        increasedContrast: Bool = false
    ) -> Bool {
        guard AtmosphereGlass.allowsAtmosphere(
            reduceTransparency: reduceTransparency,
            increasedContrast: increasedContrast
        ) else {
            return false
        }
        switch status {
        case .listening, .transcribing, .refining:
            return true
        case .idle, .done, .error:
            return false
        }
    }

    public static func lapDuration(for status: RecorderStatus) -> TimeInterval {
        switch status {
        case .listening: return 5.8
        case .transcribing: return 3.6
        case .refining: return 6.2
        case .error, .idle, .done: return 6.8
        }
    }

    public static func meanSpectrumColor(for status: RecorderStatus) -> (r: Double, g: Double, b: Double) {
        let stops = Array(siriSpectrum(for: status).dropLast())
        guard !stops.isEmpty else { return (0, 0, 0) }
        let count = Double(stops.count)
        let sum = stops.reduce((r: 0.0, g: 0.0, b: 0.0)) { ($0.r + $1.r, $0.g + $1.g, $0.b + $1.b) }
        return (sum.r / count, sum.g / count, sum.b / count)
    }

    /// 100% 满明度零黑灰（+White Tint）多彩闭合环路色板
    ///
    /// - 识别/录音（`.listening` / `.transcribing`）：冷色青蓝系，清透冷静，一眼可辨正在收音/识别；
    /// - 修改/润色（`.refining`）：暖金/紫罗兰/山茶粉红系，与冷色识别阶段形成鲜明冷暖区分。
    public static func siriSpectrum(for status: RecorderStatus) -> [(r: Double, g: Double, b: Double)] {
        switch status {
        case .listening:
            // 识别/录音：清透青蓝五色闭合光谱（水晶青 -> 天空蓝 -> 冰湖青 -> 薄荷碧 -> 钴蓝）
            return [
                (0.00, 0.84, 0.92),
                (0.14, 0.68, 1.00),
                (0.06, 0.80, 0.84),
                (0.16, 0.88, 0.74),
                (0.24, 0.62, 0.98),
                (0.00, 0.84, 0.92)
            ]
        case .transcribing:
            // 识别收尾：深邃靛蓝/冰青闭合光谱（与录音同属冷色识别系，略提明度与速率表示收束）
            return [
                (0.18, 0.56, 1.00),
                (0.00, 0.86, 0.96),
                (0.32, 0.52, 1.00),
                (0.10, 0.76, 0.98),
                (0.24, 0.48, 0.98),
                (0.18, 0.56, 1.00)
            ]
        case .refining:
            // 修改/润色：紫罗兰 → 霓虹洋红 → 珊瑚琥珀金六色闭合光谱（与冷青蓝识别阶段一眼区分）
            return [
                (0.76, 0.36, 1.00),
                (0.96, 0.36, 0.84),
                (0.98, 0.42, 0.48),
                (1.00, 0.66, 0.24),
                (0.96, 0.46, 0.64),
                (0.64, 0.38, 1.00),
                (0.76, 0.36, 1.00)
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
        boundaryPoint(
            distance: sRaw,
            size: size,
            cornerRadius: cornerRadius,
            topCornerRadius: nil,
            cameraSize: nil
        )
    }

    nonisolated public static func boundaryPoint(
        distance sRaw: CGFloat,
        size: CGSize,
        cornerRadius: CGFloat,
        topCornerRadius: CGFloat?,
        cameraSize: CGSize?
    ) -> CGPoint {
        let radius = max(0, min(cornerRadius, min(size.width, size.height) * 0.5))
        let topRadius = max(0, min(topCornerRadius ?? radius, min(size.width, size.height) * 0.5))
        let segments = boundarySegments(size: size, cornerRadius: radius, topCornerRadius: topRadius, cameraSize: cameraSize)
        let totalLength = segments.reduce(0) { $0 + $1.length }
        guard totalLength > 0.001 else { return CGPoint(x: size.width * 0.5, y: size.height * 0.5) }

        return boundaryPoint(distance: sRaw, segments: segments, totalLength: totalLength)
    }

    nonisolated private static func boundaryPoint(
        distance sRaw: CGFloat,
        segments: [BeamBoundarySegment],
        totalLength: CGFloat
    ) -> CGPoint {
        guard totalLength > 0.001, let first = segments.first else { return .zero }
        let distance = sRaw - totalLength * floor(sRaw / totalLength)
        var remainingDistance = distance
        for segment in segments {
            if remainingDistance < segment.length { return segment.point(at: remainingDistance) }
            remainingDistance -= segment.length
        }
        return first.start
    }

    nonisolated static func boundarySubpathPoints(
        from startDistance: CGFloat,
        to endDistance: CGFloat,
        size: CGSize,
        cornerRadius: CGFloat,
        topCornerRadius: CGFloat? = nil,
        cameraSize: CGSize? = nil,
        subdivisions: Int = 3
    ) -> [CGPoint] {
        let segments = boundarySegments(
            size: size,
            cornerRadius: cornerRadius,
            topCornerRadius: topCornerRadius ?? cornerRadius,
            cameraSize: cameraSize
        )
        let totalLength = segments.reduce(0) { $0 + $1.length }
        return boundarySubpathPoints(
            from: startDistance,
            to: endDistance,
            segments: segments,
            totalLength: totalLength,
            subdivisions: subdivisions
        )
    }

    nonisolated private static func boundarySubpathPoints(
        from startDistance: CGFloat,
        to endDistance: CGFloat,
        segments: [BeamBoundarySegment],
        totalLength: CGFloat,
        subdivisions: Int
    ) -> [CGPoint] {
        guard totalLength > 0.001, !segments.isEmpty else { return [] }
        let steps = max(1, subdivisions)
        return (0...steps).map { step in
            let progress = CGFloat(step) / CGFloat(steps)
            let distance = startDistance + (endDistance - startDistance) * progress
            return boundaryPoint(distance: distance, segments: segments, totalLength: totalLength)
        }
    }

    nonisolated private static func boundarySubpath(
        from startDistance: CGFloat,
        to endDistance: CGFloat,
        segments: [BeamBoundarySegment],
        totalLength: CGFloat,
        subdivisions: Int
    ) -> Path {
        let points = boundarySubpathPoints(
            from: startDistance,
            to: endDistance,
            segments: segments,
            totalLength: totalLength,
            subdivisions: subdivisions
        )
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        for point in points.dropFirst() {
            path.addLine(to: point)
        }
        return path
    }

    nonisolated private static func boundaryPath(segments: [BeamBoundarySegment]) -> Path {
        var path = Path()
        guard let first = segments.first else { return path }
        path.move(to: first.start)
        for segment in segments {
            let steps = segment.center == nil ? 1 : max(1, Int(ceil(abs(segment.angleDelta) / (.pi / 64))))
            for step in 1...steps {
                path.addLine(to: segment.point(at: segment.length * CGFloat(step) / CGFloat(steps)))
            }
        }
        path.closeSubpath()
        return path
    }

    nonisolated public static func boundaryLength(
        size: CGSize,
        cornerRadius: CGFloat,
        topCornerRadius: CGFloat? = nil,
        cameraSize: CGSize? = nil
    ) -> CGFloat {
        boundarySegments(
            size: size,
            cornerRadius: cornerRadius,
            topCornerRadius: topCornerRadius ?? cornerRadius,
            cameraSize: cameraSize
        ).reduce(0) { $0 + $1.length }
    }

    nonisolated private static func boundarySegments(
        size: CGSize,
        cornerRadius: CGFloat,
        topCornerRadius: CGFloat,
        cameraSize: CGSize?
    ) -> [BeamBoundarySegment] {
        let width = max(0, size.width)
        let height = max(0, size.height)
        let radius = max(0, min(cornerRadius, min(width, height) * 0.5))
        let topRadius = max(0, min(topCornerRadius, min(width, height) * 0.5))
        guard width > 0, height > 0 else { return [] }

        var segments: [BeamBoundarySegment] = []
        func line(_ start: CGPoint, _ end: CGPoint) {
            segments.append(BeamBoundarySegment(start: start, end: end, center: nil, radius: 0, startAngle: 0, angleDelta: 0))
        }
        func arc(_ center: CGPoint, _ arcRadius: CGFloat, _ startAngle: CGFloat, _ angleDelta: CGFloat) {
            guard arcRadius > 0 else { return }
            let start = CGPoint(x: center.x + arcRadius * cos(startAngle), y: center.y + arcRadius * sin(startAngle))
            let endAngle = startAngle + angleDelta
            let end = CGPoint(x: center.x + arcRadius * cos(endAngle), y: center.y + arcRadius * sin(endAngle))
            segments.append(BeamBoundarySegment(start: start, end: end, center: center, radius: arcRadius,
                                                startAngle: startAngle, angleDelta: angleDelta))
        }

        let cameraWidth = max(0, min(cameraSize?.width ?? 0, width))
        let cameraHeight = max(0, min(cameraSize?.height ?? 0, height))
        let notchLeft = (width - cameraWidth) * 0.5
        let notchRight = notchLeft + cameraWidth
        let notchRadius = min(12, min(cameraWidth * 0.5, cameraHeight))

        line(CGPoint(x: width, y: height * 0.5), CGPoint(x: width, y: height - radius))
        if radius > 0 {
            arc(CGPoint(x: width - radius, y: height - radius), radius, 0, .pi * 0.5)
        }
        line(CGPoint(x: width - radius, y: height), CGPoint(x: radius, y: height))
        if radius > 0 {
            arc(CGPoint(x: radius, y: height - radius), radius, .pi * 0.5, .pi * 0.5)
        }
        line(CGPoint(x: 0, y: height - radius), CGPoint(x: 0, y: topRadius))
        if topRadius > 0 {
            arc(CGPoint(x: topRadius, y: topRadius), topRadius, .pi, .pi * 0.5)
        }
        if cameraHeight > 0, cameraWidth > 0 {
            // 刘海两翼、垂直墙体及底部圆角与外侧轮廓组成一条连续边界。
            line(CGPoint(x: topRadius, y: 0), CGPoint(x: notchLeft, y: 0))
            line(CGPoint(x: notchLeft, y: 0), CGPoint(x: notchLeft, y: cameraHeight - notchRadius))
            if notchRadius > 0 {
                arc(CGPoint(x: notchLeft + notchRadius, y: cameraHeight - notchRadius), notchRadius, .pi, -.pi * 0.5)
            }
            line(CGPoint(x: notchLeft + notchRadius, y: cameraHeight), CGPoint(x: notchRight - notchRadius, y: cameraHeight))
            if notchRadius > 0 {
                arc(CGPoint(x: notchRight - notchRadius, y: cameraHeight - notchRadius), notchRadius, .pi * 0.5, -.pi * 0.5)
            }
            line(CGPoint(x: notchRight, y: cameraHeight - notchRadius), CGPoint(x: notchRight, y: 0))
            line(CGPoint(x: notchRight, y: 0), CGPoint(x: width - topRadius, y: 0))
        } else {
            line(CGPoint(x: topRadius, y: 0), CGPoint(x: width - topRadius, y: 0))
        }
        if topRadius > 0 {
            arc(CGPoint(x: width - topRadius, y: topRadius), topRadius, .pi * 1.5, .pi * 0.5)
        }
        line(CGPoint(x: width, y: topRadius), CGPoint(x: width, y: height * 0.5))
        return segments.filter { $0.length > 0.001 }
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
        let active = Self.isActive(
            for: status,
            reduceTransparency: reduceTransparency,
            increasedContrast: contrast == .increased
        )
        let duration = Self.lapDuration(for: status)
        let palette = Self.siriSpectrum(for: status)

        content.overlay {
            if active {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { (timeline: TimelineViewDefaultContext) in
                    let elapsed = reduceMotion ? 0.15 * duration : timeline.date.timeIntervalSince(startDate)
                    let phase = elapsed / max(duration, 0.2) - floor(elapsed / max(duration, 0.2))

                    Canvas { context, size in
                        let radius = min(cornerRadius, min(size.width, size.height) * 0.5)
                        let topRadius = topCornerRadius ?? radius
                        let segments = Self.boundarySegments(
                            size: size,
                            cornerRadius: radius,
                            topCornerRadius: topRadius,
                            cameraSize: cameraSize
                        )
                        let totalLength = segments.reduce(0) { $0 + $1.length }
                        guard totalLength > 4 else { return }

                        let outline = Self.boundaryPath(segments: segments)
                        var clipped = context
                        clipped.clip(to: outline)

                        let segmentCount = 128
                        let subdivisions = 3
                        let glowOpacity = colorScheme == .dark ? 0.22 : 0.16
                        clipped.drawLayer { glow in
                            glow.addFilter(.blur(radius: glowRadius * 0.55))
                            for index in 0..<segmentCount {
                                let t0 = Double(index) / Double(segmentCount)
                                let t1 = Double(index + 1) / Double(segmentCount)
                                let path = Self.boundarySubpath(
                                    from: CGFloat(t0 + phase) * totalLength,
                                    to: CGFloat(t1 + phase) * totalLength,
                                    segments: segments,
                                    totalLength: totalLength,
                                    subdivisions: subdivisions
                                )
                                glow.stroke(path, with: .color(Self.sampleColor(
                                    palette: palette, t: (t0 + t1) * 0.5, opacity: glowOpacity
                                )), style: StrokeStyle(lineWidth: glowRadius * 1.4, lineCap: .round))
                            }
                        }

                        for index in 0..<segmentCount {
                            let t0 = Double(index) / Double(segmentCount)
                            let t1 = Double(index + 1) / Double(segmentCount)
                            let path = Self.boundarySubpath(
                                from: CGFloat(t0 + phase) * totalLength,
                                to: CGFloat(t1 + phase) * totalLength,
                                segments: segments,
                                totalLength: totalLength,
                                subdivisions: subdivisions
                            )
                            let midpoint = (t0 + t1) * 0.5
                            clipped.stroke(path, with: .color(Self.sampleColor(
                                palette: palette, t: midpoint, opacity: 0.38
                            )), style: StrokeStyle(lineWidth: lineWidth * 2.2, lineCap: .round))
                            clipped.stroke(path, with: .color(Self.sampleColor(
                                palette: palette, t: midpoint, opacity: 0.96
                            )), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        }
                    }
                }
                .id(status)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.55), value: active)
        .animation(reduceMotion ? nil : .easeInOut(duration: AtmosphereGlass.transitionDuration), value: status)
    }
}

public extension View {
    /// 为卡片或胶囊附加 360° 满环顺时针恒定弧长 Siri 多彩流光边框。
    func voxSiriBorderBeam(
        status: RecorderStatus,
        cornerRadius: CGFloat = 22,
        topCornerRadius: CGFloat? = nil,
        cameraSize: CGSize? = nil,
        lineWidth: CGFloat = 2.2,
        glowRadius: CGFloat = 14
    ) -> some View {
        modifier(
            VoxSiriBorderBeamModifier(
                status: status,
                cornerRadius: cornerRadius,
                topCornerRadius: topCornerRadius,
                cameraSize: cameraSize,
                lineWidth: lineWidth,
                glowRadius: glowRadius
            )
        )
    }
}

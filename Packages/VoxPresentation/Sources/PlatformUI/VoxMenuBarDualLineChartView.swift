#if os(macOS)
import Charts
import CoreModels
import SwiftUI

/// 原生 Swift Charts 双折线耗时图（ASR 冷青折线 + 柔和渐变 AreaMark，LLM 紫罗兰折线；跳过精炼时自然断线）。
@MainActor
struct VoxMenuBarDualLineChartView: View {
    let samples: [MenuBarTimingSample]
    let activeSample: MenuBarTimingSample
    let colorScheme: ColorScheme
    let asrLineColor: Color
    let llmLineColor: Color
    let onSelectSample: (UUID) -> Void

    var body: some View {
        let upperBound = MenuBarTimingChartModel.yAxisUpperBound(from: samples)
        let ticks = MenuBarTimingChartModel.yAxisTicks(upperBound: upperBound)
        let asrSegments = MenuBarTimingChartModel.asrSegments(from: samples)
        let refinementSegments = MenuBarTimingChartModel.refinementSegments(from: samples)
        let maxIndex = max(samples.count - 1, 1)

        Chart {
            RuleMark(x: .value("选中样本", activeSample.index))
                .foregroundStyle(Color.secondary.opacity(0.28))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))

            ForEach(asrSegments) { segment in
                ForEach(segment.points) { point in
                    if let asrMs = point.asrMs {
                        AreaMark(
                            x: .value("样本", point.index),
                            yStart: .value("基线", 0),
                            yEnd: .value("识别耗时", asrMs),
                            series: .value("识别分段", "asr-area-\(segment.id)")
                        )
                        .interpolationMethod(.monotone)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [asrLineColor.opacity(colorScheme == .dark ? 0.24 : 0.16), .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        LineMark(
                            x: .value("样本", point.index),
                            y: .value("识别耗时", asrMs),
                            series: .value("识别分段", "asr-line-\(segment.id)")
                        )
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(asrLineColor)
                    }
                }
            }

            ForEach(refinementSegments) { segment in
                ForEach(segment.points) { point in
                    if let refinementMs = point.refinementMs {
                        LineMark(
                            x: .value("样本", point.index),
                            y: .value("精炼耗时", refinementMs),
                            series: .value("精炼分段", "llm-line-\(segment.id)")
                        )
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(llmLineColor)
                    }
                }
            }

            ForEach(samples) { point in
                if let asrMs = point.asrMs {
                    PointMark(
                        x: .value("样本", point.index),
                        y: .value("识别耗时", asrMs)
                    )
                    .symbolSize(point.id == activeSample.id ? 46 : 20)
                    .foregroundStyle(asrLineColor)
                }
                if let refinementMs = point.refinementMs {
                    PointMark(
                        x: .value("样本", point.index),
                        y: .value("精炼耗时", refinementMs)
                    )
                    .symbolSize(point.id == activeSample.id ? 46 : 20)
                    .foregroundStyle(llmLineColor)
                }
            }
        }
        .chartXScale(domain: 0...maxIndex)
        .chartYScale(domain: 0...upperBound)
        .chartXAxis(.hidden)
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: ticks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(Color.secondary.opacity(0.18))
                AxisValueLabel {
                    if let ms = value.as(Int.self) {
                        Text(PipelineTimingRecord.formatDuration(ms: ms))
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture()
                            .onEnded { value in
                                selectSample(at: value.location, proxy: proxy, geometry: geometry)
                            }
                    )
            }
        }
        .frame(height: 92)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("最近 \(samples.count) 次识别与精炼耗时折线图")
        .accessibilityIdentifier("vox.menu.timing.chart")
    }

    private func selectSample(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) {
        guard let plotFrame = proxy.plotFrame else { return }
        let frame = geometry[plotFrame]
        let relativeX = location.x - frame.origin.x
        guard relativeX >= 0, relativeX <= frame.width else { return }
        guard let rawIndex: Double = proxy.value(atX: relativeX) else { return }
        let clampedIndex = min(max(Int(rawIndex.rounded()), 0), max(samples.count - 1, 0))
        if let matched = samples.first(where: { $0.index == clampedIndex }) {
            onSelectSample(matched.id)
        }
    }
}
#endif

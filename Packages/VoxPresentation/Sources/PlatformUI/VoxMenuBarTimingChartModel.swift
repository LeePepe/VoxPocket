#if os(macOS)
import CoreModels
import Foundation

/// 纯值类型的双折线图数据点，供视图与单测共享，保证跳过精炼时自然断线（不伪造 0ms 点）。
struct MenuBarTimingSample: Identifiable, Equatable, Sendable {
    let index: Int
    let record: PipelineTimingRecord

    var id: UUID { record.id }
    var asrMs: Int? { record.asrDurationMs }
    var refinementMs: Int? { record.refinementDurationMs }
}

/// 折线连续分段；当某样本缺失（如关闭/跳过精炼 `refinementDurationMs == nil`）时在此断开，避免跨缺口连线。
struct MenuBarTimingSegment: Identifiable, Equatable, Sendable {
    let id: Int
    let points: [MenuBarTimingSample]
}

/// MenuBar 耗时折线图的纯数据构建器（从左较早到右最新，最多 10 条）。
enum MenuBarTimingChartModel {
    static let maxSampleCount = 10

    static func samples(
        latestTiming: PipelineTimingRecord?,
        recentTimings: [PipelineTimingRecord]
    ) -> [MenuBarTimingSample] {
        let newestFirst: [PipelineTimingRecord]
        if !recentTimings.isEmpty {
            newestFirst = Array(recentTimings.prefix(maxSampleCount))
        } else if let latestTiming {
            newestFirst = [latestTiming]
        } else {
            newestFirst = []
        }
        return newestFirst.reversed().enumerated().map { offset, record in
            MenuBarTimingSample(index: offset, record: record)
        }
    }

    static func asrSegments(from samples: [MenuBarTimingSample]) -> [MenuBarTimingSegment] {
        contiguousSegments(from: samples) { $0.asrMs != nil }
    }

    static func refinementSegments(from samples: [MenuBarTimingSample]) -> [MenuBarTimingSegment] {
        contiguousSegments(from: samples) { $0.refinementMs != nil }
    }

    static func yAxisUpperBound(from samples: [MenuBarTimingSample]) -> Int {
        let maxDuration = samples.reduce(0) { partial, sample in
            max(partial, sample.asrMs ?? 0, sample.refinementMs ?? 0)
        }
        guard maxDuration > 0 else { return 400 }
        let padded = Double(maxDuration) * 1.18
        let step: Double
        if padded <= 600 {
            step = 100
        } else if padded <= 2000 {
            step = 200
        } else {
            step = 500
        }
        return max(200, Int(ceil(padded / step) * step))
    }

    static func yAxisTicks(upperBound: Int) -> [Int] {
        let top = max(200, upperBound)
        return [0, top / 2, top]
    }

    static func activeSample(
        in samples: [MenuBarTimingSample],
        selectedID: UUID?
    ) -> MenuBarTimingSample? {
        if let selectedID, let matched = samples.first(where: { $0.id == selectedID }) {
            return matched
        }
        return samples.last
    }

    private static func contiguousSegments(
        from samples: [MenuBarTimingSample],
        predicate: (MenuBarTimingSample) -> Bool
    ) -> [MenuBarTimingSegment] {
        var segments: [MenuBarTimingSegment] = []
        var buffer: [MenuBarTimingSample] = []
        for sample in samples {
            if predicate(sample) {
                buffer.append(sample)
            } else if !buffer.isEmpty {
                segments.append(MenuBarTimingSegment(id: segments.count, points: buffer))
                buffer = []
            }
        }
        if !buffer.isEmpty {
            segments.append(MenuBarTimingSegment(id: segments.count, points: buffer))
        }
        return segments
    }
}
#endif

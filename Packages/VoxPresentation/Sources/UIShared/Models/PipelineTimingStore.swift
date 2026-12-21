import Combine
import CoreModels
import Foundation

/// 纯内存语音管道耗时环形缓冲 Store（遵循宪法 IV：不落磁盘、不打日志、零用户文本）。
///
/// 保留最近 `capacity`（默认 10）条 `PipelineTimingRecord`，最新记录始终在索引 0。
/// 供 ViewModel 写入、macOS MenuBar 实时订阅展示，并支持测试隔离注入。
@MainActor
public final class PipelineTimingStore: ObservableObject {
    public static let defaultCapacity = 10

    public let capacity: Int
    @Published public private(set) var recentRecords: [PipelineTimingRecord] = []

    public var latest: PipelineTimingRecord? {
        recentRecords.first
    }

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// 写入一条耗时记录，置顶并按容量上限裁剪最旧条目。
    public func record(_ entry: PipelineTimingRecord) {
        var next = [entry]
        next.append(contentsOf: recentRecords.prefix(max(0, capacity - 1)))
        recentRecords = next
    }

    /// 清空全部内存耗时记录。
    public func clear() {
        recentRecords = []
    }
}

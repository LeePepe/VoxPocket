#if os(macOS)
import Foundation

public protocol QuickRecordingDeadlineJob: Sendable {
    func cancel()
}

public protocol QuickRecordingDeadlineScheduling: Sendable {
    func schedule(after delay: Duration, action: @escaping @Sendable () -> Void) -> any QuickRecordingDeadlineJob
    func schedule(at deadline: ContinuousClock.Instant, action: @escaping @Sendable () -> Void) -> any QuickRecordingDeadlineJob
}

public extension QuickRecordingDeadlineScheduling {
    func schedule(at deadline: ContinuousClock.Instant, action: @escaping @Sendable () -> Void) -> any QuickRecordingDeadlineJob {
        schedule(after: max(.zero, ContinuousClock.now.duration(to: deadline)), action: action)
    }
}

public struct ContinuousQuickRecordingDeadlineScheduler: QuickRecordingDeadlineScheduling {
    public init() {}

    public func schedule(after delay: Duration, action: @escaping @Sendable () -> Void) -> any QuickRecordingDeadlineJob {
        schedule(at: ContinuousClock.now.advanced(by: delay), action: action)
    }

    public func schedule(at deadline: ContinuousClock.Instant, action: @escaping @Sendable () -> Void) -> any QuickRecordingDeadlineJob {
        TaskDeadlineJob(deadline: deadline, action: action)
    }
}

private final class TaskDeadlineJob: QuickRecordingDeadlineJob {
    private let task: Task<Void, Never>

    init(deadline: ContinuousClock.Instant, action: @escaping @Sendable () -> Void) {
        task = Task {
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch {
                return
            }
            action()
        }
    }

    func cancel() {
        task.cancel()
    }
}

/// 只管理 release 后的视觉生命周期；不取消识别或提前释放后台所有权。
@MainActor
public final class QuickRecordingReleaseLifecycle {
    public static let recognitionTimeout: Duration = .seconds(15)
    private let timeout: Duration
    private var releasedAt: ContinuousClock.Instant?
    private var hidden = false
    private var watchdog: Task<Void, Never>?

    public var isReleased: Bool { releasedAt != nil }

    public init(timeout: Duration = recognitionTimeout) { self.timeout = timeout }

    public func release(at instant: ContinuousClock.Instant = .now) {
        guard releasedAt == nil else { return }
        releasedAt = instant
    }

    public func armWatchdog(onDeadline: @escaping @MainActor () -> Void) {
        guard let releasedAt, !hidden, watchdog == nil else { return }
        let deadline = releasedAt.advanced(by: timeout)
        watchdog = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, !self.hidden else { return }
            onDeadline()
        }
    }

    /// 返回实际 hide 的 release 耗时；重复、未 release 或已经不可见时不记关闭事件。
    public func hide(dismiss: () -> Bool) -> Double? {
        guard let releasedAt, !hidden else { return nil }
        guard dismiss() else { return nil }
        hidden = true
        cancel()
        let elapsed = releasedAt.duration(to: .now).components
        return max(0, Double(elapsed.seconds) * 1_000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000)
    }

    public func cancel() {
        watchdog?.cancel()
        watchdog = nil
    }
}
#endif

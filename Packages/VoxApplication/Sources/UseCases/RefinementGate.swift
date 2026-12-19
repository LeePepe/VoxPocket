import Foundation
import Synchronization

/// 并发安全的自动大模型精炼开关门控（遵循宪法 III：以 Mutex<Bool> 保护共享状态）
///
/// 由组合根在启动、`beforeSession` 及 `PreferencesNotification.stageModelsDidChange` 时同步，
/// 供流式协调器、工作台、编辑器、快捷录音与 Watch 收件箱统一读取，避免主线程阻塞或数据竞争。
public final class AutoRefinementGate: Sendable {
    private let enabled: Mutex<Bool>

    public init(enabled: Bool = true) {
        self.enabled = Mutex(enabled)
    }

    public var isEnabled: Bool {
        enabled.withLock { $0 }
    }

    public func update(_ newValue: Bool) {
        enabled.withLock { $0 = newValue }
    }
}

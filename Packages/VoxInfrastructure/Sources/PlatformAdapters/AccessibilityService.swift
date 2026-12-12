import Foundation

/// 辅助功能权限状态
public struct FocusedApplicationIdentity: Equatable, Sendable {
    public let bundleID: String
    public let appName: String

    public init(bundleID: String, appName: String) {
        self.bundleID = bundleID
        self.appName = appName
    }
}

public struct FocusedContextSnapshot: Equatable, Sendable {
    public let application: FocusedApplicationIdentity
    public let elementIdentifier: String?
    public let prefix: String
    public let selected: String
    public let suffix: String

    public init(application: FocusedApplicationIdentity, elementIdentifier: String? = nil, prefix: String, selected: String, suffix: String) {
        self.application = application
        self.elementIdentifier = elementIdentifier
        self.prefix = prefix
        self.selected = selected
        self.suffix = suffix
    }
}

public enum AccessibilityPermissionStatus: Sendable {
    /// 已授权
    case authorized
    /// 已拒绝
    case denied
    /// 未确定
    case notDetermined
}

/// 辅助功能服务协议 (macOS)
///
/// 提供通过辅助功能 API 操作其他应用的接口。
/// 需要用户在系统设置中明确授权。
public protocol AccessibilityService: AnyObject, Sendable {

    /// 当前权限状态
    var permissionStatus: AccessibilityPermissionStatus { get }

    /// 请求辅助功能权限
    ///
    /// 会打开系统偏好设置让用户授权。
    ///
    /// - Returns: 是否已获得权限
    func requestPermission() async -> Bool

    /// 检查权限状态
    ///
    /// - Returns: 是否已授权
    func checkPermission() -> Bool

    /// 向当前聚焦的输入框插入文本
    ///
    /// - Parameter text: 要插入的文本
    /// - Throws: `VoxError.accessibilityPermissionDenied` 或 `VoxError.noFocusedTextField`
    func insertTextToFocusedElement(_ text: String) async throws

    /// 获取当前聚焦元素的文本
    ///
    /// - Returns: 聚焦元素中的文本
    /// - Throws: `VoxError.accessibilityPermissionDenied` 或 `VoxError.noFocusedTextField`
    func getTextFromFocusedElement() async throws -> String?

    /// 获取当前聚焦元素的选中文本
    ///
    /// - Returns: 选中的文本
    /// - Throws: 权限或无聚焦元素错误
    func getSelectedTextFromFocusedElement() async throws -> String?

    /// 替换当前聚焦元素的选中文本
    ///
    /// - Parameter text: 替换文本
    /// - Throws: 权限或无聚焦元素错误
    func replaceSelectedTextInFocusedElement(_ text: String) async throws

    /// Synchronously captures the press-time frontmost application identity.
    func focusedApplicationIdentity() -> FocusedApplicationIdentity?

    /// Captures only bounded non-secure focused context using parameterized ranges.
    func focusedContextSnapshot() async -> FocusedContextSnapshot?

    /// Emits bounded focused-context snapshots for the requested interval.
    func observeFocusedContext(for duration: Duration, pollInterval: Duration) -> AsyncStream<FocusedContextSnapshot?>
}

public extension AccessibilityService {
    func observeFocusedContext(
        for duration: Duration,
        pollInterval: Duration = .milliseconds(150)
    ) -> AsyncStream<FocusedContextSnapshot?> {
        AsyncStream { continuation in
            let task = Task {
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: duration)
                while !Task.isCancelled, clock.now < deadline {
                    continuation.yield(await focusedContextSnapshot())
                    do {
                        try await Task.sleep(for: pollInterval)
                    } catch {
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

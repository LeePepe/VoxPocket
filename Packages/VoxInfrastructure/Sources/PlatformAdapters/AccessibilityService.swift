import Foundation
#if os(macOS)
import ApplicationServices
#endif

/// 辅助功能权限状态
public struct FocusedApplicationIdentity: Equatable, Sendable {
    public let bundleID: String
    public let appName: String
    public let processID: Int32?

    public init(bundleID: String, appName: String, processID: Int32? = nil) {
        self.bundleID = bundleID
        self.appName = appName
        self.processID = processID
    }
}

#if os(macOS)
public struct FocusedElementIdentity: Equatable, @unchecked Sendable {
    let element: AXUIElement
    public static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
}
#endif

public struct FocusedContextSnapshot: Equatable, Sendable {
    public let application: FocusedApplicationIdentity
    public let elementIdentifier: String?
    public let prefix: String
    public let selected: String
    public let suffix: String

    public var selectionRange: NSRange?
    #if os(macOS)
    public internal(set) var elementIdentity: FocusedElementIdentity?
    #endif

    public init(application: FocusedApplicationIdentity, elementIdentifier: String? = nil, prefix: String, selected: String, suffix: String, selectionRange: NSRange? = nil) {
        self.application = application
        self.elementIdentifier = elementIdentifier
        self.prefix = prefix
        self.selected = selected
        self.suffix = suffix
        self.selectionRange = selectionRange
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

#if os(macOS)
public protocol AccessibilityObserverToken: Sendable {
    func cancel()
}

public protocol AccessibilityObserverBackend: Sendable {
    func start(for target: FocusedContextSnapshot, onEvent: @escaping @Sendable () -> Void) -> any AccessibilityObserverToken
}

public protocol AccessibilityObservationScheduler: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct ContinuousAccessibilityObservationScheduler: AccessibilityObservationScheduler, Sendable {
    public init() {}

    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}
#endif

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

    /// Synchronously verifies at the Cmd+V posting boundary that the focused element and selection still match.
    func matchesFocusedTargetSynchronously(_ target: FocusedContextSnapshot) -> Bool

    #if os(macOS)
    /// Reads only while the original process and AX element are still focused and non-secure.
    func focusedContextSnapshot(matching target: FocusedContextSnapshot) async -> FocusedContextSnapshot?
    #endif
}

public extension AccessibilityService {
    func focusedApplicationIdentity() -> FocusedApplicationIdentity? { nil }

    func focusedContextSnapshot() async -> FocusedContextSnapshot? { nil }

    func matchesFocusedTargetSynchronously(_ target: FocusedContextSnapshot) -> Bool { true }
}

#if os(macOS)
public extension AccessibilityService {
    func focusedContextSnapshot(matching target: FocusedContextSnapshot) async -> FocusedContextSnapshot? { nil }
}
#endif

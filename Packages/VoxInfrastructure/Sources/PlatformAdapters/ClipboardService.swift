import Foundation

/// 剪贴板服务协议
///
/// 提供跨平台的剪贴板操作接口。
public protocol ClipboardService: AnyObject, Sendable {

    /// 复制文本到剪贴板
    ///
    /// - Parameter text: 要复制的文本
    @discardableResult
    func copy(_ text: String) -> Bool

    /// 从剪贴板读取文本
    ///
    /// - Returns: 剪贴板中的文本，如果没有文本则返回 nil
    func paste() -> String?

    /// 清空剪贴板
    func clear()

    /// Waits for modifier keys, then invokes the paste event hook immediately before posting.
    func simulatePaste(beforePost: (@MainActor @Sendable () async -> Bool)?) async throws -> Bool

    func simulatePaste() async throws

    /// 剪贴板是否包含文本
    var hasText: Bool { get }

    /// Monotonic pasteboard generation token used to verify write ownership before posting Cmd+V.
    var pasteboardChangeCount: Int? { get }
}

public extension ClipboardService {
    var pasteboardChangeCount: Int? { nil }

    func simulatePaste(beforePost: (@MainActor @Sendable () async -> Bool)?) async throws -> Bool {
        guard await (beforePost?() ?? true), !Task.isCancelled else { return false }
        try await simulatePaste()
        return true
    }
}

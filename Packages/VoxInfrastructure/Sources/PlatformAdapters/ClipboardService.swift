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

    /// Copies text to the pasteboard and atomically returns its resulting change count.
    func copyWithChangeCount(_ text: String) -> (succeeded: Bool, changeCount: Int?)

    /// 从剪贴板读取文本
    ///
    /// - Returns: 剪贴板中的文本，如果没有文本则返回 nil
    func paste() -> String?

    /// 清空剪贴板
    func clear()

    /// Waits for modifier keys, runs any async pre-check, then validates ownership and posts Cmd+V together.
    func simulatePaste(
        expectedChangeCount: Int?,
        beforePost: (@MainActor @Sendable () async -> Bool)?,
        finalCheck: (@MainActor @Sendable () -> Bool)?
    ) async throws -> Bool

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

    func copyWithChangeCount(_ text: String) -> (succeeded: Bool, changeCount: Int?) {
        let succeeded = copy(text)
        return (succeeded, succeeded ? pasteboardChangeCount : nil)
    }

    func simulatePaste(
        expectedChangeCount: Int?,
        beforePost: (@MainActor @Sendable () async -> Bool)?,
        finalCheck: (@MainActor @Sendable () -> Bool)?
    ) async throws -> Bool {
        try await simulatePaste(beforePost: { @MainActor in
            if let beforePost, !(await beforePost()) { return false }
            if let expectedChangeCount, let current = self.pasteboardChangeCount, current != expectedChangeCount {
                return false
            }
            return finalCheck?() ?? true
        })
    }

    func simulatePaste(beforePost: (@MainActor @Sendable () async -> Bool)?) async throws -> Bool {
        guard await (beforePost?() ?? true), !Task.isCancelled else { return false }
        try await simulatePaste()
        return true
    }
}

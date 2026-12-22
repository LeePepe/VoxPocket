#if os(macOS)
import Foundation
import AppKit
import ApplicationServices
import Carbon
import LokiKit

/// macOS 剪贴板服务实现
///
/// 使用 NSPasteboard 进行剪贴板操作，
/// 使用 CGEvent 模拟粘贴快捷键。
public final class MacOSClipboardService: ClipboardService, @unchecked Sendable {

    // MARK: - 单例

    public static let shared = MacOSClipboardService()

    // MARK: - 属性

    private let pasteboard = NSPasteboard.general
    private let logger: Logger = PrintLogger(subsystem: "Clipboard")

    // MARK: - 初始化

    private init() {}

    // MARK: - ClipboardService 协议实现

    @discardableResult
    public func copy(_ text: String) -> Bool {
        copyWithChangeCount(text).succeeded
    }

    public func copyWithChangeCount(_ text: String) -> (succeeded: Bool, changeCount: Int?) {
        let claimed = pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return (false, nil) }
        guard pasteboard.changeCount == claimed else {
            // Another process wrote to the shared pasteboard during our write;
            // refuse automatic paste so we never paste another app's contents.
            return (false, nil)
        }
        logger.log(.debug, "Copied text to pasteboard", context: ["char_count": text.count])
        return (true, claimed)
    }

    public func paste() -> String? {
        pasteboard.string(forType: .string)
    }

    public func clear() {
        pasteboard.clearContents()
    }

    public var hasText: Bool {
        pasteboard.string(forType: .string) != nil
    }

    public var pasteboardChangeCount: Int? {
        pasteboard.changeCount
    }

    public func simulatePaste() async throws {
        _ = try await simulatePaste(expectedChangeCount: nil, beforePost: nil, finalCheck: nil)
    }

    public func simulatePaste(beforePost: (@MainActor @Sendable () async -> Bool)?) async throws -> Bool {
        try await simulatePaste(expectedChangeCount: nil, beforePost: beforePost, finalCheck: nil)
    }

    public func simulatePaste(
        expectedChangeCount: Int?,
        beforePost: (@MainActor @Sendable () async -> Bool)?,
        finalCheck: (@MainActor @Sendable () -> Bool)?
    ) async throws -> Bool {
        logger.debug("Simulating paste keyboard shortcut")

        let env = ProcessInfo.processInfo.environment
        let isRunningTests = env["XCTestConfigurationFilePath"] != nil || env["XCTestSessionIdentifier"] != nil
        if !isRunningTests {
            let axTrusted = AXIsProcessTrusted()
            let postAccess = CGPreflightPostEventAccess()
            if !axTrusted || !postAccess {
                if !axTrusted {
                    let promptKey = "AXTrustedCheckOptionPrompt" as CFString
                    let options = [promptKey: kCFBooleanTrue!] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                }
                if !postAccess {
                    _ = CGRequestPostEventAccess()
                }
                logger.log(.debug, "Paste blocked pending Accessibility / PostEvent permission", context: [
                    "ax_trusted": axTrusted,
                    "post_event_access": postAccess
                ])
                return false
            }
        }

        // 若用户刚松开 Space 但手指尚未完全离开 Option/Shift/Control，在发出任何按键前异步等待物理修饰键释放，避免合成出 Cmd+Option+V
        let conflictingModifiers: CGEventFlags = [.maskAlternate, .maskShift, .maskControl]
        for _ in 0..<20 {
            guard !Task.isCancelled else { return false }
            if CGEventSource.flagsState(.hidSystemState).intersection(conflictingModifiers).isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard !Task.isCancelled else { return false }

        // Execute async target/selection validation and synchronous final ownership check +
        // HID posting on MainActor with no extra executor hop between validation and posting.
        let didPost = try await validateAndPostCmdV(
            expectedChangeCount: expectedChangeCount,
            beforePost: beforePost,
            finalCheck: finalCheck
        )
        guard didPost else { return false }

        logger.debug("Paste simulation complete")
        return true
    }

    @MainActor
    private func validateAndPostCmdV(
        expectedChangeCount: Int?,
        beforePost: (@MainActor @Sendable () async -> Bool)?,
        finalCheck: (@MainActor @Sendable () -> Bool)?
    ) async throws -> Bool {
        if let beforePost {
            let passedTargetCheck = await beforePost()
            guard passedTargetCheck, !Task.isCancelled else { return false }
        }
        guard !Task.isCancelled else { return false }
        if let expectedChangeCount, pasteboard.changeCount != expectedChangeCount {
            return false
        }
        if let finalCheck, !finalCheck() {
            return false
        }

        // 使用 .privateState 隔离物理按键状态（避免刚松开 ⌥Space 时的 Option 修饰位混入 Cmd+V）
        let source = CGEventSource(stateID: .privateState)
        let vKeyCode: CGKeyCode = 9

        guard let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Command), keyDown: true) else {
            throw ClipboardError.eventCreationFailed
        }
        cmdDown.flags = .maskCommand

        guard let vDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true) else {
            throw ClipboardError.eventCreationFailed
        }
        vDown.flags = .maskCommand

        guard let vUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            throw ClipboardError.eventCreationFailed
        }
        vUp.flags = .maskCommand

        guard let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Command), keyDown: false) else {
            throw ClipboardError.eventCreationFailed
        }
        cmdUp.flags = []

        let tapLocation = CGEventTapLocation.cghidEventTap
        cmdDown.post(tap: tapLocation)
        vDown.post(tap: tapLocation)
        vUp.post(tap: tapLocation)
        cmdUp.post(tap: tapLocation)
        return true
    }
}

// MARK: - 错误类型

public enum ClipboardError: LocalizedError {
    case eventCreationFailed
    case pasteSimulationFailed

    public var errorDescription: String? {
        switch self {
        case .eventCreationFailed:
            return "Failed to create keyboard event"
        case .pasteSimulationFailed:
            return "Failed to simulate paste operation"
        }
    }
}
#endif

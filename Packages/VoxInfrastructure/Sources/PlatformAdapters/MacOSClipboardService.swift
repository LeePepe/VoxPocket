#if os(macOS)
import Foundation
import AppKit
import ApplicationServices
import Carbon
import Synchronization
import LokiKit

/// macOS 剪贴板粘贴权限检查与短 TTL 缓存门控。
///
/// 避免每次 `simulatePaste` 在热路径重复发起同步 `tccd` IPC（`AXIsProcessTrusted` + `CGPreflightPostEventAccess`）：
/// 仅在已双授权时缓存短 TTL（默认 30s）；未授权时绝不缓存，立即触发提示并拒绝粘贴；
/// 权限被系统撤销后最迟在 TTL 到期时即刻重新感知。
final class PastePermissionGate: Sendable {
    struct Checks: Sendable {
        let isRunningTests: @Sendable () -> Bool
        let isAXTrusted: @Sendable () -> Bool
        let hasPostEventAccess: @Sendable () -> Bool
        let requestAXTrust: @Sendable () -> Void
        let requestPostEventAccess: @Sendable () -> Void
        let now: @Sendable () -> ContinuousClock.Instant

        static let live = Checks(
            isRunningTests: {
                let env = ProcessInfo.processInfo.environment
                return env["XCTestConfigurationFilePath"] != nil || env["XCTestSessionIdentifier"] != nil
            },
            isAXTrusted: { AXIsProcessTrusted() },
            hasPostEventAccess: { CGPreflightPostEventAccess() },
            requestAXTrust: {
                let promptKey = "AXTrustedCheckOptionPrompt" as CFString
                let options = [promptKey: kCFBooleanTrue!] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            },
            requestPostEventAccess: { _ = CGRequestPostEventAccess() },
            now: { .now }
        )
    }

    struct Outcome: Equatable, Sendable {
        let allowed: Bool
        let axTrusted: Bool
        let postEventAccess: Bool
        let usedCache: Bool
    }

    private let ttl: Duration
    private let checks: Checks
    private let cachedGrantedUntil = Mutex<ContinuousClock.Instant?>(nil)

    init(ttl: Duration = .seconds(30), checks: Checks = .live) {
        self.ttl = ttl
        self.checks = checks
    }

    func evaluate() -> Outcome {
        if checks.isRunningTests() {
            return Outcome(allowed: true, axTrusted: true, postEventAccess: true, usedCache: false)
        }
        let current = checks.now()
        let cacheHit = cachedGrantedUntil.withLock { until -> Bool in
            guard let until else { return false }
            return current < until
        }
        if cacheHit {
            return Outcome(allowed: true, axTrusted: true, postEventAccess: true, usedCache: true)
        }
        let axTrusted = checks.isAXTrusted()
        let postAccess = checks.hasPostEventAccess()
        if axTrusted && postAccess {
            let expiresAt = current.advanced(by: ttl)
            cachedGrantedUntil.withLock { $0 = expiresAt }
            return Outcome(allowed: true, axTrusted: true, postEventAccess: true, usedCache: false)
        }
        cachedGrantedUntil.withLock { $0 = nil }
        if !axTrusted {
            checks.requestAXTrust()
        }
        if !postAccess {
            checks.requestPostEventAccess()
        }
        return Outcome(allowed: false, axTrusted: axTrusted, postEventAccess: postAccess, usedCache: false)
    }

    func invalidate() {
        cachedGrantedUntil.withLock { $0 = nil }
    }
}

/// macOS 剪贴板服务实现
///
/// 使用 NSPasteboard 进行剪贴板操作，
/// 使用 CGEvent 模拟粘贴快捷键。
// SAFETY: NSPasteboard/CGEvent calls are serialized on MainActor during paste; permissionGate uses Mutex.
public final class MacOSClipboardService: ClipboardService, @unchecked Sendable {

    // MARK: - 单例

    public static let shared = MacOSClipboardService()

    // MARK: - 属性

    private let pasteboard = NSPasteboard.general
    private let logger: Logger = PrintLogger(subsystem: "Clipboard")
    private let permissionGate: PastePermissionGate

    // MARK: - 初始化

    private init() {
        self.permissionGate = PastePermissionGate()
    }

    /// 供单测注入的初始化入口（零弹窗）。
    init(permissionGate: PastePermissionGate) {
        self.permissionGate = permissionGate
    }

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

        let permission = permissionGate.evaluate()
        if !permission.allowed {
            logger.log(.debug, "Paste blocked pending Accessibility / PostEvent permission", context: [
                "ax_trusted": permission.axTrusted,
                "post_event_access": permission.postEventAccess
            ])
            return false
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

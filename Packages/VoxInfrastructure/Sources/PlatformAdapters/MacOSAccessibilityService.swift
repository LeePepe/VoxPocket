#if os(macOS)
import Foundation
import AppKit
import ApplicationServices
import LokiKit

/// macOS 辅助功能服务实现
///
/// 使用 AXUIElement API 操作其他应用的 UI 元素。
// SAFETY: AppKit/ApplicationServices calls are serialized by the main-actor caller; the service is immutable after construction.
public final class MacOSAccessibilityService: AccessibilityService, @unchecked Sendable {

    // MARK: - 单例

    public static let shared = MacOSAccessibilityService()
    private let logger: Logger = PrintLogger(subsystem: "Accessibility")
    private let axReadQueue = DispatchQueue(label: "com.voxpocket.accessibility.read", qos: .userInitiated)

    // MARK: - 初始化

    private init() {}

    // MARK: - AccessibilityService 协议实现

    public var permissionStatus: AccessibilityPermissionStatus {
        if AXIsProcessTrusted() {
            return .authorized
        } else {
            return .denied
        }
    }

    public func requestPermission() async -> Bool {
        // 创建选项字典，提示系统弹出权限请求对话框
        // 使用字符串常量绕过 Swift 6 并发检查
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: kCFBooleanTrue!] as CFDictionary
        let isTrusted = AXIsProcessTrustedWithOptions(options)

        if !isTrusted {
            // 打开系统偏好设置的辅助功能页面
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }

        return isTrusted
    }

    public func checkPermission() -> Bool {
        AXIsProcessTrusted()
    }

    public func insertTextToFocusedElement(_ text: String) async throws {
        guard AXIsProcessTrusted() else {
            throw AccessibilityError.permissionDenied
        }

        guard let focusedElement = try getFocusedTextElement() else {
            throw AccessibilityError.noFocusedTextField
        }

        // 获取当前值
        var currentValue: AnyObject?
        AXUIElementCopyAttributeValue(focusedElement, kAXValueAttribute as CFString, &currentValue)

        let currentText = currentValue as? String ?? ""

        // 获取当前选择范围
        var selectedRangeValue: AnyObject?
        AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextRangeAttribute as CFString, &selectedRangeValue)

        var insertionPoint = currentText.count

        if let rangeValue = selectedRangeValue {
            var range = CFRange()
            if AXValueGetValue(rangeValue as! AXValue, .cfRange, &range) {
                insertionPoint = range.location
            }
        }

        // 在插入点插入文本
        let newText: String
        if insertionPoint >= 0 && insertionPoint <= currentText.count {
            let index = currentText.index(currentText.startIndex, offsetBy: insertionPoint)
            var mutableText = currentText
            mutableText.insert(contentsOf: text, at: index)
            newText = mutableText
        } else {
            newText = currentText + text
        }

        // 设置新值
        let result = AXUIElementSetAttributeValue(focusedElement, kAXValueAttribute as CFString, newText as CFTypeRef)

        guard result == .success else {
            throw AccessibilityError.operationFailed(status: result)
        }

        logger.log(.debug, "Inserted text into focused element", context: [
            "char_count": text.count
        ])
    }

    public func getTextFromFocusedElement() async throws -> String? {
        guard AXIsProcessTrusted() else {
            throw AccessibilityError.permissionDenied
        }

        guard let focusedElement = try getFocusedTextElement() else {
            throw AccessibilityError.noFocusedTextField
        }

        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(focusedElement, kAXValueAttribute as CFString, &value)

        guard result == .success else {
            throw AccessibilityError.operationFailed(status: result)
        }

        return value as? String
    }

    public func getSelectedTextFromFocusedElement() async throws -> String? {
        guard AXIsProcessTrusted() else {
            throw AccessibilityError.permissionDenied
        }

        guard let focusedElement = try getFocusedTextElement() else {
            throw AccessibilityError.noFocusedTextField
        }

        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextAttribute as CFString, &value)

        guard result == .success else {
            return nil
        }

        return value as? String
    }

    public func replaceSelectedTextInFocusedElement(_ text: String) async throws {
        guard AXIsProcessTrusted() else {
            throw AccessibilityError.permissionDenied
        }

        guard let focusedElement = try getFocusedTextElement() else {
            throw AccessibilityError.noFocusedTextField
        }

        let result = AXUIElementSetAttributeValue(focusedElement, kAXSelectedTextAttribute as CFString, text as CFTypeRef)

        guard result == .success else {
            throw AccessibilityError.operationFailed(status: result)
        }

        logger.log(.debug, "Replaced selected text in focused element", context: [
            "char_count": text.count
        ])
    }

    public func focusedApplicationIdentity() -> FocusedApplicationIdentity? {
        guard let application = NSWorkspace.shared.frontmostApplication,
              let bundleID = application.bundleIdentifier, !bundleID.isEmpty else { return nil }
        return FocusedApplicationIdentity(bundleID: bundleID, appName: application.localizedName ?? bundleID,
                                          processID: application.processIdentifier)
    }

    public func focusedContextSnapshot() async -> FocusedContextSnapshot? {
        await readFocusedContextOffMain(matching: nil)
    }

    public func isFocusedElementSecureInput() async -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard let application = await MainActor.run(body: { self.focusedApplicationIdentity() }),
              let pid = application.processID else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            axReadQueue.async {
                guard let element = self.focusedUIElement(expectedPID: pid) else {
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: self.classify(element) == .secure)
            }
        }
    }

    public func focusedContextSnapshot(matching target: FocusedContextSnapshot) async -> FocusedContextSnapshot? {
        guard target.elementIdentity != nil else { return nil }
        return await readFocusedContextOffMain(matching: target)
    }

    private func readFocusedContextOffMain(matching target: FocusedContextSnapshot?) async -> FocusedContextSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        guard let application = await MainActor.run(body: { self.focusedApplicationIdentity() }) else { return nil }
        if let target, target.application != application { return nil }
        let snapshot = await withCheckedContinuation { (continuation: CheckedContinuation<FocusedContextSnapshot?, Never>) in
            axReadQueue.async {
                continuation.resume(returning: self.readFocusedContext(application: application, matching: target))
            }
        }
        guard let snapshot, await MainActor.run(body: { self.focusedApplicationIdentity() }) == application else {
            return nil
        }
        return snapshot
    }

    private func readFocusedContext(
        application: FocusedApplicationIdentity,
        matching target: FocusedContextSnapshot?
    ) -> FocusedContextSnapshot? {
        guard let pid = application.processID,
              let element = focusedUIElement(expectedPID: pid) else { return nil }
        let identity = FocusedElementIdentity(element: element)
        var elementPID: pid_t = 0
        guard AXUIElementGetPid(element, &elementPID) == .success, elementPID == pid,
              target == nil || (target?.application == application && target?.elementIdentity == identity) else { return nil }
        func isSafe() -> Bool {
            classify(element) == .textInput
                && focusedUIElement(expectedPID: pid).map { CFEqual($0, element) } == true
        }
        var snapshot = FocusedContextSnapshotReader.read(
            application: application,
            operations: FocusedContextSnapshotReader.Operations(
                classify: { self.classify(element) },
                selectedRange: {
                    isSafe() ? self.copyRange(element, attribute: kAXSelectedTextRangeAttribute as CFString) : nil
                },
                stringForRange: { isSafe() ? self.copyParameterizedString(element, range: $0) : nil },
                elementIdentifier: { self.copyElementIdentifier(element) },
                numberOfCharacters: { isSafe() ? self.copyCharacterCount(element) : nil }
            )
        )
        guard isSafe() else { return nil }
        snapshot?.elementIdentity = identity
        return snapshot
    }

    // MARK: - 私有方法

    private func classify(_ element: AXUIElement) -> FocusedContextSnapshotReader.Classification {
        var role: AnyObject?
        var subrole: AnyObject?
        let roleStatus = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        guard roleStatus == .success, let roleValue = role as? String else { return .unreadable }
        let subroleStatus = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        switch subroleStatus {
        case .success:
            return FocusedContextSnapshotReader.classify(role: roleValue, subrole: subrole as? String, subroleReadFailed: false)
        case .noValue, .attributeUnsupported:
            return FocusedContextSnapshotReader.classify(role: roleValue, subrole: nil, subroleReadFailed: false)
        default:
            return .unreadable
        }
    }

    private func copyElementIdentifier(_ element: AXUIElement) -> String? {
        var identifier: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &identifier) == .success else {
            return nil
        }
        return identifier as? String
    }

    private func copyCharacterCount(_ element: AXUIElement) -> Int? {
        var count: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
              let number = count as? NSNumber else {
            return nil
        }
        let value = number.intValue
        return value >= 0 ? value : nil
    }

    private func focusedUIElement(expectedPID: pid_t? = nil) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedApp: AnyObject?
        guard AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedApplicationAttribute as CFString,
            &focusedApp
        ) == .success, let focusedApp,
              CFGetTypeID(focusedApp) == AXUIElementGetTypeID() else { return nil }
        let app = focusedApp as! AXUIElement
        if let expectedPID {
            var appPID: pid_t = 0
            guard AXUIElementGetPid(app, &appPID) == .success, appPID == expectedPID else { return nil }
        }

        var focusedElement: AnyObject?
        guard AXUIElementCopyAttributeValue(
            app,
            kAXFocusedUIElementAttribute as CFString,
            &focusedElement
        ) == .success, let focusedElement,
              CFGetTypeID(focusedElement) == AXUIElementGetTypeID() else { return nil }
        return (focusedElement as! AXUIElement)
    }

    private func copyRange(_ element: AXUIElement, attribute: CFString) -> CFRange? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return range
    }

    private func copyParameterizedString(_ element: AXUIElement, range: CFRange) -> String? {
        var rangeValue = range
        guard let axRange = AXValueCreate(.cfRange, &rangeValue) else { return nil }
        var result: AnyObject?
        let status = AXUIElementCopyParameterizedAttributeValue(element,
            kAXStringForRangeParameterizedAttribute as CFString, axRange, &result)
        return status == .success ? result as? String : nil
    }

    /// 获取当前聚焦的文本元素
    private func getFocusedTextElement() throws -> AXUIElement? {
        guard let element = focusedUIElement(), classify(element) == .textInput else { return nil }
        return element
    }
}

// MARK: - 错误类型

public enum AccessibilityError: LocalizedError {
    case permissionDenied
    case noFocusedTextField
    case operationFailed(status: AXError)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Accessibility permission denied. Please enable in System Settings > Privacy & Security > Accessibility."
        case .noFocusedTextField:
            return "No text field is currently focused."
        case .operationFailed(let status):
            return "Accessibility operation failed with status: \(status.rawValue)"
        }
    }
}
#endif

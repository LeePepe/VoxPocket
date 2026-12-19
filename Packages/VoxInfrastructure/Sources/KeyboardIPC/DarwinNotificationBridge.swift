import Foundation
import CoreFoundation
import Synchronization

/// 跨进程信号抽象，便于单元测试注入内存实现而无需触发真实 Darwin Notification。
public protocol KeyboardNotificationSignaling: Sendable {
    func post(name: String)
    @discardableResult
    func observe(name: String, handler: @escaping @Sendable () -> Void) -> UUID
    func removeObserver(id: UUID)
}

/// 空操作通知信号实现，用于 XCTest / UI Test Host 隔离真实 Darwin Notification。
public struct NoopKeyboardNotificationSignal: KeyboardNotificationSignaling, Sendable {
    public init() {}
    public func post(name: String) {}
    @discardableResult
    public func observe(name: String, handler: @escaping @Sendable () -> Void) -> UUID { UUID() }
    public func removeObserver(id: UUID) {}
}

/// 基于 `CFNotificationCenterGetDarwinNotifyCenter()` 的轻量跨进程通知桥接。
///
/// 并发安全：所有回调表均由 `Mutex<State>` 守护，C 回调仅拷贝闭包副本并在锁外派发。
public final class DarwinNotificationBridge: KeyboardNotificationSignaling, Sendable {
    public static let shared = DarwinNotificationBridge()

    private struct Registration {
        let id: UUID
        let name: String
        let handler: @Sendable () -> Void
    }

    private struct State {
        var registrations: [UUID: Registration] = [:]
        var subscribedNames: Set<String> = []
    }

    private let state = Mutex<State>(State())

    public init() {}

    deinit {
        let names = state.withLock { state -> Set<String> in
            let existing = state.subscribedNames
            state.registrations.removeAll()
            state.subscribedNames.removeAll()
            return existing
        }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observerPointer = Unmanaged.passUnretained(self).toOpaque()
        for name in names {
            CFNotificationCenterRemoveObserver(
                center,
                observerPointer,
                CFNotificationName(name as CFString),
                nil
            )
        }
    }

    public func post(name: String) {
        guard !name.isEmpty else { return }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }

    @discardableResult
    public func observe(name: String, handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let shouldRegisterWithDarwin = state.withLock { state -> Bool in
            state.registrations[id] = Registration(id: id, name: name, handler: handler)
            if state.subscribedNames.contains(name) {
                return false
            }
            state.subscribedNames.insert(name)
            return true
        }
        if shouldRegisterWithDarwin {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            let observerPointer = Unmanaged.passUnretained(self).toOpaque()
            CFNotificationCenterAddObserver(
                center,
                observerPointer,
                darwinBridgeCallback,
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
        return id
    }

    public func removeObserver(id: UUID) {
        let nameToUnsubscribe = state.withLock { state -> String? in
            guard let removed = state.registrations.removeValue(forKey: id) else {
                return nil
            }
            let stillReferenced = state.registrations.values.contains { $0.name == removed.name }
            if !stillReferenced {
                state.subscribedNames.remove(removed.name)
                return removed.name
            }
            return nil
        }
        if let nameToUnsubscribe {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            let observerPointer = Unmanaged.passUnretained(self).toOpaque()
            CFNotificationCenterRemoveObserver(
                center,
                observerPointer,
                CFNotificationName(nameToUnsubscribe as CFString),
                nil
            )
        }
    }

    fileprivate func dispatch(name: String) {
        let handlers = state.withLock { state in
            state.registrations.values
                .filter { $0.name == name }
                .map(\.handler)
        }
        for handler in handlers {
            handler()
        }
    }
}

private let darwinBridgeCallback: CFNotificationCallback = { _, observer, name, _, _ in
    guard let observer, let rawName = name?.rawValue as String? else { return }
    let bridge = Unmanaged<DarwinNotificationBridge>.fromOpaque(observer).takeUnretainedValue()
    bridge.dispatch(name: rawName)
}

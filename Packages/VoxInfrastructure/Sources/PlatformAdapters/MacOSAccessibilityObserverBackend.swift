#if os(macOS)
import ApplicationServices
import Foundation
import Synchronization

public final class MacOSAccessibilityObserverBackend: AccessibilityObserverBackend, Sendable {
    public static let shared = MacOSAccessibilityObserverBackend()
    private let queue = DispatchQueue(label: "VoxPocket.MacOSAccessibilityObserverBackend", qos: .utility)
    private init() {}

    public func start(for target: FocusedContextSnapshot, onEvent: @escaping @Sendable () -> Void) -> any AccessibilityObserverToken {
        guard let pid = target.application.processID, let element = target.elementIdentity?.element else {
            return Registration(queue: queue)
        }
        let registration = Registration(queue: queue)
        let box = ElementBox(element: element)
        queue.async { [registration] in
            guard !registration.isCancelled else { return }
            var observer: AXObserver?
            guard AXObserverCreate(pid, { _, _, _, refcon in
                guard let refcon else { return }
                Unmanaged<Callback>.fromOpaque(refcon).takeUnretainedValue().invoke()
            }, &observer) == .success, let observer else { return }

            let callback = Callback(onEvent)
            let refconBox = RefconBox(Unmanaged.passRetained(callback).toOpaque())
            let application = AXUIElementCreateApplication(pid)
            let notifications: [(AXUIElement, String)] = [
                (box.element, kAXValueChangedNotification),
                (box.element, kAXSelectedTextChangedNotification),
                (application, kAXFocusedUIElementChangedNotification)
            ]
            let registered = notifications.filter {
                AXObserverAddNotification(observer, $0.0, $0.1 as CFString, refconBox.raw) == .success
            }
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            let teardown = TeardownBox {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                for (element, notification) in registered {
                    AXObserverRemoveNotification(observer, element, notification as CFString)
                }
                // Release on main queue after run-loop source removal so any callback already
                // entering on the main run loop finishes before `callback` is deallocated.
                DispatchQueue.main.async {
                    Unmanaged<Callback>.fromOpaque(refconBox.raw).release()
                }
            }
            if !registration.install(teardown) {
                teardown.run()
            }
        }
        return registration
    }

    private struct ElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    private struct RefconBox: @unchecked Sendable {
        let raw: UnsafeMutableRawPointer
        init(_ raw: UnsafeMutableRawPointer) { self.raw = raw }
    }

    private final class TeardownBox: @unchecked Sendable {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }

    private final class Callback: Sendable {
        let invoke: @Sendable () -> Void
        init(_ invoke: @escaping @Sendable () -> Void) { self.invoke = invoke }
    }

    private final class Registration: AccessibilityObserverToken, Sendable {
        private struct State {
            var cancelled = false
            var teardown: TeardownBox?
        }
        private let queue: DispatchQueue
        private let state = Mutex(State())

        init(queue: DispatchQueue) { self.queue = queue }

        var isCancelled: Bool { state.withLock { $0.cancelled } }

        func install(_ teardown: TeardownBox) -> Bool {
            state.withLock { current in
                guard !current.cancelled else { return false }
                current.teardown = teardown
                return true
            }
        }

        func cancel() {
            let teardown = state.withLock { current -> TeardownBox? in
                current.cancelled = true
                defer { current.teardown = nil }
                return current.teardown
            }
            if let teardown {
                queue.async { teardown.run() }
            }
        }
    }
}
#endif

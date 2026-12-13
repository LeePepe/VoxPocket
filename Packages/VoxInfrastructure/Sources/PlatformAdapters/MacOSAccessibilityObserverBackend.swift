#if os(macOS)
import ApplicationServices
import Foundation

public final class MacOSAccessibilityObserverBackend: AccessibilityObserverBackend, Sendable {
    public static let shared = MacOSAccessibilityObserverBackend()
    private init() {}

    @MainActor
    public func start(for target: FocusedContextSnapshot, onEvent: @escaping @Sendable () -> Void) -> any AccessibilityObserverToken {
        guard let pid = target.application.processID, let element = target.elementIdentity?.element else {
            return Registration()
        }
        var observer: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<Callback>.fromOpaque(refcon).takeUnretainedValue().invoke()
        }, &observer) == .success, let observer else { return Registration() }

        let callback = Callback(onEvent)
        let refcon = Unmanaged.passUnretained(callback).toOpaque()
        let application = AXUIElementCreateApplication(pid)
        let notifications: [(AXUIElement, String)] = [
            (element, kAXValueChangedNotification),
            (element, kAXSelectedTextChangedNotification),
            (application, kAXFocusedUIElementChangedNotification)
        ]
        let registered = notifications.filter {
            AXObserverAddNotification(observer, $0.0, $0.1 as CFString, refcon) == .success
        }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return Registration {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            for (element, notification) in registered {
                AXObserverRemoveNotification(observer, element, notification as CFString)
            }
            withExtendedLifetime(callback) {}
        }
    }

    private final class Callback: Sendable {
        let invoke: @Sendable () -> Void
        init(_ invoke: @escaping @Sendable () -> Void) { self.invoke = invoke }
    }

    @MainActor
    private final class Registration: AccessibilityObserverToken {
        private var cleanup: (() -> Void)?
        init(_ cleanup: (() -> Void)? = nil) { self.cleanup = cleanup }
        func cancel() {
            cleanup?()
            cleanup = nil
        }
    }
}
#endif

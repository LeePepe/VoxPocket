#if os(macOS)
import Foundation

final class ObservationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false

    func signal() {
        lock.lock()
        signaled = true
        lock.unlock()
    }

    func consumeSignal() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let value = signaled
        signaled = false
        return value
    }
}
#endif

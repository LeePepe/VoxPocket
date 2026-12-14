#if os(macOS)
import Foundation
import Synchronization
import XCTest
@testable import PlatformAdapters

final class SystemAudioMuteGuardTests: XCTestCase {
    func testRestoresUnchangedMuteAndRemovesListeners() async {
        let hardware = FakeSystemAudioHardware()
        let guardUnderTest = SystemAudioMuteGuard(hardware: hardware)
        let session = UUID()
        await guardUnderTest.muteAfterCueCompletion(sessionID: session)
        XCTAssertEqual(hardware.muteState(1), true)
        XCTAssertEqual(hardware.listenerCount, 2)
        await guardUnderTest.restore(sessionID: session)
        XCTAssertEqual(hardware.writes, [true, false])
        XCTAssertEqual(hardware.listenerCount, 0)
    }

    func testAlreadyMutedDeviceIsNeverUnmuted() async {
        let hardware = FakeSystemAudioHardware(muted: true)
        let guardUnderTest = SystemAudioMuteGuard(hardware: hardware)
        let session = UUID()
        await guardUnderTest.muteAfterCueCompletion(sessionID: session)
        await guardUnderTest.restore(sessionID: session)
        XCTAssertEqual(hardware.muteState(1), true)
        XCTAssertTrue(hardware.writes.isEmpty)
        XCTAssertEqual(hardware.listenerCount, 0)
    }

    func testExternalMuteToggleLatchesEvenWhenMutedAgain() async {
        let hardware = FakeSystemAudioHardware()
        let guardUnderTest = SystemAudioMuteGuard(hardware: hardware)
        let session = UUID()
        await guardUnderTest.muteAfterCueCompletion(sessionID: session)
        hardware.changeExternally(.mute(1)) { $0.muted = false }
        hardware.changeExternally(.mute(1)) { $0.muted = true }
        await guardUnderTest.restore(sessionID: session)
        XCTAssertEqual(hardware.writes, [true])
        XCTAssertEqual(hardware.listenerCount, 0)
    }

    func testDefaultOutputSwitchStillRestoresLeasedDeviceWhenItsMuteWasUntouched() async {
        let hardware = FakeSystemAudioHardware()
        let guardUnderTest = SystemAudioMuteGuard(hardware: hardware)
        let session = UUID()
        await guardUnderTest.muteAfterCueCompletion(sessionID: session)
        hardware.changeExternally(.defaultOutput) { $0.device = 2 }
        await guardUnderTest.restore(sessionID: session)
        XCTAssertEqual(hardware.writes, [true, false])
        XCTAssertEqual(hardware.muteState(1), false)
        XCTAssertEqual(hardware.listenerCount, 0)
    }

    func testStaleRestoreCannotUnmuteNewerLease() async {
        let hardware = FakeSystemAudioHardware()
        let guardUnderTest = SystemAudioMuteGuard(hardware: hardware)
        let first = UUID(), second = UUID(), third = UUID()
        await guardUnderTest.muteAfterCueCompletion(sessionID: first)
        await guardUnderTest.muteAfterCueCompletion(sessionID: second)
        await guardUnderTest.restore(sessionID: first)
        XCTAssertEqual(hardware.writes, [true])
        XCTAssertEqual(hardware.listenerCount, 2)
        await guardUnderTest.restore(sessionID: second)
        await guardUnderTest.muteAfterCueCompletion(sessionID: third)
        await guardUnderTest.restore(sessionID: second)
        XCTAssertEqual(hardware.writes, [true, false, true])
        await guardUnderTest.restore(sessionID: third)
        XCTAssertEqual(hardware.writes, [true, false, true, false])
        XCTAssertEqual(hardware.listenerCount, 0)
    }

    func testTerminationDrainsActiveLease() async {
        let hardware = FakeSystemAudioHardware()
        let guardUnderTest = SystemAudioMuteGuard(hardware: hardware)
        let session = UUID()
        await guardUnderTest.muteAfterCueCompletion(sessionID: session)
        await guardUnderTest.restoreAll()
        XCTAssertEqual(hardware.writes, [true, false])
        XCTAssertEqual(hardware.listenerCount, 0)
        await guardUnderTest.restore(sessionID: session)
        XCTAssertEqual(hardware.writes, [true, false])
    }

    func testDelayedExternalUnmuteAndRemuteStillSuppressesRestore() async {
        let hardware = FakeSystemAudioHardware()
        let guardUnderTest = SystemAudioMuteGuard(hardware: hardware)
        let session = UUID()
        await guardUnderTest.muteAfterCueCompletion(sessionID: session)
        // Simulate delayed CoreAudio notification where device is already muted again
        // by the time the callback executes.
        hardware.changeExternally(.mute(1)) { $0.muted = true }
        await guardUnderTest.restore(sessionID: session)
        XCTAssertEqual(hardware.writes, [true])
        XCTAssertEqual(hardware.listenerCount, 0)
    }

    func testShutdownClosesAcquisitionAndRestoresActiveLease() async {
        let hardware = FakeSystemAudioHardware()
        let guardUnderTest = SystemAudioMuteGuard(hardware: hardware)
        await guardUnderTest.muteAfterCueCompletion(sessionID: UUID())
        await guardUnderTest.shutdown()
        XCTAssertEqual(hardware.writes, [true, false])
        XCTAssertEqual(hardware.listenerCount, 0)

        await guardUnderTest.muteAfterCueCompletion(sessionID: UUID())
        XCTAssertEqual(hardware.writes, [true, false])
        XCTAssertEqual(hardware.listenerCount, 0)
    }
}

private final class FakeSystemAudioHardware: SystemAudioHardwareAdapter {
    struct Listener: Sendable {
        let property: SystemAudioProperty
        let queue: DispatchQueue
        let changed: @Sendable () -> Void
    }

    struct State {
        var muted: Bool
        var device: UInt32 = 1
        var writes: [Bool] = []
        var listeners: [UUID: Listener] = [:]
    }

    private let state: Mutex<State>
    var writes: [Bool] { state.withLock { $0.writes } }
    var listenerCount: Int { state.withLock { $0.listeners.count } }

    init(muted: Bool = false) { state = Mutex(State(muted: muted)) }

    func defaultOutputDevice() -> UInt32? { state.withLock { $0.device } }
    func muteState(_ device: UInt32) -> Bool? { state.withLock { $0.muted } }

    func setMute(_ device: UInt32, muted: Bool) -> Bool {
        state.withLock {
            $0.muted = muted
            $0.writes.append(muted)
            for listener in $0.listeners.values where listener.property == .mute(device) {
                listener.queue.async(execute: listener.changed)
            }
        }
        return true
    }

    func listen(
        to property: SystemAudioProperty, on queue: DispatchQueue, changed: @escaping @Sendable () -> Void
    ) -> UUID? {
        let token = UUID()
        state.withLock { $0.listeners[token] = Listener(property: property, queue: queue, changed: changed) }
        return token
    }

    func removeListener(_ token: UUID) {
        _ = state.withLock { $0.listeners.removeValue(forKey: token) }
    }

    func changeExternally(_ property: SystemAudioProperty, update: (inout State) -> Void) {
        let listeners = state.withLock { current in
            update(&current)
            return current.listeners.values.filter { $0.property == property }
        }
        for listener in listeners {
            listener.queue.sync(execute: listener.changed)
        }
    }
}
#endif

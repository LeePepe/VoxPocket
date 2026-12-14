import Foundation
import Synchronization

public protocol SystemAudioMuteGuarding: AnyObject, Sendable {
    func muteAfterCueCompletion(sessionID: UUID) async
    func restore(sessionID: UUID) async
    func restoreAll() async
    func shutdown() async
    func restoreSynchronously()
}

public extension SystemAudioMuteGuarding {
    func restoreAll() async { restoreSynchronously() }
    func shutdown() async { await restoreAll() }
}

public enum SystemAudioMuteRestorePolicy {
    public static func shouldRestore(
        wasMuted: Bool,
        currentMute: Bool?,
        userChangedMute: Bool,
        deviceAvailable: Bool
    ) -> Bool {
        !wasMuted && !userChangedMute && deviceAvailable && currentMute == true
    }
}

#if os(macOS)
import CoreAudio

/// Calls and listener delivery are serialized on the guard's queue.
protocol SystemAudioHardwareAdapter: Sendable {
    func defaultOutputDevice() -> AudioDeviceID?
    func muteState(_ device: AudioDeviceID) -> Bool?
    func setMute(_ device: AudioDeviceID, muted: Bool) -> Bool
    func listen(
        to property: SystemAudioProperty, on queue: DispatchQueue, changed: @escaping @Sendable () -> Void
    ) -> UUID?
    func removeListener(_ token: UUID)
}

enum SystemAudioProperty: Equatable, Sendable {
    case mute(AudioDeviceID)
    case defaultOutput
}

public final class SystemAudioMuteGuard: SystemAudioMuteGuarding {
    public static let shared = SystemAudioMuteGuard(hardware: CoreAudioHardwareAdapter())

    private struct Lease: Sendable {
        let observationID: UUID
        var sessionID: UUID
        let deviceID: AudioDeviceID
        let initialMuted: Bool
        var listeners: [UUID] = []
        var deviceMuteExternallyChanged = false
        var outputRouteChanged = false

        func restore(using hardware: any SystemAudioHardwareAdapter) {
            defer { listeners.forEach { hardware.removeListener($0) } }
            guard !initialMuted, !deviceMuteExternallyChanged else { return }
            let currentMute = hardware.muteState(deviceID)
            if SystemAudioMuteRestorePolicy.shouldRestore(
                wasMuted: initialMuted, currentMute: currentMute,
                userChangedMute: deviceMuteExternallyChanged, deviceAvailable: currentMute != nil
            ) {
                _ = hardware.setMute(deviceID, muted: false)
            }
        }
    }

    private struct GuardState: Sendable {
        var lease: Lease?
        var closed = false
    }

    private let hardware: any SystemAudioHardwareAdapter
    private let queue = DispatchQueue(label: "VoxPocket.SystemAudioMuteGuard")
    private let state = Mutex(GuardState())

    init(hardware: any SystemAudioHardwareAdapter) {
        self.hardware = hardware
    }

    deinit {
        let snapshot = state.withLock { current -> Lease? in
            current.closed = true
            defer { current.lease = nil }
            return current.lease
        }
        queue.async { [hardware] in snapshot?.restore(using: hardware) }
    }

    public func muteAfterCueCompletion(sessionID: UUID) async {
        guard !state.withLock({ $0.closed }) else { return }
        await enqueue { [self] in acquire(sessionID: sessionID) }
    }

    public func restore(sessionID: UUID) async {
        await enqueue { [self] in release(sessionID: sessionID) }
    }

    public func restoreAll() async {
        await enqueue { [self] in release(sessionID: nil) }
    }

    public func shutdown() async {
        state.withLock { $0.closed = true }
        await enqueue { [self] in release(sessionID: nil) }
    }

    public func restoreSynchronously() {
        if Thread.isMainThread {
            queue.async { [self] in release(sessionID: nil) }
        } else {
            queue.sync { release(sessionID: nil) }
        }
    }

    private func enqueue(_ operation: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                operation()
                continuation.resume()
            }
        }
    }

    private func acquire(sessionID: UUID) {
        // Reject new leases once termination/shutdown has begun.
        let (closed, transferred) = state.withLock { current -> (Bool, Bool) in
            if current.closed { return (true, false) }
            guard current.lease != nil else { return (false, false) }
            current.lease?.sessionID = sessionID
            return (false, true)
        }
        guard !closed, !transferred, let device = hardware.defaultOutputDevice(),
              let initialMuted = hardware.muteState(device) else { return }
        let observationID = UUID()
        var newLease = Lease(observationID: observationID, sessionID: sessionID, deviceID: device, initialMuted: initialMuted)
        guard !state.withLock({ $0.closed }),
              hardware.defaultOutputDevice() == device,
              hardware.muteState(device) == initialMuted,
              initialMuted || hardware.setMute(device, muted: true) else {
            return
        }
        // Register listeners after applying our own mute write so any subsequent
        // `.mute(device)` notification represents an external change (even if the user
        // toggles unmute + remute before the delayed CoreAudio notification runs).
        for property in [SystemAudioProperty.mute(device), .defaultOutput] {
            guard let token = hardware.listen(to: property, on: queue, changed: { [weak self] in
                self?.observeChange(property, observationID: observationID)
            }) else {
                newLease.listeners.forEach { hardware.removeListener($0) }
                if !initialMuted, hardware.muteState(device) == true {
                    _ = hardware.setMute(device, muted: false)
                }
                return
            }
            newLease.listeners.append(token)
        }
        if !initialMuted, hardware.muteState(device) != true {
            newLease.deviceMuteExternallyChanged = true
        }
        let installed = state.withLock { current -> Bool in
            guard !current.closed else { return false }
            current.lease = newLease
            return true
        }
        if !installed {
            newLease.restore(using: hardware)
        }
    }

    private func observeChange(_ property: SystemAudioProperty, observationID: UUID) {
        state.withLock { current in
            guard let active = current.lease, active.observationID == observationID else { return }
            switch property {
            case .mute(let device):
                guard device == active.deviceID else { return }
                current.lease?.deviceMuteExternallyChanged = true
            case .defaultOutput:
                current.lease?.outputRouteChanged = true
            }
        }
    }

    private func release(sessionID: UUID?) {
        let snapshot = state.withLock { current -> Lease? in
            guard sessionID == nil || current.lease?.sessionID == sessionID else { return nil }
            defer { current.lease = nil }
            return current.lease
        }
        snapshot?.restore(using: hardware)
    }
}

private final class CoreAudioHardwareAdapter: SystemAudioHardwareAdapter {
    // Sendable: The immutable CoreAudio block captures only a Sendable callback; delivery uses the registered queue.
    private struct Registration: @unchecked Sendable {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let queue: DispatchQueue
        let block: AudioObjectPropertyListenerBlock
    }

    private let registrations = Mutex<[UUID: Registration]>([:])

    func defaultOutputDevice() -> AudioDeviceID? {
        guard let device = read(.defaultOutput), device != 0 else { return nil }
        return device
    }

    func muteState(_ device: AudioDeviceID) -> Bool? {
        read(.mute(device)).map { $0 != 0 }
    }

    func setMute(_ device: AudioDeviceID, muted: Bool) -> Bool {
        var (object, address) = location(.mute(device))
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    func listen(
        to property: SystemAudioProperty, on queue: DispatchQueue, changed: @escaping @Sendable () -> Void
    ) -> UUID? {
        var (object, address) = location(property)
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
        guard AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr else { return nil }
        let token = UUID()
        registrations.withLock { $0[token] = Registration(object: object, address: address, queue: queue, block: block) }
        return token
    }

    func removeListener(_ token: UUID) {
        registrations.withLock { registrations in
            guard let registration = registrations.removeValue(forKey: token) else { return }
            var address = registration.address
            _ = AudioObjectRemovePropertyListenerBlock(registration.object, &address, registration.queue, registration.block)
        }
    }

    private func read(_ property: SystemAudioProperty) -> UInt32? {
        var (object, address) = location(property)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func location(_ property: SystemAudioProperty) -> (AudioObjectID, AudioObjectPropertyAddress) {
        switch property {
        case .mute(let device):
            (device, AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ))
        case .defaultOutput:
            (AudioObjectID(kAudioObjectSystemObject), AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ))
        }
    }
}
#else
public final class SystemAudioMuteGuard: SystemAudioMuteGuarding {
    public static let shared = SystemAudioMuteGuard()
    private init() {}
    public func muteAfterCueCompletion(sessionID: UUID) async {}
    public func restore(sessionID: UUID) async {}
    public func restoreAll() async {}
    public func restoreSynchronously() {}
}
#endif

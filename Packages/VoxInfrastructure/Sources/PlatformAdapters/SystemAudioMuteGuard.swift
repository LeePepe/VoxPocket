import Foundation
import Synchronization

public protocol SystemAudioMuteGuarding: AnyObject, Sendable {
    func muteAfterCueCompletion() async
    func restore() async
    func restoreSynchronously()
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

/// Temporarily mutes the current default output without overwriting user changes.
// SAFETY: All mutable session state is protected by the Synchronization Mutex; CoreAudio operations are idempotent and failure is best effort.
public final class SystemAudioMuteGuard: SystemAudioMuteGuarding, @unchecked Sendable {
    public static let shared = SystemAudioMuteGuard()
    private struct ListenerRegistration {
        let objectID: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private struct State: @unchecked Sendable {
        var saved: (deviceID: AudioDeviceID, wasMuted: Bool)?
        var forcedDevice: AudioDeviceID?
        var forcedMute: Bool?
        var userChangedMute = false
        var listeners: [ListenerRegistration] = []
    }
    private let state = Mutex(State(saved: nil, forcedDevice: nil, forcedMute: nil, userChangedMute: false))

    private init() {}

    deinit {
        restoreStateAndMuteIfOwned()
    }

    public func muteAfterCueCompletion() async {
        guard let device = defaultOutputDevice(), let wasMuted = muteState(device) else { return }
        let shouldMute = state.withLock { value -> Bool in
            guard value.saved == nil else { return false }
            value.saved = (device, wasMuted)
            value.forcedDevice = device
            value.forcedMute = true
            value.userChangedMute = false
            return true
        }
        guard shouldMute else { return }
        guard !wasMuted else { return }
        guard setMute(device, muted: true) else {
            state.withLock {
                $0.saved = nil
                $0.forcedDevice = nil
                $0.forcedMute = nil
            }
            return
        }
        installMuteListeners(for: device)
    }

    public func restoreSynchronously() {
        restoreStateAndMuteIfOwned()
    }

    public func restore() async {
        restoreStateAndMuteIfOwned()
    }

    private func restoreStateAndMuteIfOwned() {
        let snapshot = state.withLock { value -> (deviceID: AudioDeviceID, wasMuted: Bool, userChanged: Bool)? in
            let snapshot = value.saved.map { ($0.deviceID, $0.wasMuted, value.userChangedMute) }
            value.saved = nil
            value.forcedDevice = nil
            value.forcedMute = nil
            value.userChangedMute = false
            return snapshot
        }
        removeMuteListener()
        guard let snapshot else { return }
        let currentMute = muteState(snapshot.deviceID)
        guard SystemAudioMuteRestorePolicy.shouldRestore(
            wasMuted: snapshot.wasMuted,
            currentMute: currentMute,
            userChangedMute: snapshot.userChanged,
            deviceAvailable: currentMute != nil
        ) else { return }
        _ = setMute(snapshot.deviceID, muted: false)
    }

    private func installMuteListeners(for device: AudioDeviceID) {
        removeMuteListener()
        let muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let muteListener: AudioObjectPropertyListenerBlock = { [weak self, device] _, _ in
            guard let self, let forced = self.state.withLock({ $0.forcedMute }) else { return }
            guard let current = self.muteState(device), current != forced else { return }
            self.state.withLock { $0.userChangedMute = true }
        }
        registerListener(objectID: device, address: muteAddress, block: muteListener)

        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        let defaultOutputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defaultOutputListener: AudioObjectPropertyListenerBlock = { [weak self, device] _, _ in
            guard let self, self.defaultOutputDevice() != device else { return }
            Task { [weak self] in self?.restoreStateAndMuteIfOwned() }
        }
        registerListener(objectID: systemObject, address: defaultOutputAddress, block: defaultOutputListener)

        let devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devicesListener: AudioObjectPropertyListenerBlock = { [weak self, device] _, _ in
            guard let self, self.muteState(device) == nil else { return }
            Task { [weak self] in self?.restoreStateAndMuteIfOwned() }
        }
        registerListener(objectID: systemObject, address: devicesAddress, block: devicesListener)
    }

    private func registerListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        block: @escaping AudioObjectPropertyListenerBlock
    ) {
        var mutableAddress = address
        guard AudioObjectAddPropertyListenerBlock(objectID, &mutableAddress, nil, block) == noErr else { return }
        state.withLock { $0.listeners.append(ListenerRegistration(objectID: objectID, address: address, block: block)) }
    }

    private func removeMuteListener() {
        let registrations = state.withLock { value -> [ListenerRegistration] in
            let registrations = value.listeners
            value.listeners.removeAll()
            return registrations
        }
        for registration in registrations {
            var address = registration.address
            _ = AudioObjectRemovePropertyListenerBlock(registration.objectID, &address, nil, registration.block)
        }
    }

    private func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != 0 else { return nil }
        return device
    }

    private func muteState(_ device: AudioDeviceID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    @discardableResult
    private func setMute(_ device: AudioDeviceID, muted: Bool) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = muted ? UInt32(1) : UInt32(0)
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr
    }
}
#else
// SAFETY: This no-op platform implementation has no mutable state and preserves the same Sendable contract.
public final class SystemAudioMuteGuard: SystemAudioMuteGuarding, @unchecked Sendable {
    public static let shared = SystemAudioMuteGuard()
    private init() {}
    public func muteAfterCueCompletion() async {}
    public func restore() async {}
    public func restoreSynchronously() {}
}
#endif

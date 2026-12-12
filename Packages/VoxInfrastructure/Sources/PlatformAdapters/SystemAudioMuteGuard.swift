import Foundation
import Synchronization

public protocol SystemAudioMuteGuarding: AnyObject, Sendable {
    func muteAfterCueCompletion() async
    func restore() async
    func restoreSynchronously()
}

#if os(macOS)
import CoreAudio

/// Temporarily mutes the current default output without overwriting user changes.
// SAFETY: All mutable session state is protected by the Synchronization Mutex; CoreAudio operations are idempotent and failure is best effort.
public final class SystemAudioMuteGuard: SystemAudioMuteGuarding, @unchecked Sendable {
    public static let shared = SystemAudioMuteGuard()
    private struct State: @unchecked Sendable {
        var saved: (deviceID: AudioDeviceID, wasMuted: Bool)?
        var forcedDevice: AudioDeviceID?
        var forcedMute: Bool?
        var userChangedMute = false
        var listener: AudioObjectPropertyListenerBlock?
        var listenerDevice: AudioDeviceID?
    }
    private let state = Mutex(State(saved: nil, forcedDevice: nil, forcedMute: nil, userChangedMute: false, listener: nil, listenerDevice: nil))

    private init() {}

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
        installMuteListener(for: device)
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
        guard let snapshot, !snapshot.wasMuted, !snapshot.userChanged,
              let currentMute = muteState(snapshot.deviceID), currentMute == true else { return }
        _ = setMute(snapshot.deviceID, muted: false)
    }

    private func installMuteListener(for device: AudioDeviceID) {
        removeMuteListener()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener: AudioObjectPropertyListenerBlock = { [weak self, device] _, _ in
            guard let self, let forced = self.state.withLock({ $0.forcedMute }) else { return }
            guard let current = self.muteState(device), current != forced else { return }
            self.state.withLock { $0.userChangedMute = true }
        }
        guard AudioObjectAddPropertyListenerBlock(device, &address, nil, listener) == noErr else { return }
        state.withLock {
            $0.listener = listener
            $0.listenerDevice = device
        }
    }

    private func removeMuteListener() {
        let handles = state.withLock { value -> (AudioDeviceID, AudioObjectPropertyListenerBlock)? in
            guard let device = value.listenerDevice, let listener = value.listener else { return nil }
            value.listener = nil
            value.listenerDevice = nil
            return (device, listener)
        }
        guard let (device, listener) = handles else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(device, &address, nil, listener)
        // Listener handles are cleared under the state mutex before removal.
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

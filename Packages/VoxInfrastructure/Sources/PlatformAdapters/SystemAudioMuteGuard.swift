import Foundation
import Synchronization

public protocol SystemAudioMuteGuarding: AnyObject, Sendable {
    func muteAfterCueCompletion() async
    func restore() async
}

#if os(macOS)
import CoreAudio

/// Temporarily mutes the current default output without overwriting user changes.
// SAFETY: All mutable session state is protected by the Synchronization Mutex; CoreAudio operations are idempotent and failure is best effort.
public final class SystemAudioMuteGuard: SystemAudioMuteGuarding, @unchecked Sendable {
    public static let shared = SystemAudioMuteGuard()
    private struct State: Sendable {
        var saved: (deviceID: AudioDeviceID, wasMuted: Bool)?
        var forcedDevice: AudioDeviceID?
        var forcedMute: Bool?
    }
    private let state = Mutex(State(saved: nil, forcedDevice: nil, forcedMute: nil))

    private init() {}

    public func muteAfterCueCompletion() async {
        guard let device = defaultOutputDevice(), let wasMuted = muteState(device) else { return }
        let shouldMute = state.withLock { value -> Bool in
            guard value.saved == nil else { return false }
            value.saved = (device, wasMuted)
            value.forcedDevice = device
            value.forcedMute = true
            return true
        }
        guard shouldMute else { return }
        guard !wasMuted else { return }
        _ = setMute(device, muted: true)
    }

    public func restore() async {
        let snapshot = state.withLock { value -> (deviceID: AudioDeviceID, wasMuted: Bool)? in
            let snapshot = value.saved
            value.saved = nil
            value.forcedDevice = nil
            value.forcedMute = nil
            return snapshot
        }
        guard let snapshot, let currentMute = muteState(snapshot.deviceID) else { return }
        guard currentMute == true, !snapshot.wasMuted else { return }
        _ = setMute(snapshot.deviceID, muted: false)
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
}
#endif

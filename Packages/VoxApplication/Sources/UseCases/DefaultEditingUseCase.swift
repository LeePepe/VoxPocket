import Foundation
import Combine
import Synchronization
import CoreModels

/// 编辑用例简化实现
///
/// 使用 `CurrentValueSubject` 管理文本状态，
/// 暂不依赖完整的 TextHistory 补丁系统。
// SAFETY: Sendable: Combine CurrentValueSubject is bridged while mutable voice-zone state is guarded by Mutex<VoiceZoneState>.
public final class DefaultEditingUseCase: EditingUseCase, @unchecked Sendable {

    private let textSubject: CurrentValueSubject<String, Never>

    // MARK: - 语音区域状态

    private struct VoiceZoneState: Sendable {
        var voiceAnchorLocation: Int? = nil
        var isVoiceZoneLocked: Bool = false
    }

    private let state = Mutex(VoiceZoneState())

    public var currentText: String { textSubject.value }

    public var currentTextPublisher: AnyPublisher<String, Never> {
        textSubject.eraseToAnyPublisher()
    }

    public var voiceAnchorLocation: Int? { state.withLock { $0.voiceAnchorLocation } }
    public var isVoiceZoneLocked: Bool { state.withLock { $0.isVoiceZoneLocked } }

    public init(initialText: String = "") {
        self.textSubject = CurrentValueSubject<String, Never>(initialText)
    }

    // MARK: - Voice Zone API

    public func setVoiceAnchor(_ location: Int) {
        state.withLock { $0.voiceAnchorLocation = max(0, location) }
    }

    public func clearVoiceAnchor() {
        state.withLock { $0.voiceAnchorLocation = nil }
    }

    public func setVoiceZoneLocked(_ locked: Bool) {
        state.withLock { $0.isVoiceZoneLocked = locked }
    }

    public func replaceVoiceZone(with text: String) throws {
        let updatedText = try state.withLock { s -> String in
            guard let anchor = s.voiceAnchorLocation else {
                throw NSError(domain: "DefaultEditingUseCase", code: -2,
                              userInfo: [NSLocalizedDescriptionKey: "语音锚点未设置，无法替换语音区域"])
            }
            let nsString = textSubject.value as NSString
            let alignedAnchor = Self.alignedUTF16Offset(anchor, in: nsString)
            let prefix = nsString.substring(to: alignedAnchor)
            return prefix + text
        }
        textSubject.send(updatedText)
    }

    // MARK: - 编辑操作（含语音区域锁定检查）

    public func applyEdit(range: CoreModels.TextRange, newText: String) throws {
        let updatedText = try state.withLock { s -> String in
            if s.isVoiceZoneLocked && Self.rangeOverlapsVoiceZone(range, anchor: s.voiceAnchorLocation) {
                throw voiceZoneLockError()
            }
            let nsString = textSubject.value as NSString
            let nsRange = NSRange(location: range.location, length: range.length)

            guard nsRange.location >= 0,
                  nsRange.length >= 0,
                  nsRange.location + nsRange.length <= nsString.length else {
                throw NSError(domain: "DefaultEditingUseCase", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "编辑范围超出文本长度"])
            }

            return nsString.replacingCharacters(in: nsRange, with: newText)
        }
        textSubject.send(updatedText)
    }

    public func replaceAll(with text: String) throws {
        try state.withLock { s in
            guard !s.isVoiceZoneLocked else {
                throw voiceZoneLockError()
            }
        }
        textSubject.send(text)
    }

    public func insert(_ text: String, at location: Int) throws {
        let updatedText = try state.withLock { s -> String in
            if s.isVoiceZoneLocked {
                let anchor = s.voiceAnchorLocation ?? Int.max
                if location >= anchor {
                    throw voiceZoneLockError()
                }
            }
            let nsString = textSubject.value as NSString
            guard location >= 0, location <= nsString.length else {
                throw NSError(domain: "DefaultEditingUseCase", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "插入位置超出文本长度"])
            }
            return nsString.inserting(text, at: location)
        }
        textSubject.send(updatedText)
    }

    public func delete(range: CoreModels.TextRange) throws {
        let updatedText = try state.withLock { s -> String in
            if s.isVoiceZoneLocked && Self.rangeOverlapsVoiceZone(range, anchor: s.voiceAnchorLocation) {
                throw voiceZoneLockError()
            }
            let nsRange = NSRange(location: range.location, length: range.length)
            let nsString = textSubject.value as NSString
            guard nsRange.location >= 0,
                  nsRange.length >= 0,
                  nsRange.location + nsRange.length <= nsString.length else {
                throw NSError(domain: "DefaultEditingUseCase", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "删除范围超出文本长度"])
            }
            return nsString.replacingCharacters(in: nsRange, with: "")
        }
        textSubject.send(updatedText)
    }

    public func append(_ text: String) throws {
        let updatedText = try state.withLock { s -> String in
            guard !s.isVoiceZoneLocked else {
                throw voiceZoneLockError()
            }
            return textSubject.value + text
        }
        textSubject.send(updatedText)
    }

    public func mergeRecentEdits() {
        // 简化实现暂不支持合并
    }

    // MARK: - 辅助方法

    private static func alignedUTF16Offset(_ rawOffset: Int, in nsString: NSString) -> Int {
        let clamped = max(0, min(rawOffset, nsString.length))
        guard clamped > 0, clamped < nsString.length else {
            return clamped
        }
        let composedRange = nsString.rangeOfComposedCharacterSequence(at: clamped)
        if composedRange.location < clamped && NSMaxRange(composedRange) > clamped {
            return composedRange.location
        }
        return clamped
    }

    private func voiceZoneLockError() -> NSError {
        NSError(
            domain: "DefaultEditingUseCase",
            code: -3,
            userInfo: [NSLocalizedDescriptionKey: "语音区域已锁定，无法修改语音区域内容"]
        )
    }

    /// 判断给定范围是否与语音区域（从 anchor 到文本末尾）重叠
    private static func rangeOverlapsVoiceZone(_ range: CoreModels.TextRange, anchor: Int?) -> Bool {
        guard let anchor else { return false }
        return range.location + range.length > anchor
    }
}

// MARK: - NSString helper

private extension NSString {
    func inserting(_ string: String, at index: Int) -> String {
        let mutable = NSMutableString(string: self)
        mutable.insert(string, at: index)
        return mutable as String
    }
}

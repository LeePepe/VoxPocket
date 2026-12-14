#if os(macOS)
import Foundation
import PlatformAdapters

@MainActor
public protocol PostPasteEditObservationUseCase: AnyObject {
    func start(pastedText: String, replacing target: FocusedContextSnapshot)
}

@MainActor
public final class DefaultPostPasteEditObservationUseCase: PostPasteEditObservationUseCase {
    public static let observationDuration: Duration = .seconds(15)
    public static let replacementSettleDuration: Duration = .milliseconds(750)

    enum Event: Sendable { case axEvent, settled(UInt64) }
    private let accessibility: any AccessibilityService
    private let backend: any AccessibilityObserverBackend
    private let scheduler: any AccessibilityObservationScheduler
    private let dictionary: any VoiceDictionaryUseCase
    private var observation: Task<Void, Never>?

    public init(accessibility: any AccessibilityService, dictionary: any VoiceDictionaryUseCase,
                backend: any AccessibilityObserverBackend = MacOSAccessibilityObserverBackend.shared,
                scheduler: any AccessibilityObservationScheduler = ContinuousAccessibilityObservationScheduler()) {
        self.accessibility = accessibility
        self.dictionary = dictionary
        self.backend = backend
        self.scheduler = scheduler
    }

    deinit { observation?.cancel() }

    public func start(pastedText: String, replacing target: FocusedContextSnapshot) {
        observation?.cancel()
        observation = nil
        guard let selection = target.selectionRange, selection.location >= 0,
              !pastedText.isEmpty, pastedText.utf16.count <= 1_200,
              selection.location <= Int.max - pastedText.utf16.count else { return }
        let span = NSRange(location: selection.location, length: pastedText.utf16.count)
        let events = AsyncStream<Event>.makeStream()
        let token = backend.start(for: target) { events.continuation.yield(.axEvent) }
        let timeout = Task { [scheduler] in
            defer { events.continuation.finish() }
            try await scheduler.sleep(for: Self.observationDuration)
        }
        observation = Task { [accessibility, dictionary, scheduler] in
            var settleTask: Task<Void, Error>?
            defer {
                settleTask?.cancel()
                timeout.cancel()
                token.cancel()
                events.continuation.finish()
            }
            guard await dictionary.isLearningEnabled(), !Task.isCancelled else { return }
            var selected: FocusedContextSnapshot?
            var pendingCandidate: (source: String, replacement: String)?
            var settleGeneration: UInt64 = 0
            for await event in events.stream {
                guard !Task.isCancelled else { return }
                if case let .settled(generation) = event {
                    guard generation == settleGeneration, let pendingCandidate else { continue }
                    _ = await dictionary.recordCorrection(source: pendingCandidate.source, replacement: pendingCandidate.replacement)
                    return
                }
                guard let current = await accessibility.focusedContextSnapshot(matching: target),
                      !Task.isCancelled, current.application == target.application,
                      current.elementIdentity == target.elementIdentity,
                      current.elementIdentifier == target.elementIdentifier else { return }
                settleTask?.cancel()
                if !current.selected.isEmpty {
                    selected = current
                    pendingCandidate = nil
                } else if let selected, let correction = Self.replacement(from: selected, to: current, original: pastedText, span: span) {
                    pendingCandidate = correction
                    settleGeneration += 1
                    settleTask = Task { [generation = settleGeneration] in
                        try await scheduler.sleep(for: Self.replacementSettleDuration)
                        try Task.checkCancellation()
                        events.continuation.yield(.settled(generation))
                    }
                } else {
                    pendingCandidate = nil
                    selected = nil
                }
            }
        }
    }

    // The selected text must correspond to the original pasted span at that exact offset.
    // Both snapshots must agree on the unchanged portions around the selection and caret.
    static func replacement(from before: FocusedContextSnapshot, to after: FocusedContextSnapshot,
                            original: String, span: NSRange) -> (source: String, replacement: String)? {
        guard let selection = before.selectionRange, let caret = after.selectionRange,
              selection.location >= span.location, selection.length > 0,
              selection.location <= NSMaxRange(span), selection.length <= NSMaxRange(span) - selection.location,
              selection.length == before.selected.utf16.count, caret.length == 0, after.selected.isEmpty,
              caret.location > selection.location else { return nil }
        let offset = selection.location - span.location
        let originalUTF16 = Array(original.utf16)
        guard originalUTF16.count == span.length else { return nil }
        let selectionEnd = offset + selection.length
        guard before.prefix.utf16.suffix(offset).elementsEqual(originalUTF16[..<offset]),
              before.selected.utf16.elementsEqual(originalUTF16[offset..<selectionEnd]),
              before.suffix.utf16.prefix(span.length - selectionEnd).elementsEqual(originalUTF16[selectionEnd...]),
              before.suffix.utf16.elementsEqual(after.suffix.utf16) else { return nil }

        let insertedLength = caret.location - selection.location
        let afterPrefix = Array(after.prefix.utf16)
        guard insertedLength <= afterPrefix.count else { return nil }
        let unchanged = afterPrefix.dropLast(insertedLength)
        let overlap = min(unchanged.count, before.prefix.utf16.count)
        guard overlap >= offset,
              unchanged.suffix(overlap).elementsEqual(before.prefix.utf16.suffix(overlap)) else { return nil }
        let replacement = String(decoding: afterPrefix.suffix(insertedLength), as: UTF16.self)
        guard replacement != before.selected,
              [replacement, before.selected].allSatisfy({ text in
                  !text.isEmpty && text.count <= 64 && text.allSatisfy { $0.isLetter || $0.isNumber }
              }) else { return nil }
        return (before.selected, replacement)
    }
}
#endif

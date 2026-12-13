import PlatformAdapters
import Persistence

/// Evaluate against the provider actually executing the request, not a preferred provider.
public enum RefinementPromptContextPolicy: Sendable {
    public struct Context: Sendable {
        public let focusedText: String?
        public let dictionaryHints: [String]
    }

    public static func effectiveContext(
        isOnDevice: Bool,
        focusedContext: FocusedContextSnapshot?,
        dictionaryEntries: [VoiceDictionaryEntry],
        focusedContextEnabled: Bool,
        dictionaryHintsEnabled: Bool
    ) -> Context {
        guard isOnDevice else { return Context(focusedText: nil, dictionaryHints: []) }
        let focusedText = focusedContextEnabled ? focusedContext.map {
            String(decoding: Array($0.prefix.utf16.suffix(256)), as: UTF16.self)
                + String(decoding: Array($0.selected.utf16.prefix(256)), as: UTF16.self)
                + String(decoding: Array($0.suffix.utf16.prefix(256)), as: UTF16.self)
        } : nil
        let hints = dictionaryHintsEnabled ? Array(dictionaryEntries.lazy.filter {
            $0.occurrences >= 2 && !$0.source.isEmpty && !$0.replacement.isEmpty
                && $0.source.utf16.prefix(65).count <= 64 && $0.replacement.utf16.prefix(65).count <= 64
        }.prefix(12).map { "\($0.source) → \($0.replacement)" }) : []
        return Context(focusedText: focusedText, dictionaryHints: hints)
    }
}

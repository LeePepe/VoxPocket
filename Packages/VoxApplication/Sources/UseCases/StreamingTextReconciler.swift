import Foundation

/// Reconciles cumulative raw transcription snapshots with incremental refined text.
///
/// The reconciler owns freeze windows, overlap removal, revision handling, divergence
/// fallback, and idempotent finalization so every streaming consumer shares one policy.
public struct StreamingTextReconciler: Sendable {
    public private(set) var frozenOutput = ""
    public private(set) var overlapContext = ""
    public private(set) var lastSnapshot = ""
    public private(set) var pendingDelta = ""
    public private(set) var shouldUseRawFallback = false
    private var frozenRawPrefix = ""
    private var finalizedOutput: String?
    private var lastRenderedOutput = ""

    fileprivate static let maximumDelta = 600
    fileprivate static let maximumContext = 240
    fileprivate static let terminators = Set("。！？.!?\n")

    public init() {}

    public mutating func reset() {
        frozenOutput = ""
        overlapContext = ""
        lastSnapshot = ""
        pendingDelta = ""
        shouldUseRawFallback = false
        frozenRawPrefix = ""
        finalizedOutput = nil
        lastRenderedOutput = ""
    }

    public mutating func reduce(snapshot: String, refined: String, pauseBoundary: Bool = false) -> String {
        if let finalizedOutput { return finalizedOutput }
        guard !refined.isEmpty else {
            return shouldUseRawFallback || lastRenderedOutput.isEmpty ? snapshot : lastRenderedOutput
        }
        let reconciledRefinement = deduplicateRepeatedSentences(refined, raw: snapshot)
        guard !shouldUseRawFallback else {
            lastSnapshot = snapshot
            lastRenderedOutput = snapshot
            return snapshot
        }
        guard !Self.isExtremeDivergence(raw: snapshot, refined: reconciledRefinement) else {
            shouldUseRawFallback = true
            lastSnapshot = snapshot
            pendingDelta = String(snapshot.suffix(Self.maximumDelta))
            lastRenderedOutput = snapshot
            return snapshot
        }

        reconcileRawRevision(snapshot)
        reconcileRefinedRevision(reconciledRefinement)
        let unfrozenRaw = String(snapshot.dropFirst(frozenRawPrefix.count))
        let rawWindow = String(unfrozenRaw.prefix(Self.maximumDelta))
        pendingDelta = rawWindow
        let rawCharacters = Array(rawWindow)
        let sentenceBoundary = rawCharacters.lastIndex(where: Self.terminators.contains).map { $0 + 1 }
        let shouldFreeze = sentenceBoundary != nil || unfrozenRaw.count >= Self.maximumDelta
            || (pauseBoundary && !unfrozenRaw.isEmpty)
        guard shouldFreeze else {
            lastSnapshot = snapshot
            lastRenderedOutput = rendered(reconciledRefinement)
            return lastRenderedOutput
        }

        let rawFreezeCount = min(sentenceBoundary ?? Self.maximumDelta, rawWindow.count)
        let candidateTail = unfrozenRefinedTail(reconciledRefinement)
        let boundedRefinedTail = String(candidateTail.prefix(Self.maximumDelta))
        let refinedCharacters = Array(boundedRefinedTail)
        let refinedBoundary = refinedCharacters.lastIndex(where: Self.terminators.contains).map { $0 + 1 }
            ?? boundedRefinedTail.count
        let frozenTail = String(refinedCharacters.prefix(refinedBoundary))
        if frozenOutput.isEmpty || !reconciledRefinement.hasPrefix(frozenOutput) {
            frozenOutput = frozenTail
        } else {
            frozenOutput += frozenTail
        }
        frozenRawPrefix = String(snapshot.prefix(frozenRawPrefix.count + rawFreezeCount))
        pendingDelta = String(snapshot.dropFirst(frozenRawPrefix.count).prefix(Self.maximumDelta))
        overlapContext = Self.trailingSentenceContext(frozenOutput)
        lastSnapshot = snapshot
        lastRenderedOutput = rendered(reconciledRefinement)
        return lastRenderedOutput
    }

    public mutating func finalize(snapshot: String, refined: String) -> String {
        if let finalizedOutput { return finalizedOutput }
        guard !shouldUseRawFallback else {
            finalizedOutput = snapshot
            return snapshot
        }
        let output = reduce(snapshot: snapshot, refined: refined, pauseBoundary: true)
        finalizedOutput = shouldUseRawFallback ? snapshot : output
        return finalizedOutput ?? output
    }

    private mutating func reconcileRawRevision(_ snapshot: String) {
        guard !frozenRawPrefix.isEmpty, !snapshot.hasPrefix(frozenRawPrefix) else { return }
        frozenOutput = ""
        overlapContext = ""
        frozenRawPrefix = ""
        pendingDelta = String(snapshot.suffix(Self.maximumDelta))
    }

    private mutating func reconcileRefinedRevision(_ refined: String) {
        guard !frozenOutput.isEmpty, !refined.hasPrefix(frozenOutput) else { return }
        frozenOutput = ""
        overlapContext = ""
        frozenRawPrefix = ""
        pendingDelta = String(lastSnapshot.suffix(Self.maximumDelta))
    }

    private func unfrozenRefinedTail(_ refined: String) -> String {
        guard !frozenOutput.isEmpty, refined.hasPrefix(frozenOutput) else { return refined }
        return String(refined.dropFirst(frozenOutput.count))
    }

    private func rendered(_ refined: String) -> String {
        guard !shouldUseRawFallback else { return lastSnapshot }
        guard !frozenOutput.isEmpty else { return refined }
        let tail = unfrozenRefinedTail(refined)
        return frozenOutput + removeOverlap(from: tail)
    }

    private func removeOverlap(from tail: String) -> String {
        let frozen = Array(overlapContext)
        let next = Array(tail)
        let maximum = min(frozen.count, next.count)
        guard maximum > 1 else { return tail }
        for count in stride(from: maximum, through: 2, by: -1) {
            let left = normalizedOverlap(String(frozen.suffix(count)))
            let right = normalizedOverlap(String(next.prefix(count)))
            guard left.count >= 2, left == right else { continue }
            return String(next.dropFirst(count))
        }
        return tail
    }

    fileprivate static func trailingSentenceContext(_ text: String) -> String {
        let characters = Array(text.suffix(Self.maximumContext))
        let boundaries = characters.indices.filter { Self.terminators.contains(characters[$0]) }
        let endsAtBoundary = boundaries.last == characters.indices.last
        let precedingBoundaries = endsAtBoundary ? 3 : 2
        let start = boundaries.count >= precedingBoundaries ? boundaries[boundaries.count - precedingBoundaries] + 1 : 0
        return String(characters[start...])
    }

    private func normalizedOverlap(_ text: String) -> String {
        String(text.filter { $0.isLetter || $0.isNumber })
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private func deduplicateRepeatedSentences(_ text: String, raw: String) -> String {
        let rawSentenceCounts = sentenceCounts(in: raw)
        let characters = Array(text)
        var result = ""
        var segmentStart = 0
        var previousSentence: String?
        var emittedCounts: [String: Int] = [:]
        for index in characters.indices where Self.terminators.contains(characters[index]) {
            let segment = String(characters[segmentStart..<index])
            let normalized = normalizedOverlap(segment)
            let emittedCount = emittedCounts[normalized, default: 0]
            if normalized.isEmpty || normalized != previousSentence
                || emittedCount < rawSentenceCounts[normalized, default: 0] {
                result += segment + String(characters[index])
            }
            if !normalized.isEmpty {
                previousSentence = normalized
                emittedCounts[normalized] = emittedCount + 1
            }
            segmentStart = index + 1
        }
        result += String(characters[segmentStart...])
        return result
    }

    private func sentenceCounts(in text: String) -> [String: Int] {
        let characters = Array(text)
        var counts: [String: Int] = [:]
        var segmentStart = 0
        for index in characters.indices where Self.terminators.contains(characters[index]) {
            let normalized = normalizedOverlap(String(characters[segmentStart..<index]))
            if !normalized.isEmpty { counts[normalized, default: 0] += 1 }
            segmentStart = index + 1
        }
        let trailing = normalizedOverlap(String(characters[segmentStart...]))
        if !trailing.isEmpty { counts[trailing, default: 0] += 1 }
        return counts
    }

    static func containsSubstantiveContent(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    static func isExtremeDivergence(raw: String, refined: String) -> Bool {
        // 防御异常流式精炼将含实质内容的句子坍缩为纯标点或空白（如仅剩单个“。”）。
        if containsSubstantiveContent(raw), !containsSubstantiveContent(refined) {
            return true
        }
        let rawCount = raw.count
        let refinedCount = refined.count
        let difference = abs(rawCount - refinedCount)
        guard difference >= 48 else { return false }
        let larger = max(rawCount, refinedCount)
        let smaller = min(rawCount, refinedCount)
        return Double(larger) > 3 * Double(smaller)
    }
}

/// Freezes only completed requests. A revised raw prefix invalidates just the affected windows.
struct StreamingRefinementWindows: Sendable {
    struct Window: Sendable {
        let raw: String
        let context: String
        let freezes: Bool

        var prompt: String? {
            RefinementPromptContextPolicy.streamingWindowPrompt(isOnDevice: true, precedingContext: context)
        }
    }

    private struct Segment: Sendable {
        let raw: String
        let output: String
    }

    private var frozen: [Segment] = []
    private var provisional: Segment?
    private var lastSnapshotAt: ContinuousClock.Instant?
    private(set) var diverged = false

    mutating func begin(_ snapshot: String, at time: ContinuousClock.Instant) {
        var remaining = snapshot[...]
        let valid = frozen.prefix { segment in
            guard remaining.hasPrefix(segment.raw) else { return false }
            remaining = remaining.dropFirst(segment.raw.count)
            return true
        }
        frozen = Array(valid)
        if let provisional, let lastSnapshotAt,
           lastSnapshotAt.duration(to: time) >= .milliseconds(800),
           remaining.hasPrefix(provisional.raw), remaining.count > provisional.raw.count {
            frozen.append(provisional)
        }
        provisional = nil
        lastSnapshotAt = time
    }

    func next(in snapshot: String) -> Window? {
        guard !diverged else { return nil }
        let offset = frozen.reduce(0) { $0 + $1.raw.count }
        let remaining = snapshot.dropFirst(offset)
        guard !remaining.isEmpty else { return nil }
        let context = StreamingTextReconciler.trailingSentenceContext(String(snapshot.prefix(offset)))

        // 未冻结文本整体不超过单窗上限时，作为单个窗口一次提交给 LLM 精炼：
        // 避免包含句中标点且末尾无标点的多句终稿（如 "第一句。第二句"）被拆成 2 次串行 HTTP 请求。
        // 若末尾已落句末标点则冻结整段；否则标记为 provisional（超过 800ms 后若后续继续增长会自动冻结）。
        if remaining.count <= StreamingTextReconciler.maximumDelta {
            let raw = String(remaining)
            let endsAtBoundary = raw.last.map(StreamingTextReconciler.terminators.contains) ?? false
            let freezes = endsAtBoundary || raw.count == StreamingTextReconciler.maximumDelta
            return Window(raw: raw, context: context, freezes: freezes)
        }

        // 超长文本（> maximumDelta）按单窗上限内的最后句末标点切分并冻结前段，保留分窗保护。
        let bounded = remaining.prefix(StreamingTextReconciler.maximumDelta)
        let boundary = bounded.lastIndex(where: StreamingTextReconciler.terminators.contains)
        let raw = boundary.map { String(bounded[...$0]) } ?? String(bounded)
        return Window(raw: raw, context: context, freezes: true)
    }

    mutating func complete(_ window: Window, refined: String) {
        let text = refined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            let raw = Segment(raw: window.raw, output: window.raw)
            if window.freezes { frozen.append(raw) } else { provisional = raw }
            return
        }
        guard !StreamingTextReconciler.isExtremeDivergence(raw: window.raw, refined: text) else {
            diverged = true
            return
        }
        let segment = Segment(raw: window.raw, output: renderWindow(window, text: text))
        if window.freezes { frozen.append(segment) } else { provisional = segment }
    }

    func renderPartial(_ text: String, in window: Window) -> String {
        frozen.map(\.output).joined() + renderWindow(window, text: text)
    }

    func result(for snapshot: String) -> String {
        guard !diverged else { return snapshot }
        return frozen.map(\.output).joined() + (provisional?.output ?? "")
    }

    private func renderWindow(_ window: Window, text: String) -> String {
        let leading = window.raw.prefix(while: \.isWhitespace)
        let trailing = window.raw.reversed().prefix(while: \.isWhitespace).reversed()
        return String(leading) + text.trimmingCharacters(in: .whitespacesAndNewlines) + String(trailing)
    }
}

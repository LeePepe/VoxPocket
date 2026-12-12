import Foundation

struct StreamingFreezeReducer: Sendable {
    private(set) var frozenOutput = ""
    private(set) var overlapContext = ""
    private(set) var lastSnapshot = ""
    private(set) var pendingDelta = ""

    mutating func reset() {
        frozenOutput = ""
        overlapContext = ""
        lastSnapshot = ""
        pendingDelta = ""
    }

    mutating func reduce(snapshot: String, refined: String) -> String {
        guard !refined.isEmpty else { return snapshot }
        let delta = snapshot.count >= lastSnapshot.count ? String(snapshot.dropFirst(lastSnapshot.count)) : snapshot
        pendingDelta += delta
        lastSnapshot = snapshot
        let endsSentence = pendingDelta.contains { "。！？.!?\n".contains($0) }
        guard endsSentence || pendingDelta.count >= 600 else {
            if !frozenOutput.isEmpty && !refined.hasPrefix(frozenOutput) {
                frozenOutput = ""
                overlapContext = ""
                return refined
            }
            let liveSuffix = unfrozenTail(of: refined)
            return frozenOutput.isEmpty ? refined : frozenOutput + liveSuffix
        }

        let characters = Array(refined)
        let boundary = characters.lastIndex(where: { "。！？.!?\n".contains($0) })
        let preceding = boundary.map { String(characters[...$0]) } ?? String(refined.dropLast(min(600, refined.count)))
        let liveSuffix = boundary.map { String(characters.dropFirst($0 + 1)) } ?? String(refined.suffix(600))
        appendFinalized(preceding)
        pendingDelta = ""
        return frozenOutput + liveSuffix
    }

    private func unfrozenTail(of refined: String) -> String {
        guard !frozenOutput.isEmpty else { return refined }
        guard refined.hasPrefix(frozenOutput) else { return refined }
        return String(refined.dropFirst(frozenOutput.count))
    }

    private mutating func appendFinalized(_ preceding: String) {
        if frozenOutput.isEmpty {
            frozenOutput = preceding
        } else if preceding.hasPrefix(frozenOutput) {
            frozenOutput = preceding
        } else {
            // A revised model prefix invalidates the old frozen branch; adopt the new cumulative prefix.
            frozenOutput = preceding
        }
        overlapContext = String(frozenOutput.suffix(240))
    }

    private func commonOverlap(left: String, right: String) -> String {
        let maxLength = min(left.count, right.count)
        guard maxLength > 0 else { return "" }
        for length in stride(from: maxLength, through: 1, by: -1) {
            if left.suffix(length) == right.prefix(length) { return String(right.prefix(length)) }
        }
        return ""
    }
}

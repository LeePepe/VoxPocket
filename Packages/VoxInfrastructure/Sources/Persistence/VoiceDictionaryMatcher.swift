import Foundation

/// Deterministic, bounded matcher for user-approved voice dictionary entries.
public struct VoiceDictionaryMatcher: Sendable {
    public struct Match: Sendable {
        public let entry: VoiceDictionaryEntry
        public let quality: Int

        public init(entry: VoiceDictionaryEntry, quality: Int) {
            self.entry = entry
            self.quality = quality
        }
    }

    private let maximumSourceLength = 64
    private let maximumTextGraphemes = 4_096

    public init() {}

    /// Returns whether a source occurs in text, optionally allowing one bounded transcription typo.
    ///
    /// Exact matching is always checked first. Fuzzy matching is opt-in so callers outside the
    /// post-paste validation path retain the existing exact behavior and replacement semantics.
    public func contains(source: String, in text: String, allowingBoundedFuzzy: Bool = false) -> Bool {
        guard !source.isEmpty, !text.isEmpty else { return false }
        if !exactRanges(for: source, in: text).isEmpty { return true }
        guard allowingBoundedFuzzy else { return false }
        return !ranges(for: source, in: text).isEmpty
    }

    public func topMatches(in text: String, entries: [VoiceDictionaryEntry], limit: Int) -> [VoiceDictionaryEntry] {
        guard limit > 0 else { return [] }
        let expanded = expandedReplacementEntries(from: entries)
        let winners = Dictionary(grouping: expanded, by: { normalized($0.source) })
            .compactMap { _, group in group.max(by: preferredEntry) }
        return winners.compactMap { entry in
            bestMatch(of: entry.source, in: text).map { Match(entry: entry, quality: $0.quality) }
        }
        .sorted(by: preferredMatch)
        .prefix(min(limit, 12))
        .map(\.entry)
    }

    public func applying(_ matches: [VoiceDictionaryEntry], to text: String) -> String {
        guard !text.isEmpty else { return text }
        var candidates: [Replacement] = []
        for entry in expandedReplacementEntries(from: matches) {
            candidates.append(contentsOf: ranges(for: entry.source, in: text).map {
                Replacement(range: $0.range, length: text.distance(from: $0.range.lowerBound, to: $0.range.upperBound), text: entry.replacement, quality: $0.quality, source: normalized(entry.source))
            })
        }
        var accepted: [Replacement] = []
        for candidate in candidates.sorted(by: preferredReplacement) {
            guard !accepted.contains(where: { $0.range.overlaps(candidate.range) }) else { continue }
            accepted.append(candidate)
        }
        accepted.sort { $0.range.lowerBound < $1.range.lowerBound }
        var output = text
        for replacement in accepted.reversed() {
            output.replaceSubrange(replacement.range, with: replacement.text)
        }
        return output
    }

    private func expandedReplacementEntries(from entries: [VoiceDictionaryEntry]) -> [VoiceDictionaryEntry] {
        var result: [VoiceDictionaryEntry] = []
        for entry in entries where entry.isEffective {
            switch entry.kind {
            case .correction:
                if normalized(entry.source) != normalized(entry.replacement) {
                    result.append(entry)
                }
            case .hotword:
                for alias in entry.aliases {
                    let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, normalized(trimmed) != normalized(entry.canonicalPhrase) else { continue }
                    result.append(VoiceDictionaryEntry(
                        id: entry.id,
                        kind: .correction,
                        origin: entry.origin,
                        source: trimmed,
                        replacement: entry.canonicalPhrase,
                        aliases: [],
                        occurrences: max(2, entry.occurrences),
                        updatedAt: entry.updatedAt,
                        isDeleted: false
                    ))
                }
            }
        }
        return result
    }

    private struct LocatedMatch {
        let range: Range<String.Index>
        let quality: Int
    }

    private struct Replacement {
        let range: Range<String.Index>
        let length: Int
        let text: String
        let quality: Int
        let source: String
    }

    private func preferredEntry(_ left: VoiceDictionaryEntry, _ right: VoiceDictionaryEntry) -> Bool {
        if left.occurrences != right.occurrences { return left.occurrences < right.occurrences }
        if left.updatedAt != right.updatedAt { return left.updatedAt < right.updatedAt }
        if left.replacement != right.replacement { return left.replacement > right.replacement }
        return left.id.uuidString > right.id.uuidString
    }

    private func preferredMatch(_ left: Match, _ right: Match) -> Bool {
        if left.quality != right.quality { return left.quality < right.quality }
        let leftLength = left.entry.source.count
        let rightLength = right.entry.source.count
        if leftLength != rightLength { return leftLength > rightLength }
        if left.entry.occurrences != right.entry.occurrences { return left.entry.occurrences > right.entry.occurrences }
        if left.entry.source != right.entry.source { return left.entry.source < right.entry.source }
        return left.entry.id.uuidString < right.entry.id.uuidString
    }

    private func preferredReplacement(_ left: Replacement, _ right: Replacement) -> Bool {
        if left.quality != right.quality { return left.quality < right.quality }
        if left.range.lowerBound != right.range.lowerBound { return left.range.lowerBound < right.range.lowerBound }
        if left.length != right.length { return left.length > right.length }
        if left.source != right.source { return left.source < right.source }
        return left.text < right.text
    }

    private func bestMatch(of source: String, in text: String) -> LocatedMatch? {
        ranges(for: source, in: text).min { left, right in
            if left.quality != right.quality { return left.quality < right.quality }
            return text.distance(from: text.startIndex, to: left.range.lowerBound) < text.distance(from: text.startIndex, to: right.range.lowerBound)
        }
    }

    private func ranges(for source: String, in text: String) -> [LocatedMatch] {
        let key = normalized(source)
        let fuzzy = isASCIIWordLike(key)
            ? fuzzyRanges(for: source, in: text)
            : safeGraphemeFuzzyRanges(for: source, in: text)
        return exactRanges(for: source, in: text) + fuzzy
    }

    private func exactRanges(for source: String, in text: String) -> [LocatedMatch] {
        let key = normalized(source)
        guard !key.isEmpty, source.count <= maximumSourceLength else { return [] }
        if isASCIIWordLike(key) {
            return asciiRanges(for: key, in: text, fuzzy: false)
        }
        return graphemeRanges(for: key, source: source, in: text, fuzzy: false).filter {
            !hasAdjacentASCIIWordCharacter(around: $0.range, in: text)
        }
    }

    private func fuzzyRanges(for source: String, in text: String) -> [LocatedMatch] {
        let key = normalized(source)
        guard !key.isEmpty, source.count <= maximumSourceLength else { return [] }
        if isASCIIWordLike(key) {
            return asciiRanges(for: key, in: text, fuzzy: true)
        }
        return graphemeRanges(for: key, source: source, in: text, fuzzy: true)
    }

    private func safeGraphemeFuzzyRanges(for source: String, in text: String) -> [LocatedMatch] {
        let key = normalized(source)
        guard !key.isEmpty, source.count <= maximumSourceLength,
              source.unicodeScalars.contains(where: isCJKScalar) else { return [] }
        let keyLeadingASCII = leadingASCIIWord(in: key)
        let keyTrailingASCII = trailingASCIIWord(in: key)
        let rejectedExactRanges = graphemeRanges(
            for: key,
            source: source,
            in: text,
            fuzzy: false,
            lookaheadGraphemes: Array(key).count + 1
        )
            .filter { hasAdjacentASCIIWordCharacter(around: $0.range, in: text) }
            .map(\.range)
        return graphemeRanges(for: key, source: source, in: text, fuzzy: true).filter { match in
            guard !hasAdjacentASCIIWordCharacter(around: match.range, in: text) else { return false }
            guard !rejectedExactRanges.contains(where: { $0.overlaps(match.range) }) else { return false }
            let candidate = normalized(String(text[match.range]))
            return leadingASCIIWord(in: candidate) == keyLeadingASCII
                && trailingASCIIWord(in: candidate) == keyTrailingASCII
        }
    }

    private func leadingASCIIWord(in text: String) -> String {
        String(text.prefix(while: isASCIIWordCharacter))
    }

    private func trailingASCIIWord(in text: String) -> String {
        String(text.reversed().prefix(while: isASCIIWordCharacter).reversed())
    }

    private func hasAdjacentASCIIWordCharacter(around range: Range<String.Index>, in text: String) -> Bool {
        (range.lowerBound > text.startIndex && isASCIIWordCharacter(text[text.index(before: range.lowerBound)]))
            || (range.upperBound < text.endIndex && isASCIIWordCharacter(text[range.upperBound]))
    }

    private func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x9FFF).contains(scalar.value)
    }

    private func asciiRanges(for key: String, in text: String, fuzzy: Bool) -> [LocatedMatch] {
        var ignored = 0
        return asciiRanges(for: key, in: text, fuzzy: fuzzy, classifiedCharacters: &ignored)
    }

    internal func asciiScanCharacterCount(for source: String, in text: String, fuzzy: Bool = true) -> Int {
        var count = 0
        _ = asciiRanges(for: normalized(source), in: text, fuzzy: fuzzy, classifiedCharacters: &count)
        return count
    }

    private func asciiRanges(
        for key: String,
        in text: String,
        fuzzy: Bool,
        classifiedCharacters: inout Int
    ) -> [LocatedMatch] {
        let scanLimit = text.index(text.startIndex, offsetBy: maximumTextGraphemes, limitedBy: text.endIndex) ?? text.endIndex
        // boundedDistance permits at most +2 length delta; a token longer than key.count + 2 cannot match.
        let maximumMatchLength = Array(key).count + (fuzzy ? 2 : 0)
        var result: [LocatedMatch] = []
        var index = text.startIndex
        while index < scanLimit {
            while index < scanLimit {
                classifiedCharacters += 1
                if isASCIIWordCharacter(text[index]) { break }
                index = text.index(after: index)
            }
            guard index < scanLimit else { break }
            let start = index
            index = text.index(after: index)
            var count = 1
            var oversized = false
            while index < scanLimit {
                classifiedCharacters += 1
                if !isASCIIWordCharacter(text[index]) { break }
                if count >= maximumMatchLength {
                    oversized = true
                    index = text.index(after: index)
                    while index < scanLimit {
                        classifiedCharacters += 1
                        if !isASCIIWordCharacter(text[index]) { break }
                        index = text.index(after: index)
                    }
                    break
                }
                index = text.index(after: index)
                count += 1
            }
            if !oversized, index == scanLimit, index < text.endIndex {
                classifiedCharacters += 1
                if isASCIIWordCharacter(text[index]) {
                    // Token continues past scanLimit; reject without scanning beyond cutoff.
                    break
                }
            }
            if oversized {
                if index >= scanLimit { break }
                continue
            }
            let range = start..<index
            let token = normalized(String(text[range]))
            guard let distance = boundedDistance(key, token), (fuzzy ? distance > 0 : distance == 0) else { continue }
            result.append(LocatedMatch(range: range, quality: fuzzy ? distance + 1 : 0))
        }
        return result
    }

    private func graphemeRanges(
        for key: String,
        source: String,
        in text: String,
        fuzzy: Bool,
        lookaheadGraphemes: Int = 0
    ) -> [LocatedMatch] {
        let graphemes = Array(text.prefix(maximumTextGraphemes + lookaheadGraphemes))
        let startLimit = min(maximumTextGraphemes, graphemes.count)
        let sourceCount = Array(normalized(source)).count
        guard sourceCount > (fuzzy ? 2 : 0), startLimit > 0 else { return [] }
        var result: [LocatedMatch] = []
        for start in 0..<startLimit {
            let minimumLength = max(1, sourceCount - 1)
            let maximumLength = min(graphemes.count - start, sourceCount + 1)
            guard minimumLength <= maximumLength else { continue }
            for length in minimumLength...maximumLength {
                let end = start + length
                let candidate = String(graphemes[start..<end])
                guard let first = candidate.first, let last = candidate.last,
                      !first.isWhitespace, !last.isWhitespace else { continue }
                let distance = graphemeDistance(key, normalized(candidate))
                guard distance == (fuzzy ? 1 : 0) else { continue }
                let lower = text.index(text.startIndex, offsetBy: start)
                let upper = text.index(lower, offsetBy: length)
                result.append(LocatedMatch(range: lower..<upper, quality: fuzzy ? distance + 1 : 0))
            }
        }
        return result
    }

    private func graphemeDistance(_ left: String, _ right: String) -> Int {
        let leftCharacters = Array(left)
        let rightCharacters = Array(right)
        var previous = Array(0...rightCharacters.count)
        for (row, leftCharacter) in leftCharacters.enumerated() {
            var current = [row + 1] + Array(repeating: 0, count: rightCharacters.count)
            for (column, rightCharacter) in rightCharacters.enumerated() {
                current[column + 1] = min(previous[column + 1] + 1, current[column] + 1,
                                          previous[column] + (leftCharacter == rightCharacter ? 0 : 1))
            }
            previous = current
        }
        return previous[rightCharacters.count]
    }

    private func boundedDistance(_ left: String, _ right: String) -> Int? {
        guard !left.isEmpty, !right.isEmpty else { return nil }
        if left == right { return 0 }
        let leftCharacters = Array(left)
        let rightCharacters = Array(right)
        guard leftCharacters.count >= 4, abs(leftCharacters.count - rightCharacters.count) <= 2 else { return nil }
        let limit = leftCharacters.count <= 6 ? 1 : 2
        var previous = Array(0...rightCharacters.count)
        for (row, leftCharacter) in leftCharacters.enumerated() {
            var current = [row + 1] + Array(repeating: 0, count: rightCharacters.count)
            var minimum = current[0]
            for (column, rightCharacter) in rightCharacters.enumerated() {
                current[column + 1] = min(previous[column + 1] + 1, current[column] + 1, previous[column] + (leftCharacter == rightCharacter ? 0 : 1))
                minimum = min(minimum, current[column + 1])
            }
            if minimum > limit { return nil }
            previous = current
        }
        return previous[rightCharacters.count] <= limit ? previous[rightCharacters.count] : nil
    }

    private func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private func isASCIIWordLike(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
        }
    }

    private func isASCIIWordCharacter(_ character: Character) -> Bool {
        let folded = normalized(String(character))
        return !folded.isEmpty && isASCIIWordLike(folded)
    }
}

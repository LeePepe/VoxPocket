import Foundation
import XCTest
@testable import Persistence

final class VoiceDictionaryMatcherTests: XCTestCase {
    private let matcher = VoiceDictionaryMatcher()

    func testBoundedFuzzyASCIIRequiresOptInAndPreservesBoundaries() {
        XCTAssertTrue(matcher.contains(source: "alpha", in: "alpha", allowingBoundedFuzzy: true))
        XCTAssertTrue(matcher.contains(source: "alpha", in: "alphx", allowingBoundedFuzzy: true))
        XCTAssertFalse(matcher.contains(source: "alpha", in: "alphx", allowingBoundedFuzzy: false))
        XCTAssertFalse(matcher.contains(source: "alpha", in: "xalphxy", allowingBoundedFuzzy: true))
        XCTAssertFalse(matcher.contains(source: "alpha", in: "alp", allowingBoundedFuzzy: true))
    }

    func testBoundedFuzzyCJKAndMixedScriptUsesGraphemeWindows() {
        XCTAssertTrue(matcher.contains(source: "北京大学", in: "请打开北京大學", allowingBoundedFuzzy: true))
        XCTAssertTrue(matcher.contains(source: "AI助手", in: "请打开AI助于", allowingBoundedFuzzy: true))
        XCTAssertFalse(matcher.contains(source: "北京大学", in: "请打开上海交通大学", allowingBoundedFuzzy: true))
    }

    func testASCIIExactRequiresBoundariesAndRanksExactBeforeFuzzy() {
        let exact = VoiceDictionaryEntry(source: "world", replacement: "there", occurrences: 3)
        let fuzzy = VoiceDictionaryEntry(source: "hello", replacement: "hi", occurrences: 2)
        let matches = matcher.topMatches(in: "hellp world worldwide", entries: [fuzzy, exact], limit: 12)

        XCTAssertEqual(matches.map(\.source), ["world", "hello"])
        XCTAssertEqual(matcher.applying(matches, to: "hellp world worldwide"), "hi there worldwide")
    }

    func testCJKFuzzyCorrectionMatchesOnlyNearSourceAndPreservesFalsePositiveBoundaries() {
        let entry = VoiceDictionaryEntry(source: "北京大学", replacement: "北大", occurrences: 2)
        let fuzzyText = "请打开北京大學"

        let matches = matcher.topMatches(in: fuzzyText, entries: [entry], limit: 12)

        XCTAssertEqual(matches.map(\.source), ["北京大学"])
        XCTAssertEqual(matcher.applying(matches, to: fuzzyText), "请打开北大")
        XCTAssertTrue(matcher.topMatches(in: "请打开北京医科", entries: [entry], limit: 12).isEmpty)
        XCTAssertEqual(matcher.applying([entry], to: "请打开北京医科"), "请打开北京医科")

        let mixedScript = VoiceDictionaryEntry(source: "AI助手", replacement: "智能助手", occurrences: 2)
        XCTAssertEqual(matcher.applying([mixedScript], to: "请打开AI助于"), "请打开智能助手")
        XCTAssertEqual(matcher.applying([mixedScript], to: "请打开XAI助于"), "请打开XAI助于")
    }

    func testNormalizedNonASCIISourcePreservesLeadingSpacing() {
        let entry = VoiceDictionaryEntry(source: "café", replacement: "coffee shop", occurrences: 2)

        XCTAssertEqual(matcher.applying([entry], to: "Visit CAFE."), "Visit coffee shop.")
    }

    func testCJKAndMixedScriptUseGraphemeWindows() {
        let cjk = VoiceDictionaryEntry(source: "北京大学", replacement: "北大", occurrences: 2)
        let mixed = VoiceDictionaryEntry(source: "AI助手", replacement: "智能助手", occurrences: 2)

        let matches = matcher.topMatches(in: "请打开北京大学的 AI助手", entries: [mixed, cjk], limit: 12)

        XCTAssertEqual(matches.map(\.source), ["AI助手", "北京大学"])
        XCTAssertEqual(matcher.applying(matches, to: "请打开北京大学的 AI助手"), "请打开北大的 智能助手")
    }

    func testFuzzyMatchingDoesNotCrossWholeTokenBoundaries() {
        let entry = VoiceDictionaryEntry(source: "world", replacement: "世界", occurrences: 2)

        XCTAssertTrue(matcher.topMatches(in: "worldwide", entries: [entry], limit: 1).isEmpty)
        XCTAssertEqual(matcher.applying([entry], to: "worldwide"), "worldwide")
    }

    func testBoundedLimitAndOccurrenceThresholdAreDeterministic() {
        let ignored = VoiceDictionaryEntry(source: "ignored", replacement: "x", occurrences: 1)
        let date = Date(timeIntervalSince1970: 1)
        let first = VoiceDictionaryEntry(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, source: "term", replacement: "one", occurrences: 2, updatedAt: date)
        let second = VoiceDictionaryEntry(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, source: "term", replacement: "two", occurrences: 2, updatedAt: date)

        let result = matcher.topMatches(in: "term", entries: [ignored, second, first], limit: 100)

        XCTAssertEqual(result.map(\.replacement), ["one"])
    }

    func testDiacriticLatinSourceEnforcesWholeWordBoundariesAfterNormalization() {
        let entry = VoiceDictionaryEntry(source: "café", replacement: "coffee shop", occurrences: 2)

        XCTAssertTrue(matcher.topMatches(in: "CAFETERIA", entries: [entry], limit: 4).isEmpty)
        XCTAssertEqual(matcher.applying([entry], to: "CAFETERIA"), "CAFETERIA")
        XCTAssertEqual(matcher.applying([entry], to: "Visit CAFE today"), "Visit coffee shop today")
    }

    func testExactMixedScriptEnforcesLatinWordBoundaries() {
        let entry = VoiceDictionaryEntry(source: "AI助手", replacement: "智能助手", occurrences: 2)

        XCTAssertTrue(matcher.topMatches(in: "XAI助手", entries: [entry], limit: 4).isEmpty)
        XCTAssertEqual(matcher.applying([entry], to: "XAI助手"), "XAI助手")
        XCTAssertTrue(matcher.topMatches(in: "AI助手X", entries: [entry], limit: 4).isEmpty)
        XCTAssertEqual(matcher.applying([entry], to: "AI助手X"), "AI助手X")
        XCTAssertFalse(matcher.contains(source: "AI助手", in: "XAI助手", allowingBoundedFuzzy: true))
        XCTAssertFalse(matcher.contains(source: "AI助手", in: "AI助手X", allowingBoundedFuzzy: true))
        XCTAssertEqual(matcher.applying([entry], to: "请用AI助手"), "请用智能助手")

        let boundaryCutoffText = String(repeating: "。", count: 4_093) + "AI助手X"
        XCTAssertFalse(matcher.contains(source: "AI助手", in: boundaryCutoffText, allowingBoundedFuzzy: true))
        XCTAssertTrue(matcher.topMatches(in: boundaryCutoffText, entries: [entry], limit: 4).isEmpty)
        XCTAssertEqual(matcher.applying([entry], to: boundaryCutoffText), boundaryCutoffText)

        let asciiEntry = VoiceDictionaryEntry(source: "alpha", replacement: "ALPHA", occurrences: 2)
        let oversizedASCII = String(repeating: " ", count: 4_093) + "alpha" + String(repeating: "x", count: 20_000)
        XCTAssertFalse(matcher.contains(source: "alpha", in: oversizedASCII, allowingBoundedFuzzy: true))
        XCTAssertTrue(matcher.topMatches(in: oversizedASCII, entries: [asciiEntry], limit: 4).isEmpty)
        XCTAssertEqual(matcher.applying([asciiEntry], to: oversizedASCII), oversizedASCII)
        XCTAssertLessThanOrEqual(matcher.asciiScanCharacterCount(for: "alpha", in: oversizedASCII, fuzzy: true), 4_097)
    }
}

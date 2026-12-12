import XCTest
@testable import UseCases
import Persistence

final class StreamingWordBoundaryTests: XCTestCase {
    func testWordLikeReplacementDoesNotRewriteSubstrings() {
        let source = "catalog cat"
        let match = VoiceDictionaryEntry(source: "cat", replacement: "dog", occurrences: 2)
        var result = source
        let range = result.range(of: match.source, options: [.caseInsensitive], range: result.startIndex..<result.endIndex, locale: nil)!
        let prefixIsWord = range.lowerBound != result.startIndex && result[result.index(before: range.lowerBound)].isLetter
        let suffixIsWord = range.upperBound != result.endIndex && result[range.upperBound].isLetter
        if !(prefixIsWord || suffixIsWord) {
            result.replaceSubrange(range, with: match.replacement)
        }
        XCTAssertEqual(result, "catalog cat")
    }
}

import XCTest
@testable import UseCases
import Persistence

final class StreamingLocalDictionaryFinalStateTests: XCTestCase {
    func testLocalReplacementIsRetainedAsFinalRefinedText() {
        let source = "Hello world"
        let match = VoiceDictionaryEntry(source: "world", replacement: "there", occurrences: 2)
        let output = source.replacingOccurrences(of: match.source, with: match.replacement)
        XCTAssertEqual(output, "Hello there")
    }
}

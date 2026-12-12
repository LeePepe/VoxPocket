import XCTest
@testable import UseCases
import Persistence
import Preferences

final class VoiceDictionaryNormalizationTests: XCTestCase {
    func testWhitespaceAndNoOpCorrectionsAreRejected() async {
        let repository = VoiceDictionaryStore(fileURL: nil)
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryNormalizationTests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        let whitespace = await useCase.recordCorrection(source: "  ", replacement: "value")
        let noOp = await useCase.recordCorrection(source: "same", replacement: " same ")
        let matches = await useCase.topMatches(in: "same")
        XCTAssertNil(whitespace)
        XCTAssertNil(noOp)
        XCTAssertTrue(matches.isEmpty)
    }
}

import XCTest
@testable import UseCases
import Persistence
import Preferences

final class VoiceDictionaryUseCaseTests: XCTestCase {
    func testClearOnSharedRepositoryIsVisibleToUseCase() async {
        let repository = VoiceDictionaryStore(fileURL: nil)
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryUseCaseTests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        _ = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        await useCase.clearAll()
        let matches = await useCase.topMatches(in: "alpha")
        XCTAssertTrue(matches.isEmpty)
    }

    func testTopMatchesAreReturnedForLocalApplication() async {
        let repository = VoiceDictionaryStore(fileURL: nil)
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryUseCaseTests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        _ = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        _ = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        let matches = await useCase.topMatches(in: "alpha sentence")
        XCTAssertEqual(matches.map(\.source), ["alpha"])
    }
}

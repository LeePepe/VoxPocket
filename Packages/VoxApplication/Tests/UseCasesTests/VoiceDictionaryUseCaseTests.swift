import XCTest
@testable import UseCases
import Persistence
import Preferences

final class VoiceDictionaryUseCaseTests: XCTestCase {
    func testClearOnSharedRepositoryIsVisibleToUseCase() async {
        let repository = InMemoryDictionaryRepository()
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryUseCaseTests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        _ = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        await useCase.clearAll()
        let matches = await useCase.topMatches(in: "alpha")
        XCTAssertTrue(matches.isEmpty)
    }

    func testTopMatchesAreReturnedForLocalApplication() async {
        let repository = InMemoryDictionaryRepository()
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryUseCaseTests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        _ = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        _ = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        let matches = await useCase.topMatches(in: "alpha sentence")
        XCTAssertEqual(matches.map(\.source), ["alpha"])
    }

    private actor InMemoryDictionaryRepository: VoiceDictionaryRepository {
        private var values: [VoiceDictionaryEntry] = []
        private var suppressed: Set<String> = []
        func entries() async -> [VoiceDictionaryEntry] { values }
        func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry {
            if let index = values.firstIndex(where: { $0.source == source && $0.replacement == replacement }) {
                let old = values[index]
                let updated = VoiceDictionaryEntry(id: old.id, source: source, replacement: replacement, occurrences: old.occurrences + 1)
                values[index] = updated
                return updated
            }
            let entry = VoiceDictionaryEntry(source: source, replacement: replacement)
            values.append(entry)
            return entry
        }
        func remove(id: UUID) async { values.removeAll { $0.id == id } }
        func suppress(source: String) async { suppressed.insert(source); values.removeAll { $0.source == source } }
        func isSuppressed(source: String) async -> Bool { suppressed.contains(source) }
        func topMatches(in text: String, limit: Int) async -> [VoiceDictionaryEntry] {
            values.filter { text.contains($0.source) && $0.occurrences >= 2 }.prefix(limit).map { $0 }
        }
        func clear() async { values.removeAll(); suppressed.removeAll() }
    }
}

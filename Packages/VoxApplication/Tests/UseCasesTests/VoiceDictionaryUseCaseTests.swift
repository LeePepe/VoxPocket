import XCTest
@testable import UseCases
import Persistence
import Preferences
import VoxKitBridge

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

    func testFuzzyAndNormalizedMatchesAreAppliedLocally() async {
        let repository = VoiceDictionaryStore(fileURL: nil)
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryFuzzyTests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        _ = await useCase.recordCorrection(source: "café", replacement: "coffee shop")
        _ = await useCase.recordCorrection(source: "café", replacement: "coffee shop")

        let matches = await useCase.topMatches(in: "CAFE")
        let applied = await useCase.applyLocally(to: "Visit CAFE.")
        XCTAssertEqual(matches.map(\.source), ["café"])
        XCTAssertEqual(applied, "Visit coffee shop.")
    }

    func testLearnedASCIITypoIsAppliedLocally() async {
        let repository = VoiceDictionaryStore(fileURL: nil)
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryLearnedTypoTests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        _ = await useCase.recordCorrection(source: "hello", replacement: "你好")
        _ = await useCase.recordCorrection(source: "hello", replacement: "你好")

        let matches = await useCase.topMatches(in: "Please say hellp!")
        let applied = await useCase.applyLocally(to: "Please say hellp!")

        XCTAssertEqual(matches.map(\.source), ["hello"])
        XCTAssertEqual(applied, "Please say 你好!")
    }

    func testTopMatchesAreBoundedToTwelve() async {
        let repository = VoiceDictionaryStore(fileURL: nil)
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryTop12Tests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        let sources = (0..<13).map { "token\($0)" }
        for source in sources {
            _ = await useCase.recordCorrection(source: source, replacement: "replacement-\(source)")
            _ = await useCase.recordCorrection(source: source, replacement: "replacement-\(source)")
        }

        let matches = await useCase.topMatches(in: sources.joined(separator: " "))
        XCTAssertEqual(matches.count, 12)
    }

    func testUndoAndSuppressionPreventFuturePromotion() async {
        let repository = VoiceDictionaryStore(fileURL: nil)
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "VoiceDictionaryUndoTests.\(UUID())")!)
        let useCase = DefaultVoiceDictionaryUseCase(store: repository, preferences: preferences)
        _ = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        let promoted = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        XCTAssertNotNil(promoted)
        await useCase.undo(promoted!)
        let afterUndo = await useCase.topMatches(in: "alpha")
        XCTAssertTrue(afterUndo.isEmpty)

        _ = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        await useCase.suppress(source: "ALPHA")
        let suppressedCorrection = await useCase.recordCorrection(source: "alpha", replacement: "beta")
        let afterSuppression = await useCase.topMatches(in: "alpha")
        XCTAssertNil(suppressedCorrection)
        XCTAssertTrue(afterSuppression.isEmpty)
    }

    func testManualHotwordAndCorrectionRefreshHintsAndRespectCloudOptOut() async {
        let store = VoiceDictionaryStore(fileURL: nil)
        let suite = "VoiceDictionaryManualHintsTests.\(UUID().uuidString)"
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suite)!)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let hintsProvider = VoiceDictionaryHintsProvider()
        let useCase = DefaultVoiceDictionaryUseCase(
            store: store,
            preferences: preferences,
            hintsProvider: hintsProvider
        )

        let hotword = await useCase.addHotword(phrase: "VoxPocket", aliases: ["沃克斯"])
        let correction = await useCase.addCorrection(source: "斯威夫特数据", replacement: "SwiftData")
        XCTAssertNotNil(hotword)
        XCTAssertNotNil(correction)
        // Cloud hotwords default to opt-out (false); on-device hints and local matching work immediately.
        XCTAssertTrue(hintsProvider.currentRecognitionHints().hotwords.isEmpty)
        let defaultCloudHints = await useCase.recognitionHints(limit: 100, forCloud: true)
        XCTAssertTrue(defaultCloudHints.hotwords.isEmpty)
        let localHints = await useCase.recognitionHints(limit: 100, forCloud: false)
        XCTAssertEqual(localHints.hotwords.map(\.phrase), ["VoxPocket", "SwiftData"])
        XCTAssertEqual(hintsProvider.onDeviceView().currentRecognitionHints().hotwords.map(\.phrase), ["VoxPocket", "SwiftData"])

        // Explicitly opting in enables cloud hotwords immediately without rebuilding engine.
        await useCase.setCloudHotwordsEnabled(true)
        XCTAssertEqual(hintsProvider.currentRecognitionHints().hotwords.map(\.phrase), ["VoxPocket", "SwiftData"])
        let optInCloudHints = await useCase.recognitionHints(limit: 100, forCloud: true)
        XCTAssertEqual(optInCloudHints.hotwords.map(\.phrase), ["VoxPocket", "SwiftData"])

        // Turning cloud hotwords back off suppresses cloud hints while keeping on-device & local matching active.
        await useCase.setCloudHotwordsEnabled(false)
        XCTAssertTrue(hintsProvider.currentRecognitionHints().hotwords.isEmpty)

        let applied = await useCase.applyLocally(to: "测试沃克斯与斯威夫特数据")
        XCTAssertEqual(applied, "测试VoxPocket与SwiftData")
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
        func applyLocally(to text: String) async -> String { text }
        func clear() async { values.removeAll(); suppressed.removeAll() }
    }
}

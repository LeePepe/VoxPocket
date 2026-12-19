import Foundation
import XCTest
import Persistence
import Preferences
import UseCases
@testable import UIShared

@MainActor
final class VoiceDictionarySettingsViewModelTests: XCTestCase {
    private var suite: String!
    private var preferences: UserDefaultsPreferencesStore!

    override func setUp() async throws {
        suite = "VoiceDictionarySettingsViewModelTests.\(UUID().uuidString)"
        preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suite)!)
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func testCRUDFilterSearchAndEditFlow() async {
        let store = VoiceDictionaryStore(fileURL: nil)
        let transport = MockVMCloudTransport(available: true)
        let sync = CloudKitVoiceDictionarySyncService(store: store, transport: transport)
        let useCase = DefaultVoiceDictionaryUseCase(store: store, preferences: preferences, syncService: sync)
        let vm = VoiceDictionarySettingsViewModel(useCase: useCase)

        await vm.load()
        XCTAssertTrue(vm.entries.isEmpty)
        XCTAssertTrue(vm.isICloudSyncEnabled)
        XCTAssertFalse(vm.isCloudHotwordsEnabled)
        XCTAssertTrue(vm.isAutoDetectLanguageEnabled)

        // Add hotword with aliases
        vm.addMode = .hotword
        vm.hotwordPhraseDraft = "VoxPocket"
        vm.hotwordAliasesDraft = "沃克斯，box pocket"
        let addedHotword = await vm.submitAddDraft()
        XCTAssertTrue(addedHotword)
        XCTAssertEqual(vm.entries.count, 1)
        XCTAssertEqual(vm.entries.first?.aliases, ["沃克斯", "box pocket"])

        // Add manual correction
        vm.addMode = .correction
        vm.correctionSourceDraft = "斯威夫特数据"
        vm.correctionReplacementDraft = "SwiftData"
        let addedCorrection = await vm.submitAddDraft()
        XCTAssertTrue(addedCorrection)
        XCTAssertEqual(vm.entries.count, 2)

        // Search & Filter
        vm.searchQuery = "box pocket"
        XCTAssertEqual(vm.filteredEntries.map(\.canonicalPhrase), ["VoxPocket"])
        vm.searchQuery = ""
        vm.selectedFilter = .correction
        XCTAssertEqual(vm.filteredEntries.map(\.replacement), ["SwiftData"])
        vm.selectedFilter = .all

        // Edit hotword
        let hotwordEntry = try! XCTUnwrap(vm.entries.first(where: { $0.kind == .hotword }))
        vm.beginEditing(hotwordEntry)
        vm.editSourceDraft = "VoxPocket App"
        vm.editAliasesDraft = "沃克斯"
        let savedEdit = await vm.saveEditing()
        XCTAssertTrue(savedEdit)
        XCTAssertTrue(vm.entries.contains(where: { $0.canonicalPhrase == "VoxPocket App" }))

        // Delete one entry
        let correctionEntry = try! XCTUnwrap(vm.entries.first(where: { $0.kind == .correction }))
        await vm.deleteEntry(correctionEntry)
        XCTAssertEqual(vm.entries.count, 1)

        // Sync now & toggles
        await vm.syncNow()
        if case .synced(_, let count) = vm.syncStatus {
            XCTAssertEqual(count, 1)
        } else {
            XCTFail("Expected .synced, got \(vm.syncStatus)")
        }

        await vm.setAutoDetectLanguageEnabled(false)
        XCTAssertFalse(vm.isAutoDetectLanguageEnabled)
        await vm.setCloudHotwordsEnabled(true)
        XCTAssertTrue(vm.isCloudHotwordsEnabled)
        await vm.setCloudHotwordsEnabled(false)
        XCTAssertFalse(vm.isCloudHotwordsEnabled)

        // Clear all
        await vm.clearAll()
        XCTAssertTrue(vm.entries.isEmpty)
    }
}

private actor MockVMCloudTransport: VoiceDictionaryCloudSyncTransport {
    let available: Bool
    var remote: [VoiceDictionaryEntry] = []

    init(available: Bool) { self.available = available }
    func isAccountAvailable() async -> Bool { available }
    func fetchAllEntries() async throws -> [VoiceDictionaryEntry] { remote }
    func saveEntries(_ entries: [VoiceDictionaryEntry]) async throws {
        var map = Dictionary(uniqueKeysWithValues: remote.map { ($0.id, $0) })
        for entry in entries { map[entry.id] = entry }
        remote = Array(map.values)
    }
}

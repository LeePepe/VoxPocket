import Foundation
import XCTest
import VoxCore
import Persistence
@testable import VoxKitBridge

final class VoiceDictionaryHintsProviderTests: XCTestCase {
    func testHintsProviderPrioritizesManualEntriesAndRespectsCloudOptIn() {
        let now = Date()
        let autoEntry = VoiceDictionaryEntry(
            kind: .correction,
            origin: .autoLearned,
            source: "autoold",
            replacement: "AutoCanonical",
            occurrences: 3,
            updatedAt: now
        )
        let pendingAuto = VoiceDictionaryEntry(
            kind: .correction,
            origin: .autoLearned,
            source: "pending",
            replacement: "NotYetEffective",
            occurrences: 1,
            updatedAt: now
        )
        let manualHotword = VoiceDictionaryEntry.hotword(
            phrase: "VoxPocket",
            aliases: ["沃克斯", "box pocket"],
            origin: .manual,
            updatedAt: now.addingTimeInterval(-10)
        )

        let provider = VoiceDictionaryHintsProvider(
            initialEntries: [autoEntry, pendingAuto, manualHotword],
            cloudHotwordsEnabled: true,
            isCloudChannel: true
        )

        let cloudHints = provider.currentRecognitionHints()
        XCTAssertEqual(cloudHints.hotwords.map(\.phrase), ["VoxPocket", "AutoCanonical"])
        XCTAssertEqual(cloudHints.hotwords.first?.aliases, ["沃克斯", "box pocket"])
        XCTAssertEqual(cloudHints.hotwords.last?.aliases, ["autoold"])

        // Turning off cloud hotwords suppresses cloud hints, while on-device view stays active.
        provider.updateCloudHotwordsEnabled(false)
        XCTAssertTrue(provider.currentRecognitionHints().hotwords.isEmpty)
        let onDeviceHints = provider.onDeviceView().currentRecognitionHints()
        XCTAssertEqual(onDeviceHints.hotwords.map(\.phrase), ["VoxPocket", "AutoCanonical"])
    }

    func testHintsProviderUpdatesDynamicallyWithoutRebuildingEngine() {
        let provider = VoiceDictionaryHintsProvider(initialEntries: [], cloudHotwordsEnabled: true)
        XCTAssertTrue(provider.currentRecognitionHints().hotwords.isEmpty)

        provider.update(entries: [VoiceDictionaryEntry.hotword(phrase: "SwiftData", aliases: ["思威特"])])
        let updated = provider.currentRecognitionHints()
        XCTAssertEqual(updated.hotwords.map(\.phrase), ["SwiftData"])
        XCTAssertEqual(updated.providerWords(limit: 10), ["SwiftData", "思威特"])
    }
}

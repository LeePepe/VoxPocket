import Foundation
import XCTest
#if canImport(CloudKit)
import CloudKit
#endif
import Synchronization
@testable import Persistence
@testable import PlatformAdapters

final class VoiceDictionarySharedVocabularyTests: XCTestCase {
    func testLegacyPayloadDecodesWithBackwardCompatibleDefaults() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vox-dict-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("voice-dictionary.json")
        let entryID = UUID()
        let legacyJSON = """
        {
          "entries": [
            {
              "id": "\(entryID.uuidString)",
              "source": "沃克斯",
              "replacement": "VoxPocket",
              "occurrences": 3,
              "updatedAt": 1000
            }
          ],
          "suppressed": ["oldnoise"]
        }
        """
        try legacyJSON.data(using: .utf8)!.write(to: fileURL)

        let store = VoiceDictionaryStore(fileURL: fileURL)
        let loaded = await store.entries()
        XCTAssertEqual(loaded.count, 1)
        let entry = try XCTUnwrap(loaded.first)
        XCTAssertEqual(entry.id, entryID)
        XCTAssertEqual(entry.kind, .correction)
        XCTAssertEqual(entry.origin, .autoLearned)
        XCTAssertEqual(entry.isDeleted, false)
        XCTAssertEqual(entry.aliases, [])
        XCTAssertTrue(entry.isEffective)
        let suppressed = await store.isSuppressed(source: "OLDNOISE")
        XCTAssertTrue(suppressed)
    }

    func testManualHotwordAndManualCorrectionAreImmediatelyEffective() async {
        let store = VoiceDictionaryStore(fileURL: nil)
        let hotword = await store.addHotword(phrase: "VoxPocket", aliases: ["沃克斯", "box pocket"])
        let correction = await store.addCorrection(source: "斯威夫特数据", replacement: "SwiftData")

        XCTAssertEqual(hotword?.kind, .hotword)
        XCTAssertEqual(hotword?.origin, .manual)
        XCTAssertEqual(hotword?.isEffective, true)
        XCTAssertEqual(correction?.kind, .correction)
        XCTAssertEqual(correction?.origin, .manual)
        XCTAssertEqual(correction?.occurrences, 1)
        XCTAssertEqual(correction?.isEffective, true)

        let matches = await store.topMatches(in: "今天调试沃克斯和斯威夫特数据", limit: 12)
        let applied = DefaultVoiceDictionaryMatchingPolicy.shared.applying(matches, to: "今天调试沃克斯和斯威夫特数据")
        XCTAssertEqual(applied, "今天调试VoxPocket和SwiftData")
    }

    func testAutoLearnedCorrectionStillRequiresTwoOccurrences() async {
        let store = VoiceDictionaryStore(fileURL: nil)
        let first = await store.recordCorrection(source: "alpha", replacement: "beta")
        XCTAssertEqual(first.origin, .autoLearned)
        XCTAssertEqual(first.occurrences, 1)
        XCTAssertFalse(first.isEffective)

        let matchesAfterOne = await store.topMatches(in: "alpha test", limit: 12)
        XCTAssertTrue(matchesAfterOne.isEmpty)

        let second = await store.recordCorrection(source: "alpha", replacement: "beta")
        XCTAssertEqual(second.occurrences, 2)
        XCTAssertTrue(second.isEffective)

        let matchesAfterTwo = await store.topMatches(in: "alpha test", limit: 12)
        XCTAssertEqual(matchesAfterTwo.map(\.replacement), ["beta"])
    }

    func testTombstonePreventsResurrectionAcrossDevicesLWW() async {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = t1.addingTimeInterval(60)
        let store = VoiceDictionaryStore(fileURL: nil, nowProvider: { t1 })

        let created = await store.addHotword(phrase: "ExP", aliases: [])
        XCTAssertNotNil(created)
        guard let created else { return }

        // Simulate remote deletion with newer timestamp (t2).
        let remoteTombstone = created.markedDeleted(at: t2)
        _ = await store.mergeRemoteEntries([remoteTombstone])
        let activeAfterDelete = await store.entries()
        XCTAssertTrue(activeAfterDelete.isEmpty)

        // An older device pushing stale non-deleted copy at t1 must NOT resurrect the deleted entry.
        let toPushBack = await store.mergeRemoteEntries([created])
        let activeAfterStalePush = await store.entries()
        XCTAssertTrue(activeAfterStalePush.isEmpty)
        XCTAssertTrue(toPushBack.contains(where: { $0.id == created.id && $0.isDeleted }))
    }

    func testLWWConflictPrefersNewerUpdateAndPreservesTombstones() async {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let id = UUID()
        let store = VoiceDictionaryStore(fileURL: nil, nowProvider: { base })

        let localOlder = VoiceDictionaryEntry.manualCorrection(
            id: id,
            source: "k8s",
            replacement: "Kubernetes",
            updatedAt: base
        )
        _ = await store.updateEntry(localOlder)

        let remoteNewer = VoiceDictionaryEntry.manualCorrection(
            id: id,
            source: "k8s",
            replacement: "Kubernetes Cluster",
            updatedAt: base.addingTimeInterval(120)
        )
        _ = await store.mergeRemoteEntries([remoteNewer])
        let entries = await store.entries()
        XCTAssertEqual(entries.first?.replacement, "Kubernetes Cluster")
    }

    func testCloudKitSyncServiceMergesRemoteAndPushesLocalChanges() async {
        let now = Date(timeIntervalSince1970: 1_700_000_500)
        let store = VoiceDictionaryStore(fileURL: nil, nowProvider: { now })
        let localManual = await store.addHotword(phrase: "VoxPocket", aliases: ["沃克斯"])
        let autoOnce = await store.recordCorrection(source: "temp", replacement: "temporary")
        XCTAssertNotNil(localManual)
        XCTAssertEqual(autoOnce.occurrences, 1)

        let remoteEntry = VoiceDictionaryEntry.hotword(
            phrase: "SwiftData",
            aliases: ["斯威夫特数据"],
            origin: .manual,
            updatedAt: now.addingTimeInterval(10)
        )
        let transport = MockCloudSyncTransport(accountAvailable: true, remoteEntries: [remoteEntry])
        let sync = CloudKitVoiceDictionarySyncService(store: store, transport: transport, nowProvider: { now })

        let status = await sync.syncNow(syncEnabled: true, includeAutoLearned: true)
        guard case .synced(_, let count) = status else {
            return XCTFail("Expected .synced, got \(status)")
        }
        // localManual + autoOnce (still stored, count=3 total active including autoOnce) + remoteEntry
        XCTAssertEqual(count, 3)

        let saved = await transport.savedEntries()
        // Only localManual should be pushed (autoOnce has occurrences=1, ineligible).
        XCTAssertEqual(saved.map(\.canonicalPhrase), ["VoxPocket"])

        let merged = await store.entries()
        XCTAssertTrue(merged.contains(where: { $0.canonicalPhrase == "SwiftData" }))
        XCTAssertTrue(merged.contains(where: { $0.canonicalPhrase == "VoxPocket" }))
    }

    func testCloudKitSyncServiceDegradesGracefullyWhenOfflineOrDisabled() async {
        let store = VoiceDictionaryStore(fileURL: nil)
        _ = await store.addHotword(phrase: "OfflineTerm", aliases: [])

        let offlineTransport = MockCloudSyncTransport(accountAvailable: false, remoteEntries: [])
        let sync = CloudKitVoiceDictionarySyncService(store: store, transport: offlineTransport)

        let syncOffStatus = await sync.syncNow(syncEnabled: false, includeAutoLearned: true)
        XCTAssertEqual(syncOffStatus, .syncOff)

        let unavailableStatus = await sync.syncNow(syncEnabled: true, includeAutoLearned: true)
        if case .unavailable = unavailableStatus {
            // Expected graceful degradation
        } else {
            XCTFail("Expected .unavailable, got \(unavailableStatus)")
        }

        let failingTransport = MockCloudSyncTransport(accountAvailable: true, remoteEntries: [], shouldThrow: true)
        let failingSync = CloudKitVoiceDictionarySyncService(store: store, transport: failingTransport)
        let failedStatus = await failingSync.syncNow(syncEnabled: true, includeAutoLearned: true)
        if case .failed(let code) = failedStatus {
            XCTAssertFalse(code.contains("OfflineTerm"))
        } else {
            XCTFail("Expected .failed, got \(failedStatus)")
        }
        let remaining = await store.entries()
        XCTAssertEqual(remaining.map(\.canonicalPhrase), ["OfflineTerm"])
    }

    func testPushLocalChangesMergesRemoteBeforeUploadingToAvoidOverwritingNewerRemoteVersion() async {
        let t1 = Date(timeIntervalSince1970: 1_700_001_000)
        let t2 = t1.addingTimeInterval(300)
        let sharedID = UUID()

        // Stale device holds an older copy of sharedID at t1 and edits an unrelated term locally.
        let store = VoiceDictionaryStore(fileURL: nil, nowProvider: { t1 })
        let staleLocal = VoiceDictionaryEntry.manualCorrection(
            id: sharedID,
            source: "k8s",
            replacement: "OldLocal",
            updatedAt: t1
        )
        _ = await store.updateEntry(staleLocal)
        _ = await store.addHotword(phrase: "UnrelatedNewTerm", aliases: [])

        // Remote holds a newer tombstone for sharedID at t2.
        let remoteTombstone = staleLocal.markedDeleted(at: t2)
        let transport = MockCloudSyncTransport(accountAvailable: true, remoteEntries: [remoteTombstone])
        let sync = CloudKitVoiceDictionarySyncService(store: store, transport: transport, nowProvider: { t2 })

        let status = await sync.pushLocalChanges(syncEnabled: true, includeAutoLearned: true)
        guard case .synced = status else {
            return XCTFail("Expected .synced, got \(status)")
        }

        // Stale device must NOT overwrite remoteTombstone; only UnrelatedNewTerm is uploaded.
        let uploaded = await transport.savedEntries()
        XCTAssertEqual(uploaded.map(\.canonicalPhrase), ["UnrelatedNewTerm"])
        let remaining = await store.entries()
        XCTAssertEqual(remaining.map(\.canonicalPhrase), ["UnrelatedNewTerm"])
    }

    #if canImport(CloudKit)
    func testValidateSaveResultsThrowsOnPerRecordFailure() {
        let recordID = CKRecord.ID(recordName: UUID().uuidString)
        let saveResults: [CKRecord.ID: Result<CKRecord, Error>] = [
            recordID: .failure(NSError(domain: CKErrorDomain, code: CKError.serverRecordChanged.rawValue))
        ]
        XCTAssertThrowsError(try CloudKitVoiceDictionaryTransport.validateSaveResults(saveResults))
    }

    func testEvaluateCloudKitEntitlementsRequiresMatchingServiceAndContainer() {
        let container = CloudKitVoiceDictionaryTransport.defaultContainerIdentifier

        XCTAssertFalse(
            CloudKitVoiceDictionaryTransport.evaluateCloudKitEntitlements(
                servicesEntitlement: nil,
                containersEntitlement: nil,
                containerIdentifier: container
            )
        )
        XCTAssertFalse(
            CloudKitVoiceDictionaryTransport.evaluateCloudKitEntitlements(
                servicesEntitlement: ["CloudKit"],
                containersEntitlement: ["iCloud.com.example.other"],
                containerIdentifier: container
            )
        )
        XCTAssertFalse(
            CloudKitVoiceDictionaryTransport.evaluateCloudKitEntitlements(
                servicesEntitlement: ["KeyValue"],
                containersEntitlement: [container],
                containerIdentifier: container
            )
        )
        XCTAssertFalse(
            CloudKitVoiceDictionaryTransport.evaluateCloudKitEntitlements(
                servicesEntitlement: ["CloudDocuments"],
                containersEntitlement: [container],
                containerIdentifier: container
            )
        )
        XCTAssertFalse(
            CloudKitVoiceDictionaryTransport.evaluateCloudKitEntitlements(
                servicesEntitlement: ["CloudKit"],
                containersEntitlement: [container],
                containerIdentifier: "   "
            )
        )
        XCTAssertTrue(
            CloudKitVoiceDictionaryTransport.evaluateCloudKitEntitlements(
                servicesEntitlement: ["CloudKit", "CloudDocuments"],
                containersEntitlement: [container],
                containerIdentifier: container
            )
        )
        XCTAssertTrue(
            CloudKitVoiceDictionaryTransport.evaluateCloudKitEntitlements(
                servicesEntitlement: ["CloudKit"],
                containersEntitlement: [container],
                containerIdentifier: container
            )
        )
        XCTAssertTrue(
            CloudKitVoiceDictionaryTransport.evaluateCloudKitEntitlements(
                servicesEntitlement: "*",
                containersEntitlement: nil,
                developmentContainersEntitlement: [container],
                containerIdentifier: container
            )
        )
    }

    func testUnentitledTransportNeverInstantiatesCKContainerInProductionEnvironment() async throws {
        let containerTouches = Mutex(0)
        let transport = CloudKitVoiceDictionaryTransport(
            containerIdentifier: CloudKitVoiceDictionaryTransport.defaultContainerIdentifier,
            entitlementCheck: { _ in false },
            environmentProvider: { [:] },
            argumentsProvider: { ["/Applications/VoxPocket.app/Contents/MacOS/VoxPocket"] },
            containerProvider: {
                containerTouches.withLock { $0 += 1 }
                XCTFail("Unentitled host must never instantiate CKContainer")
                fatalError("Unreachable")
            },
            databaseProvider: {
                containerTouches.withLock { $0 += 1 }
                XCTFail("Unentitled host must never instantiate CKDatabase")
                fatalError("Unreachable")
            }
        )

        let available = await transport.isAccountAvailable()
        XCTAssertFalse(available)

        let fetched = try await transport.fetchAllEntries()
        XCTAssertTrue(fetched.isEmpty)

        let sample = VoiceDictionaryEntry.hotword(phrase: "VoxPocket", aliases: [], origin: .manual)
        try await transport.saveEntries([sample])
        XCTAssertEqual(containerTouches.withLock { $0 }, 0)

        let store = VoiceDictionaryStore(fileURL: nil)
        _ = await store.addHotword(phrase: "LocalOnlyTerm", aliases: [])
        let syncService = CloudKitVoiceDictionarySyncService(store: store, transport: transport)
        let status = await syncService.syncNow(syncEnabled: true, includeAutoLearned: true)
        if case .unavailable = status {
            // Expected fallback without SIGTRAP
        } else {
            XCTFail("Expected .unavailable when CloudKit entitlement is absent, got \(status)")
        }
        let entries = await store.entries()
        XCTAssertEqual(entries.map(\.canonicalPhrase), ["LocalOnlyTerm"])
    }
    #endif

    func testUnentitledUbiquitousKVStoreShortCircuitsWithoutTouchingSystemStore() {
        XCTAssertFalse(SystemUbiquitousAIOrderKVStore.evaluateUbiquitousKVStoreEntitlement(nil))
        XCTAssertFalse(SystemUbiquitousAIOrderKVStore.evaluateUbiquitousKVStoreEntitlement("  "))
        XCTAssertTrue(
            SystemUbiquitousAIOrderKVStore.evaluateUbiquitousKVStoreEntitlement("4Z8GG667QD.com.leepepe.voxpocket")
        )

        let kvStore = SystemUbiquitousAIOrderKVStore(
            availabilityCheck: { true },
            entitlementCheck: { false }
        )
        XCTAssertFalse(kvStore.isCloudAvailable)
        kvStore.setData(Data([0x01, 0x02]), forKey: "vox.icloud.ai.order.test")
        XCTAssertNil(kvStore.data(forKey: "vox.icloud.ai.order.test"))
        XCTAssertTrue(kvStore.dictionaryRepresentation().isEmpty)
        XCTAssertFalse(kvStore.synchronize())
    }
}

private actor MockCloudSyncTransport: VoiceDictionaryCloudSyncTransport {
    private let accountAvailable: Bool
    private var remote: [VoiceDictionaryEntry]
    private let shouldThrow: Bool
    private var saved: [VoiceDictionaryEntry] = []

    init(accountAvailable: Bool, remoteEntries: [VoiceDictionaryEntry], shouldThrow: Bool = false) {
        self.accountAvailable = accountAvailable
        self.remote = remoteEntries
        self.shouldThrow = shouldThrow
    }

    func isAccountAvailable() async -> Bool { accountAvailable }

    func fetchAllEntries() async throws -> [VoiceDictionaryEntry] {
        if shouldThrow { throw NSError(domain: "MockCloud", code: 503) }
        return remote
    }

    func saveEntries(_ entries: [VoiceDictionaryEntry]) async throws {
        if shouldThrow { throw NSError(domain: "MockCloud", code: 503) }
        saved.append(contentsOf: entries)
    }

    func savedEntries() -> [VoiceDictionaryEntry] { saved }
}

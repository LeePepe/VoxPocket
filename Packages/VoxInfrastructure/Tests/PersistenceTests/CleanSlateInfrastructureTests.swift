import XCTest
import Synchronization
import CoreModels
@testable import Persistence
@testable import PlatformAdapters

final class CleanSlateInfrastructureTests: XCTestCase {
    func testRepositoriesSanitizeCloudPayloads() async throws {
        let cloud = InMemoryCloudSyncTransport()
        let repo = DefaultVoiceCaptureRepository(cloudSync: cloud)
        try await repo.save(VoiceCapture(rawTranscript: "raw", refinedText: "refined", localAudioFileName: "audio"))
        guard let captureData = try await cloud.captureMetadata() else { return XCTFail("missing capture payload") }
        let captures = try JSONDecoder().decode([VoiceCapture].self, from: captureData)
        XCTAssertEqual(captures.first?.rawTranscript, "")
        XCTAssertEqual(captures.first?.refinedText, "")
        XCTAssertNil(captures.first?.localAudioFileName)

        let todoRepo = DefaultVoiceTodoRepository(cloudSync: cloud)
        try await todoRepo.save(VoiceTodo(title: "title", taskPrompt: "prompt", rawTranscript: "raw", lastExecutionSummary: "summary", localAudioFileName: "audio"))
        guard let todoData = try await cloud.todoMetadata() else { return XCTFail("missing todo payload") }
        let todos = try JSONDecoder().decode([VoiceTodo].self, from: todoData)
        XCTAssertEqual(todos.first?.title, "")
        XCTAssertEqual(todos.first?.taskPrompt, "")
        XCTAssertEqual(todos.first?.rawTranscript, "")
        XCTAssertNil(todos.first?.lastExecutionSummary)
        XCTAssertNil(todos.first?.localAudioFileName)
    }

    func testAIRunnerUsesSandboxTaskFileAndDiscreteArguments() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let projectDirectory = directory.appendingPathComponent("project")
        let sandboxDirectory = directory.appendingPathComponent("sandbox")
        let service = DefaultAIRunnerExecutionService(processRunner: { executable, arguments, cwd in
            XCTAssertFalse(arguments.contains("title"))
            XCTAssertFalse(arguments.contains("$(unsafe)"))
            return (0, "ok")
        }, sandboxTasksDirectory: sandboxDirectory)
        let project = ProjectBinding(projectKey: "P", displayName: "P", localDirectoryPath: projectDirectory.path)
        let result = try await service.execute(todo: VoiceTodo(title: "title", taskPrompt: "$(unsafe)"), project: project, template: .herdrDefault)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.taskFilePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectDirectory.appendingPathComponent(".voxpocket/tasks").path))
        let fileContents = try String(contentsOfFile: result.taskFilePath, encoding: .utf8)
        XCTAssertFalse(fileContents.contains("title"))
        XCTAssertFalse(fileContents.contains("$(unsafe)"))
        XCTAssertTrue(fileContents.contains("\"project_key\":\"P\""))

        let unconfiguredService = DefaultAIRunnerExecutionService(sandboxTasksDirectory: sandboxDirectory)
        let disabledResult = try await unconfiguredService.execute(todo: VoiceTodo(title: "title", taskPrompt: "$(unsafe)"), project: project, template: .herdrDefault)
        XCTAssertEqual(disabledResult.exitCode, -1)
        XCTAssertTrue(disabledResult.outputSummary.contains("disabled by the sandbox privacy boundary"))
    }

    func testLinearTodoSyncServiceParsingAndBidirectionalStateMapping() async throws {
        let noop = NoopTodoExternalSyncService()
        XCTAssertFalse(noop.isEnabled)
        XCTAssertFalse(noop.isAutoSyncEnabled)
        let emptySnapshots = try await noop.fetchRemoteSnapshots()
        XCTAssertTrue(emptySnapshots.isEmpty)

        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "Triage", stateType: "triage", labels: []), .inbox)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "Backlog", stateType: "backlog", labels: []), .inbox)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "Todo", stateType: "unstarted", labels: []), .inbox)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "In Progress", stateType: "started", labels: []), .running)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "In Review", stateType: "started", labels: []), .running)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "In Progress", stateType: "started", labels: ["Blocked"]), .failed)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "Todo", stateType: "unstarted", labels: ["Needs Decision"]), .failed)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "Todo", stateType: "unstarted", labels: ["NEED_GO"]), .failed)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "Done", stateType: "completed", labels: ["Blocked"]), .done)
        XCTAssertEqual(LinearTodoSyncService.mapLinearStateToLocal(state: "Canceled", stateType: "canceled", labels: []), .done)

        XCTAssertEqual(LinearTodoSyncService.mapLocalStateToLinearState(.inbox), "Todo")
        XCTAssertEqual(LinearTodoSyncService.mapLocalStateToLinearState(.running), "In Progress")
        XCTAssertEqual(LinearTodoSyncService.mapLocalStateToLinearState(.done), "Done")
        XCTAssertEqual(LinearTodoSyncService.mapLocalStateToLinearState(.failed), "Todo")

        let service = LinearTodoSyncService(
            isEnabled: true,
            isAutoSyncEnabled: true,
            teamKey: "EXAMPLE",
            pushTransport: { todo, teamKey in
                XCTAssertEqual(teamKey, "EXAMPLE")
                XCTAssertEqual(todo.rawTranscript, "")
                XCTAssertNil(todo.localAudioFileName)
                return """
                {
                  "ok": true,
                  "command": "idea",
                  "issue": {
                    "id": "00000000-0000-0000-0000-000000000090",
                    "identifier": "EXAMPLE-90",
                    "title": "\(todo.title)",
                    "state": "Triage",
                    "stateType": "triage",
                    "project": "Personal project",
                    "priority": 0,
                    "url": "https://linear.app/example/issue/EXAMPLE-90",
                    "createdAt": "2026-11-09T13:30:00Z",
                    "updatedAt": "2026-11-09T13:30:00Z",
                    "labels": []
                  }
                }
                """.data(using: .utf8)!
            },
            pullTransport: { teamKey in
                XCTAssertEqual(teamKey, "EXAMPLE")
                return """
                {
                  "ok": true,
                  "command": "list-issues",
                  "issues": [
                    {
                      "id": "00000000-0000-0000-0000-000000000090",
                      "identifier": "EXAMPLE-90",
                      "title": "Older duplicate snapshot",
                      "state": "Todo",
                      "stateType": "unstarted",
                      "project": "Personal project",
                      "priority": 2,
                      "url": "https://linear.app/example/issue/EXAMPLE-90",
                      "createdAt": "2026-11-09T13:30:00Z",
                      "updatedAt": "2026-11-09T13:45:00Z",
                      "labels": []
                    },
                    {
                      "id": "00000000-0000-0000-0000-000000000090",
                      "identifier": "EXAMPLE-90",
                      "title": "Remote updated title",
                      "state": "In Progress",
                      "stateType": "started",
                      "project": "Personal project",
                      "priority": 2,
                      "url": "https://linear.app/example/issue/EXAMPLE-90",
                      "createdAt": "2026-11-09T13:30:00Z",
                      "updatedAt": "2026-11-09T14:00:00Z",
                      "labels": []
                    },
                    {
                      "id": "00000000-0000-0000-0000-000000000091",
                      "identifier": "EXAMPLE-91",
                      "title": "Blocked remote item",
                      "state": "In Progress",
                      "stateType": "started",
                      "project": "Personal project",
                      "priority": 1,
                      "url": "https://linear.app/example/issue/EXAMPLE-91",
                      "createdAt": "2026-11-09T13:30:00Z",
                      "updatedAt": "2026-11-09T14:05:00Z",
                      "labels": ["NEED_GO"]
                    }
                  ]
                }
                """.data(using: .utf8)!
            }
        )

        let pushedMeta = try await service.pushTodo(VoiceTodo(title: "Sync me", rawTranscript: "sensitive raw transcript", localAudioFileName: "clip.m4a"))
        XCTAssertEqual(pushedMeta.provider, "linear")
        XCTAssertEqual(pushedMeta.externalID, "EXAMPLE-90")
        XCTAssertEqual(pushedMeta.externalURL, "https://linear.app/example/issue/EXAMPLE-90")
        XCTAssertEqual(pushedMeta.teamKey, "EXAMPLE")
        XCTAssertEqual(pushedMeta.projectName, "Personal project")
        XCTAssertEqual(pushedMeta.syncState, .synced)
        XCTAssertEqual(pushedMeta.remoteUpdatedAt, "2026-11-09T13:30:00Z")
        XCTAssertNil(pushedMeta.lastError)

        let snapshots = try await service.fetchRemoteSnapshots()
        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(snapshots[0].externalID, "EXAMPLE-90")
        XCTAssertEqual(snapshots[0].title, "Remote updated title")
        XCTAssertEqual(snapshots[0].executionState, .running)
        XCTAssertEqual(snapshots[1].externalID, "EXAMPLE-91")
        XCTAssertEqual(snapshots[1].executionState, .failed)

        // File-backed and cloud-transport concurrency regression test:
        // 1) Reload immediately after concurrent updates + delete (no extra delete after the task group) and assert the deleted item is absent and the survivor's persisted value matches its in-memory value.
        // 2) Delay the older cloud write so it would finish after a subsequent delete if cloud writes were not serialized through completion, and assert the final cloud metadata does not resurrect the deleted item.
        actor DelayedCloudSyncTransport: CloudSyncTransport {
            private var captureData: Data?
            private var todoData: Data?
            private var writeCount = 0

            func saveCaptureMetadata(_ data: Data) async throws {
                captureData = data
            }

            func saveTodoMetadata(_ data: Data) async throws {
                writeCount += 1
                if writeCount == 1 {
                    try? await Task.sleep(for: .milliseconds(40))
                }
                todoData = data
            }

            func captureMetadata() async throws -> Data? { captureData }
            func todoMetadata() async throws -> Data? { todoData }
        }

        let persistenceDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let delayedCloud = DelayedCloudSyncTransport()
        let fileRepo = DefaultVoiceTodoRepository(directoryURL: persistenceDir, cloudSync: delayedCloud)
        let targetTodo = VoiceTodo(title: "File-backed target")
        let survivorTodo = VoiceTodo(title: "Survivor")
        try await fileRepo.save(targetTodo)
        try await fileRepo.save(survivorTodo)

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<25 {
                group.addTask {
                    _ = try? await fileRepo.update(id: targetTodo.id) { current in
                        current.withEdits(title: "Concurrent edit \(i)")
                    }
                    _ = try? await fileRepo.update(id: survivorTodo.id) { current in
                        current.withEdits(title: "Survivor edit \(i)")
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(10))
                try? await fileRepo.delete(by: targetTodo.id)
            }
        }
        let inMemoryTarget = try await fileRepo.fetch(by: targetTodo.id)
        let fetchedInMemorySurvivor = try await fileRepo.fetch(by: survivorTodo.id)
        let inMemorySurvivor = try XCTUnwrap(fetchedInMemorySurvivor)
        XCTAssertNil(inMemoryTarget)

        let reloadedRepo = DefaultVoiceTodoRepository(directoryURL: persistenceDir)
        let reloadedTarget = try await reloadedRepo.fetch(by: targetTodo.id)
        let fetchedReloadedSurvivor = try await reloadedRepo.fetch(by: survivorTodo.id)
        let reloadedSurvivor = try XCTUnwrap(fetchedReloadedSurvivor)
        XCTAssertNil(reloadedTarget)
        XCTAssertEqual(reloadedSurvivor, inMemorySurvivor)

        // Explicit delayed-write race check: start save of ephemeral item (which sleeps 40ms in transport if first, or test with fresh repo)
        let raceCloud = DelayedCloudSyncTransport()
        let raceRepo = DefaultVoiceTodoRepository(directoryURL: persistenceDir.appendingPathComponent("race", isDirectory: true), cloudSync: raceCloud)
        let ephemeral = VoiceTodo(title: "Ephemeral")
        async let slowSave: Void = raceRepo.save(ephemeral)
        try await Task.sleep(for: .milliseconds(5))
        async let fastDelete: Void = raceRepo.delete(by: ephemeral.id)
        _ = try await (slowSave, fastDelete)
        let fetchedCloudData = try await raceCloud.todoMetadata()
        let finalCloudData = try XCTUnwrap(fetchedCloudData)
        let finalCloudTodos = try JSONDecoder().decode([VoiceTodo].self, from: finalCloudData)
        XCTAssertTrue(finalCloudTodos.isEmpty)
    }

    func testPartialCorruptionRecoversValidItemsAndWritesCorruptedBackupWithoutWipingStore() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cleanslate-partial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let encoder = JSONEncoder()
        let c1 = VoiceCapture(rawTranscript: "capture-1", refinedText: "refined-1", updatedAt: Date(timeIntervalSince1970: 1000))
        let c2 = VoiceCapture(rawTranscript: "capture-2", refinedText: "refined-2", updatedAt: Date(timeIntervalSince1970: 2000))
        let c1JSON = try XCTUnwrap(String(data: encoder.encode(c1), encoding: .utf8))
        let c2JSON = try XCTUnwrap(String(data: encoder.encode(c2), encoding: .utf8))
        let corruptedCaptureJSON = """
        [\(c1JSON), {"id": "NOT-A-VALID-UUID", "mode": "text"}, \(c2JSON)]
        """
        let capturesFile = dir.appendingPathComponent("voice-captures.json")
        try corruptedCaptureJSON.write(to: capturesFile, atomically: true, encoding: .utf8)

        let captureRepo = DefaultVoiceCaptureRepository(directoryURL: dir)
        XCTAssertFalse(captureRepo.isCorruptedUnreadable)
        let captureBackupURL = try XCTUnwrap(captureRepo.corruptedBackupURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captureBackupURL.path))
        XCTAssertTrue(captureBackupURL.lastPathComponent.hasPrefix("voice-captures.json.corrupted-"))
        let recoveredCaptures = try await captureRepo.fetchAll()
        XCTAssertEqual(recoveredCaptures.map(\.id), [c2.id, c1.id])

        let c3 = VoiceCapture(rawTranscript: "capture-3", refinedText: "refined-3", updatedAt: Date(timeIntervalSince1970: 3000))
        try await captureRepo.save(c3)
        let reloadedCaptureRepo = DefaultVoiceCaptureRepository(directoryURL: dir)
        let finalCaptures = try await reloadedCaptureRepo.fetchAll()
        XCTAssertEqual(finalCaptures.map(\.id), [c3.id, c2.id, c1.id])

        let t1 = VoiceTodo(title: "todo-1", updatedAt: Date(timeIntervalSince1970: 1000))
        let t2 = VoiceTodo(title: "todo-2", updatedAt: Date(timeIntervalSince1970: 2000))
        let t1JSON = try XCTUnwrap(String(data: encoder.encode(t1), encoding: .utf8))
        let t2JSON = try XCTUnwrap(String(data: encoder.encode(t2), encoding: .utf8))
        let corruptedTodoJSON = """
        [\(t1JSON), {"id": "INVALID-UUID", "title": 12345}, \(t2JSON)]
        """
        let todosFile = dir.appendingPathComponent("voice-todos.json")
        try corruptedTodoJSON.write(to: todosFile, atomically: true, encoding: .utf8)

        let todoRepo = DefaultVoiceTodoRepository(directoryURL: dir)
        XCTAssertFalse(todoRepo.isCorruptedUnreadable)
        let todoBackupURL = try XCTUnwrap(todoRepo.corruptedBackupURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: todoBackupURL.path))
        XCTAssertTrue(todoBackupURL.lastPathComponent.hasPrefix("voice-todos.json.corrupted-"))
        let recoveredTodos = try await todoRepo.fetchAll()
        XCTAssertEqual(recoveredTodos.map(\.id), [t2.id, t1.id])

        let t3 = VoiceTodo(title: "todo-3", updatedAt: Date(timeIntervalSince1970: 3000))
        try await todoRepo.save(t3)
        let reloadedTodoRepo = DefaultVoiceTodoRepository(directoryURL: dir)
        let finalTodos = try await reloadedTodoRepo.fetchAll()
        XCTAssertEqual(finalTodos.map(\.id), [t3.id, t2.id, t1.id])
    }

    func testTotalCorruptionBacksUpAndProtectsStoreFromBeingOverwritten() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cleanslate-total-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let truncatedBytes = Data("{\"corrupted_truncated_payload\": [1, 2, ".utf8)
        let capturesFile = dir.appendingPathComponent("voice-captures.json")
        let todosFile = dir.appendingPathComponent("voice-todos.json")
        try truncatedBytes.write(to: capturesFile)
        try truncatedBytes.write(to: todosFile)

        let captureRepo = DefaultVoiceCaptureRepository(directoryURL: dir)
        XCTAssertTrue(captureRepo.isCorruptedUnreadable)
        let captureBackupURL = try XCTUnwrap(captureRepo.corruptedBackupURL)
        XCTAssertEqual(try Data(contentsOf: captureBackupURL), truncatedBytes)

        do {
            try await captureRepo.save(VoiceCapture(rawTranscript: "new", refinedText: "new"))
            XCTFail("Expected corruptedStoreProtected error when saving to unrecoverably corrupted capture store")
        } catch let error as CleanSlatePersistenceError {
            XCTAssertEqual(error, .corruptedStoreProtected(backupURL: captureBackupURL))
        }
        XCTAssertEqual(try Data(contentsOf: capturesFile), truncatedBytes)

        let todoRepo = DefaultVoiceTodoRepository(directoryURL: dir)
        XCTAssertTrue(todoRepo.isCorruptedUnreadable)
        let todoBackupURL = try XCTUnwrap(todoRepo.corruptedBackupURL)
        XCTAssertEqual(try Data(contentsOf: todoBackupURL), truncatedBytes)

        do {
            try await todoRepo.save(VoiceTodo(title: "new todo"))
            XCTFail("Expected corruptedStoreProtected error when saving to unrecoverably corrupted todo store")
        } catch let error as CleanSlatePersistenceError {
            XCTAssertEqual(error, .corruptedStoreProtected(backupURL: todoBackupURL))
        }
        XCTAssertEqual(try Data(contentsOf: todosFile), truncatedBytes)
    }

    func testCaptureRepositoryConcurrentSaveAndDeleteSerializesCloudMetadata() async throws {
        actor DelayedCaptureCloudSyncTransport: CloudSyncTransport {
            private var captureData: Data?
            private var todoData: Data?
            private var writeCount = 0

            func saveCaptureMetadata(_ data: Data) async throws {
                writeCount += 1
                if writeCount == 1 {
                    try? await Task.sleep(for: .milliseconds(40))
                }
                captureData = data
            }

            func saveTodoMetadata(_ data: Data) async throws {
                todoData = data
            }

            func captureMetadata() async throws -> Data? { captureData }
            func todoMetadata() async throws -> Data? { todoData }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cleanslate-capture-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloud = DelayedCaptureCloudSyncTransport()
        let repo = DefaultVoiceCaptureRepository(directoryURL: dir, cloudSync: cloud)
        let ephemeral = VoiceCapture(rawTranscript: "ephemeral", refinedText: "ephemeral")
        let survivor = VoiceCapture(rawTranscript: "survivor", refinedText: "survivor")

        async let slowSave: Void = repo.save(ephemeral)
        try await Task.sleep(for: .milliseconds(5))
        async let fastDelete: Void = repo.delete(by: ephemeral.id)
        async let survivorSave: Void = repo.save(survivor)
        _ = try await (slowSave, fastDelete, survivorSave)

        let inMemory = try await repo.fetchAll()
        XCTAssertEqual(inMemory.map(\.id), [survivor.id])

        let reloaded = DefaultVoiceCaptureRepository(directoryURL: dir)
        let onDisk = try await reloaded.fetchAll()
        XCTAssertEqual(onDisk.map(\.id), [survivor.id])

        let fetchedCloudData = try await cloud.captureMetadata()
        let cloudData = try XCTUnwrap(fetchedCloudData)
        let cloudCaptures = try JSONDecoder().decode([VoiceCapture].self, from: cloudData)
        XCTAssertEqual(cloudCaptures.map(\.id), [survivor.id])
    }

    #if os(macOS)
    @MainActor
    func testMacOSGlobalHotkeyServiceRegistersAndUnregistersCarbonLongPressHotkeys() async throws {
        let service = MacOSGlobalHotkeyService.shared
        let direct = HotkeyDefinition(keyCode: 49, modifiers: 2048, identifier: HotkeyIdentifier.directToText)
        let todo = HotkeyDefinition(keyCode: 49, modifiers: 2560, identifier: HotkeyIdentifier.voiceToTodo)
        var events: [String] = []
        service.registerLongPress(direct, onPress: {
            await MainActor.run { events.append("press") }
        }, onRelease: {
            await MainActor.run { events.append("release") }
        })
        service.registerLongPress(todo, onPress: {}, onRelease: {})
        XCTAssertEqual(service.getRegistered(HotkeyIdentifier.directToText), direct)
        XCTAssertEqual(service.getRegistered(HotkeyIdentifier.voiceToTodo), todo)

        let id = try XCTUnwrap(service.registeredHotkeyID(for: HotkeyIdentifier.directToText))
        XCTAssertEqual(service.carbonLongPressDuration, 0)

        // Default zero-delay path triggers onPress immediately and orders onRelease after onPress
        let immediatePressExp = expectation(description: "immediatePress")
        let immediateReleaseExp = expectation(description: "immediateRelease")
        service.registerLongPress(direct, onPress: {
            await MainActor.run {
                events.append("immediate-press")
                immediatePressExp.fulfill()
            }
        }, onRelease: {
            await MainActor.run {
                events.append("immediate-release")
                immediateReleaseExp.fulfill()
            }
        })
        let immediateId = try XCTUnwrap(service.registeredHotkeyID(for: HotkeyIdentifier.directToText))
        service.handleHotkeyTriggered(id: immediateId)
        service.handleHotkeyReleased(id: immediateId)
        await fulfillment(of: [immediatePressExp, immediateReleaseExp], timeout: 2.0)
        XCTAssertEqual(events, ["immediate-press", "immediate-release"])
        events.removeAll()

        service.carbonLongPressDuration = 0.04
        defer { service.carbonLongPressDuration = 0 }

        // Quick tap-release shorter than carbonLongPressDuration must not trigger onPress
        service.handleHotkeyTriggered(id: id)
        service.handleHotkeyReleased(id: id)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(events, [])

        // Holding past carbonLongPressDuration triggers onPress once and onRelease on release
        let pressExp = expectation(description: "press")
        let releaseExp = expectation(description: "release")
        service.registerLongPress(direct, onPress: {
            await MainActor.run {
                events.append("press")
                pressExp.fulfill()
            }
        }, onRelease: {
            await MainActor.run {
                events.append("release")
                releaseExp.fulfill()
            }
        })
        let refreshedId = try XCTUnwrap(service.registeredHotkeyID(for: HotkeyIdentifier.directToText))
        service.handleHotkeyTriggered(id: refreshedId)
        service.handleHotkeyTriggered(id: refreshedId)
        await fulfillment(of: [pressExp], timeout: 2.0)
        XCTAssertEqual(events, ["press"])

        service.handleHotkeyReleased(id: refreshedId)
        service.handleHotkeyReleased(id: refreshedId)
        await fulfillment(of: [releaseExp], timeout: 2.0)
        XCTAssertEqual(events, ["press", "release"])

        service.unregister(HotkeyIdentifier.directToText)
        service.unregister(HotkeyIdentifier.voiceToTodo)
        XCTAssertNil(service.getRegistered(HotkeyIdentifier.directToText))
        XCTAssertNil(service.getRegistered(HotkeyIdentifier.voiceToTodo))

        let clipboard = MacOSClipboardService.shared
        clipboard.copy("synthetic-clipboard-test")
        XCTAssertEqual(clipboard.paste(), "synthetic-clipboard-test")
        try await clipboard.simulatePaste()
    }
    #endif

    func testHotkeyDefinitionDisplayStringSupportsF13ThroughF20NumAndCarbonModifiers() {
        let f19Single = HotkeyDefinition(keyCode: 80, modifiers: 0, identifier: HotkeyIdentifier.toggleRecording)
        XCTAssertEqual(f19Single.displayString, "F19")

        let numKey = HotkeyDefinition(keyCode: 71, modifiers: 0, identifier: HotkeyIdentifier.toggleRecording)
        XCTAssertEqual(numKey.displayString, "Num")

        let optionSpace = HotkeyDefinition(keyCode: 49, modifiers: 2048, identifier: HotkeyIdentifier.directToText)
        XCTAssertEqual(optionSpace.displayString, "⌥Space")

        let optionShiftSpace = HotkeyDefinition(keyCode: 49, modifiers: 2560, identifier: HotkeyIdentifier.voiceToTodo)
        XCTAssertEqual(optionShiftSpace.displayString, "⌥⇧Space")

        let cmdShiftR = HotkeyDefinition(keyCode: 15, modifiers: 256 | 512, identifier: HotkeyIdentifier.showPopover)
        XCTAssertEqual(cmdShiftR.displayString, "⇧⌘R")

        let ctrlOptionCmdF13 = HotkeyDefinition(keyCode: 105, modifiers: 4096 | 2048 | 256, identifier: HotkeyIdentifier.toggleRecording)
        XCTAssertEqual(ctrlOptionCmdF13.displayString, "⌃⌥⌘F13")

        let legacyMask = HotkeyDefinition(keyCode: 98, modifiers: (1 << 0) | (1 << 3), identifier: HotkeyIdentifier.showPopover)
        XCTAssertEqual(legacyMask.displayString, "⌃⌘F7")
    }

    func testICloudAIOrderSyncAndMacAutoPickupClosedLoop() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-ai-orders-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kvStore = InMemoryUbiquitousAIOrderKVStore()
        let syncService = ICloudAIOrderSyncService(
            ordersDirectoryURL: tempDir.appendingPathComponent("AIOrders", isDirectory: true),
            kvStore: kvStore
        )
        let configStore = UserAIRunnerConfigStore(
            configFileURL: tempDir.appendingPathComponent("ai-runner-config.json")
        )
        try configStore.saveConfig(
            UserAIRunnerConfig(
                isAutoPickupEnabled: true,
                runnerDisplayName: "Mac Test Agent",
                scriptPathOrCommand: "custom-runner --order {{order_file}} --status {{status_file}}",
                defaultWorkingDirectory: tempDir.path
            )
        )

        let todo = VoiceTodo(
            title: "液态玻璃交互走查",
            description: "核对双按钮极简底栏对比度",
            priority: .p0,
            tags: ["#VoxPocket", "#iOS"],
            subtasks: [
                VoiceTodoSubtask(title: "步骤 1"),
                VoiceTodoSubtask(title: "步骤 2")
            ]
        )

        // 1. Verify unavailable cloud transport fails explicitly on submitOrderToICloud
        let offlineKVStore = InMemoryUbiquitousAIOrderKVStore(isCloudAvailable: false)
        let offlineSync = ICloudAIOrderSyncService(
            ordersDirectoryURL: tempDir.appendingPathComponent("OfflineOrders", isDirectory: true),
            kvStore: offlineKVStore
        )
        XCTAssertFalse(offlineSync.isCloudSyncAvailable)
        do {
            _ = try await offlineSync.submitOrderToICloud(todo: todo)
            XCTFail("Expected cloudTransportUnavailable error when iCloud is unavailable")
        } catch let error as ICloudAIOrderSyncError {
            XCTAssertEqual(error, .cloudTransportUnavailable)
        }

        // 2. iPhone submits order to iCloud (sanitized on disk/KVS so no transcription-derived text leaves sandbox)
        let submitted = try await syncService.submitOrderToICloud(todo: todo)
        XCTAssertEqual(submitted.state, .queued)
        XCTAssertEqual(submitted.subtaskCount, 2)
        let loadedFromDisk = try await syncService.loadOrder(orderID: submitted.orderID)
        XCTAssertEqual(loadedFromDisk?.title, "")
        XCTAssertEqual(loadedFromDisk?.description, "")
        XCTAssertEqual(loadedFromDisk?.subtasks, [])
        XCTAssertEqual(loadedFromDisk?.subtaskCount, 2)

        // 3. Unconfigured Mac pickup service fails explicitly instead of fabricating completion
        let unconfiguredPickup = MacAIOrderAutoPickupService(
            syncService: syncService,
            configStore: configStore
        )
        let unconfiguredResult = try await unconfiguredPickup.claimAndExecuteOrder(submitted)
        XCTAssertEqual(unconfiguredResult.state, .failed)
        XCTAssertTrue(unconfiguredResult.outputSummary?.contains("disabled by the sandbox privacy boundary") == true)

        // Verify cloud KVS payload strips outputSummary, progressStage, and assignedRunnerName completely
        let kvsData = try XCTUnwrap(kvStore.data(forKey: ICloudAIOrderSyncService.kvsKeyPrefix + submitted.orderID.uuidString))
        let kvsOrder = try JSONDecoder().decode(ICloudAIExecutionOrder.self, from: kvsData)
        XCTAssertNil(kvsOrder.outputSummary)
        XCTAssertNil(kvsOrder.assignedRunnerName)
        XCTAssertEqual(kvsOrder.progressStage, "failed")

        // 3. Re-submit and verify Mac auto-pickup service with injected shellExecutor claims queued order, streams VOX_STATUS/VOX_PROGRESS lines, and completes
        let secondSubmitted = try await syncService.submitOrderToICloud(todo: todo)
        let observedStatesMutex = Mutex<[AIOrderExecutionState]>([])
        let pickupService = MacAIOrderAutoPickupService(
            syncService: syncService,
            configStore: configStore,
            shellExecutor: { command, env, cwd, reporter in
                XCTAssertTrue(command.contains("custom-runner"))
                XCTAssertEqual(env["VOX_TODO_ID"], todo.id.uuidString)
                if let claimed = try await syncService.loadOrder(orderID: secondSubmitted.orderID) {
                    observedStatesMutex.withLock { $0.append(claimed.state) }
                }
                let stdout = """
                VOX_PROGRESS: 0.45
                VOX_STATUS: 正在执行步骤 1 与步骤 2
                VOX_PROGRESS: 0.85
                VOX_STATUS: 正在汇总检查结果
                已完成 2 项液态玻璃走查子步骤
                """
                return (0, stdout)
            }
        )

        let processed = try await pickupService.pollAndProcessQueuedOrders()
        XCTAssertEqual(processed.count, 1)
        let observedStates = observedStatesMutex.withLock { $0 }
        XCTAssertTrue(observedStates.contains(.claimedByMac) || observedStates.contains(.running))

        let loadedFinalOrder = try await syncService.loadOrder(orderID: secondSubmitted.orderID)
        let finalOrder = try XCTUnwrap(loadedFinalOrder)
        XCTAssertEqual(finalOrder.state, .completed)
        XCTAssertEqual(finalOrder.outputSummary, "已完成 2 项液态玻璃走查子步骤")
        XCTAssertEqual(finalOrder.assignedRunnerName, "Mac Test Agent")

        // 4. Verify programmatic custom code handler registration
        pickupService.registerCustomCodeHandler { order, reporter in
            _ = try await reporter.reportProgress(stage: "Swift 闭包处理器执行中", fraction: 0.7)
            return "Swift 闭包完成: \(order.subtaskCount) 步"
        }
        let thirdOrder = try await syncService.submitOrderToICloud(todo: todo)
        let processedThird = try await pickupService.claimAndExecuteOrder(thirdOrder)
        XCTAssertEqual(processedThird.state, .completed)
        XCTAssertEqual(processedThird.outputSummary, "Swift 闭包完成: 2 步")

        // 5. Verify external KVS notification selects only the newest order per todo and ignores stale historical orders
        let receivedReportsMutex = Mutex<[AIExecutionStatusReport]>([])
        let streamTask = Task {
            for await report in syncService.statusReports {
                receivedReportsMutex.withLock { $0.append(report) }
            }
        }
        defer { streamTask.cancel() }
        try await Task.sleep(for: .milliseconds(20))

        // Inject an older queued order into KVS alongside the newer completed thirdOrder and simulate external KVS change
        let staleOrder = ICloudAIExecutionOrder(
            todoID: todo.id,
            state: .queued,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100)
        ).sanitizedForCloudSync()
        kvStore.setData(try JSONEncoder().encode(staleOrder), forKey: ICloudAIOrderSyncService.kvsKeyPrefix + staleOrder.orderID.uuidString)
        kvStore.simulateExternalSyncNotification()
        try await Task.sleep(for: .milliseconds(40))

        let replayed = receivedReportsMutex.withLock { $0 }
        XCTAssertFalse(replayed.contains(where: { $0.orderID == staleOrder.orderID }), "Stale historical order must never be broadcast over a newer order")

        // 6. Verify sub-second precision: two orders created within the SAME second (e.g. .100s and .450s)
        //    must preserve sub-second `createdAt` across JSON persistence so a delayed report from older order A
        //    is rejected even after retry order B publishes its first status report!
        let sameSecondWhole = floor(Date().timeIntervalSince1970) + 100.0
        let sameSecondBase = Date(timeIntervalSince1970: sameSecondWhole + 0.100)
        let subSecondOrderA = ICloudAIExecutionOrder(
            orderID: UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!, // Artificially highest UUID
            todoID: todo.id,
            state: .queued,
            createdAt: sameSecondBase,
            updatedAt: sameSecondBase
        ).sanitizedForCloudSync()
        try await syncService.saveOrder(subSecondOrderA)

        let retryOrderB = try await syncService.submitOrderToICloud(
            todo: todo,
            now: Date(timeIntervalSince1970: sameSecondWhole + 0.450) // Within the exact same whole second (.450s vs .100s)!
        )
        // Publish a first progress report for retryOrderB (which reloads retryOrderB from disk)
        _ = try await syncService.publishStatusReport(
            AIExecutionStatusReport(
                orderID: retryOrderB.orderID,
                todoID: todo.id,
                state: .running,
                progressStage: "Retry B running",
                progressFraction: 0.4,
                updatedAt: sameSecondBase.addingTimeInterval(0.500)
            )
        )
        try await Task.sleep(for: .milliseconds(20))
        receivedReportsMutex.withLock { $0.removeAll() }

        let delayedReportFromOlderOrderA = AIExecutionStatusReport(
            orderID: subSecondOrderA.orderID,
            todoID: todo.id,
            state: .failed,
            progressStage: "Delayed failure from older order A",
            progressFraction: 1.0,
            outputSummary: "Older order A timed out",
            updatedAt: sameSecondBase.addingTimeInterval(5.0)
        )
        _ = try await syncService.publishStatusReport(delayedReportFromOlderOrderA)
        try await Task.sleep(for: .milliseconds(30))

        let afterDelayedFromA = receivedReportsMutex.withLock { $0 }
        XCTAssertFalse(
            afterDelayedFromA.contains(where: { $0.orderID == subSecondOrderA.orderID }),
            "Delayed report from older order A created in the same second must be rejected after retry order B is active"
        )
        let latestPersistedForTodo = try await syncService.loadLatestOrder(forTodoID: todo.id)
        XCTAssertEqual(latestPersistedForTodo?.orderID, retryOrderB.orderID)
    }
}

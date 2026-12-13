import VoxCore
import VoxKitBridge
import Foundation
import Combine
import LokiKit
import VoxSpeech
import CoreModels
import Synchronization

/// 录音用例默认实现
///
/// 桥接 `TranscriptionCoordinator` 到 `RecordingUseCase` 协议。
public final class DefaultRecordingUseCase: QuickRecordingUseCase, @unchecked Sendable {

    private let primaryCoordinator: TranscriptionCoordinator
    private let fallbackCoordinator: (any TranscriptionCoordinator)?
    private let operationGate = RecordingOperationGate()
    private let stateSubject = CurrentValueSubject<RecordingState, Never>(.idle)
    private let audioLevelSubject = CurrentValueSubject<Float, Never>(0)
    private var cancellables = Set<AnyCancellable>()
    private let telemetry: any TelemetryService
    private var language: Locale
    private var recordingStartTime: Date?
    private let activeSelectionLock = NSLock()
    private var activeSelection: ActiveSelection = .primary
    private struct QuickSession {
        let coordinator: any TranscriptionCoordinator
        let control: any QuickRecordingReleaseControlling
        var snapshot: QuickRecordingReleaseSnapshot?
    }
    private let quickSession = Mutex<QuickSession?>(nil)

    public var state: RecordingState { stateSubject.value }

    public var statePublisher: AnyPublisher<RecordingState, Never> {
        stateSubject.eraseToAnyPublisher()
    }

    public var audioLevelPublisher: AnyPublisher<Float, Never> {
        audioLevelSubject.eraseToAnyPublisher()
    }

    public init(
        coordinator: TranscriptionCoordinator,
        fallbackCoordinator: (any TranscriptionCoordinator)? = nil,
        language: Locale = Locale(identifier: "zh-Hans"),
        telemetry: any TelemetryService = NoopTelemetryService()
    ) {
        self.primaryCoordinator = coordinator
        self.fallbackCoordinator = fallbackCoordinator
        self.language = language
        self.telemetry = telemetry

        bindCoordinatorPublishers(coordinator, selection: .primary)
        if let fallbackCoordinator {
            bindCoordinatorPublishers(fallbackCoordinator, selection: .fallback)
        }
    }

    public func startRecording() async throws {
        let coordinator = try quickSession.withLock { $0?.coordinator } ?? resolveCoordinatorForStart()
        let language = self.language
        try await operationGate.withExclusiveAccess { [weak self] in
            guard let self else { return }
            self.setActiveSelection(self.selection(for: coordinator))
            try await coordinator.start(language: language)
            self.recordingStartTime = Date()
        }
    }

    public func prepareQuickRecording() throws {
        let coordinator = try resolveCoordinatorForStart()
        guard let control = coordinator as? any QuickRecordingReleaseControlling else {
            throw VoxError.transcriptionFailed(reason: "Quick recording release control unavailable")
        }
        try control.prepareQuickRecording()
        setActiveSelection(selection(for: coordinator))
        quickSession.withLock { $0 = QuickSession(coordinator: coordinator, control: control) }
    }

    public func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        try quickSession.withLock { session in
            guard var current = session else { throw VoxError.transcriptionFailed(reason: "Quick recording session unavailable") }
            if let snapshot = current.snapshot { return snapshot }
            let snapshot = try current.control.freezeQuickRecordingRelease()
            current.snapshot = snapshot
            session = current
            return snapshot
        }
    }

    public func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        guard let current = quickSession.withLock({ $0 }), current.snapshot?.sessionID == snapshot.sessionID,
              current.snapshot?.hasRecognizedSpeech == true || !snapshot.hasRecognizedSpeech else { return }
        try await operationGate.withExclusiveAccess {
            guard self.quickSession.withLock({ $0?.snapshot?.sessionID == snapshot.sessionID }) else { return }
            defer {
                self.quickSession.withLock { if $0?.snapshot?.sessionID == snapshot.sessionID { $0 = nil } }
                self.recordingStartTime = nil
            }
            try await current.control.completeQuickRecordingRelease(snapshot)
            if snapshot.hasRecognizedSpeech { self.trackRecordingStopped() }
        }
    }

    public func abortUnverifiedQuickRecordingRelease() async {
        await operationGate.withExclusiveAccess {
            let coordinator = self.quickSession.withLock { session in
                defer { session = nil }
                return session?.coordinator
            }
            await coordinator?.stop()
            self.recordingStartTime = nil
        }
    }

    public func stopRecording() async throws {
        let coordinator = currentCoordinator()
        await operationGate.withExclusiveAccess { [weak self] in
            await coordinator.stop()
            guard let self else { return }
            self.trackRecordingStopped()
        }
    }

    private func trackRecordingStopped() {
        let duration = recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
        recordingStartTime = nil
        telemetry.track(name: VoxPocketTelemetryEventName.recordingStopped.rawValue,
                        properties: ["duration_s": String(format: "%.1f", duration)])
    }

    public func pauseRecording() {
        currentCoordinator().pause()
    }

    public func resumeRecording() {
        currentCoordinator().resume()
    }

    public func cancelRecording() {
        Task { [weak self] in
            guard let self else { return }
            let coordinator = self.currentCoordinator()
            await self.operationGate.withExclusiveAccess {
                await coordinator.stop()
            }
            self.stateSubject.send(.idle)
            self.audioLevelSubject.send(0)
        }
    }

    public func checkPermission() async -> Bool {
        currentCoordinator().audioCaptureService.hasPermission
    }

    public func requestPermission() async -> Bool {
        await currentCoordinator().audioCaptureService.requestPermission()
    }

    private func bindCoordinatorPublishers(
        _ coordinator: any TranscriptionCoordinator,
        selection: ActiveSelection
    ) {
        coordinator.audioCaptureService.statePublisher
            .sink { [weak self] captureState in
                guard let self, self.currentSelection() == selection else { return }
                switch captureState {
                case .idle, .interrupted:
                    self.stateSubject.send(.idle)
                    self.audioLevelSubject.send(0)
                    self.setActiveSelection(.primary)
                case .recording:
                    self.stateSubject.send(.recording(duration: 0))
                case .paused:
                    self.stateSubject.send(.paused(duration: 0))
                case .error(let message):
                    self.stateSubject.send(.error(message))
                }
            }
            .store(in: &cancellables)

        coordinator.audioLevelPublisher
            .sink { [weak self] level in
                guard let self, self.currentSelection() == selection else { return }
                self.audioLevelSubject.send(level)
            }
            .store(in: &cancellables)
    }

    private func resolveCoordinatorForStart() throws -> any TranscriptionCoordinator {
        guard let loadable = primaryCoordinator as? any ModelLoadingObservable else {
            return primaryCoordinator
        }

        if let startControl = primaryCoordinator as? any ModelLoadingStartControlling,
           !startControl.blocksRecordingUntilModelReady {
            return primaryCoordinator
        }

        switch loadable.modelLoadingState {
        case .ready:
            return primaryCoordinator
        case .downloading, .loading, .idle, .failed:
            if let fallbackCoordinator {
                return fallbackCoordinator
            }
        }

        switch loadable.modelLoadingState {
        case .ready:
            return primaryCoordinator
        case .downloading(let progress):
            let percent = Int(progress * 100)
            throw VoxError.transcriptionFailed(reason: "本地模型正在下载（\(percent)%）")
        case .loading:
            throw VoxError.transcriptionFailed(reason: "本地模型正在初始化，请稍候再试")
        case .failed(let reason):
            throw VoxError.transcriptionFailed(reason: "本地模型加载失败：\(reason)")
        case .idle:
            throw VoxError.modelNotReady
        }
    }

    private func currentCoordinator() -> any TranscriptionCoordinator {
        switch currentSelection() {
        case .primary:
            return primaryCoordinator
        case .fallback:
            return fallbackCoordinator ?? primaryCoordinator
        }
    }

    private func selection(for coordinator: any TranscriptionCoordinator) -> ActiveSelection {
        if let fallbackCoordinator,
           ObjectIdentifier(fallbackCoordinator) == ObjectIdentifier(coordinator) {
            return .fallback
        }
        return .primary
    }

    private func currentSelection() -> ActiveSelection {
        activeSelectionLock.lock()
        defer { activeSelectionLock.unlock() }
        return activeSelection
    }

    private func setActiveSelection(_ selection: ActiveSelection) {
        activeSelectionLock.lock()
        activeSelection = selection
        activeSelectionLock.unlock()
    }
}

private enum ActiveSelection {
    case primary
    case fallback
}

private actor RecordingOperationGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withExclusiveAccess<T>(_ operation: () async throws -> T) async rethrows -> T {
        await lock()
        defer { unlock() }
        return try await operation()
    }

    private func lock() async {
        if !isLocked {
            isLocked = true
            return
        }

        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func unlock() {
        if waiters.isEmpty {
            isLocked = false
            return
        }

        let next = waiters.removeFirst()
        next.resume()
    }
}

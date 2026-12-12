import Foundation
import Combine
import Synchronization
import LokiKit
import Persistence

/// 流式输入协调器默认实现
///
/// 数据流：snapshotPublisher → scheduleRefinement → refineText → replaceVoiceZone
///
/// 安全不变量：
/// 1. 快照门控关闭先于订阅取消（防止晚到的最终结果静默丢失）
/// 2. isStreaming 原子性 check-and-set（防止并发双重启动）
/// 3. 每次 scheduleRefinement 先调用 refinementUseCase.cancel()（无幽灵 LLM 流）
/// 4. Generation ID + Task.isCancelled 双重保护每次写入（防止过期写入）
/// 5. simulatePaste 仅在 stopStreaming() 完成后由调用方触发
/// 6. 停止时仅使用最新快照的完整精炼结果；超时或失败保留全量原文
// Sendable: Combine 桥接；可变协调状态由 Mutex 保护，输出在 MainActor 发布。
// SAFETY: Combine subject 自身线程安全，依赖均为 Sendable，任务句柄只在 state 锁内访问。
public final class DefaultStreamingInputCoordinator: @unchecked Sendable {

    // MARK: - 依赖

    private let editingUseCase: EditingUseCase
    private let transcriptionUseCase: TranscriptionUseCase
    private let refinementUseCase: RefinementUseCase
    private let logger: Logger
    private let stopTimeout: Duration
    private let dictionaryUseCase: (any VoiceDictionaryUseCase)?

    // MARK: - 状态

    // Sendable: AnyCancellable 仅在所属 state 的 Mutex 锁内访问。
    // SAFETY: Combine 订阅与所有可变字段由同一个 Mutex 串行化。
    private struct CoordinatorState: @unchecked Sendable {
        var currentSnapshotText: String = ""
        var currentGeneration: UInt64 = 0
        var isStreaming: Bool = false
        var currentTask: Task<Void, Never>? = nil
        var currentTaskCompletion: AsyncStream<Void>? = nil
        var lastRefinedText: String = ""
        var lastRefinedSnapshotText: String = ""
        var freezeReducer = StreamingFreezeReducer()
        var chunkCancellable: AnyCancellable? = nil
    }

    private let state = Mutex<CoordinatorState>(CoordinatorState())

    // MARK: - 输出

    private let refinedVoiceTextSubject = PassthroughSubject<String, Never>()

    public var refinedVoiceTextPublisher: AnyPublisher<String, Never> {
        refinedVoiceTextSubject.eraseToAnyPublisher()
    }

    // MARK: - Init

    public init(
        editing: EditingUseCase,
        transcription: TranscriptionUseCase,
        refinement: RefinementUseCase,
        logger: Logger? = nil,
        stopTimeout: Duration = .seconds(5),
        dictionaryUseCase: (any VoiceDictionaryUseCase)? = nil
    ) {
        self.editingUseCase = editing
        self.transcriptionUseCase = transcription
        self.refinementUseCase = refinement
        self.logger = logger ?? PrintLogger(subsystem: "StreamingInputCoordinator")
        self.stopTimeout = stopTimeout
        self.dictionaryUseCase = dictionaryUseCase
    }
}

// MARK: - StreamingInputCoordinator

extension DefaultStreamingInputCoordinator: StreamingInputCoordinator {

    public func startStreaming() async {
        // 原子性 check-and-set：单锁区防止并发双重启动
        let shouldStart = state.withLock { s -> Bool in
            if s.isStreaming { return false }
            s.isStreaming = true
            s.currentSnapshotText = ""
            s.currentGeneration = 0
            s.lastRefinedText = ""
            s.lastRefinedSnapshotText = ""
            s.freezeReducer.reset()
            return true
        }
        guard shouldStart else {
            logger.debug("startStreaming: already streaming, ignoring")
            return
        }

        // 设置语音锚点并锁定语音区域（使用 UTF-16 长度与 NSString 切片保持一致）
        let anchorUTF16Length = (editingUseCase.currentText as NSString).length
        editingUseCase.setVoiceAnchor(anchorUTF16Length)
        editingUseCase.setVoiceZoneLocked(true)
        logger.debug("startStreaming: voice anchor set at \(anchorUTF16Length), zone locked")

        // 先订阅（PassthroughSubject：订阅后才能收到事件）
        let cancellable = transcriptionUseCase.snapshotPublisher
            .sink { [weak self] snapshot in
                guard let self else { return }
                self.state.withLock { $0.currentSnapshotText = snapshot }
                self.scheduleRefinement(snapshot: snapshot)
            }
        state.withLock { $0.chunkCancellable = cancellable }

        // 订阅安装完成后再激活门控（不会漏掉快照）
        transcriptionUseCase.snapshotGateActive = true
        logger.debug("startStreaming: snapshot gate activated")
    }

    public func stopStreaming() async {
        transcriptionUseCase.snapshotGateActive = false
        defer {
            editingUseCase.setVoiceZoneLocked(false)
            editingUseCase.clearVoiceAnchor()
            state.withLock { $0.isStreaming = false }
        }

        let finalSnapshot = state.withLock { s -> String? in
            s.chunkCancellable?.cancel()
            s.chunkCancellable = nil
            guard !s.currentSnapshotText.isEmpty, s.currentTask == nil,
                  s.lastRefinedSnapshotText != s.currentSnapshotText else { return nil }
            return s.currentSnapshotText
        }
        if let finalSnapshot {
            scheduleRefinement(snapshot: finalSnapshot)
        }

        var finished = true
        if let completion = state.withLock({ $0.currentTaskCompletion }) {
            finished = await waitForRefinement(completion)
        }

        let timeoutSnapshot = state.withLock { $0.currentSnapshotText }
        let timeoutMatches = await dictionaryUseCase?.topMatches(in: timeoutSnapshot) ?? []
        let (finalText, shouldCancel) = state.withLock { s in
            let hasLatestRefinement = finished && !s.lastRefinedText.isEmpty
                && s.lastRefinedSnapshotText == s.currentSnapshotText
            if !hasLatestRefinement {
                s.currentGeneration &+= 1
                s.currentTask?.cancel()
            }
            s.currentTask = nil
            s.currentTaskCompletion = nil
            let raw = hasLatestRefinement ? s.lastRefinedText : s.currentSnapshotText
            return (hasLatestRefinement ? raw : applyLocalMatches(raw, matches: timeoutMatches),
                    !hasLatestRefinement && !s.currentSnapshotText.isEmpty)
        }
        if shouldCancel { refinementUseCase.cancel() }
        if !finalText.isEmpty {
            if !voiceZoneReflects(finalText) {
                try? editingUseCase.replaceVoiceZone(with: finalText)
            }
            await MainActor.run { self.refinedVoiceTextSubject.send(finalText) }
        }
        logger.debug("stopStreaming: final text emitted, length=\(finalText.count)")
    }

    public func cancel() {
        transcriptionUseCase.snapshotGateActive = false
        state.withLock { s in
            s.chunkCancellable?.cancel()
            s.chunkCancellable = nil
            s.currentGeneration &+= 1
            s.currentTask?.cancel()
            s.currentTask = nil
            s.currentTaskCompletion = nil
            s.currentSnapshotText = ""
            s.lastRefinedText = ""
            s.lastRefinedSnapshotText = ""
            s.isStreaming = false
        }
        refinementUseCase.cancel()
        editingUseCase.clearVoiceAnchor()
        editingUseCase.setVoiceZoneLocked(false)
        logger.debug("cancel: streaming cancelled, voice zone unlocked")
    }
}

// MARK: - 私有方法

private extension DefaultStreamingInputCoordinator {

    /// 调度精炼任务（取消上一次后立即启动新任务）
    func scheduleRefinement(snapshot: String) {
        let gen: UInt64 = state.withLock { s in
            s.currentGeneration &+= 1
            s.currentTask?.cancel()
            s.currentTask = nil
            return s.currentGeneration
        }
        refinementUseCase.cancel()  // 终止上一次 LLM 流
        logger.debug("scheduleRefinement: gen=\(gen), snapshot length=\(snapshot.count)")

        let (completion, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        state.withLock { s in
            guard s.currentGeneration == gen else { continuation.finish(); return }
            s.currentTaskCompletion = completion
            s.currentTask = Task { [weak self] in
                defer { continuation.finish() }
                await self?.refine(snapshot: snapshot, generation: gen)
            }
        }
    }

    func refine(snapshot: String, generation: UInt64) async {
        defer {
            state.withLock { s in
                if s.currentGeneration == generation { s.currentTask = nil }
            }
        }
        guard state.withLock({ $0.currentGeneration }) == generation,
              !Task.isCancelled else { return }
        var refinedText = ""
        let localMatches = await dictionaryUseCase?.topMatches(in: snapshot) ?? []
        guard state.withLock({ $0.currentGeneration }) == generation, !Task.isCancelled else { return }
        do {
            // Learned values are retained for local post-processing; remote refinement receives original text only.
            for try await event in refinementUseCase.refineText(snapshot, customPrompt: nil) {
                guard state.withLock({ $0.currentGeneration }) == generation,
                      !Task.isCancelled else { return }
                if case .chunk(let text) = event {
                    let rendered = state.withLock { state in
                        state.freezeReducer.reduce(snapshot: snapshot, refined: text)
                    }
                    let locallyRendered = applyLocalMatches(rendered, matches: localMatches)
                    try editingUseCase.replaceVoiceZone(with: locallyRendered)
                    refinedText = locallyRendered
                    await MainActor.run {
                        guard self.state.withLock({ $0.currentGeneration }) == generation,
                              !Task.isCancelled else { return }
                        self.refinedVoiceTextSubject.send(locallyRendered)
                    }
                }
            }
            state.withLock { s in
                guard s.currentGeneration == generation, !Task.isCancelled else { return }
                let rendered = s.freezeReducer.reduce(snapshot: snapshot, refined: refinedText)
                s.lastRefinedText = rendered
                s.lastRefinedSnapshotText = snapshot
            }
        } catch {
            if !Task.isCancelled {
                let fallback = applyLocalMatches(snapshot, matches: localMatches)
                let isCurrent = state.withLock { state -> Bool in
                    guard state.currentGeneration == generation else { return false }
                    state.lastRefinedText = fallback
                    state.lastRefinedSnapshotText = snapshot
                    return true
                }
                guard isCurrent, !Task.isCancelled else { return }
                try? editingUseCase.replaceVoiceZone(with: fallback)
                guard state.withLock({ $0.currentGeneration == generation }) else { return }
                await MainActor.run {
                    guard self.state.withLock({ $0.currentGeneration == generation }) else { return }
                    self.refinedVoiceTextSubject.send(fallback)
                }
                logger.error("refineText stream error (gen=\(generation)): \(error.localizedDescription)")
            }
        }
    }

    func applyLocalMatches(_ text: String, matches: [VoiceDictionaryEntry]) -> String {
        var replacements: [(Int, Int, String)] = []
        for match in matches.sorted(by: { $0.source.count > $1.source.count }) {
            let source = match.source
            let wordLike = source.allSatisfy { $0.isLetter || $0.isNumber }
            && !source.unicodeScalars.contains { $0.value >= 0x3400 && $0.value <= 0x9FFF }
            var searchOffset = 0
            while searchOffset < text.count,
              let range = text.range(of: source, options: [.caseInsensitive], range: text.index(text.startIndex, offsetBy: searchOffset)..<text.endIndex, locale: nil) {
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let upper = text.distance(from: text.startIndex, to: range.upperBound)
            let prefix = lower > 0 ? text[text.index(text.startIndex, offsetBy: lower - 1)] : nil
            let suffix = upper < text.count ? text[text.index(text.startIndex, offsetBy: upper)] : nil
            if !wordLike || !((prefix?.isLetter == true || prefix?.isNumber == true) || (suffix?.isLetter == true || suffix?.isNumber == true)) {
                replacements.append((lower, upper, match.replacement))
                }
            searchOffset = upper
            }
        }
        var result = text
        var accepted: [(Int, Int, String)] = []
        for replacement in replacements.sorted(by: {
            if $0.0 != $1.0 { return $0.0 < $1.0 }
            return ($0.1 - $0.0) > ($1.1 - $1.0)
        }) {
            guard accepted.last?.1 ?? -1 <= replacement.0 else { continue }
            accepted.append(replacement)
        }
        for (lower, upper, replacement) in accepted.reversed() {
            result.replaceSubrange(text.index(text.startIndex, offsetBy: lower)..<text.index(text.startIndex, offsetBy: upper), with: replacement)
        }
        return result
    }

    func waitForRefinement(_ completion: AsyncStream<Void>) async -> Bool {
        // 等待可取消的完成信号，而非 task.value；超时不会卡在 TaskGroup 的退出等待中。
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = completion.makeAsyncIterator()
                _ = await iterator.next()
                return !Task.isCancelled
            }
            group.addTask { [stopTimeout] in
                try? await Task.sleep(for: stopTimeout)
                return false
            }
            let finished = await group.next() ?? false
            group.cancelAll()
            return finished
        }
    }

    func voiceZoneReflects(_ text: String) -> Bool {
        guard let anchor = editingUseCase.voiceAnchorLocation else { return false }
        let currentText = editingUseCase.currentText as NSString
        return currentText.substring(from: min(anchor, currentText.length)) == text
    }
}

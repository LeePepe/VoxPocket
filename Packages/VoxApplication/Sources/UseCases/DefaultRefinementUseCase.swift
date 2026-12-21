import VoxCore
import VoxRefine
import VoxKitBridge
import Foundation
import Combine
import CoreModels
import VoxSpeech
import LokiKit

/// LLM 优化用例默认实现
///
/// 桥接 `RefineWorkflowRunning` 到 `RefinementUseCase` 协议。
/// 读取当前文本，调用 LLM 优化，将结果提交到编辑历史。
public final class DefaultRefinementUseCase: @unchecked Sendable {

    private let runner: any RefineWorkflowRunning
    private let editingUseCase: EditingUseCase
    private let telemetry: any TelemetryService
    private let dictionaryUseCase: (any VoiceDictionaryUseCase)?

    private let stateSubject = CurrentValueSubject<RefinementState, Never>(.idle)

    public init(
        runner: any RefineWorkflowRunning,
        editing: EditingUseCase,
        telemetry: any TelemetryService = NoopTelemetryService(),
        dictionaryUseCase: (any VoiceDictionaryUseCase)? = nil
    ) {
        self.runner = runner
        self.editingUseCase = editing
        self.telemetry = telemetry
        self.dictionaryUseCase = dictionaryUseCase
    }

    private func buildRefinementContext() async -> RefinementContext? {
        guard let dictionaryUseCase else { return nil }
        let isOnDevice = runner.currentProviderType == .appleIntelligence
        let cloudEnabled = await dictionaryUseCase.isCloudHotwordsEnabled()
        guard isOnDevice || cloudEnabled else { return nil }
        let entries = await dictionaryUseCase.listEntries()
        return RefinementPromptContextPolicy.refinementContext(
            isOnDevice: isOnDevice,
            dictionaryEntries: entries,
            cloudVocabularyHintsEnabled: cloudEnabled
        )
    }
}

// MARK: - RefinementUseCase

extension DefaultRefinementUseCase: RefinementUseCase {

    public var state: RefinementState {
        stateSubject.value
    }

    public var statePublisher: AnyPublisher<RefinementState, Never> {
        stateSubject.eraseToAnyPublisher()
    }

    public var isConfigured: Bool {
        runner.isConfigured
    }

    public var isExecutingOnDevice: Bool {
        runner.currentProviderType == .appleIntelligence
    }

    public var providerDisplayName: String? {
        switch runner.currentProviderType {
        case .azureFoundry:
            return "Azure Foundry"
        case .appleIntelligence:
            return "Apple Intelligence"
        case .openAICompatible:
            return "OpenAI 兼容网关"
        case .none:
            return nil
        }
    }

    public func refine(customPrompt: String?) async throws {
        let text = editingUseCase.currentText
        guard !text.isEmpty else { return }

        let startTime = Date()
        stateSubject.send(.refining(progress: "处理中..."))

        do {
            let prompt = RefinementPromptContextPolicy.effectivePrompt(customPrompt: customPrompt)
            let context = await buildRefinementContext()
            let request = RefinementRequest(text: text, customPrompt: prompt, context: context)
            let response = try await runner.refine(request)
            try editingUseCase.replaceAll(with: response.refinedText)
            stateSubject.send(.completed)
            telemetry.track(name: VoxPocketTelemetryEventName.refinementCompleted.rawValue, properties: [
                "duration_ms": String(Int(Date().timeIntervalSince(startTime) * 1000))
            ])
        } catch {
            stateSubject.send(.error(error.localizedDescription))
            telemetry.track(name: VoxPocketTelemetryEventName.refinementFailed.rawValue, properties: [
                "duration_ms": String(Int(Date().timeIntervalSince(startTime) * 1000))
            ])
            throw error
        }
    }

    public func refineSelection(range: NSRange, customPrompt: String?) async throws {
        let fullText = editingUseCase.currentText
        guard let swiftRange = Range(range, in: fullText) else { return }

        let selectedText = String(fullText[swiftRange])
        guard !selectedText.isEmpty else { return }

        stateSubject.send(.refining(progress: "处理中..."))

        do {
            let prompt = RefinementPromptContextPolicy.effectivePrompt(customPrompt: customPrompt)
            let context = await buildRefinementContext()
            let request = RefinementRequest(text: selectedText, customPrompt: prompt, context: context)
            let response = try await runner.refine(request)
            let textRange = CoreModels.TextRange(location: range.location, length: range.length)
            try editingUseCase.applyEdit(range: textRange, newText: response.refinedText)
            stateSubject.send(.completed)
        } catch {
            stateSubject.send(.error(error.localizedDescription))
            throw error
        }
    }

    public func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        refineStreaming(customPrompt: customPrompt, transcriptionMetadata: nil)
    }

    public func refineStreaming(
        customPrompt: String?,
        transcriptionMetadata: TranscriptionMetadata?
    ) -> AsyncThrowingStream<RefinementEvent, Error> {
        let text = editingUseCase.currentText
        guard !text.isEmpty else {
            return AsyncThrowingStream { $0.finish() }
        }

        let basePrompt = RefinementPromptContextPolicy.effectivePrompt(customPrompt: customPrompt)
        nonisolated(unsafe) let stateSubject = self.stateSubject
        let runner = self.runner

        let telemetry = self.telemetry

        return AsyncThrowingStream { continuation in
            let task = Task { @Sendable in
                // 发送开始状态
                let startTime = Date()
                let refiningState = RefinementState.refining(progress: "处理中...")
                stateSubject.send(refiningState)
                continuation.yield(.state(refiningState))

                do {
                    let context = await self.buildRefinementContext()
                    let request = RefinementRequest(
                        text: text,
                        customPrompt: basePrompt,
                        transcriptionMetadata: transcriptionMetadata,
                        context: context
                    )
                    // 获取流式响应
                    let innerStream = try await runner.refineStreaming(request)

                    // 发送文本块
                    for try await chunk in innerStream {
                        guard !Task.isCancelled else { break }
                        continuation.yield(.chunk(chunk))
                    }

                    // 发送完成状态
                    if !Task.isCancelled {
                        stateSubject.send(.completed)
                        continuation.yield(.state(.completed))
                        telemetry.track(name: VoxPocketTelemetryEventName.refinementCompleted.rawValue, properties: [
                            "duration_ms": String(Int(Date().timeIntervalSince(startTime) * 1000))
                        ])
                    }
                    continuation.finish()
                } catch {
                    // 发送错误状态
                    if !Task.isCancelled {
                        let errorState = RefinementState.error(error.localizedDescription)
                        stateSubject.send(errorState)
                        telemetry.track(name: VoxPocketTelemetryEventName.refinementFailed.rawValue, properties: [
                            "duration_ms": String(Int(Date().timeIntervalSince(startTime) * 1000))
                        ])
                        continuation.finish(throwing: error)
                    }
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        guard !text.isEmpty else {
            return AsyncThrowingStream { $0.finish() }
        }

        let basePrompt = RefinementPromptContextPolicy.effectivePrompt(customPrompt: customPrompt)
        nonisolated(unsafe) let stateSubject = self.stateSubject
        let runner = self.runner
        let telemetry = self.telemetry

        return AsyncThrowingStream { continuation in
            let task = Task { @Sendable in
                let startTime = Date()
                let refiningState = RefinementState.refining(progress: "处理中...")
                stateSubject.send(refiningState)
                continuation.yield(.state(refiningState))

                do {
                    guard !Task.isCancelled else { continuation.finish(); return }
                    let context = await self.buildRefinementContext()
                    let request = RefinementRequest(
                        text: text,
                        customPrompt: basePrompt,
                        context: context
                    )
                    let innerStream = try await runner.refineStreaming(request)
                    for try await chunk in innerStream {
                        guard !Task.isCancelled else { break }
                        continuation.yield(.chunk(chunk))
                    }
                    if !Task.isCancelled {
                        stateSubject.send(.completed)
                        continuation.yield(.state(.completed))
                        telemetry.track(name: VoxPocketTelemetryEventName.refinementCompleted.rawValue, properties: [
                            "duration_ms": String(Int(Date().timeIntervalSince(startTime) * 1000))
                        ])
                    }
                    continuation.finish()
                } catch {
                    if !Task.isCancelled {
                        let errorState = RefinementState.error(error.localizedDescription)
                        stateSubject.send(errorState)
                        telemetry.track(name: VoxPocketTelemetryEventName.refinementFailed.rawValue, properties: [
                            "duration_ms": String(Int(Date().timeIntervalSince(startTime) * 1000))
                        ])
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func cancel() {
        runner.cancel()
        stateSubject.send(.idle)
    }

    // MARK: - Transcription-Aware Refinement

    /// 基于 TranscriptionResult 进行优化（包含元数据）
    ///
    /// 此方法接收完整的 TranscriptionResult，提取元数据传递给 LLM，
    /// 以支持内容分析和上下文感知的优化。
    ///
    /// - Parameters:
    ///   - result: 转录结果（包含文本、类型、置信度等）
    ///   - customPrompt: 可选的自定义提示词
    public func refineWithTranscription(
        _ result: TranscriptionResult,
        customPrompt: String? = nil
    ) async throws {
        guard !result.text.isEmpty else { return }

        let startTime = Date()
        let progressMessage = result.isFinal ? "分析语音内容..." : "处理中..."
        stateSubject.send(.refining(progress: progressMessage))

        do {
            let metadata = TranscriptionMetadata(from: result)
            let context = await buildRefinementContext()
            let request = RefinementRequest(
                text: result.text,
                customPrompt: RefinementPromptContextPolicy.effectivePrompt(customPrompt: customPrompt),
                transcriptionMetadata: metadata,
                context: context
            )

            let response = try await runner.refine(request)

            try editingUseCase.replaceAll(with: response.refinedText)
            stateSubject.send(.completed)
            telemetry.track(name: VoxPocketTelemetryEventName.refinementCompleted.rawValue, properties: [
                "duration_ms": String(Int(Date().timeIntervalSince(startTime) * 1000))
            ])
        } catch {
            stateSubject.send(.error(error.localizedDescription))
            telemetry.track(name: VoxPocketTelemetryEventName.refinementFailed.rawValue, properties: [
                "duration_ms": String(Int(Date().timeIntervalSince(startTime) * 1000))
            ])
            throw error
        }
    }
}

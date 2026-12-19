#if os(macOS)
import AppKit
import CoreModels
import SwiftUI
import UseCases
import Vision
import XCTest
@testable import UIShared

@MainActor
final class VoxWorkspaceRenderingTests: XCTestCase {
    private actor FakeCaptureAndTodoUseCase: VoiceCaptureAndTodoUseCase {
        var storedCaptures: [VoiceCapture]
        var storedTodos: [VoiceTodo] = []
        init(storedCaptures: [VoiceCapture] = []) { self.storedCaptures = storedCaptures }
        func recordCompletedCapture(mode: CaptureMode, rawTranscript: String, refinedText: String, localAudioFileName: String?, durationSeconds: TimeInterval, deviceSource: DeviceSource) async throws -> (capture: VoiceCapture, todo: VoiceTodo?) {
            let capture = VoiceCapture(mode: mode, rawTranscript: rawTranscript, refinedText: refinedText, localAudioFileName: localAudioFileName, durationSeconds: durationSeconds, deviceSource: deviceSource, state: .completed)
            storedCaptures.append(capture)
            let todo = mode == .todo ? VoiceTodo(title: rawTranscript, taskPrompt: refinedText, rawTranscript: rawTranscript, projectKey: "VP", sourceCaptureID: capture.id) : nil
            if let todo { storedTodos.append(todo) }
            return (capture, todo)
        }
        func recordFailedCapture(mode: CaptureMode, stage: FailureStage, reason: String, rawTranscript: String, localAudioFileName: String?, durationSeconds: TimeInterval, deviceSource: DeviceSource) async throws -> VoiceCapture {
            VoiceCapture(mode: mode, rawTranscript: rawTranscript, state: .failed(stage: stage, reason: reason))
        }
        func retryCapture(id: UUID, targetMode: CaptureMode?) async throws -> (capture: VoiceCapture, todo: VoiceTodo?) {
            (storedCaptures[0], storedTodos.first)
        }
        func convertCaptureToTodo(captureID: UUID) async throws -> VoiceTodo { storedTodos[0] }
        func updateTodo(_ todo: VoiceTodo) async throws -> VoiceTodo {
            if let index = storedTodos.firstIndex(where: { $0.id == todo.id }) {
                storedTodos[index] = todo
            } else {
                storedTodos.append(todo)
            }
            return todo
        }
        func runTodoWithAI(todoID: UUID, project: ProjectBinding, template: AIRunnerTemplate) async throws -> VoiceTodo { storedTodos[0] }
        func markTodoDone(todoID: UUID) async throws -> VoiceTodo {
            guard let index = storedTodos.firstIndex(where: { $0.id == todoID }) else { throw NSError(domain: "test", code: 1) }
            let updated = storedTodos[index].withExecutionState(.done, completedAt: Date())
            storedTodos[index] = updated
            return updated
        }
        func deleteCapture(id: UUID) async throws {}
        func deleteTodo(id: UUID) async throws {
            storedTodos.removeAll { $0.id == id }
        }
        func fetchCaptures() async throws -> [VoiceCapture] { storedCaptures }
        func fetchTodos() async throws -> [VoiceTodo] { storedTodos }
    }

    @MainActor
    func testNativeMacWorkspaceRendersSharedHomeAtActualMinimumSize() async throws {
        let vm = VoxWorkspaceViewModel(useCase: FakeCaptureAndTodoUseCase())
        await vm.seedDemoDataIfEmptyForPreview()
        for scheme in [ColorScheme.light, .dark] {
            let host = NSHostingView(rootView: MacOSCleanSlateWorkspaceView(viewModel: vm)
                .environment(\.colorScheme, scheme)
                .frame(width: 820, height: 520))
            let panel = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: 820, height: 520),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            panel.contentView = host
            panel.orderFront(nil)
            defer { panel.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try XCTUnwrap(bitmap.cgImage)
            let background = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 50)?.usingColorSpace(.sRGB))
            let brightness = (background.redComponent + background.greenComponent + background.blueComponent) / 3
            if scheme == .light { XCTAssertGreaterThan(brightness, 0.8) }
            else { XCTAssertLessThan(brightness, 0.6) }
            let request = VNRecognizeTextRequest()
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            try VNImageRequestHandler(cgImage: image).perform([request])
            let words = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined()
            XCTAssertTrue(words.contains("工具应当像空气一样安静"), words)
            XCTAssertFalse(words.contains("选择一个待办"))
            if let directory = ProcessInfo.processInfo.environment["VOX_RECORDER_RENDER_DIR"] {
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("mac-home-\(scheme).png"))
            }
        }
    }
}
#endif

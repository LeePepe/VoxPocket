import VoxCore
import Combine
import Foundation

public protocol TranscriptionCoordinator: AnyObject, Sendable {
    var audioCaptureService: any AudioCaptureService { get }
    var speechRecognitionService: any SpeechRecognitionService { get }
    var hasSpeechPermission: Bool { get }
    var finalResultPublisher: AnyPublisher<TranscriptionResult, Error> { get }
    var liveResultPublisher: AnyPublisher<TranscriptionResult, Error> { get }
    var audioLevelPublisher: AnyPublisher<Float, Never> { get }
    var isTranscribing: Bool { get }
    func start(language: Locale) async throws
    func stop() async
    func pause()
    func resume()
}

public extension TranscriptionCoordinator {
    var hasSpeechPermission: Bool { true }
}

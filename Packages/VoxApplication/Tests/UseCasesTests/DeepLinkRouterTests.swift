import XCTest
import CoreModels
import UseCases

@MainActor
final class DeepLinkRouterTests: XCTestCase {
    func testResolvesKeyboardSessionActions() {
        let router = DefaultDeepLinkRouter()
        XCTAssertEqual(
            router.resolve(URL(string: "voxpocket://keyboardSession?action=start")!),
            .keyboardSession(.start)
        )
        XCTAssertEqual(
            router.resolve(URL(string: "voxpocket://keyboardSession?action=warm")!),
            .keyboardSession(.warm)
        )
        XCTAssertEqual(
            router.resolve(URL(string: "voxpocket://keyboardSession")!),
            .keyboardSession(.start)
        )
        XCTAssertNil(
            router.resolve(URL(string: "voxpocket://keyboardSession?action=unknown")!)
        )
    }

    func testPreservesExistingRoutes() {
        let router = DefaultDeepLinkRouter()
        let id = UUID()
        XCTAssertEqual(router.resolve(URL(string: "voxpocket://quickRecord")!), .startRecording)
        XCTAssertEqual(router.resolve(URL(string: "voxpocket://quickRecord?mode=text")!), .startRecordingInMode(.text))
        XCTAssertEqual(router.resolve(URL(string: "voxpocket://quickRecord?mode=todo")!), .startRecordingInMode(.todo))
        XCTAssertNil(router.resolve(URL(string: "voxpocket://quickRecord?mode=bad")!))
        XCTAssertEqual(router.resolve(URL(string: "voxpocket://stopRecording")!), .stopRecording)
        XCTAssertEqual(router.resolve(URL(string: "voxpocket://newSession")!), .newSession)
        XCTAssertEqual(router.resolve(URL(string: "voxpocket://session/\(id.uuidString)")!), .openSession(id))
        XCTAssertNil(router.resolve(URL(string: "https://example.com/keyboardSession")!))
    }
}

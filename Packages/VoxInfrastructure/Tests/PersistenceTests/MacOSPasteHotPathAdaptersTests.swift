#if os(macOS)
import Foundation
import Synchronization
import XCTest
@testable import PlatformAdapters

final class MacOSPasteHotPathAdaptersTests: XCTestCase {
    func testIsFocusedElementSecureInputDelegatesToInjectedSecureInputCheckerWithoutAXIPC() async {
        let calls = Mutex(0)
        let secureService = MacOSAccessibilityService(secureEventInputChecker: {
            calls.withLock { $0 += 1 }
            return true
        })
        let insecureService = MacOSAccessibilityService(secureEventInputChecker: {
            calls.withLock { $0 += 1 }
            return false
        })

        let first = await secureService.isFocusedElementSecureInput()
        let second = await insecureService.isFocusedElementSecureInput()

        XCTAssertTrue(first)
        XCTAssertFalse(second)
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    func testPastePermissionGateCachesGrantedResultWithinTTLAndRevalidatesAfterExpiry() {
        let nowStorage = Mutex(ContinuousClock.now)
        let axGranted = Mutex(true)
        let postGranted = Mutex(true)
        let axCheckCount = Mutex(0)
        let postCheckCount = Mutex(0)
        let axPromptCount = Mutex(0)
        let postPromptCount = Mutex(0)

        let gate = PastePermissionGate(
            ttl: .seconds(30),
            checks: .init(
                isRunningTests: { false },
                isAXTrusted: {
                    axCheckCount.withLock { $0 += 1 }
                    return axGranted.withLock { $0 }
                },
                hasPostEventAccess: {
                    postCheckCount.withLock { $0 += 1 }
                    return postGranted.withLock { $0 }
                },
                requestAXTrust: { axPromptCount.withLock { $0 += 1 } },
                requestPostEventAccess: { postPromptCount.withLock { $0 += 1 } },
                now: { nowStorage.withLock { $0 } }
            )
        )

        // 首次检查：命中真实 TCC 检查并写入短 TTL 缓存
        let first = gate.evaluate()
        XCTAssertEqual(first, .init(allowed: true, axTrusted: true, postEventAccess: true, usedCache: false))
        XCTAssertEqual(axCheckCount.withLock { $0 }, 1)
        XCTAssertEqual(postCheckCount.withLock { $0 }, 1)
        XCTAssertEqual(axPromptCount.withLock { $0 }, 0)
        XCTAssertEqual(postPromptCount.withLock { $0 }, 0)

        // TTL 内第二次调用：直接走缓存，零多余 TCC IPC
        nowStorage.withLock { $0 = $0.advanced(by: .seconds(29)) }
        let second = gate.evaluate()
        XCTAssertEqual(second, .init(allowed: true, axTrusted: true, postEventAccess: true, usedCache: true))
        XCTAssertEqual(axCheckCount.withLock { $0 }, 1)
        XCTAssertEqual(postCheckCount.withLock { $0 }, 1)

        // 超过 TTL 且权限已被系统撤销：立即重新检测、清缓存并触发对应授权提示
        axGranted.withLock { $0 = false }
        nowStorage.withLock { $0 = $0.advanced(by: .seconds(2)) }
        let third = gate.evaluate()
        XCTAssertEqual(third, .init(allowed: false, axTrusted: false, postEventAccess: true, usedCache: false))
        XCTAssertEqual(axCheckCount.withLock { $0 }, 2)
        XCTAssertEqual(postCheckCount.withLock { $0 }, 2)
        XCTAssertEqual(axPromptCount.withLock { $0 }, 1)
        XCTAssertEqual(postPromptCount.withLock { $0 }, 0)

        // 失败结果不缓存；权限恢复后立即通过
        axGranted.withLock { $0 = true }
        let fourth = gate.evaluate()
        XCTAssertEqual(fourth, .init(allowed: true, axTrusted: true, postEventAccess: true, usedCache: false))
        XCTAssertEqual(axCheckCount.withLock { $0 }, 3)
        XCTAssertEqual(postCheckCount.withLock { $0 }, 3)
    }

    func testPastePermissionGateSkipsTCCChecksAndPromptsUnderXCTest() {
        let axCheckCount = Mutex(0)
        let postCheckCount = Mutex(0)
        let axPromptCount = Mutex(0)
        let postPromptCount = Mutex(0)

        let gate = PastePermissionGate(
            ttl: .seconds(30),
            checks: .init(
                isRunningTests: { true },
                isAXTrusted: {
                    axCheckCount.withLock { $0 += 1 }
                    return false
                },
                hasPostEventAccess: {
                    postCheckCount.withLock { $0 += 1 }
                    return false
                },
                requestAXTrust: { axPromptCount.withLock { $0 += 1 } },
                requestPostEventAccess: { postPromptCount.withLock { $0 += 1 } },
                now: { .now }
            )
        )

        let outcome = gate.evaluate()
        XCTAssertEqual(outcome, .init(allowed: true, axTrusted: true, postEventAccess: true, usedCache: false))
        XCTAssertEqual(axCheckCount.withLock { $0 }, 0)
        XCTAssertEqual(postCheckCount.withLock { $0 }, 0)
        XCTAssertEqual(axPromptCount.withLock { $0 }, 0)
        XCTAssertEqual(postPromptCount.withLock { $0 }, 0)
    }

    func testClipboardServiceBlocksPasteWithoutPostingWhenPermissionDenied() async throws {
        let axPromptCount = Mutex(0)
        let postPromptCount = Mutex(0)
        let beforePostCalled = Mutex(false)
        let gate = PastePermissionGate(
            ttl: .seconds(30),
            checks: .init(
                isRunningTests: { false },
                isAXTrusted: { false },
                hasPostEventAccess: { false },
                requestAXTrust: { axPromptCount.withLock { $0 += 1 } },
                requestPostEventAccess: { postPromptCount.withLock { $0 += 1 } },
                now: { .now }
            )
        )
        let service = MacOSClipboardService(permissionGate: gate)

        let didPost = try await service.simulatePaste(
            expectedChangeCount: nil,
            beforePost: { @MainActor in
                beforePostCalled.withLock { $0 = true }
                return true
            },
            finalCheck: nil
        )

        XCTAssertFalse(didPost)
        XCTAssertFalse(beforePostCalled.withLock { $0 })
        XCTAssertEqual(axPromptCount.withLock { $0 }, 1)
        XCTAssertEqual(postPromptCount.withLock { $0 }, 1)
    }
}
#endif

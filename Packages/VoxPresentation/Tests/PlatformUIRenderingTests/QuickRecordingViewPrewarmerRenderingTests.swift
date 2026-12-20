#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import PlatformUI

@MainActor
final class QuickRecordingViewPrewarmerRenderingTests: XCTestCase {
    /// 性能阈值只在显式诊断时启用，避免共享 CI 的负载让功能测试不稳定。
    func testColdPresentationBudgetWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["VOX_COLD_RENDER_CHECK"] == "1" else { return }
        let prewarmer = QuickRecordingViewPrewarmer()
        var maximumGap = 0.0
        let start = ProcessInfo.processInfo.systemUptime
        let heartbeat = Task { @MainActor in
            var previous = start
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(4)) } catch { return }
                let now = ProcessInfo.processInfo.systemUptime
                maximumGap = max(maximumGap, (now - previous) * 1000)
                previous = now
            }
        }
        await Task.yield()
        try await prewarmer.prepare()
        try await Task.sleep(for: .milliseconds(16))
        let prewarmingGap = maximumGap
        maximumGap = 0
        let host = NSHostingView(rootView: QuickRecordingIslandView(status: .listening, transcript: ""))
        let panel = NSPanel(contentRect: CGRect(x: -10000, y: -10000, width: 480, height: 148),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderFrontRegardless()
        defer { heartbeat.cancel(); panel.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        print("Prewarming maximum main-thread gap: \(prewarmingGap)ms; first presentation: \(maximumGap)ms")
        XCTAssertLessThan(prewarmingGap, 50, "预热不能把首次 Fn 的卡顿转移到启动后")
        XCTAssertLessThan(maximumGap, 50)
    }
}
#endif

#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import PlatformUI

@MainActor
final class QuickRecordingPanelTests: XCTestCase {
    func testFloatingPanelStaysAttachedToRealNotchAfterPresentation() async throws {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }),
              let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else {
            throw XCTSkip("原生贴顶集成测试需要真实刘海屏；几何边界由独立测试覆盖")
        }
        let camera = CGRect(x: left.maxX, y: screen.frame.maxY - screen.safeAreaInsets.top,
                            width: right.minX - left.maxX, height: screen.safeAreaInsets.top)
        let placement = QuickRecordingPlacement(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, cameraRect: camera)
        let panel = QuickRecordingPanel(contentRect: CGRect(origin: .zero, size: placement.panelFrame.size),
                                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.placement = placement
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        XCTAssertEqual(panel.constrainFrameRect(placement.panelFrame, to: screen), placement.panelFrame,
                       "系统窗口约束回调不得把贴顶岛体推到菜单栏下方")
        XCTAssertEqual(panel.constrainFrameRect(placement.panelFrame, to: nil), placement.panelFrame,
                       "AppKit 传入 nil screen 时同样不得把贴顶岛体推到菜单栏下方")
        XCTAssertGreaterThanOrEqual(panel.level.rawValue, NSWindow.Level.statusBar.rawValue)
        let host = NSHostingView(rootView: QuickRecordingIslandView(status: .idle, transcript: ""))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        panel.contentView = host
        let controller = NSWindowController(window: panel)
        panel.setFrame(placement.panelFrame, display: true)
        host.rootView = QuickRecordingIslandView(status: .idle, transcript: "", placement: placement)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(panel.frame.maxY, screen.frame.maxY, accuracy: 1)
        XCTAssertEqual(panel.frame.midX, camera.midX, accuracy: 1)
        XCTAssertEqual(host.bounds.size, placement.panelFrame.size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let wingX = Int(((host.bounds.width - camera.width) / 2 - 20) * scale)
        let wingAlpha = try XCTUnwrap(bitmap.colorAt(x: wingX, y: Int(10 * scale))).alphaComponent
        let opaqueFallback = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if opaqueFallback {
            XCTAssertGreaterThan(wingAlpha, 0.95)
        } else {
            // 原生 Liquid Glass 浮窗翼部为半透明玻璃，不再由 alpha = 1.0 实底遮挡。
            XCTAssertGreaterThan(wingAlpha, 0.35)
            XCTAssertLessThan(wingAlpha, 0.90)
        }
        XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: Int(10 * scale))).alphaComponent, 0.05)
        if let directory = ProcessInfo.processInfo.environment["VOX_ISLAND_RENDER_DIR"] {
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let url = URL(fileURLWithPath: directory).appendingPathComponent("appkit-notched-panel.png")
            try await Task.detached { try data.write(to: url) }.value
        }
        withExtendedLifetime(controller) {}
    }
}
#endif

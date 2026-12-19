#if os(macOS)
import AppKit
import XCTest
@testable import PlatformUI

@MainActor
final class QuickRecordingPanelGeometryTests: XCTestCase {
    func testOnlyValidTopAttachmentOverridesSystemMenuBarDisplacement() {
        let screen = CGRect(x: 0, y: -1329, width: 2056, height: 1329)
        let camera = CGRect(x: 928, y: -38, width: 200, height: 38)
        let placement = QuickRecordingPlacement(screenFrame: screen, visibleFrame: screen, cameraRect: camera)
        let panel = QuickRecordingPanel(contentRect: placement.panelFrame,
                                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.placement = placement
        let proposed = placement.panelFrame
        let displaced = proposed.offsetBy(dx: 0, dy: -39)
        XCTAssertEqual(panel.resolvedFrame(proposed: proposed, constrained: displaced,
                                           screenFrame: screen, screenHasCamera: true), proposed)
        XCTAssertEqual(panel.resolvedFrame(proposed: proposed, constrained: displaced,
                                           screenFrame: screen, screenHasCamera: false), displaced)
        for invalid in [proposed.offsetBy(dx: 0, dy: -20), proposed.offsetBy(dx: -2000, dy: 0),
                        proposed.insetBy(dx: -10, dy: 0), proposed.offsetBy(dx: 100, dy: 0)] {
            XCTAssertEqual(panel.resolvedFrame(proposed: invalid, constrained: displaced,
                                               screenFrame: screen, screenHasCamera: true), displaced)
        }
        panel.placement = .floating
        XCTAssertEqual(panel.resolvedFrame(proposed: proposed, constrained: displaced,
                                           screenFrame: screen, screenHasCamera: true), displaced)
    }

    func testFloatingPanelPreservesStatusBarLevelRegardlessOfAssignmentOrder() {
        let panel = QuickRecordingPanel(contentRect: CGRect(x: 0, y: 0, width: 480, height: 148),
                                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isFloatingPanel = true
        XCTAssertGreaterThanOrEqual(panel.level.rawValue, NSWindow.Level.statusBar.rawValue,
                                    "设置 isFloatingPanel = true 不得把贴顶浮窗层级降回 .floating(3)")

        let panelReverse = QuickRecordingPanel(contentRect: CGRect(x: 0, y: 0, width: 480, height: 148),
                                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panelReverse.isFloatingPanel = true
        panelReverse.level = .statusBar
        XCTAssertEqual(panelReverse.level, .statusBar)

        let higherLevelPanel = QuickRecordingPanel(contentRect: CGRect(x: 0, y: 0, width: 480, height: 148),
                                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        higherLevelPanel.level = .popUpMenu
        higherLevelPanel.isFloatingPanel = true
        XCTAssertGreaterThanOrEqual(higherLevelPanel.level.rawValue, NSWindow.Level.statusBar.rawValue)
    }

    func testNilScreenInConstrainFrameRectFallsBackToContainingOrCurrentScreen() {
        let notch = QuickRecordingPanel.ScreenCandidate(
            frame: CGRect(x: 0, y: 0, width: 2056, height: 1329), hasCamera: true
        )
        let external = QuickRecordingPanel.ScreenCandidate(
            frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080), hasCamera: false
        )
        let camera = CGRect(x: 918, y: 1291, width: 220, height: 38)
        let placement = QuickRecordingPlacement(
            screenFrame: notch.frame,
            visibleFrame: CGRect(x: 0, y: 82, width: 2056, height: 1208),
            cameraRect: camera
        )
        let proposed = placement.panelFrame
        let displaced = proposed.offsetBy(dx: 0, dy: -39)
        let panel = QuickRecordingPanel(contentRect: proposed,
                                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.placement = placement

        // AppKit 传入 screen == nil 且 panel.screen 仍是旧外接屏时，按包含 proposed 的真实屏幕解析到刘海屏。
        let resolvedFromAvailable = QuickRecordingPanel.resolveTargetScreen(
            explicit: nil, current: external, available: [external, notch], proposed: proposed
        )
        XCTAssertEqual(resolvedFromAvailable, notch)
        XCTAssertEqual(
            panel.resolvedFrame(proposed: proposed, constrained: displaced,
                                screenFrame: resolvedFromAvailable!.frame,
                                screenHasCamera: resolvedFromAvailable!.hasCamera),
            proposed
        )

        // 当显式传入非 nil screen 时优先使用显式参数。
        let resolvedExplicit = QuickRecordingPanel.resolveTargetScreen(
            explicit: external, current: notch, available: [external, notch], proposed: proposed
        )
        XCTAssertEqual(resolvedExplicit, external)

        // 传入 nil 且当前屏已包含 proposed 时直接使用当前屏。
        let resolvedCurrent = QuickRecordingPanel.resolveTargetScreen(
            explicit: nil, current: notch, available: [external, notch], proposed: proposed
        )
        XCTAssertEqual(resolvedCurrent, notch)

        // 无可用屏幕且越界时回退到 current，并由 resolvedFrame 交给 AppKit 约束。
        let offscreen = proposed.offsetBy(dx: 5000, dy: 0)
        let resolvedFallback = QuickRecordingPanel.resolveTargetScreen(
            explicit: nil, current: external, available: [external, notch], proposed: offscreen
        )
        XCTAssertEqual(resolvedFallback, external)
        XCTAssertEqual(
            panel.resolvedFrame(proposed: offscreen, constrained: displaced,
                                screenFrame: resolvedFallback!.frame,
                                screenHasCamera: resolvedFallback!.hasCamera),
            displaced
        )
    }

    func testConstrainFrameRectWithNilScreenKeepsNotchAttachmentWhenNotchedScreenAvailable() {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }),
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else {
            return
        }
        let camera = CGRect(x: left.maxX, y: screen.frame.maxY - screen.safeAreaInsets.top,
                            width: right.minX - left.maxX, height: screen.safeAreaInsets.top)
        let placement = QuickRecordingPlacement(
            screenFrame: screen.frame, visibleFrame: screen.visibleFrame, cameraRect: camera
        )
        let panel = QuickRecordingPanel(contentRect: placement.panelFrame,
                                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.placement = placement
        // 即使先模拟低层级被 AppKit super.constrainFrameRect 压到菜单栏下方，screen == nil 时仍须保住合法贴顶帧。
        panel.level = .floating
        let result = panel.constrainFrameRect(placement.panelFrame, to: nil)
        XCTAssertEqual(result, placement.panelFrame)
    }
}
#endif

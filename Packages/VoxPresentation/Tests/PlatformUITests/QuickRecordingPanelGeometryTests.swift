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
}
#endif

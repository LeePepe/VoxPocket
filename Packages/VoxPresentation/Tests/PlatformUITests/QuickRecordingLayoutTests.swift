#if os(macOS)
import XCTest
import SwiftUI
import UIShared
@testable import PlatformUI

final class QuickRecordingLayoutTests: XCTestCase {
    @MainActor
    func testEntranceShapeInterpolatesSendableValueCopies() async {
        let mask = QuickRecordingEntranceMask(progress: 0, cameraSize: .zero)
        let bounds = CGRect(x: 0, y: 0, width: 280, height: 52)
        let result = await Task.detached {
            var copy = mask
            copy.animatableData = 0.5
            return copy.path(in: bounds).boundingRect
        }.value
        XCTAssertEqual(mask.animatableData, 0)
        XCTAssertEqual(result, QuickRecordingLayout.entranceRect(in: bounds, cameraSize: .zero, progress: 0.5))
    }

    func testEntranceStartsAsTopCenterDotAndFinishesAtExactBounds() {
        let bounds = CGRect(x: 17, y: 23, width: 280, height: 52)
        let dot = QuickRecordingLayout.entranceRect(in: bounds, cameraSize: .zero, progress: 0)
        XCTAssertEqual(dot.size, CGSize(width: 8, height: 8))
        XCTAssertEqual(dot.midX, bounds.midX)
        XCTAssertEqual(dot.minY, bounds.minY)
        XCTAssertEqual(QuickRecordingLayout.entranceRect(in: bounds, cameraSize: .zero, progress: 1), bounds)
    }

    func testNotchedEntranceGrowsFromCameraBottomWithoutOvershoot() {
        let bounds = CGRect(x: 0, y: 0, width: 336, height: 52)
        let camera = CGSize(width: 192, height: 36)
        var previous = QuickRecordingLayout.entranceRect(in: bounds, cameraSize: camera, progress: 0)
        XCTAssertEqual(previous.minY, camera.height)
        for step in 1...20 {
            let frame = QuickRecordingLayout.entranceRect(in: bounds, cameraSize: camera, progress: CGFloat(step) / 20)
            XCTAssertTrue(bounds.contains(frame))
            XCTAssertEqual(frame.midX, bounds.midX)
            XCTAssertGreaterThanOrEqual(frame.width, previous.width)
            XCTAssertGreaterThanOrEqual(frame.maxY, previous.maxY)
            XCTAssertLessThanOrEqual(frame.minY, previous.minY)
            previous = frame
        }
        XCTAssertEqual(previous, bounds)
    }

    func testEntranceClampsInvalidProgressAndSmallHost() {
        let bounds = CGRect(x: 0, y: 0, width: 5, height: 4)
        let camera = CGSize(width: 192, height: 36)
        let start = QuickRecordingLayout.entranceRect(in: bounds, cameraSize: camera, progress: 0)
        for value: CGFloat in [-1, .nan, .infinity] {
            XCTAssertEqual(QuickRecordingLayout.entranceRect(in: bounds, cameraSize: camera, progress: value), start)
        }
        XCTAssertTrue(bounds.contains(start))
        XCTAssertEqual(QuickRecordingLayout.entranceRect(in: bounds, cameraSize: camera, progress: 2), bounds)
    }

    func testStreamingTextDoesNotRepeatedlyResizeExpandedIsland() {
        let first = QuickRecordingLayout.islandSize(for: .listening, showsTranscript: true, textHeight: 30)
        let next = QuickRecordingLayout.islandSize(for: .listening, showsTranscript: true, textHeight: 100)
        XCTAssertEqual(first, next)
    }
    func testWaitingAndExpandedProportionsMatchApprovedDesign() {
        XCTAssertEqual(QuickRecordingLayout.islandSize(for: .listening).width, 280)
        XCTAssertEqual(QuickRecordingLayout.islandSize(for: .listening, showsTranscript: true).width, 480)
        XCTAssertEqual(QuickRecordingLayout.islandCorner(for: .listening), 24)
        XCTAssertEqual(QuickRecordingLayout.readingHeight, 80)
    }

    func testShortAndLongTranscriptsShareStableReadingEnvelope() {
        let short = QuickRecordingLayout.islandSize(for: .listening, showsTranscript: true, textHeight: 74)
        let long = QuickRecordingLayout.islandSize(for: .listening, showsTranscript: true, textHeight: 1000)
        XCTAssertEqual(short.height, long.height)
        XCTAssertEqual(long.height, QuickRecordingLayout.panelHeight)
    }

    func testNotchedPanelAttachesToActualScreenTop() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let camera = CGRect(x: 660, y: 946, width: 192, height: 36)
        let placement = QuickRecordingPlacement(screenFrame: screen, visibleFrame: screen.insetBy(dx: 0, dy: 36), cameraRect: camera)
        XCTAssertEqual(placement.panelFrame.maxY, screen.maxY)
        XCTAssertEqual(placement.panelFrame.midX, camera.midX)
        XCTAssertEqual(placement.cameraSize, camera.size)
        XCTAssertTrue(placement.isAttached)
        let waiting = QuickRecordingLayout.size(for: .listening, showsTranscript: false, placement: placement)
        XCTAssertGreaterThanOrEqual(waiting.width, camera.width + QuickRecordingLayout.cameraWingSpace)
    }

    func testExternalScreenUsesVisibleFrameAndNoFakeCamera() {
        let screen = CGRect(x: -1920, y: 120, width: 1920, height: 1080)
        let visible = CGRect(x: -1870, y: 160, width: 1870, height: 1015)
        let placement = QuickRecordingPlacement(screenFrame: screen, visibleFrame: visible)
        XCTAssertFalse(placement.isAttached)
        XCTAssertEqual(placement.cameraSize, .zero)
        XCTAssertEqual(placement.panelFrame.midX, visible.midX)
        XCTAssertEqual(placement.panelFrame.maxY, visible.maxY - 12)
        XCTAssertTrue(visible.contains(placement.panelFrame))
    }

    func testNarrowScreenClampsPanelAndAvoidsUnusableCameraWings() {
        let screen = CGRect(x: 700, y: -900, width: 390, height: 700)
        let camera = CGRect(x: 770, y: -230, width: 250, height: 30)
        let placement = QuickRecordingPlacement(screenFrame: screen, visibleFrame: screen, cameraRect: camera)
        XCTAssertEqual(placement.panelFrame.width, 358)
        XCTAssertFalse(placement.isAttached)
        XCTAssertTrue(screen.contains(placement.panelFrame))
    }

    func testAllStatesFitHostIncludingErrorWithTranscript() {
        for status in RecorderStatus.allCases {
            for showsTranscript in [false, true] {
                let size = QuickRecordingLayout.size(for: status, showsTranscript: showsTranscript, placement: .floating)
                XCTAssertLessThanOrEqual(size.width, QuickRecordingLayout.panelWidth)
                XCTAssertLessThanOrEqual(size.height, QuickRecordingLayout.panelHeight)
            }
        }
    }

    func testInvalidCameraOutsideScreenDoesNotCreateNotch() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let placement = QuickRecordingPlacement(screenFrame: screen, visibleFrame: screen,
                                                cameraRect: CGRect(x: 2000, y: 900, width: 180, height: 30))
        XCTAssertFalse(placement.isAttached)
    }

    func testProcessingStagesDoNotResizeVisibleText() {
        let sizes = [RecorderStatus.listening, .transcribing, .refining, .done, .error].map {
            QuickRecordingLayout.islandSize(for: $0, showsTranscript: true)
        }
        XCTAssertTrue(sizes.allSatisfy { $0 == sizes.first })
    }

    func testSingleLoopNotchedOutlineExcludesCameraCutoutUnderNonZeroWinding() {
        let rect = CGRect(x: 0, y: 0, width: 480, height: 148)
        let camera = CGSize(width: 192, height: 36)
        let outline = QuickRecordingIslandOutline(cameraSize: camera)
        let path = outline.path(in: rect)

        XCTAssertEqual(path.boundingRect.origin.x, rect.minX, accuracy: 0.5)
        XCTAssertEqual(path.boundingRect.origin.y, rect.minY, accuracy: 0.5)
        XCTAssertEqual(path.boundingRect.width, rect.width, accuracy: 0.5)
        XCTAssertEqual(path.boundingRect.height, rect.height, accuracy: 0.5)

        // 中央摄像头区域必须严格在单环路径外部（默认 non-zero 规则，供 `.glassEffect(_:in:)` 正确挖空）。
        XCTAssertFalse(path.contains(CGPoint(x: rect.midX, y: 10)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.midX, y: camera.height * 0.5)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.midX - camera.width * 0.5 + 10, y: camera.height - 6)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.midX + camera.width * 0.5 - 10, y: camera.height - 6)))

        // 左右翼、贴顶直角与下方正文区必须在路径内部。
        XCTAssertTrue(path.contains(CGPoint(x: 60, y: 18)))
        XCTAssertTrue(path.contains(CGPoint(x: rect.maxX - 60, y: 18)))
        XCTAssertTrue(path.contains(CGPoint(x: 2, y: 2)))
        XCTAssertTrue(path.contains(CGPoint(x: rect.maxX - 2, y: 2)))
        XCTAssertTrue(path.contains(CGPoint(x: rect.midX, y: camera.height + 12)))
        XCTAssertTrue(path.contains(CGPoint(x: rect.midX, y: rect.maxY - 24)))

        // 底部两角保留 24pt 圆角。
        XCTAssertFalse(path.contains(CGPoint(x: 2, y: rect.maxY - 2)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - 2, y: rect.maxY - 2)))
    }

    func testFloatingOutlineUsesAllFourRoundedCornersWithSolidTopCenter() {
        let rect = CGRect(x: 0, y: 0, width: 480, height: 148)
        let path = QuickRecordingIslandOutline(cameraSize: .zero).path(in: rect)

        // 外接无刘海屏：顶部中央位于路径内部，四角均为 24pt 圆角。
        XCTAssertTrue(path.contains(CGPoint(x: rect.midX, y: 10)))
        XCTAssertTrue(path.contains(CGPoint(x: rect.midX, y: rect.midY)))
        XCTAssertFalse(path.contains(CGPoint(x: 2, y: 2)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - 2, y: 2)))
        XCTAssertFalse(path.contains(CGPoint(x: 2, y: rect.maxY - 2)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - 2, y: rect.maxY - 2)))
    }
}
#endif

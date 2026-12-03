import XCTest
import CoreGraphics
@testable import UIShared

@MainActor
final class VoxSiriBorderBeamTests: XCTestCase {
    func testActiveStatusFollowsRecorderLifecycle() {
        XCTAssertFalse(VoxSiriBorderBeamModifier.isActive(for: .idle))
        XCTAssertFalse(VoxSiriBorderBeamModifier.isActive(for: .done))
        XCTAssertTrue(VoxSiriBorderBeamModifier.isActive(for: .listening))
        XCTAssertTrue(VoxSiriBorderBeamModifier.isActive(for: .transcribing))
        XCTAssertTrue(VoxSiriBorderBeamModifier.isActive(for: .refining))
        XCTAssertTrue(VoxSiriBorderBeamModifier.isActive(for: .error))
    }

    func testClosedLoopSiriSpectraAreDistinctAndSeamless() {
        let listening = VoxSiriBorderBeamModifier.siriSpectrum(for: .listening)
        let refining = VoxSiriBorderBeamModifier.siriSpectrum(for: .refining)
        let transcribing = VoxSiriBorderBeamModifier.siriSpectrum(for: .transcribing)

        // 360° 满环无断点要求首尾颜色严格闭合
        XCTAssertEqual(listening.first?.r, listening.last?.r)
        XCTAssertEqual(listening.first?.g, listening.last?.g)
        XCTAssertEqual(listening.first?.b, listening.last?.b)

        XCTAssertEqual(refining.first?.r, refining.last?.r)
        XCTAssertEqual(refining.first?.g, refining.last?.g)
        XCTAssertEqual(refining.first?.b, refining.last?.b)

        // 收音暖彩光谱与 AI 润色冷极光光谱必须明显区分
        XCTAssertNotEqual(listening.count, refining.count)
        XCTAssertNotEqual(listening[2].r, refining[2].r)
        XCTAssertLessThan(VoxSiriBorderBeamModifier.lapDuration(for: .transcribing),
                          VoxSiriBorderBeamModifier.lapDuration(for: .listening))
    }

    func testConstantArcLengthBoundaryPointStaysOnRoundedBoxPerimeter() {
        let size = CGSize(width: 320, height: 64)
        let radius: CGFloat = 24
        let ihx = max(size.width * 0.5 - radius, 0)
        let ihy = max(size.height * 0.5 - radius, 0)
        let perimeter = 4 * ihx + 4 * ihy + 2 * .pi * radius

        // 相差 1/4 周长的弧长采样点，步进弧长恒定且严格落在胶囊边界内
        var previous = VoxSiriBorderBeamModifier.boundaryPoint(distance: 0, size: size, cornerRadius: radius)
        for step in 1...16 {
            let s = perimeter * CGFloat(step) / 16.0
            let pt = VoxSiriBorderBeamModifier.boundaryPoint(distance: s, size: size, cornerRadius: radius)
            XCTAssertGreaterThanOrEqual(pt.x, -0.01)
            XCTAssertLessThanOrEqual(pt.x, size.width + 0.01)
            XCTAssertGreaterThanOrEqual(pt.y, -0.01)
            XCTAssertLessThanOrEqual(pt.y, size.height + 0.01)
            let chord = hypot(pt.x - previous.x, pt.y - previous.y)
            XCTAssertGreaterThan(chord, 1.0, "恒定弧长步进在非圆形胶囊上不得停滞")
            previous = pt
        }
    }
}

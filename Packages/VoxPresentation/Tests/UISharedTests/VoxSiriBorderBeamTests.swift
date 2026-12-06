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
        XCTAssertFalse(VoxSiriBorderBeamModifier.isActive(for: .error))

        // 辅助显示模式（减少透明度 / 增强对比度）应与 AtmosphereGlass 一并关闭装饰柔光边框
        XCTAssertFalse(VoxSiriBorderBeamModifier.isActive(for: .listening, reduceTransparency: true))
        XCTAssertFalse(VoxSiriBorderBeamModifier.isActive(for: .refining, increasedContrast: true))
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

        XCTAssertEqual(transcribing.first?.r, transcribing.last?.r)
        XCTAssertEqual(transcribing.first?.g, transcribing.last?.g)
        XCTAssertEqual(transcribing.first?.b, transcribing.last?.b)

        // 收音暖彩光谱与 AI 润色冷极光光谱必须明显区分
        XCTAssertNotEqual(listening.count, refining.count)
        XCTAssertNotEqual(listening[2].r, refining[2].r)
        XCTAssertLessThan(VoxSiriBorderBeamModifier.lapDuration(for: .transcribing),
                          VoxSiriBorderBeamModifier.lapDuration(for: .listening))
    }

    func testNotchedBoundaryIncludesWingsWallsBottomAndExteriorContour() {
        let size = CGSize(width: 336, height: 148)
        let camera = CGSize(width: 192, height: 36)
        let radius: CGFloat = 24
        let length = VoxSiriBorderBeamModifier.boundaryLength(
            size: size, cornerRadius: radius, topCornerRadius: 0, cameraSize: camera
        )
        let leftSideLength = size.height - radius
        let lowerExteriorLength = size.height * 0.5 - radius + .pi * radius * 0.5
            + size.width - 2 * radius + .pi * radius * 0.5 + leftSideLength
        let leftWingDistance = lowerExteriorLength + 36
        let leftWing = VoxSiriBorderBeamModifier.boundaryPoint(
            distance: leftWingDistance, size: size, cornerRadius: radius, topCornerRadius: 0, cameraSize: camera
        )
        XCTAssertEqual(leftWing, CGPoint(x: 36, y: 0))

        let leftWallDistance = lowerExteriorLength + 72 + 12
        let leftWall = VoxSiriBorderBeamModifier.boundaryPoint(
            distance: leftWallDistance, size: size, cornerRadius: radius, topCornerRadius: 0, cameraSize: camera
        )
        XCTAssertEqual(leftWall.x, (size.width - camera.width) * 0.5, accuracy: 0.001)
        XCTAssertEqual(leftWall.y, 12, accuracy: 0.001)

        let leftNotchCorner = VoxSiriBorderBeamModifier.boundaryPoint(
            distance: lowerExteriorLength + 72 + (camera.height - 12) + .pi * 6,
            size: size, cornerRadius: radius, topCornerRadius: 0, cameraSize: camera
        )
        XCTAssertEqual(hypot(leftNotchCorner.x - 84, leftNotchCorner.y - 24), 12, accuracy: 0.001)

        let bottomMiddle = VoxSiriBorderBeamModifier.boundaryPoint(
            distance: lowerExteriorLength + 72 + (camera.height - 12) + .pi * 6 + (camera.width - 24) * 0.5,
            size: size, cornerRadius: radius, topCornerRadius: 0, cameraSize: camera
        )
        XCTAssertEqual(bottomMiddle.y, camera.height, accuracy: 0.001)
        XCTAssertEqual(bottomMiddle.x, size.width * 0.5, accuracy: 0.001)
        XCTAssertGreaterThan(length, size.width * 2 + size.height * 2)

        let floatingLength = VoxSiriBorderBeamModifier.boundaryLength(size: size, cornerRadius: radius)
        let exteriorRightBottom = VoxSiriBorderBeamModifier.boundaryPoint(
            distance: size.height * 0.5 - radius + .pi * radius / 3,
            size: size, cornerRadius: radius, topCornerRadius: nil, cameraSize: nil
        )
        XCTAssertEqual(floatingLength, 2 * (size.width + size.height - 4 * radius) + 2 * .pi * radius, accuracy: 0.001)
        XCTAssertEqual(exteriorRightBottom.y, size.height - radius + radius * sin(.pi / 3), accuracy: 0.001)
        XCTAssertGreaterThan(exteriorRightBottom.x, size.width - radius)
        XCTAssertLessThan(exteriorRightBottom.x, size.width)
    }

    func testBoundarySubpathCrossingPhaseWrapHasNoInteriorChordJump() {
        let size = CGSize(width: 336, height: 148)
        let radius: CGFloat = 24
        let perimeter = VoxSiriBorderBeamModifier.boundaryLength(size: size, cornerRadius: radius)
        let points = VoxSiriBorderBeamModifier.boundarySubpathPoints(
            from: perimeter * 0.995,
            to: perimeter * 1.003,
            size: size,
            cornerRadius: radius
        )

        XCTAssertEqual(points.count, 4)
        for (start, end) in zip(points, points.dropFirst()) {
            let chord = hypot(end.x - start.x, end.y - start.y)
            XCTAssertLessThanOrEqual(chord, perimeter / 256, "A phase-wrap sample must follow the perimeter, not cross its interior")
        }
    }

    func testBoundaryPointWrapsAtPerimeterLength() {
        let size = CGSize(width: 320, height: 64)
        let radius: CGFloat = 24
        let perimeter = VoxSiriBorderBeamModifier.boundaryLength(size: size, cornerRadius: radius)

        let origin = VoxSiriBorderBeamModifier.boundaryPoint(distance: 0, size: size, cornerRadius: radius)
        let wrapped = VoxSiriBorderBeamModifier.boundaryPoint(distance: perimeter, size: size, cornerRadius: radius)
        XCTAssertEqual(wrapped.x, origin.x, accuracy: 0.001)
        XCTAssertEqual(wrapped.y, origin.y, accuracy: 0.001)

        let negativeDistance: CGFloat = -12.5
        let equivalentPositiveDistance = perimeter - 12.5
        let negativePoint = VoxSiriBorderBeamModifier.boundaryPoint(
            distance: negativeDistance, size: size, cornerRadius: radius
        )
        let equivalentPositivePoint = VoxSiriBorderBeamModifier.boundaryPoint(
            distance: equivalentPositiveDistance, size: size, cornerRadius: radius
        )
        XCTAssertEqual(negativePoint.x, equivalentPositivePoint.x, accuracy: 0.001)
        XCTAssertEqual(negativePoint.y, equivalentPositivePoint.y, accuracy: 0.001)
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

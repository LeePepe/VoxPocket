#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import UIShared

@MainActor
final class AtmosphereSurfaceConsistencyTests: XCTestCase {
    func testMainRemainsOpaqueWhileIslandUsesTranslucentLiquidGlassAndMatchingFallback() async throws {
        let systemOpaqueFallback = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

        for scheme in [ColorScheme.light, .dark] {
            for status in [RecorderStatus.idle, .listening, .refining, .error] {
                let main = try await render(BackgroundAtmosphere(status: status), scheme: scheme)
                let island = try await render(QuickRecordingPhaseSurface(status: status), scheme: scheme)
                let fallback = try await render(
                    QuickRecordingPhaseSurface(status: status, forceOpaqueFallback: true),
                    scheme: scheme
                )
                let expectedBase = try XCTUnwrap(NSColor(AtmosphereGlass.baseColor(for: scheme)).usingColorSpace(.sRGB))

                for x in [0.2, 0.5, 0.8] {
                    for y in [0.2, 0.5, 0.8] {
                        let mainColor = try pixelColor(main, x: x, y: y)
                        let islandColor = try pixelColor(island, x: x, y: y)
                        let fallbackColor = try pixelColor(fallback, x: x, y: y)

                        // 主窗口必须始终维持不透明实底（DC-011：任务内容面不透明）。
                        XCTAssertGreaterThan(mainColor.alphaComponent, 0.95, "主面板必须保持实底：\(scheme), \(status)")

                        // 浮窗在正常透明模式下移除 alpha=1.0 实底遮挡，呈现原生 Liquid Glass 透视玻璃。
                        if systemOpaqueFallback {
                            XCTAssertGreaterThan(islandColor.alphaComponent, 0.95)
                        } else {
                            XCTAssertGreaterThan(islandColor.alphaComponent, 0.30, "浮窗玻璃应保留轻度可读性托底：\(scheme), \(status)")
                            XCTAssertLessThan(islandColor.alphaComponent, 0.90, "浮窗玻璃不应被 alpha=1.0 实底封死：\(scheme), \(status)")
                        }

                        // 无障碍降级（Reduce Transparency / Increased Contrast）必须回退到与主面板同源的不透明 baseColor。
                        XCTAssertGreaterThan(fallbackColor.alphaComponent, 0.95, "降级浮窗必须为不透明实底：\(scheme), \(status)")
                        XCTAssertEqual(fallbackColor.redComponent, expectedBase.redComponent, accuracy: 0.03)
                        XCTAssertEqual(fallbackColor.greenComponent, expectedBase.greenComponent, accuracy: 0.03)
                        XCTAssertEqual(fallbackColor.blueComponent, expectedBase.blueComponent, accuracy: 0.03)
                    }
                }
            }
        }
    }

    private func render<V: View>(_ view: V, scheme: ColorScheme) async throws -> NSBitmapImageRep {
        let size = NSSize(width: 480, height: 148)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .clipped().environment(\.colorScheme, scheme))
        let panel = NSPanel(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.contentView = host
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    private func pixelColor(_ bitmap: NSBitmapImageRep, x: Double, y: Double) throws -> NSColor {
        try XCTUnwrap(bitmap.colorAt(x: Int(Double(bitmap.pixelsWide) * x),
                                     y: Int(Double(bitmap.pixelsHigh) * y))?.usingColorSpace(.sRGB))
    }
}
#endif

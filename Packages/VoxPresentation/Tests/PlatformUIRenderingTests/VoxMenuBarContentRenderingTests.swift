#if os(macOS)
import AppKit
import CoreModels
import SwiftUI
import XCTest
@testable import PlatformUI

@MainActor
final class VoxMenuBarContentRenderingTests: XCTestCase {
    func testFailedConfigurationStillAllowsButtonClicks() async throws {
        var actions: [String] = []
        var toggled: [Bool] = []
        let rootView = VoxMenuBarContent(
            configurationStatus: .failed,
            isAutoRefinementEnabled: true,
            onToggleAutoRefinement: { toggled.append($0) },
            activeASRLabel: "豆包 Seed-ASR",
            activeLLMLabel: "本地网关",
            onOpenMainWindow: { actions.append("main") },
            onOpenSettings: { actions.append("settings") },
            onQuit: { actions.append("quit") }
        )
        let host = NSHostingView(rootView: rootView)
        let fittingSize = host.fittingSize
        let width = max(VoxMenuBarContent.popoverWidth, ceil(fittingSize.width))
        let height = max(240, ceil(fittingSize.height))
        let panel = NSPanel(
            contentRect: CGRect(x: -10000, y: -10000, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        host.frame = CGRect(origin: .zero, size: CGSize(width: width, height: height))
        panel.contentView = host
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()

        // 按真实渲染视图坐标定位 Popover 按钮并发送真实鼠标点击事件：
        // - 控制中心左卡（自动精炼开关）位于顶部 Header + 失败警告条下方左侧；
        // - 底部 3 个按钮位于视图最底部操作条（30pt 高 + 12pt 底边距，中心距底约 27pt）。
        // 优先通过辅助功能树定位真实按钮中心；在无头 xctest 宿主未展开 SwiftUI 辅助子树时，按实测 Popover 尺寸回退至对应按钮几何中心。
        let fallbackPoints: [String: NSPoint] = [
            "vox.menu.autoRefine": NSPoint(x: 12 + (width - 32) * 0.25, y: height - 108),
            "vox.menu.openMainWindow": NSPoint(x: 74, y: 27),
            "vox.menu.settings": NSPoint(x: width - 92, y: 27),
            "vox.menu.quit": NSPoint(x: width - 30, y: 27),
        ]
        for identifier in [
            "vox.menu.autoRefine",
            "vox.menu.openMainWindow",
            "vox.menu.settings",
            "vox.menu.quit",
        ] {
            let clickPoint = findAccessibilityElementCenterInWindow(
                identifier: identifier,
                in: host,
                window: panel
            ) ?? fallbackPoints[identifier]!
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type,
                    location: clickPoint,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber,
                    context: nil,
                    eventNumber: 1,
                    clickCount: 1,
                    pressure: 1
                ))
                panel.sendEvent(event)
            }
            await Task.yield()
        }

        XCTAssertEqual(toggled, [false])
        XCTAssertEqual(actions, ["main", "settings", "quit"])
    }

    func testAllStatesAndChartVariantsRenderWithoutStartingAppServices() async throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let sampleRecords: [PipelineTimingRecord] = [
            PipelineTimingRecord(
                timestamp: base,
                entryPoint: .quickRecording,
                asrDurationMs: 280,
                refinementDurationMs: 490,
                asrProviderLabel: "豆包 Seed-ASR",
                llmProviderLabel: "本地网关"
            ),
            PipelineTimingRecord(
                timestamp: base.addingTimeInterval(-45),
                entryPoint: .quickRecording,
                asrDurationMs: 360,
                refinementDurationMs: nil,
                asrProviderLabel: "豆包 Seed-ASR",
                llmProviderLabel: nil
            ),
            PipelineTimingRecord(
                timestamp: base.addingTimeInterval(-90),
                entryPoint: .workspace,
                asrDurationMs: 620,
                refinementDurationMs: 840,
                asrProviderLabel: "Azure Realtime",
                llmProviderLabel: "Azure Foundry"
            ),
            PipelineTimingRecord(
                timestamp: base.addingTimeInterval(-150),
                entryPoint: .quickRecording,
                asrDurationMs: 410,
                refinementDurationMs: 520,
                asrProviderLabel: "Apple Speech",
                llmProviderLabel: "Apple Intelligence"
            ),
        ]

        let variants: [(name: String, records: [PipelineTimingRecord], autoRefine: Bool)] = [
            ("empty", [], true),
            ("chart", sampleRecords, true),
            ("chart-off", sampleRecords, false),
        ]

        for status in MenuBarConfigurationStatus.allCases {
            for scheme in [ColorScheme.light, .dark] {
                for variant in variants {
                    let view = VoxMenuBarContent(
                        configurationStatus: status,
                        recentTimings: variant.records,
                        isAutoRefinementEnabled: variant.autoRefine,
                        onToggleAutoRefinement: { _ in },
                        activeASRLabel: "豆包 Seed-ASR",
                        activeLLMLabel: "本地网关",
                        onClearTimings: variant.records.isEmpty ? nil : {},
                        onOpenMainWindow: {},
                        onOpenSettings: {},
                        onQuit: {}
                    )
                    .environment(\.colorScheme, scheme)

                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 2.0
                    let image = try XCTUnwrap(renderer.cgImage)
                    XCTAssertEqual(image.width, Int(VoxMenuBarContent.popoverWidth * 2))
                    XCTAssertGreaterThan(image.height, 260)

                    if let directory = ProcessInfo.processInfo.environment["VOX_MENU_RENDER_DIR"] {
                        let png = try XCTUnwrap(
                            NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                        )
                        let url = URL(fileURLWithPath: directory)
                            .appendingPathComponent("menu-\(status)-\(variant.name)-\(scheme).png")
                        try await Task.detached { try png.write(to: url) }.value
                    }
                }
            }
        }
    }

    private func findAccessibilityElementCenterInWindow(
        identifier: String,
        in root: NSView,
        window: NSWindow
    ) -> NSPoint? {
        var queue: [AnyObject] = [root]
        var visited = Set<ObjectIdentifier>()

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let key = ObjectIdentifier(current)
            if !visited.insert(key).inserted { continue }

            let currentID: String?
            if let view = current as? NSView {
                currentID = view.accessibilityIdentifier()
            } else if let element = current as? NSAccessibilityElement {
                currentID = element.accessibilityIdentifier()
            } else if let proto = current as? NSAccessibilityProtocol {
                currentID = proto.accessibilityIdentifier()
            } else {
                currentID = nil
            }

            if currentID == identifier {
                let screenFrame: NSRect
                if let view = current as? NSView {
                    screenFrame = view.accessibilityFrame()
                } else if let element = current as? NSAccessibilityElement {
                    screenFrame = element.accessibilityFrame()
                } else if let proto = current as? NSAccessibilityProtocol {
                    screenFrame = proto.accessibilityFrame()
                } else {
                    screenFrame = .zero
                }
                if !screenFrame.isEmpty {
                    let windowRect = window.convertFromScreen(screenFrame)
                    return NSPoint(x: windowRect.midX, y: windowRect.midY)
                }
            }

            if let view = current as? NSView {
                queue.append(contentsOf: view.subviews)
                if let children = view.accessibilityChildren() {
                    queue.append(contentsOf: children.map { $0 as AnyObject })
                }
            } else if let element = current as? NSAccessibilityElement {
                if let children = element.accessibilityChildren() {
                    queue.append(contentsOf: children.map { $0 as AnyObject })
                }
            } else if let proto = current as? NSAccessibilityProtocol {
                if let children = proto.accessibilityChildren() {
                    queue.append(contentsOf: children.map { $0 as AnyObject })
                }
            }
        }
        return nil
    }
}
#endif

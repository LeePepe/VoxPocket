#if os(macOS)
import AppKit

/// 快捷岛的 AppKit 宿主，屏幕位置由真实刘海几何决定。
@MainActor
public final class QuickRecordingPanel: NSPanel {
    public var placement: QuickRecordingPlacement = .floating

    /// 必须在 `isFloatingPanel = true` 之后显式抬升到 `.statusBar`；
    /// `NSPanel.isFloatingPanel = true` 会把 `level` 重置回 `.floating` (3)，导致窗口被压在菜单栏与刘海下方。
    public override var isFloatingPanel: Bool {
        didSet {
            if isFloatingPanel, level.rawValue < NSWindow.Level.statusBar.rawValue {
                level = .statusBar
            }
        }
    }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        let constrained = super.constrainFrameRect(frameRect, to: screen)
        // AppKit 在 `orderFrontRegardless()` 等路径常传入 `screen == nil`；按参数 → 当前屏 → 包含目标帧的屏回退解析。
        let candidates = NSScreen.screens.map { ScreenCandidate(frame: $0.frame, hasCamera: $0.safeAreaInsets.top > 0) }
        let explicit = screen.map { ScreenCandidate(frame: $0.frame, hasCamera: $0.safeAreaInsets.top > 0) }
        let current = self.screen.map { ScreenCandidate(frame: $0.frame, hasCamera: $0.safeAreaInsets.top > 0) }
        guard let target = Self.resolveTargetScreen(explicit: explicit, current: current,
                                                    available: candidates, proposed: frameRect) else {
            return constrained
        }
        return resolvedFrame(proposed: frameRect, constrained: constrained,
                             screenFrame: target.frame, screenHasCamera: target.hasCamera)
    }

    struct ScreenCandidate: Equatable, Sendable {
        let frame: CGRect
        let hasCamera: Bool
    }

    static func resolveTargetScreen(
        explicit: ScreenCandidate?,
        current: ScreenCandidate?,
        available: [ScreenCandidate],
        proposed: CGRect
    ) -> ScreenCandidate? {
        if let explicit { return explicit }
        if let current, current.frame.contains(proposed) { return current }
        return available.first(where: { $0.frame.contains(proposed) }) ?? current
    }

    func resolvedFrame(proposed: CGRect, constrained: CGRect, screenFrame: CGRect, screenHasCamera: Bool) -> CGRect {
        // 仅保留当前真实刘海的合法贴顶位置；外接屏、移动、越界与变尺寸仍交给 AppKit。
        guard placement.isAttached, screenHasCamera, screenFrame.contains(proposed),
              proposed == placement.panelFrame, abs(proposed.maxY - screenFrame.maxY) < 1 else {
            return constrained
        }
        return proposed
    }
}
#endif

#if os(macOS)
import SwiftUI
import XCTest
@testable import PlatformUI

@MainActor
final class VoxMenuBarContentTests: XCTestCase {
    func testStatusDoesNotPromiseRecordingOrRemoteServiceReadiness() {
        XCTAssertEqual(MenuBarConfigurationStatus.loading.title, "正在加载本机配置…")
        XCTAssertEqual(MenuBarConfigurationStatus.loaded.title, "配置已加载")
        XCTAssertEqual(MenuBarConfigurationStatus.failed.title, "本机配置需要检查")
    }

    func testConstructingAnyMenuStateDoesNotRunInjectedActions() {
        for status in MenuBarConfigurationStatus.allCases {
            var actions: [String] = []
            let view = VoxMenuBarContent(configurationStatus: status,
                                         onOpenMainWindow: { actions.append("main") },
                                         onOpenSettings: { actions.append("settings") },
                                         onQuit: { actions.append("quit") })
            _ = view.body
            XCTAssertTrue(actions.isEmpty)
            // 配置失败不取消恢复入口；平台生命周期动作仍完全由宿主注入。
            view.onOpenMainWindow?()
            view.onOpenSettings()
            view.onQuit()
            XCTAssertEqual(actions, ["main", "settings", "quit"])
        }
    }

    func testSettingsOnlyMenuDoesNotHaveAMainWindowAction() {
        var actions: [String] = []
        let view = VoxMenuBarContent(configurationStatus: .failed,
                                     onOpenSettings: { actions.append("settings") },
                                     onQuit: { actions.append("quit") })
        XCTAssertNil(view.onOpenMainWindow)
        _ = view.body
        XCTAssertTrue(actions.isEmpty)
        view.onOpenSettings()
        view.onQuit()
        XCTAssertEqual(actions, ["settings", "quit"])
    }

}
#endif

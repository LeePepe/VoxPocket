import UIKit
import SwiftUI
import KeyboardIPC

/// `VoxPocketKeyboardExtension` 入口控制器。
///
/// 托管极简纯语音 SwiftUI 面板，仅依赖轻量 `KeyboardIPC`，
/// 通过 `textDocumentProxy` 直接在宿主 App 当前光标处插入文本。
@MainActor
final class KeyboardViewController: UIInputViewController {
    private var viewModel: VoxKeyboardBridgeViewModel?
    private var hostingController: UIHostingController<VoxKeyboardRootView>?

    override func viewDidLoad() {
        super.viewDidLoad()

        let bridgeViewModel = VoxKeyboardBridgeViewModel(
            store: .appGroupStore(),
            notifications: DarwinNotificationBridge.shared,
            onInsertText: { [weak self] text in
                self?.textDocumentProxy.insertText(text)
            },
            onDeleteBackward: { [weak self] in
                self?.textDocumentProxy.deleteBackward()
            },
            onAdvanceInputMode: { [weak self] in
                self?.advanceToNextInputMode()
            },
            onOpenHostURL: { [weak self] url in
                self?.openURLViaResponderChain(url) ?? false
            }
        )
        viewModel = bridgeViewModel

        let host = UIHostingController(rootView: VoxKeyboardRootView(viewModel: bridgeViewModel))
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
        hostingController = host

        syncKeyboardEnvironment()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        syncKeyboardEnvironment()
        viewModel?.startObserving()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        viewModel?.stopObserving()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        syncKeyboardEnvironment()
    }

    private func syncKeyboardEnvironment() {
        viewModel?.updateEnvironment(
            hasFullAccess: hasFullAccess,
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            returnKeyType: textDocumentProxy.returnKeyType ?? .default
        )
    }

    /// 键盘扩展无法直接访问 `UIApplication.shared`，需沿 Responder 链安全尝试触发 `open(_:options:completionHandler:)`。
    private func openURLViaResponderChain(_ url: URL) -> Bool {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return true
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
        return true
    }
}

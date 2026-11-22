import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController, KeyboardHost {
    private let dictation = DictationController()
    private var heightConstraint: NSLayoutConstraint?

    var proxy: UITextDocumentProxy { textDocumentProxy }

    override func viewDidLoad() {
        super.viewDidLoad()
        dictation.host = self

        // The capture page draws nothing; it only has to be on screen for WebKit to record.
        let webView = dictation.microphone.webView
        webView.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        webView.isOpaque = false
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        view.addSubview(webView)

        let keyboard = UIHostingController(rootView: KeyboardView(
            dictation: dictation,
            showsGlobe: needsInputModeSwitchKey,
            onGlobe: { [unowned self] in advanceToNextInputMode() },
            onDelete: { [unowned self] in textDocumentProxy.deleteBackward() },
            onReturn: { [unowned self] in textDocumentProxy.insertText("\n") },
            onHeightChange: { [unowned self] in heightConstraint?.constant = $0 }
        ))
        keyboard.view.backgroundColor = .clear
        keyboard.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(keyboard)
        view.addSubview(keyboard.view)
        keyboard.didMove(toParent: self)

        let height = view.heightAnchor.constraint(equalToConstant: KeyboardView.height(showsBanner: false))
        height.priority = .defaultHigh
        heightConstraint = height
        NSLayoutConstraint.activate([
            height,
            keyboard.view.topAnchor.constraint(equalTo: view.topAnchor),
            keyboard.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            keyboard.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keyboard.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        dictation.keyboardDidAppear()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        dictation.keyboardWillDisappear()
    }

    override func selectionDidChange(_ textInput: (any UITextInput)?) {
        super.selectionDidChange(textInput)
        dictation.selectionMayHaveChanged()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        dictation.selectionMayHaveChanged()
    }

    func switchToPreviousKeyboard() {
        advanceToNextInputMode()
    }

    func openContainingApp(_ url: URL) {
        ContainingAppOpener.open(url, from: self)
    }
}

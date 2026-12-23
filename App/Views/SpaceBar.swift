import SwiftUI
import UIKit

/// Meldet Drücken und Loslassen der Leertaste einer angeschlossenen Tastatur.
/// Bei jeder Störung gilt sie als losgelassen: wenn iPadOS abbricht, ein Textfeld
/// die Tastatur bekommt, die Ansicht verschwindet oder die App nach hinten geht.
struct SpaceBar: UIViewRepresentable {

    let action: (Bool) -> Void

    func makeUIView(context: Context) -> KeyView { KeyView() }

    func updateUIView(_ view: KeyView, context: Context) {
        view.action = action
        view.listen()
    }

    static func dismantleUIView(_ view: KeyView, coordinator: ()) { view.letGo() }

    final class KeyView: UIView {

        var action: (Bool) -> Void = { _ in }
        private var isDown = false
        private var isEditing = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            let center = NotificationCenter.default
            for name in [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification] {
                center.addObserver(self, selector: #selector(editingBegan), name: name, object: nil)
            }
            for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification] {
                center.addObserver(self, selector: #selector(editingEnded), name: name, object: nil)
            }
            center.addObserver(self, selector: #selector(letGo), name: UIApplication.willResignActiveNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError("wird nur im Code erzeugt") }

        @objc private func editingBegan() {
            isEditing = true
            letGo()
        }

        @objc private func editingEnded() {
            isEditing = false
            // Vielleicht übernimmt gleich das nächste Feld.
            DispatchQueue.main.async { [weak self] in self?.listen() }
        }

        /// Tasten bekommt nur, wer sie angefordert hat.
        func listen() {
            guard !isEditing, !isFirstResponder, window != nil else { return }
            becomeFirstResponder()
        }

        override var canBecomeFirstResponder: Bool { !isEditing }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            window == nil ? letGo() : listen()
        }

        override func resignFirstResponder() -> Bool {
            letGo()
            return super.resignFirstResponder()
        }

        private func isSpace(_ presses: Set<UIPress>) -> Bool {
            presses.contains { $0.key?.keyCode == .keyboardSpacebar && $0.key?.modifierFlags.isEmpty == true }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard isSpace(presses) else { return super.pressesBegan(presses, with: event) }
            guard !isDown else { return }
            isDown = true
            action(true)
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            // Ohne Blick auf Zusatztasten: Die können inzwischen dazugekommen sein.
            if presses.contains(where: { $0.key?.keyCode == .keyboardSpacebar }) { letGo() }
            super.pressesEnded(presses, with: event)
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            letGo()
            super.pressesCancelled(presses, with: event)
        }

        @objc func letGo() {
            guard isDown else { return }
            isDown = false
            action(false)
        }
    }
}

import UIKit
import RDKit

protocol KeyboardInputDelegate: AnyObject {
    var modifierState: ModifierState { get }
    func sendInput(_ event: InputEvent)
    /// Hardware key presses. Returns the presses that were not handled.
    func handlePresses(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress>
}

/// Invisible first responder that brings up the soft keyboard and forwards text as input events.
final class KeyboardInputView: UIView, UIKeyInput {
    weak var delegate: KeyboardInputDelegate?
    private let accessory: UIView?

    // UITextInputTraits
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var keyboardType: UIKeyboardType = .default
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default
    var inlinePredictionType: UITextInlinePredictionType = .no

    init(accessory: UIView?) {
        self.accessory = accessory
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        isUserInteractionEnabled = false
        alpha = 0.01
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { accessory }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard let d = delegate else { return }
        let mods = d.modifierState.active
        if text == "\n" || text == "\r" {
            d.sendInput(.keyTap(code: MacKey.returnKey, modifiers: mods))
            d.modifierState.consume()
            return
        }
        if !mods.isEmpty, text.count == 1, let ch = text.first, let key = KeyMap.key(for: ch) {
            var m = mods
            if key.shift { m.insert(.shift) }
            d.sendInput(.keyTap(code: key.code, modifiers: m))
            d.modifierState.consume()
            return
        }
        d.sendInput(.text(text))
    }

    func deleteBackward() {
        guard let d = delegate else { return }
        d.sendInput(.keyTap(code: MacKey.delete, modifiers: d.modifierState.active))
        d.modifierState.consume()
    }

    // Hardware keyboard while the soft keyboard is up: route to the same handler, don't let UIKit insert text.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = delegate?.handlePresses(presses, down: true) ?? presses
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = delegate?.handlePresses(presses, down: false) ?? presses
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = delegate?.handlePresses(presses, down: false) ?? presses
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }
}

import UIKit

/// An invisible view that owns the iOS software keyboard while typing to
/// the Mac. It has no text of its own: every insertion and deletion is
/// forwarded as key presses.
///
/// Limits of this approach (they come from iOS, not from the Mac):
/// the software keyboard reports characters, not physical keys. There is no
/// key-down/key-up pair, no key repeat while a key is held, and no Command,
/// Option, Control, Esc, Tab or arrow keys, which is why the accessory row
/// above the keyboard provides them.
final class KeyboardInputView: UIView, UIKeyInput {
    private let input: InputController
    private lazy var accessory = KeyboardAccessoryView(input: input) { [weak self] in
        self?.resignFirstResponder()
    }

    var onActiveChanged: ((Bool) -> Void)?

    init(input: InputController) {
        self.input = input
        super.init(frame: .zero)
        isHidden = false
        alpha = 0.01            // must stay in the hierarchy to be first responder
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var canBecomeFirstResponder: Bool { true }

    override var inputAccessoryView: UIView? { accessory }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onActiveChanged?(true) }
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onActiveChanged?(false) }
        return resigned
    }

    // MARK: UIKeyInput

    /// Always true so the Backspace key stays enabled.
    var hasText: Bool { true }

    func insertText(_ text: String) {
        input.type(text)
    }

    func deleteBackward() {
        input.pressKey(Keysym.backspace)
    }

    // MARK: UITextInputTraits
    // Everything that would rewrite what the user typed is off: the Mac
    // must receive exactly the keys pressed.

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default
}

/// The row above the keyboard: Esc, Tab, the four Mac modifiers with their
/// held state shown, arrows, and a button to hide the keyboard.
final class KeyboardAccessoryView: UIInputView {
    private let input: InputController
    private let onDismiss: () -> Void
    private var modifierButtons: [MacModifier: UIButton] = [:]

    init(input: InputController, onDismiss: @escaping () -> Void) {
        self.input = input
        self.onDismiss = onDismiss
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        allowsSelfSizing = false
        autoresizingMask = .flexibleWidth
        build()
        observeModifiers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func build() {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(keyButton(title: "esc", label: "Escape", identifier: "escape") { $0.pressKey(Keysym.escape) })
        stack.addArrangedSubview(keyButton(title: "tab", label: "Tab", identifier: "tab") { $0.pressKey(Keysym.tab) })
        for modifier in [MacModifier.control, .option, .command, .shift] {
            let button = keyButton(title: modifier.symbol, label: modifier.accessibilityName,
                                   identifier: modifier.rawValue) { $0.toggle(modifier) }
            modifierButtons[modifier] = button
            stack.addArrangedSubview(button)
        }
        let arrows: [(String, String, String, UInt32)] = [
            ("arrow.left", "Left arrow", "left", Keysym.left), ("arrow.down", "Down arrow", "down", Keysym.down),
            ("arrow.up", "Up arrow", "up", Keysym.up), ("arrow.right", "Right arrow", "right", Keysym.right),
        ]
        for (symbol, label, identifier, keysym) in arrows {
            stack.addArrangedSubview(keyButton(symbol: symbol, label: label, identifier: identifier) { $0.pressKey(keysym) })
        }
        stack.addArrangedSubview(keyButton(symbol: "delete.forward", label: "Forward delete",
                                           identifier: "forwardDelete") { $0.pressKey(Keysym.forwardDelete) })

        let dismiss = UIButton(configuration: .plain(), primaryAction: UIAction { [onDismiss] _ in onDismiss() })
        dismiss.configuration?.image = UIImage(systemName: "keyboard.chevron.compact.down")
        dismiss.accessibilityLabel = "Hide keyboard"
        dismiss.accessibilityIdentifier = "keyboard.accessory.hide"
        dismiss.translatesAutoresizingMaskIntoConstraints = false

        scroll.addSubview(stack)
        addSubview(scroll)
        addSubview(dismiss)
        NSLayoutConstraint.activate([
            dismiss.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4),
            dismiss.centerYAnchor.constraint(equalTo: centerYAnchor),
            dismiss.widthAnchor.constraint(equalToConstant: 44),
            dismiss.heightAnchor.constraint(equalToConstant: 44),
            scroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: dismiss.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
    }

    /// - Parameter identifier: the last part of the button's accessibility
    ///   identifier, for the UI tests. Not shown and not spoken.
    private func keyButton(title: String? = nil, symbol: String? = nil, label: String, identifier: String,
                           action: @escaping @MainActor (InputController) -> Void) -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.title = title
        if let symbol { configuration.image = UIImage(systemName: symbol) }
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        configuration.cornerStyle = .medium
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            UIDevice.current.playInputClick()
            action(self.input)
        })
        button.accessibilityLabel = label
        button.accessibilityIdentifier = "keyboard.accessory.\(identifier)"
        // 44 pt is the minimum comfortable tap target.
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.heightAnchor.constraint(equalToConstant: 40).isActive = true
        return button
    }

    /// Re-reads the held modifiers whenever they change and updates the
    /// buttons, so a modifier that is down on the Mac is always shown as
    /// down here.
    private func observeModifiers() {
        let held = withObservationTracking { input.heldModifiers } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observeModifiers() }
        }
        for (modifier, button) in modifierButtons {
            let isHeld = held.contains(modifier)
            button.configuration?.baseBackgroundColor = isHeld ? .tintColor : nil
            button.configuration?.baseForegroundColor = isHeld ? .white : nil
            button.isSelected = isHeld
            button.accessibilityValue = isHeld ? "Held" : "Not held"
        }
    }
}

extension KeyboardAccessoryView: UIInputViewAudioFeedback {
    nonisolated var enableInputClicksWhenVisible: Bool { true }
}

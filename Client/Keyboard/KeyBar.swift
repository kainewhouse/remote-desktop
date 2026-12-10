import UIKit
import RDKit

protocol KeyBarDelegate: AnyObject {
    var modifierState: ModifierState { get }
    func keyBar(_ bar: KeyBar, tap code: UInt16, modifiers: Modifiers)
    func keyBarConfirmQuit(_ bar: KeyBar)
    func keyBarDismissKeyboard(_ bar: KeyBar)
}

/// Keyboard accessory: sticky modifiers, special keys, fn row, shortcuts.
final class KeyBar: UIInputView {
    weak var delegate: KeyBarDelegate? {
        didSet { refreshModifiers() }
    }

    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private var modifierButtons: [(Modifiers, UIButton)] = []
    private var lastModifierTap: [UInt32: Date] = [:]
    private var fnButton: UIButton!
    private var mainGroup: [UIView] = []
    private var fnGroup: [UIView] = []
    private var fnShown = false

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 48) }

    private func build() {
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 36),
        ])

        let mods: [(String, Modifiers)] = [("⌘", .command), ("⌥", .option), ("⌃", .control), ("⇧", .shift)]
        for (title, m) in mods {
            let b = makeButton(title: title, width: 40) { [weak self] in self?.modifierTapped(m) }
            modifierButtons.append((m, b))
            stack.addArrangedSubview(b)
        }
        stack.addArrangedSubview(separator())
        stack.addArrangedSubview(makeButton(title: "esc", width: 46) { [weak self] in self?.key(MacKey.escape) })
        stack.addArrangedSubview(makeButton(title: "tab", width: 46) { [weak self] in self?.key(MacKey.tab) })
        fnButton = makeButton(title: "fn", width: 40) { [weak self] in self?.toggleFn() }
        stack.addArrangedSubview(fnButton)

        // Main group: arrows, delete, shortcuts.
        var main: [UIView] = []
        main.append(makeButton(symbol: "arrow.left", width: 40) { [weak self] in self?.key(MacKey.leftArrow) })
        main.append(makeButton(symbol: "arrow.up", width: 40) { [weak self] in self?.key(MacKey.upArrow) })
        main.append(makeButton(symbol: "arrow.down", width: 40) { [weak self] in self?.key(MacKey.downArrow) })
        main.append(makeButton(symbol: "arrow.right", width: 40) { [weak self] in self?.key(MacKey.rightArrow) })
        main.append(makeButton(symbol: "delete.right", width: 44) { [weak self] in self?.key(MacKey.forwardDelete) })
        main.append(separator())
        let shortcuts: [(String, UInt16, Modifiers)] = [
            ("⌘⇥", MacKey.tab, .command), ("⌘Space", MacKey.space, .command),
            ("⌘C", MacKey.c, .command), ("⌘V", MacKey.v, .command), ("⌘Z", MacKey.z, .command),
            ("⌘W", MacKey.w, .command),
        ]
        for (title, code, m) in shortcuts {
            main.append(makeButton(title: title, width: nil) { [weak self] in self?.shortcut(code, m) })
        }
        main.append(makeButton(title: "⌘Q", width: nil) { [weak self] in
            guard let self else { return }
            self.delegate?.keyBarConfirmQuit(self)
        })
        main.append(makeButton(symbol: "rectangle.3.group", width: 44) { [weak self] in self?.shortcut(MacKey.upArrow, .control) })
        mainGroup = main
        main.forEach { stack.addArrangedSubview($0) }

        // fn group: F1–F12.
        for (i, code) in MacKey.functionKeys.enumerated() {
            let b = makeButton(title: "F\(i + 1)", width: 42) { [weak self] in self?.key(code) }
            b.isHidden = true
            fnGroup.append(b)
            stack.addArrangedSubview(b)
        }

        stack.addArrangedSubview(separator())
        stack.addArrangedSubview(makeButton(symbol: "keyboard.chevron.compact.down", width: 44) { [weak self] in
            guard let self else { return }
            self.delegate?.keyBarDismissKeyboard(self)
        })
    }

    private func separator() -> UIView {
        let v = UIView()
        v.backgroundColor = UIColor.white.withAlphaComponent(0.15)
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return v
    }

    private func makeButton(title: String? = nil, symbol: String? = nil, width: CGFloat?, action: @escaping () -> Void) -> UIButton {
        var cfg = UIButton.Configuration.filled()
        cfg.baseBackgroundColor = UIColor(white: 0.32, alpha: 1)
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .medium
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        if let title {
            var attr = AttributedString(title)
            attr.font = .systemFont(ofSize: 15, weight: .medium)
            cfg.attributedTitle = attr
        }
        if let symbol {
            cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        }
        let b = UIButton(configuration: cfg, primaryAction: UIAction { _ in
            UIDevice.current.playInputClick()
            action()
        })
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 36).isActive = true
        if let width { b.widthAnchor.constraint(greaterThanOrEqualToConstant: width).isActive = true }
        return b
    }

    // MARK: Actions

    private func key(_ code: UInt16) {
        let mods = delegate?.modifierState.active ?? []
        delegate?.keyBar(self, tap: code, modifiers: mods)
        delegate?.modifierState.consume()
    }

    private func shortcut(_ code: UInt16, _ mods: Modifiers) {
        delegate?.keyBar(self, tap: code, modifiers: mods)
    }

    private func modifierTapped(_ m: Modifiers) {
        guard let state = delegate?.modifierState else { return }
        let now = Date()
        if let last = lastModifierTap[m.rawValue], now.timeIntervalSince(last) < 0.35, state.oneShot.contains(m) {
            state.lock(m)
            lastModifierTap[m.rawValue] = nil
        } else {
            state.tap(m)
            lastModifierTap[m.rawValue] = now
        }
    }

    private func toggleFn() {
        fnShown.toggle()
        UIView.performWithoutAnimation {
            mainGroup.forEach { $0.isHidden = fnShown }
            fnGroup.forEach { $0.isHidden = !fnShown }
        }
        style(fnButton, on: fnShown, locked: false)
    }

    func refreshModifiers() {
        guard let state = delegate?.modifierState else { return }
        for (m, b) in modifierButtons {
            style(b, on: state.active.contains(m), locked: state.locked.contains(m))
        }
    }

    private func style(_ b: UIButton, on: Bool, locked: Bool) {
        var cfg = b.configuration
        cfg?.baseBackgroundColor = on ? (locked ? .systemOrange : .systemBlue) : UIColor(white: 0.32, alpha: 1)
        b.configuration = cfg
    }
}

extension KeyBar: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

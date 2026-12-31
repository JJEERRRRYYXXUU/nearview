import ClientCore
import InputCore
import SwiftUI
import UIKit

/// The OS owns positioning and the actual keyboard. Only real key taps repeat.
/// Dragging to scroll, lifting a finger, losing focus or ending the lease cancels.
private final class KeyScroll: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
    private(set) var keys: [KeyButton] = []
    var spacing: CGFloat = 3 { didSet { remeasure() } }
    private var laidOutSize: CGSize?

    init() {
        super.init(frame: .zero)
        showsHorizontalScrollIndicator = false
        delaysContentTouches = false
        alwaysBounceHorizontal = false
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (row: KeyScroll, _) in
            row.remeasure()
        }
    }
    func append(_ key: KeyButton) {
        keys.append(key)
        addSubview(key)
        remeasure()
    }
    func clear() {
        for key in keys { key.removeFromSuperview() }
        keys.removeAll()
        remeasure()
    }
    func remeasure() {
        laidOutSize = nil
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard laidOutSize != bounds.size else { return }
        laidOutSize = bounds.size
        // Align the actual keycaps. At AX5 the button alignment rectangles
        // can leave over 50 pt of untappable space between adjacent actions.
        var x: CGFloat = 0
        for key in keys {
            let size = key.intrinsicContentSize
            key.frame = CGRect(x: x, y: (bounds.height - size.height) / 2,
                               width: size.width, height: size.height)
            x += size.width + spacing
        }
        contentSize = CGSize(width: max(0, x - spacing), height: bounds.height)
    }
    required init?(coder: NSCoder) { nil }
}

private final class KeyButton: UIButton {
    var send: (() -> Void)?
    private var timer: Timer?
    private var repeated = false
    // Avoid the platform's wide default action-button insets for an
    // accessory. Measure the visible glyph, including an optional lock.
    private let shortLabel: Bool
    private static func font(shortLabel: Bool) -> UIFont {
        UIFontMetrics(forTextStyle: .subheadline)
            .scaledFont(for: .systemFont(ofSize: 16, weight: .semibold), maximumPointSize: shortLabel ? 18 : 25)
    }
    override var intrinsicContentSize: CGSize {
        let title = configuration?.title ?? ""
        let text = (title as NSString).size(withAttributes: [.font: Self.font(shortLabel: shortLabel)]).width
        let icon = configuration?.image.map { $0.size.width + (title.isEmpty ? 0 : 2) } ?? 0
        return CGSize(width: max(44, ceil(text + icon) + (shortLabel ? 12 : 16)), height: 44)
    }
    init(_ title: String, label: String? = nil, icon: String? = nil, repeatable: Bool = false) {
        // Keep the first six keycaps wholly visible on a 390 pt phone,
        // even with AX5 text. Named shortcuts can grow and scroll freely.
        let compact = title == "Esc" || title == "Tab" || title == "Fn"
        shortLabel = compact
        super.init(frame: .zero)
        var style = UIButton.Configuration.filled()
        if let icon {
            style.image = UIImage(systemName: icon)
        } else {
            style.title = title
        }
        style.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: compact ? 6 : 8, bottom: 0, trailing: compact ? 6 : 8)
        style.cornerStyle = .medium
        style.buttonSize = .small
        style.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        style.baseBackgroundColor = UIColor(white: 1, alpha: 0.11)
        style.baseForegroundColor = .white
        style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var updated = attributes
            updated.font = KeyButton.font(shortLabel: compact)
            return updated
        }
        configuration = style
        accessibilityLabel = label ?? title
        showsLargeContentViewer = true
        largeContentTitle = accessibilityLabel
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            heightAnchor.constraint(equalToConstant: 44),
        ])
        if repeatable {
            addTarget(self, action: #selector(start), for: .touchDown)
            addTarget(self, action: #selector(cancel), for: [.touchCancel, .touchDragExit, .touchUpOutside])
        }
        addTarget(self, action: #selector(activate), for: .primaryActionTriggered)
    }
    required init?(coder: NSCoder) { nil }

    @objc private func activate() {
        cancel()
        if !repeated { send?() }
        repeated = false
    }
    @objc private func start() {
        cancel()
        repeated = false
        let timer = Timer(timeInterval: 0.075, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.isTracking, self.isTouchInside, self.window != nil else {
                    timer.invalidate()
                    return
                }
                self.repeated = true
                self.send?()
            }
        }
        timer.fireDate = Date(timeIntervalSinceNow: 0.4)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    @objc func cancel() {
        timer?.invalidate()
        timer = nil
    }
    private var modifierState: PhoneTyping.Modifier?
    func select(_ value: PhoneTyping.Modifier) {
        guard modifierState != value else { return }
        modifierState = value
        accessibilityValue = switch value { case .locked: "Locked"; case .once: "Next key"; case .off: "Released" }
        accessibilityTraits = value == .off ? .button : [.button, .selected]
        var style = configuration
        style?.baseBackgroundColor = value == .off ? UIColor(white: 1, alpha: 0.11) : UIColor(NearviewStyle.interactive)
        style?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        style?.image = value == .locked ? UIImage(systemName: "lock.fill") : nil
        style?.imagePadding = 2
        configuration = style
        invalidateIntrinsicContentSize()
        (superview as? KeyScroll)?.remeasure()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancel() }
    }
}

private final class TypingAccessory: UIInputView {
    let scroll = KeyScroll()
    let compose = KeyButton("Compose / Dictate", icon: "square.and.pencil")
    let dismiss = KeyButton("Dismiss keyboard", icon: "keyboard.chevron.compact.down")
    let local = UILabel()
    var modifierKeys: [UInt16: KeyButton] = [:]
    weak var dock: TypingDock?
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 52) }
    init(narrow: Bool) {
        super.init(frame: CGRect(x: 0, y: 0, width: narrow ? 375 : 390, height: 52), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth
        backgroundColor = UIColor(NearviewStyle.canvas)
        allowsSelfSizing = true
        let row = UIStackView(arrangedSubviews: [compose, scroll, local, dismiss])
        row.translatesAutoresizingMaskIntoConstraints = false
        // 375 pt phones fit six 44 pt keys between Compose and Dismiss
        // by tightening only the gaps. Keep this spacing through rotation.
        let margin: CGFloat = narrow ? 4 : 6
        row.spacing = narrow ? 2 : 4
        if narrow { scroll.spacing = 2 }
        row.alignment = .center
        local.isHidden = true
        local.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .medium),
                                                                           maximumPointSize: 24)
        local.textColor = .white
        local.textAlignment = .center
        local.text = "Compose / Dictate"
        local.adjustsFontSizeToFitWidth = true
        local.minimumScaleFactor = 0.72
        local.numberOfLines = 2
        local.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: margin),
            row.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -margin),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 48),
            compose.widthAnchor.constraint(equalToConstant: 44),
            dismiss.widthAnchor.constraint(equalToConstant: 44),
        ])
        dismiss.send = { [weak self] in self?.dock?.close() }
        compose.send = { [weak self] in self?.dock?.toggleCompose() }
        for (glyph, name, usage) in [("⌘","Command",227), ("⌥","Option",226), ("⌃","Control",224), ("⇧","Shift",225)] {
            let button = KeyButton(glyph, label: name)
            button.accessibilityHint = "Tap for one key. Double tap to lock. Tap a locked key to release."
            button.send = { [weak self] in self?.dock?.toggle(UInt16(usage)) }
            scroll.append(button)
            modifierKeys[UInt16(usage)] = button
        }
        for (label, name, usage) in [("Esc","Escape",41), ("Tab","Tab",43), ("←","Left arrow",80),
                                    ("↑","Up arrow",82), ("↓","Down arrow",81), ("→","Right arrow",79),
                                    ("Fwd Del","Forward Delete",76)] {
            let button = KeyButton(label, label: name, icon: usage == 76 ? "delete.forward" : nil, repeatable: true)
            button.send = { [weak self] in self?.dock?.press(UInt16(usage)) }
            scroll.append(button)
        }
        let fn = KeyButton("Fn")
        fn.showsMenuAsPrimaryAction = true
        let names = (1...12).map { ("F\($0)", 57 + $0) } + [("Home",74), ("End",77), ("PgUp",75), ("PgDn",78)]
        fn.menu = UIMenu(children: names.map { name, key in
            UIAction(title: name) { [weak self] _ in self?.dock?.press(UInt16(key)) }
        })
        scroll.append(fn)
    }
    required init?(coder: NSCoder) { nil }
    func stopRepeating() { for button in scroll.keys { button.cancel() } }
    func setCompose(_ active: Bool) {
        stopRepeating()
        scroll.isHidden = active
        local.isHidden = !active
        compose.configuration?.image = UIImage(systemName: active ? "keyboard" : "square.and.pencil")
        compose.accessibilityLabel = active ? "Live typing" : "Compose / Dictate"
    }
}

private final class ProxyEditor: UITextView {
    weak var dock: TypingDock?
    override var hasText: Bool { dock?.composing == false || super.hasText }
    override func deleteBackward() {
        if let dock, !dock.composing, markedTextRange == nil, text.isEmpty {
            dock.press(42)
        } else {
            super.deleteBackward()
        }
    }
    override func unmarkText() {
        super.unmarkText()
        dock?.commitIfReady()
    }
}

/// A single native UITextView remains first responder through mode changes
/// and rotation. In Live it is a clear proxy. Compose reveals that same editor
/// above its accessory with the user's standard IME and system dictation.
final class TypingDock: UIView, UITextViewDelegate {
    private let editor = ProxyEditor()
    private let accessory: TypingAccessory
    private let chips = KeyScroll()
    private let send = KeyButton("Send")
    private let expand = KeyButton("Expand draft", icon: "chevron.up")
    private let message = UILabel()
    private var height: NSLayoutConstraint!
    private var shortcuts = [PhoneTyping.Shortcut]()
    private var expanded = false
    private var warning: String?
    private var compact = false
    private var draft = ""
    private var adjusting = false
    private let session: TypingSession
    private weak var pad: ControlPad.PadView?
    private(set) var composing = false
    private var closing = false

    init(pad: ControlPad.PadView, session: TypingSession) {
        self.session = session
        accessory = TypingAccessory(narrow: min(pad.bounds.width, pad.bounds.height) < 390)
        self.pad = pad
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        pad.addSubview(self)
        height = heightAnchor.constraint(equalToConstant: 1)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: pad.leadingAnchor),
            trailingAnchor.constraint(equalTo: pad.trailingAnchor),
            bottomAnchor.constraint(equalTo: pad.keyboardLayoutGuide.topAnchor),
            topAnchor.constraint(greaterThanOrEqualTo: pad.topAnchor, constant: 8),
            height,
        ])
        accessory.dock = self
        editor.dock = self
        editor.delegate = self
        editor.inputAccessoryView = accessory
        editor.inputAssistantItem.leadingBarButtonGroups = []
        editor.inputAssistantItem.trailingBarButtonGroups = []
        editor.accessibilityLabel = "Live typing"
        editor.autocapitalizationType = .none
        editor.textContentType = nil
        editor.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17), maximumPointSize: 26)
        editor.textContainerInset = UIEdgeInsets(top: 6, left: 6, bottom: 5, right: 6)
        editor.layer.cornerRadius = 10
        editor.overrideUserInterfaceStyle = .dark
        editor.returnKeyType = .default
        send.configuration?.baseBackgroundColor = UIColor(NearviewStyle.interactive)
        send.send = { [weak self] in self?.sendDraft() }
        expand.send = { [weak self] in
            guard let self else { return }
            self.expanded.toggle()
            self.expand.accessibilityLabel = self.expanded ? "Collapse draft" : "Expand draft"
            self.expand.configuration?.image = UIImage(systemName: self.expanded ? "chevron.down" : "chevron.up")
            self.refresh()
        }
        message.textColor = UIColor(NearviewStyle.warning)
        message.font = .systemFont(ofSize: 14, weight: .semibold)
        message.textAlignment = .center
        message.numberOfLines = 2
        message.accessibilityTraits = [.staticText, .updatesFrequently]
        for item in [chips, editor, send, expand, message] { addSubview(item) }
        configureTraits()
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(willHide),
                                              name: UIResponder.keyboardWillHideNotification, object: nil)
    }
    required init?(coder: NSCoder) { nil }
    func present() {
        guard editor.becomeFirstResponder() else { close(); return }
        pad?.setNeedsLayout()
    }
    @objc private func willHide() {
        accessory.stopRepeating()
        session.releaseModifiers()
        if !closing { refresh() }
    }
    func close() {
        guard !closing else { return }
        closing = true
        NotificationCenter.default.removeObserver(self)
        accessory.stopRepeating()
        session.close()
        editor.delegate = nil
        editor.dock = nil
        editor.text = ""
        editor.undoManager?.removeAllActions()
        draft = ""
        _ = editor.resignFirstResponder()
        removeFromSuperview()
        pad?.keyboardClosed(self)
    }
    func textViewDidEndEditing(_ textView: UITextView) { close() }
    private func configureTraits() {
        editor.autocorrectionType = composing ? .default : .no
        editor.spellCheckingType = composing ? .default : .no
        editor.smartQuotesType = composing ? .default : .no
        editor.smartDashesType = composing ? .default : .no
        editor.smartInsertDeleteType = composing ? .default : .no
        editor.inlinePredictionType = composing ? .default : .no
        editor.autocapitalizationType = composing ? .sentences : .none
        editor.accessibilityLabel = composing ? "Text for the Mac" : "Live typing"
        editor.isAccessibilityElement = composing
        editor.textColor = composing ? .white : .clear
        editor.tintColor = composing ? UIColor(NearviewStyle.action) : .clear
        editor.backgroundColor = composing ? UIColor(white: 1, alpha: 0.13) : .clear
    }
    func toggleCompose() {
        guard session.active else { close(); return }
        adjusting = true
        session.releaseModifiers()
        if composing { draft = editor.text }
        composing.toggle()
        editor.text = composing ? draft : ""
        editor.undoManager?.removeAllActions()
        configureTraits()
        accessory.setCompose(composing)
        editor.reloadInputViews()
        adjusting = false
        refresh()
    }
    private func sendDraft() {
        guard composing, editor.markedTextRange == nil else { return }
        if session.sendDraft(editor.text) {
            editor.text = ""
            editor.undoManager?.removeAllActions()
            draft = ""
            refresh()
        } else {
            refresh(error: "Couldn’t send. Check control and the draft.")
        }
    }
    func textViewDidChange(_ textView: UITextView) { commitIfReady() }
    func commitIfReady() {
        guard !adjusting, !closing else { return }
        guard !composing else { refresh(); return }
        guard editor.markedTextRange == nil, !editor.text.isEmpty else { return }
        let text = editor.text ?? ""
        // Keep a single Return live. A multi-character paste or IME commit
        // with embedded command keys belongs in the visible draft first.
        if text.utf8.count > 1 && text.contains(where: { $0.isNewline || $0 == "\t" }) {
            draft += text
            toggleCompose()
            return
        }
        adjusting = true
        let accepted = session.insert(text)
        editor.text = ""
        editor.undoManager?.removeAllActions()
        adjusting = false
        refresh(error: accepted ? nil : "Release modifiers or use Compose.")
    }
    func toggle(_ usage: UInt16) {
        guard !composing, !closing else { return }
        session.modifier(usage)
        refresh()
    }
    func press(_ usage: UInt16) {
        guard !composing, !closing else { return }
        session.press(usage)
        refresh()
    }
    private func refresh(error: String? = nil) {
        guard session.active else { close(); return }
        for (usage, key) in accessory.modifierKeys { key.select(session.modifiers[usage] ?? .off) }
        if shortcuts != session.shortcuts {
            shortcuts = session.shortcuts
            chips.clear()
            for action in shortcuts {
                let button = KeyButton(action.name)
                button.send = { [weak self] in
                    guard let self, !self.closing, !self.composing else { return }
                    _ = self.session.shortcut(action)
                    self.refresh()
                }
                chips.append(button)
            }
            chips.contentOffset = .zero
        }
        send.isHidden = !composing
        expand.isHidden = !composing
        let valid = composing && PhoneTyping.valid(editor.text)
        send.isEnabled = valid && editor.markedTextRange == nil
        chips.isHidden = shortcuts.isEmpty || composing
        var warning = error
        if composing, !editor.text.isEmpty {
            if !valid {
                warning = "Shorten the draft or remove control characters."
            } else if editor.text.contains(where: { $0.isNewline || $0 == "\t" }) {
                warning = "Return or Tab can run commands or move focus."
            }
        }
        self.warning = warning
        sizeForKeyboard()
    }
    private var isWide: Bool {
        guard let size = pad?.bounds.size else { return false }
        return size.width > size.height
    }
    private func sizeForKeyboard() {
        // A landscape IME may leave less than 120 pt. Put the warning in the
        // accessory's idle title slot so expansion never hides the first line.
        compact = isWide && composing
        message.text = warning
        message.isHidden = warning == nil || compact
        let inline = compact ? warning : nil
        accessory.local.text = inline ?? "Compose / Dictate"
        accessory.local.textColor = inline == nil ? .white : UIColor(NearviewStyle.warning)
        let row: CGFloat = composing ? (expanded ? (compact ? 84 : 100) : 52) : chips.isHidden ? 1 : 52
        height.constant = row + (message.isHidden ? 0 : 36)
        backgroundColor = height.constant > 1 ? UIColor(NearviewStyle.canvas) : .clear
        setNeedsLayout()
        pad?.setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if compact != (isWide && composing) { sizeForKeyboard() }
        let safe = window?.safeAreaInsets ?? .zero
        // Leave both floating pills operable when the expanded text view
        // reaches their row. Insets include the capped role label and padding.
        let shared = isWide && frame.minY < safe.top + 62
        let x = safe.left + (shared ? 196 : 6)
        let right = bounds.width - safe.right - (shared ? 116 : 6)
        let w = max(1, right - x)
        let header: CGFloat = message.isHidden ? 0 : 36
        let y = header + 4
        let h = max(1, bounds.height - header - 8)
        message.frame = CGRect(x: x, y: 0, width: w, height: header)
        expand.frame = CGRect(x: x, y: y, width: 44, height: 44)
        let sendWidth = max(64, send.intrinsicContentSize.width)
        send.frame = CGRect(x: right - sendWidth, y: y, width: sendWidth, height: 44)
        chips.frame = CGRect(x: x, y: y, width: w, height: h)
        editor.frame = composing
            ? CGRect(x: x + 48, y: y, width: max(1, w - sendWidth - 52), height: h)
            : CGRect(x: x, y: 0, width: 2, height: 1)
        pad?.keyboardChanged(top: frame.minY)
    }
}

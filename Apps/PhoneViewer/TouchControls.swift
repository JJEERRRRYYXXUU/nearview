import ClientCore
import InputCore
import SwiftUI
import UIKit

enum TouchMode: String, CaseIterable {
    case trackpad = "Trackpad"
    case direct = "Direct touch"
    case inspect = "Zoom & pan"
}
enum TextMode: String, CaseIterable {
    case host = "Host IME"
    case client = "Client text"
}

@MainActor final class PhoneInput: ObservableObject {
    @Published var mode = TouchMode.trackpad
    @Published var textMode = TextMode.host
    @Published private(set) var dragging = false
    @Published private(set) var keys = DeveloperKeys()
    var sticky: Set<UInt16> { keys.sticky }
    @Published private(set) var showDev = false
    @Published var managing = false
    @Published private var optionsVisible = false
    var editingLocally: Bool { managing || optionsVisible }
    func setOptionsVisible(_ visible: Bool) {
        if visible { releaseLocal() }
        optionsVisible = visible
    }
    @Published private(set) var hint = ""
    let library = MacroLibrary()
    private var physical = Set<UInt16>()
    private var inferred = Set<UInt16>()
    private weak var remote: RemoteController?
    func use(_ control: RemoteController?) {
        releaseLocal()
        remote = control
        showDev = false
        managing = false
        mode = .trackpad
        textMode = .host
    }
    func releaseLocal() {
        if dragging { remote?.submit(.button(.primary, false)) }
        for key in physical.union(sticky).sorted() { remote?.submit(.key(key, false)) }
        physical.removeAll()
        if !sticky.isEmpty { keys.clear() }
        if !hint.isEmpty { hint = "" }
        inferred.removeAll()
        if dragging { dragging = false }
    }
    func toggle(_ usb: UInt16) {
        guard !editingLocally else { return }
        _ = keys.toggle(usb, physical: physical, remote: remote)
        hint = ""
    }
    func toggleDev() {
        guard !editingLocally, remote?.interactive == true else { return }
        releaseLocal()
        if mode == .inspect { mode = .trackpad }
        textMode = .host
        showDev.toggle()
    }
    func manageMacros() {
        guard !editingLocally, showDev, remote?.interactive == true else { return }
        releaseLocal()
        managing = true
    }
    func tapKey(_ key: UInt16) {
        guard !editingLocally, !dragging, showDev else { return }
        hint = keys.tap(key, physical: physical, remote: remote) ? "" : "Release held keys first."
    }
    func run(_ macro: DevMacro) {
        guard macro.valid, !editingLocally, !dragging, showDev else { return }
        hint = keys.perform(macro.action, physical: physical, remote: remote) ? "" : "Release held keys first."
    }
    func interrupt() {
        run(DevMacro.defaults[0])
    }
    func key(_ press: UIPress, down: Bool) {
        guard let key = press.key, let usage = UInt16(exactly: key.keyCode.rawValue) else { return }
        handleKey(usage, flags: key.modifierFlags, down: down)
    }
    func handleKey(_ usb: UInt16, flags: UIKeyModifierFlags, down: Bool) {
        guard !editingLocally, remote?.interactive == true, textMode == .host, RemoteAction.validUSB(usb) else {
            return
        }
        if usb >= 224 {
            inferred.remove(usb)
            setKey(usb, down: down)
            return
        }
        if down {
            for (flag, usage) in [
                (UIKeyModifierFlags.control, UInt16(224)), (.shift, 225), (.alternate, 226), (.command, 227),
            ] {
                if flags.contains(flag) {
                    if !physical.contains(usage + 4) && !physical.contains(usage) {
                        inferred.insert(usage)
                        setKey(usage, down: true)
                    }
                } else {
                    inferred.remove(usage)
                    setKey(usage, down: false)
                    setKey(usage + 4, down: false)
                }
            }
        }
        setKey(usb, down: down)
        // Some keyboards only provide a modifier via the flags on a printable press.
        if !down && !physical.contains(where: { $0 < 224 }) {
            for usage in inferred.sorted() { setKey(usage, down: false) }
            inferred.removeAll()
        }
    }
    private func setKey(_ usb: UInt16, down: Bool) {
        let change = down ? physical.insert(usb).inserted : physical.remove(usb) != nil
        if change && !sticky.contains(usb) { remote?.submit(.key(usb, down)) }
    }
    func toggleDrag() {
        guard !editingLocally, let remote, remote.submit(.button(.primary, !dragging)) else { return }
        dragging.toggle()
    }
    func click(secondary: Bool) {
        guard !editingLocally else { return }
        guard !dragging else {
            toggleDrag()
            return
        }
        let which: ButtonID = secondary ? .secondary : .primary
        if remote?.submit(.button(which, true)) == true { remote?.submit(.button(which, false)) }
    }
    func position(_ point: CGPoint, in viewport: Viewport) -> Bool {
        guard !editingLocally, let valid = try? viewport.content(at: point) else { return false }
        return remote?.submit(.absolute(valid)) == true
    }
    func move(_ delta: CGPoint, scroll: Bool) {
        guard !editingLocally else { return }
        remote?.delta(x: delta.x, y: delta.y, scroll: scroll)
    }
    func text(_ text: String) -> Bool {
        guard !editingLocally, !dragging, physical.isEmpty, sticky.isEmpty, textMode == .client,
            RemoteAction.validText(text)
        else {
            return false
        }
        return remote?.submit(.text(text)) == true
    }
}

struct ControlPad: UIViewRepresentable {
    @ObservedObject var input: PhoneInput
    let viewport: Viewport
    func makeUIView(context: Context) -> PadView { PadView(input: input, viewport: viewport) }
    func updateUIView(_ view: PadView, context: Context) {
        view.viewport = viewport
        view.updateResponder()
    }
    static func dismantleUIView(_ view: PadView, coordinator: ()) {
        view.input.releaseLocal()
        view.resignFirstResponder()
    }
    final class PadView: UIView {
        let input: PhoneInput
        var viewport: Viewport
        init(input: PhoneInput, viewport: Viewport) {
            self.input = input
            self.viewport = viewport
            super.init(frame: .zero)
            backgroundColor = .clear
            isMultipleTouchEnabled = true
            isAccessibilityElement = true
            accessibilityLabel = "Remote pointer"
            accessibilityTraits = .button
            accessibilityHint = "Clicks at the current pointer position."
            accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Right click", target: self, selector: #selector(rightClick))
            ]
            let primary = UITapGestureRecognizer(target: self, action: #selector(tap(_:)))
            let secondary = UITapGestureRecognizer(target: self, action: #selector(tap(_:)))
            secondary.numberOfTouchesRequired = 2
            primary.require(toFail: secondary)
            let drag = UIPanGestureRecognizer(target: self, action: #selector(pointerMotion(_:)))
            drag.maximumNumberOfTouches = 1
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(pointerMotion(_:)))
            scroll.minimumNumberOfTouches = 2
            scroll.maximumNumberOfTouches = 2
            for gesture in [primary, secondary, drag, scroll] { addGestureRecognizer(gesture) }
        }
        required init?(coder: NSCoder) { nil }
        override var canBecomeFirstResponder: Bool { input.textMode == .host && !input.editingLocally }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateResponder()
        }
        func updateResponder() {
            if window != nil && canBecomeFirstResponder && !isFirstResponder { becomeFirstResponder() }
            if !canBecomeFirstResponder && isFirstResponder { resignFirstResponder() }
        }
        override func accessibilityActivate() -> Bool {
            guard window != nil, !input.editingLocally else { return false }
            input.click(secondary: false)
            return true
        }
        @objc private func rightClick() -> Bool {
            guard window != nil, !input.editingLocally, !input.dragging else { return false }
            input.click(secondary: true)
            return true
        }
        @objc private func tap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended else { return }
            if input.mode == .direct && !input.position(gesture.location(in: self), in: viewport) { return }
            input.click(secondary: gesture.numberOfTouchesRequired == 2)
        }
        @objc private func pointerMotion(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .cancelled || gesture.state == .failed {
                input.releaseLocal()
                return
            }
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            if gesture.minimumNumberOfTouches == 2 {
                input.move(delta, scroll: true)
            } else if input.mode == .direct {
                _ = input.position(gesture.location(in: self), in: viewport)
            } else {
                input.move(delta, scroll: false)
            }
        }
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses { input.key(press, down: true) }
        }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses { input.key(press, down: false) }
        }
        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { input.releaseLocal() }
    }
}

struct InputTools: View {
    @ObservedObject var input: PhoneInput
    @State private var draft = ""
    private let keys: [(String, UInt16)] = [("Ctrl", 224), ("Shift", 225), ("Opt", 226), ("Cmd", 227)]

    private func menuLabel(_ name: String) -> some View {
        HStack(spacing: 4) {
            Text(name)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
        }.frame(minHeight: 44).contentShape(Rectangle())
    }
    private var modes: some View {
        HStack(spacing: 16) {
            Menu {
                ForEach(TouchMode.allCases, id: \.self) { mode in
                    Button(mode.rawValue) {
                        input.releaseLocal()
                        input.mode = mode
                    }
                }
            } label: {
                menuLabel(input.mode.rawValue)
            }
            Menu {
                ForEach(TextMode.allCases, id: \.self) { mode in
                    Button(mode.rawValue) {
                        input.releaseLocal()
                        draft = ""
                        input.textMode = mode
                    }
                }
            } label: {
                menuLabel(input.textMode.rawValue)
            }
        }
    }
    @ViewBuilder private var pointer: some View {
        if input.mode != .inspect {
            HStack(spacing: 12) {
                Button(action: input.toggleDrag) {
                    Text(input.dragging ? "Drop" : "Drag")
                        .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                }.tint(input.dragging ? Color.nearviewControl : Color.nearviewAction)
                Button { input.click(secondary: true) } label: {
                    Text("Right click").frame(minHeight: 44).contentShape(.rect)
                }.disabled(input.dragging)
            }
        }
    }
    @ViewBuilder private var modifiers: some View {
        if input.mode != .inspect && input.textMode == .host {
            HStack(spacing: 10) {
                ForEach(keys, id: \.1) { name, usb in
                    let held = input.sticky.contains(usb)
                    Button {
                        input.toggle(usb)
                    } label: {
                        Text(name).frame(minWidth: 52, minHeight: 44)
                            .foregroundStyle(held ? Color.white : Color.primary)
                            .background(
                                held ? Color.nearviewSelected : Color(uiColor: .tertiarySystemFill),
                                in: RoundedRectangle(cornerRadius: 10))
                    }.modifier(ModifierKeyAccessibility(code: usb, name: name, held: held))
                }
            }
        }
    }
    var body: some View {
        VStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) {
                    modes
                    pointer
                    modifiers
                }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 0) {
                    HStack(spacing: 14) {
                        modes
                        pointer
                    }
                    modifiers
                }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 0) {
                    modes
                    pointer
                    modifiers
                }
            }.font(.subheadline.weight(.medium))
            if input.textMode == .client {
                HStack {
                    TextField("Type locally, then send", text: $draft).textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .accessibilityLabel("Text for the host")
                    Button {
                        if input.text(draft) { draft = "" }
                    } label: {
                        Text("Send").frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                    }.disabled(input.dragging || !RemoteAction.validText(draft))
                }
            }
        }.padding(.horizontal, 12).padding(.vertical, 4).frame(maxWidth: .infinity).background(Color(uiColor: .systemBackground))
    }
}

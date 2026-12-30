import ClientCore
import InputCore
import SharedProtocol
import SwiftUI
import UIKit

enum TouchMode: String, CaseIterable {
    case trackpad = "Trackpad"
    case direct = "Touch"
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
    @Published var choosingKeyboard = false
    var editingLocally: Bool { managing || optionsVisible || choosingKeyboard }
    func setOptionsVisible(_ visible: Bool) {
        if visible { releaseLocal() }
        optionsVisible = visible
    }
    @Published private(set) var hint = ""
    let library = MacroLibrary()
    private let held = MobileHeld()
    private var physical = Set<UInt16>()
    private var inferred = Set<UInt16>()
    private weak var remote: RemoteController?
    weak var pad: ControlPad.PadView?
    var pointerFPS: () -> Int = { 60 }
    var lastEvent: UInt64 { remote?.lastEvent ?? 0 }
    var currentCursor: CursorSample? { remote?.cursor }
    func sendPosition(_ point: ContentPoint) { remote?.submit(.absolute(point)) }
    func reconcile(_ sample: CursorSample) { pad?.reconcile(sample) }
    // Remember only the layout inside this connection attempt. Input,
    // editing, text entry and clipboard consent are never restored.
    private var layout: (dev: Bool, mode: TouchMode)?
    func forgetLayout() { layout = nil }
    func use(_ control: RemoteController?) {
        pad?.clearPointer()
        if remote != nil { layout = (showDev, mode) }
        releaseLocal()
        remote = control
        showDev = control == nil ? false : layout?.dev ?? false
        managing = false
        choosingKeyboard = false
        mode = control == nil ? .trackpad : layout?.mode ?? .trackpad
        textMode = .host
    }
    func releaseLocal() {
        pad?.flush()
        for action in held.release() { remote?.submit(action) }
        physical.removeAll()
        if !sticky.isEmpty { keys.clear() }
        if !hint.isEmpty { hint = "" }
        inferred.removeAll()
        if dragging { dragging = false }
    }
    func toggle(_ usb: UInt16) {
        pad?.flush()
        guard !editingLocally else { return }
        let down = !sticky.contains(usb)
        if !physical.contains(usb) && !held.change(Int32(usb), down: down) { return }
        if !keys.toggle(usb, physical: physical, remote: remote) { releaseLocal() }
        hint = ""
    }
    func toggleDev() {
        guard !editingLocally, remote?.interactive == true else { return }
        releaseLocal()
        textMode = .host
        showDev.toggle()
    }
    func manageMacros() {
        guard !editingLocally, showDev, remote?.interactive == true else { return }
        releaseLocal()
        managing = true
    }
    func tapKey(_ key: UInt16) {
        pad?.flush()
        guard !editingLocally, !dragging, showDev else { return }
        hint = keys.tap(key, physical: physical, remote: remote) ? "" : "Release held keys first."
    }
    func run(_ macro: DevMacro) {
        pad?.flush()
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
        pad?.flush()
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
        guard physical.contains(usb) != down else { return }
        if !sticky.contains(usb) {
            guard held.change(Int32(usb), down: down) else { return }
            guard remote?.submit(.key(usb, down)) == true else { releaseLocal(); return }
        }
        if down { physical.insert(usb) } else { physical.remove(usb) }
    }
    func toggleDrag() {
        pad?.flush()
        guard !editingLocally, let remote, remote.interactive, held.change(-1, down: !dragging) else { return }
        guard remote.submit(.button(.primary, !dragging)) else { releaseLocal(); return }
        dragging.toggle()
    }
    func click(secondary: Bool) {
        pad?.flush()
        guard !editingLocally else { return }
        guard !dragging else {
            toggleDrag()
            return
        }
        let which: ButtonID = secondary ? .secondary : .primary
        _ = remote?.sequence([.button(which, true), .button(which, false)])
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
        pad?.flush()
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
    let interactive: Bool
    let logicalWidth: Int
    let update: (Viewport) -> Void
    func makeUIView(context: Context) -> PadView { PadView(input: input, viewport: viewport) }
    func updateUIView(_ view: PadView, context: Context) {
        let mode: MobileGesture.Mode = !interactive || input.editingLocally ? .inspect
            : input.mode == .direct ? .touch : .trackpad
        let changed = view.mode != mode || view.viewport.geometry.generation != viewport.geometry.generation
        if changed || view.viewport.size != viewport.size { view.cancel() }
        input.pad = view
        view.mode = mode
        view.viewport = viewport
        view.logicalWidth = logicalWidth
        if changed {
            view.clearPointer()
            if let sample = input.currentCursor { view.reconcile(sample) }
        }
        view.update = update
        view.paint()
        view.isAccessibilityElement = interactive
        view.updateResponder()
    }
    static func dismantleUIView(_ view: PadView, coordinator: ()) {
        view.detach()
        view.input.releaseLocal()
        _ = view.resignFirstResponder()
    }
    final class PadView: UIView {
        let input: PhoneInput
        var viewport: Viewport
        var logicalWidth = 0
        var mode = MobileGesture.Mode.inspect
        var update: ((Viewport) -> Void)?
        private var contacts = Set<UITouch>()
        private var gesture = MobileGesture()
        private var ownsDrag = false
        private final class FrameTarget: NSObject {
            weak var pad: PadView?
            @objc func tick(_ link: CADisplayLink) { pad?.display(link) }
        }
        private var frames = PointerFrames()
        private var cursor: TrackpadCursor
        private var lastMove: UInt64 = 0
        private var clock: CADisplayLink?
        private let marker = CAShapeLayer()

        private func wake() {
            guard window != nil else { return }
            if clock == nil {
                let target = FrameTarget()
                target.pad = self
                let link = CADisplayLink(target: target, selector: #selector(FrameTarget.tick(_:)))
                link.add(to: .main, forMode: .common)
                clock = link
            }
            let hz = Float(min(input.pointerFPS(), window?.windowScene?.screen.maximumFramesPerSecond ?? 60))
            clock?.preferredFrameRateRange = CAFrameRateRange(minimum: min(30, hz), maximum: hz, preferred: hz)
            clock?.isPaused = false
        }
        private func display(_ link: CADisplayLink) {
            flush(edge: false, at: UInt64(link.targetTimestamp * 1e9))
            cursor.step(reduceMotion: UIAccessibility.isReduceMotionEnabled)
            paint()
            link.isPaused = !frames.pending && !cursor.correcting
        }
        func flush(edge: Bool = true, at now: UInt64 = Mono.ns) {
            guard mode != .inspect, let action = frames.take(at: now, fps: input.pointerFPS(), edge: edge) else { return }
            switch action {
            case .absolute(let point): input.sendPosition(point)
            case .relative(let delta): input.move(delta, scroll: false)
            }
            lastMove = input.lastEvent
        }
        func reconcile(_ sample: CursorSample) {
            guard mode == .trackpad else { return }
            cursor.reconcile(sample, generation: viewport.geometry.generation, lastMove: lastMove, pending: frames.pending)
            paint()
            if cursor.correcting { wake() }
        }
        func clearPointer() {
            frames = PointerFrames()
            cursor = TrackpadCursor(generation: viewport.geometry.generation)
            lastMove = 0
            clock?.isPaused = true
            paint()
        }
        func paint() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if mode == .trackpad, let p = cursor.local(in: viewport), bounds.contains(p) {
                marker.position = p
                marker.isHidden = false
            } else { marker.isHidden = true }
            CATransaction.commit()
        }
        func detach() {
            clock?.invalidate()
            clock = nil
            clearPointer()
            if input.pad === self { input.pad = nil }
        }
        init(input: PhoneInput, viewport: Viewport) {
            self.input = input
            self.viewport = viewport
            cursor = TrackpadCursor(generation: viewport.geometry.generation)
            super.init(frame: .zero)
            backgroundColor = .clear
            clipsToBounds = true
            marker.bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
            marker.path = UIBezierPath(ovalIn: marker.bounds.insetBy(dx: 3, dy: 3)).cgPath
            marker.lineWidth = 2.5
            marker.strokeColor = UIColor.white.cgColor
            marker.fillColor = UIColor.black.withAlphaComponent(0.82).cgColor
            marker.shadowColor = UIColor.black.cgColor
            marker.shadowRadius = 1.5
            marker.shadowOpacity = 0.9
            marker.shadowOffset = .zero
            marker.isHidden = true
            layer.addSublayer(marker)
            isMultipleTouchEnabled = true
            isAccessibilityElement = true
            accessibilityLabel = "Remote pointer"
            accessibilityTraits = .button
            accessibilityHint = "Clicks at the current pointer position."
            accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Right click", target: self, selector: #selector(rightClick))
            ]
        }
        required init?(coder: NSCoder) { nil }
        override var canBecomeFirstResponder: Bool { mode != .inspect && input.textMode == .host && !input.editingLocally }
        override func layoutSubviews() {
            super.layoutSubviews()
            paint()
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            marker.contentsScale = traitCollection.displayScale
            if window == nil { clock?.invalidate(); clock = nil }
            if window != nil && (frames.pending || cursor.correcting) { wake() }
            updateResponder()
        }
        func updateResponder() {
            if window != nil && canBecomeFirstResponder && !isFirstResponder { becomeFirstResponder() }
            if !canBecomeFirstResponder && isFirstResponder { _ = resignFirstResponder() }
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
        private func apply(_ actions: [MobileGesture.Action]) {
            for action in actions {
                switch action {
                case .pan(let factor, let focus, let offset):
                    if let next = try? viewport.adjusted(factor: factor, focus: focus, translation: offset) {
                        viewport = next
                        update?(next)
                    }
                case .absolute(let point):
                    if let target = try? viewport.content(at: point) {
                        frames.position(target)
                        wake()
                    }
                case .click(let point, let secondary):
                    flush()
                    if mode == .touch && !input.position(point, in: viewport) { continue }
                    input.click(secondary: secondary)
                case .move(let delta, let elapsed):
                    if let scaled = try? viewport.trackpad(delta, elapsedMS: elapsed, logicalWidth: logicalWidth) {
                        frames.move(scaled)
                        cursor.move(scaled, logicalWidth: logicalWidth,
                                    logicalHeight: logicalWidth * viewport.geometry.height / max(viewport.geometry.width, 1))
                        paint()
                        wake()
                    }
                case .scroll(let delta):
                    flush()
                    input.move(delta, scroll: true)
                case .drag(let down):
                    if down && !input.dragging {
                        input.toggleDrag()
                        ownsDrag = input.dragging
                    } else if !down && ownsDrag {
                        ownsDrag = false
                        if input.dragging { input.toggleDrag() }
                    }
                }
            }
        }
        private var points: [CGPoint] { contacts.map { $0.location(in: self) } }
        func cancel() {
            flush()
            contacts.removeAll()
            apply(gesture.cancel())
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            contacts.formUnion(touches)
            apply(gesture.begin(points, time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime, mode: mode))
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            apply(gesture.move(points, time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime))
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            flush()
            apply(gesture.end(time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime))
            contacts.subtract(touches)
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancel() }
        override func resignFirstResponder() -> Bool {
            cancel()
            input.releaseLocal()
            return super.resignFirstResponder()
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
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var input: PhoneInput
    let singleRow: Bool
    @State private var draft = ""
    @FocusState private var typing: Bool
    private let keys: [(String, UInt16)] = [("Ctrl", 224), ("Shift", 225), ("Opt", 226), ("Cmd", 227)]

    private var pointerMode: some View {
        Button {
            input.releaseLocal()
            input.mode = input.mode == .trackpad ? .direct : .trackpad
        } label: {
            Text(input.mode.rawValue).fixedSize().frame(minWidth: 44, minHeight: 44).contentShape(.rect)
        }.accessibilityLabel("Pointer mode").accessibilityValue(input.mode.rawValue)
            .accessibilityHint(input.mode == .trackpad ? "Switch to direct touch" : "Switch to trackpad")
    }
    private var keyboard: some View {
        Button {
            input.releaseLocal()
            typing = false
            input.choosingKeyboard = true
        } label: {
            HStack(spacing: 4) {
                if input.textMode == .client { Image(systemName: "keyboard") }
                else { Text(input.textMode.rawValue) }
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }.frame(minWidth: 44, minHeight: 44).contentShape(.rect)
        }
        .accessibilityLabel("Keyboard input")
        .accessibilityValue(input.textMode.rawValue)
        .accessibilityHint("Choose Host IME or Client text. Releases held input.")
    }
    private var modes: some View {
        HStack(spacing: 16) {
            pointerMode
            keyboard
        }
    }
    @ViewBuilder private var pointer: some View {
        Group {
            HStack(spacing: 12) {
                Button(action: input.toggleDrag) {
                    Text(input.dragging ? "Drop" : "Drag").fixedSize()
                        .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                }.tint(input.dragging ? Color.nearviewControl : Color.nearviewAction)
                Button { input.click(secondary: true) } label: {
                    Text("Right click").fixedSize().frame(minHeight: 44).contentShape(.rect)
                }.disabled(input.dragging)
            }
        }
    }
    @ViewBuilder private var modifiers: some View {
        if input.textMode == .host {
            HStack(spacing: 10) {
                ForEach(keys, id: \.1) { name, usb in
                    let held = input.sticky.contains(usb)
                    Button {
                        input.toggle(usb)
                    } label: {
                        Text(name).fixedSize().frame(minWidth: 52, minHeight: 44)
                            .foregroundStyle(held ? Color.white : Color.primary)
                            .background(
                                held ? Color.nearviewSelected : Color(uiColor: .tertiarySystemFill),
                                in: RoundedRectangle(cornerRadius: 10))
                    }.modifier(ModifierKeyAccessibility(code: usb, name: name, held: held))
                }
            }
        }
    }
    private var composer: some View {
        HStack {
            TextField("Type locally, then send", text: $draft).textFieldStyle(.roundedBorder)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .accessibilityLabel("Text for the host").focused($typing)
            Button {
                if input.text(draft) { draft = "" }
            } label: {
                Text("Send").frame(minWidth: 44, minHeight: 44).contentShape(.rect)
            }.disabled(input.dragging || !RemoteAction.validText(draft))
        }
    }
    // AnyLayout keeps the actual text field and first responder alive as
    // the software keyboard removes the margin for a second row.
    private var localText: some View {
        let layout = singleRow ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 4))
        return ScrollView(.horizontal, showsIndicators: true) {
            layout {
                HStack(spacing: 8) {
                    keyboard
                    composer.frame(width: 280).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 16) {
                    pointerMode
                    pointer
                }
            }.fixedSize()
        }.fixedSize(horizontal: false, vertical: true)
    }
    var body: some View {
        VStack(spacing: 4) {
            Group {
                if input.textMode == .client {
                    localText
                } else if singleRow {
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(spacing: 18) {
                            modes
                            pointer
                            modifiers
                        }.fixedSize()
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } else if typeSize >= .xxLarge {
                    VStack(spacing: 0) {
                        modes
                        pointer
                        modifiers
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 18) {
                            modes
                            pointer
                            modifiers
                        }.fixedSize()
                        VStack(spacing: 0) {
                            HStack(spacing: 14) {
                                modes
                                pointer
                            }
                            modifiers
                        }.fixedSize()
                        VStack(spacing: 0) {
                            modes
                            pointer
                            modifiers
                        }
                    }
                }
            }.font(.subheadline.weight(.medium))
        }.padding(.horizontal, singleRow ? 0 : 12)
            .padding(.vertical, singleRow ? 0 : 4)
            .frame(maxWidth: .infinity).background(Color(uiColor: .systemBackground))
            // The system keyboard can obscure a menu anchored to this row.
            // Let the system present the choices separately from the bar.
            .confirmationDialog("Keyboard input", isPresented: $input.choosingKeyboard, titleVisibility: .visible) {
                ForEach(TextMode.allCases, id: \.self) { mode in
                    Button(mode.rawValue) {
                        draft = ""
                        input.textMode = mode
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
    }
}

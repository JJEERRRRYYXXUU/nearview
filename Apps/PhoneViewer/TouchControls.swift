import ClientCore
import InputCore
import SharedProtocol
import SwiftUI
import UIKit

enum TouchMode: String, CaseIterable {
    case trackpad = "Trackpad"
    case direct = "Touch"
}
/// Shared by SwiftUI's dock and the native keyboard layout guide.
struct PhoneDockLayout {
    let stacked: Bool
    init(width: CGFloat, large: Bool) {
        stacked = width < 354 || (width < 550 && large)
    }
    var height: CGFloat { stacked ? 116 : 62 }
}

/// The pointer is animated by Core Animation, outside SwiftUI. Invalidate
/// only the floating controls and only when crossing the measured boundary.
@MainActor final class PhoneDock: ObservableObject {
    @Published private(set) var dimmed = false
    private var proximity = DockProximity()
    private(set) var frame = CGRect.zero
    private var cursor: CGPoint?
    private var enabled = false
    private var pending = false

    func configure(frame: CGRect, enabled: Bool) {
        self.frame = frame
        self.enabled = enabled
        update()
    }
    func track(_ point: CGPoint?) {
        guard point != cursor else { return }
        cursor = point
        update()
    }
    func restore() {
        proximity.restore()
        if dimmed { dimmed = false }
    }
    private func update() {
        proximity.update(cursor: cursor, frame: frame, enabled: enabled)
        guard dimmed != proximity.dimmed, !pending else { return }
        pending = true
        // A resize can paint during updateUIView. Resolve the latest position
        // after layout and before the next input event, never a stale sample.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            if self.dimmed != self.proximity.dimmed { self.dimmed = self.proximity.dimmed }
        }
    }
}

@MainActor final class PhoneInput: ObservableObject {
    let dock = PhoneDock()
    @Published var mode = TouchMode.trackpad
    @Published var collapsed = false
    @Published fileprivate(set) var keyboardOpen = false
    @Published private(set) var typingControlsTop: CGFloat?
    private var nextControlsTop: CGFloat?
    private var queuedLayout = false

    func positionTypingControls(at top: CGFloat?) {
        nextControlsTop = top
        guard !queuedLayout, top != typingControlsTop else { return }
        queuedLayout = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queuedLayout = false
            let value = self.keyboardOpen ? self.nextControlsTop : nil
            if value != self.typingControlsTop { self.typingControlsTop = value }
        }
    }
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
    private let held = MobileHeld()
    private var physical = Set<UInt16>()
    private var pointerButtons = [ButtonID]()
    private var pointerLease: RemoteController.Lease?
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
    func forgetLayout() { layout = nil; collapsed = false }
    func use(_ control: RemoteController?) {
        pad?.clearPointer()
        if remote != nil { layout = (showDev, mode) }
        releaseLocal()
        remote = control
        showDev = control == nil ? false : layout?.dev ?? false
        managing = false
        mode = control == nil ? .trackpad : layout?.mode ?? .trackpad
    }
    var lease: RemoteController.Lease? { remote?.lease }
    var gesturePlatform: String? { remote?.trackpadPlatform }
    func sendGesture(_ data: Data, expected: RemoteController.Lease) -> Bool {
        guard !editingLocally, let remote, remote.lease == expected else { return false }
        return remote.trackpad(data, expected: expected)
    }
    func openKeyboard() {
        guard !editingLocally, !keyboardOpen, let remote, let session = TypingSession(remote), let pad else { return }
        pad.commitFieldTap()
        releasePhysicalKeys()
        showDev = false
        pad.openKeyboard(session)
    }
    func toggleKeyboard() {
        pad?.cancelTrackpad()
        if keyboardOpen { pad?.dismissKeyboard() } else { openKeyboard() }
    }
    func releaseLocal() {
        pad?.endKeyboard()
        releasePhysicalKeys()
    }
    private func releasePhysicalKeys() {
        pad?.cancelTrackpad()
        pad?.cancelTap()
        pad?.flush()
        for action in held.release() { remote?.submit(action) }
        pointerButtons.removeAll()
        pointerLease = nil
        physical.removeAll()
        if !sticky.isEmpty { keys.clear() }
        if !hint.isEmpty { hint = "" }
        inferred.removeAll()
        if dragging { dragging = false }
    }
    func toggle(_ usb: UInt16) {
        pad?.cancelTrackpad()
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
        showDev.toggle()
    }
    func manageMacros() {
        guard !editingLocally, showDev, remote?.interactive == true else { return }
        releaseLocal()
        managing = true
    }
    func tapKey(_ key: UInt16) {
        pad?.cancelTrackpad()
        pad?.flush()
        guard !editingLocally, !dragging, !deviceDragging, showDev else { return }
        hint = keys.tap(key, physical: physical, remote: remote) ? "" : "Release held keys first."
    }
    func run(_ macro: DevMacro) {
        pad?.cancelTrackpad()
        pad?.flush()
        guard macro.valid, !editingLocally, !dragging, !deviceDragging, showDev else { return }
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
        pad?.cancelTrackpad()
        pad?.flush()
        guard !editingLocally, remote?.interactive == true, !keyboardOpen, RemoteAction.validUSB(usb) else {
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
    /// Native mouse and Pencil are absolute, regardless of the finger
    /// gesture mode. Never let a held button end under a replacement lease.
    func deviceButtons(mask: Int, at target: ContentPoint?, expected: RemoteController.Lease) {
        guard !editingLocally, !keyboardOpen, let remote, remote.lease == expected else { return }
        if let owner = pointerLease, owner != expected { return }
        var actions = [RemoteAction]()
        for button in pointerButtons.reversed() where mask & (1 << (button.rawValue - 1)) == 0 {
            if held.change(button.ledgerCode, down: false) { actions.append(.button(button, false)) }
            pointerButtons.removeAll { $0 == button }
        }
        if let target {
            actions.insert(.absolute(target), at: 0)
            for button: ButtonID in [.primary, .secondary, .middle] {
                guard mask & (1 << (button.rawValue - 1)) != 0,
                      button != .middle || remote.supportsMiddleButton,
                      held.change(button.ledgerCode, down: true) else { continue }
                pointerButtons.append(button)
                actions.append(.button(button, true))
            }
        }
        pointerLease = pointerButtons.isEmpty ? nil : expected
        if !actions.isEmpty && !remote.sequence(actions, expected: expected) { releaseLocal() }
    }
    func releaseDeviceButtons() {
        guard let owner = pointerLease else { return }
        deviceButtons(mask: 0, at: nil, expected: owner)
    }
    var deviceDragging: Bool { !pointerButtons.isEmpty }
    func toggleDrag() {
        pad?.cancelTrackpad()
        pad?.flush()
        guard !editingLocally, !keyboardOpen, !deviceDragging, let remote, remote.interactive, held.change(-1, down: !dragging) else { return }
        guard remote.submit(.button(.primary, !dragging)) else { releaseLocal(); return }
        dragging.toggle()
    }
    func click(secondary: Bool) {
        pad?.cancelTrackpad()
        pad?.flush()
        guard !editingLocally, !deviceDragging else { return }
        guard !dragging else {
            toggleDrag()
            return
        }
        let which: ButtonID = secondary ? .secondary : .primary
        _ = remote?.sequence([.button(which, true), .button(which, false)])
    }
    func click(at point: ContentPoint?, secondary: Bool, expected: RemoteController.Lease) {
        guard !editingLocally, let remote, remote.lease == expected else { return }
        pad?.flush()
        let which: ButtonID = secondary ? .secondary : .primary
        var actions: [RemoteAction] = point.map { [.absolute($0)] } ?? []
        actions += dragging ? [.button(.primary, false)] : [.button(which, true), .button(which, false)]
        guard remote.sequence(actions, expected: expected) else { releaseLocal(); return }
        if dragging {
            _ = held.change(-1, down: false)
            dragging = false
        }
    }
    func position(_ point: CGPoint, in viewport: Viewport) -> Bool {
        guard !editingLocally, let valid = try? viewport.content(at: point) else { return false }
        return remote?.submit(.absolute(valid)) == true
    }
    func move(_ delta: CGPoint, scroll: Bool) {
        guard !editingLocally else { return }
        remote?.delta(x: delta.x, y: delta.y, scroll: scroll)
    }
}

struct ControlPad: UIViewRepresentable {
    @ObservedObject var input: PhoneInput
    let viewport: Viewport
    let interactive: Bool
    let logicalWidth: Int
    let toggleChrome: () -> Void
    let update: (Viewport) -> Void
    func makeUIView(context: Context) -> PadView { PadView(input: input, viewport: viewport) }
    func updateUIView(_ view: PadView, context: Context) {
        let mode: MobileGesture.Mode = !interactive || input.editingLocally ? .inspect
            : input.mode == .direct ? .touch : .trackpad
        let changed = view.mode != mode || view.viewport.geometry.generation != viewport.geometry.generation
        let resized = view.viewport.size != viewport.size
        if changed || resized { view.cancel() }
        if resized || view.viewport.zoom != viewport.zoom { view.resetTravel() }
        input.pad = view
        view.mode = mode
        view.viewport = viewport
        view.logicalWidth = logicalWidth
        if changed {
            view.clearPointer()
            if let sample = input.currentCursor { view.reconcile(sample) }
        }
        view.toggleChrome = toggleChrome
        view.update = update
        if resized { view.setNeedsLayout() }
        view.paint()
        view.isAccessibilityElement = interactive && !input.keyboardOpen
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
        var toggleChrome: (() -> Void)?
        private var keyboard: TypingDock?
        // PadView is the single owner of responder changes. A user reversal can
        // reclaim an empty live proxy until the next frame has been presented.
        // Authority changes never go through this reversible handoff.
        private var retiring: TypingDock?
        private var retirementFrame: CFTimeInterval?
        private var parked: TypingDock?
        private var waitingForHide: Task<Void, Never>?

        private func cancelHandoff() {
            waitingForHide?.cancel()
            waitingForHide = nil
        }
        @objc private func keyboardDidHide() {
            guard waitingForHide != nil else { return }
            cancelHandoff()
            updateResponder()
        }
        private func waitForKeyboardHide() {
            cancelHandoff()
            // A physical keyboard or interrupted scene may not post didHide.
            // This fallback only restores physical keys, never delays an open.
            waitingForHide = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.keyboardDidHide()
            }
        }
        private var unobscured: Viewport?
        private var targetPan: CGSize?
        private var lastTick: CFTimeInterval?
        private var focusPoint: ContentPoint?
        private var keyboardTop: CGFloat?
        private var following = false
        private var density: CGFloat { window?.windowScene?.screen.scale ?? traitCollection.displayScale }
        private var delayedTap: (point: CGPoint, secondary: Bool, task: Task<Void, Never>, commit: () -> Void)?
        private func setViewport(_ next: Viewport) {
            viewport = next
            update?(next)
            paint()
        }
        func openKeyboard(_ session: TypingSession) {
            guard keyboard == nil, window != nil, session.active else { session.close(); return }
            cancel()
            following = false
            targetPan = nil
            // Reopening during restoration must keep the original resting
            // pan, not an intermediate frame of the outgoing animation.
            if unobscured == nil { unobscured = viewport }
            cancelHandoff()
            input.keyboardOpen = true
            if let dock = retiring, dock.canResume {
                retiring = nil
                retirementFrame = nil
                keyboard = dock
                dock.resume(session)
                return
            }
            finishRetirement()
            if let dock = parked {
                parked = nil
                keyboard = dock
                // Restore first responder while its delegate and input lease
                // are detached. Reject anything the system inserted meanwhile.
                if dock.refocus() {
                    dock.resume(session)
                    return
                }
                dock.retire()
                keyboard = nil
            }
            guard window != nil, session.active, input.keyboardOpen else {
                session.close()
                input.keyboardOpen = false
                return
            }
            let dock = TypingDock(pad: self, session: session)
            keyboard = dock
            dock.present()
        }
        func dismissKeyboard() { keyboard?.close(reversible: true) }
        func endKeyboard() {
            cancelHandoff()
            keyboard?.close()
            finishRetirement()
            parked?.retire()
            parked = nil
        }
        private func finishRetirement(keep: Bool = false) {
            guard let dock = retiring else { return }
            if keep && dock.canResume {
                // Never insert a pad.becomeFirstResponder() into a system
                // keyboard dismissal. It competes with an immediate reopen.
                waitForKeyboardHide()
                parked = dock
                dock.retire(keep: true)
            } else { dock.retire() }
            retiring = nil
            retirementFrame = nil
        }
        func keyboardClosed(_ dock: TypingDock, reversible: Bool) {
            guard keyboard === dock else { return }
            keyboard = nil
            retiring = dock
            if reversible, window != nil { wake() } else { finishRetirement() }
            keyboardTop = nil
            if let base = unobscured, base.size == viewport.size {
                moveTo(base.pan)
            }
            if targetPan == nil { unobscured = nil }
            input.keyboardOpen = false
            input.positionTypingControls(at: nil)
        }
        func resetTravel() {
            following = false
            targetPan = nil
            lastTick = nil
            keyboardTop = nil
            unobscured = nil
        }
        private var focus: ContentPoint? {
            if !nativePointerVisible, mode == .trackpad, let point = cursor.point { return point }
            if let focusPoint { return focusPoint }
            if let sample = input.currentCursor {
                return try? ContentPoint(x: sample.x, y: sample.y, generation: viewport.geometry.generation)
            }
            return try? viewport.content(at: CGPoint(x: bounds.midX, y: bounds.midY))
        }
        func keyboardChanged(top: CGFloat, force: Bool = false) {
            guard keyboard != nil, top > 0, bounds.height > top, bounds.size == viewport.size,
                  force || keyboardTop != top, let point = focus else { return }
            keyboardTop = top
            if unobscured == nil { unobscured = viewport }
            guard let base = unobscured, let target = try? base.avoidingKeyboard(
                insetPixels: (bounds.height - top) * density, density: density, focus: point) else { return }
            moveTo(target.pan)
        }
        private func moveTo(_ pan: CGSize) {
            targetPan = pan == viewport.pan ? nil : pan
            if targetPan != nil { wake() }
        }
        private func followCursor() {
            guard mode == .trackpad, let point = cursor.point else { return }
            if let top = keyboardTop {
                keyboardChanged(top: top, force: true)
            } else if viewport.zoom > 1, let next = try? viewport.following(point) {
                unobscured = nil
                moveTo(next.pan)
            }
        }
        private func stepPan(_ link: CADisplayLink) {
            guard let pan = targetPan else { lastTick = nil; return }
            let elapsed = link.targetTimestamp - (lastTick ?? link.timestamp)
            lastTick = link.targetTimestamp
            guard let next = try? viewport.advancing(to: pan, elapsedMS: max(1, elapsed * 1000),
                                                     density: density, reduceMotion: UIAccessibility.isReduceMotionEnabled)
            else { targetPan = nil; return }
            if next.pan == pan {
                targetPan = nil
                lastTick = nil
                if keyboard == nil { unobscured = nil }
            }
            setViewport(next)
        }
        private weak var pointingTouch: UITouch?
        private var nativePointerVisible = false
        private var deviceScroll = false
        private var contacts = Set<UITouch>()
        private var lifted = [CGPoint]()
        // Touch, inspection and older hosts retain the original local
        // zoom recognizer. Exactly one path owns any group of contacts.
        private var gesture = MobileGesture()
        private let precision = TrackpadContacts()
        private var padLease: RemoteController.Lease?
        private var preferences = TrackpadPreferences()
        private var precisionActive = false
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
            if precision.needsFrame { applyTrackpad(precision.frame(time: link.timestamp)) }
            flush(edge: false, at: UInt64(link.targetTimestamp * 1e9))
            let wasCorrecting = cursor.correcting
            cursor.step(reduceMotion: UIAccessibility.isReduceMotionEnabled)
            if wasCorrecting && following { followCursor() }
            stepPan(link)
            if retiring != nil {
                if let barrier = retirementFrame {
                    if link.targetTimestamp > barrier {
                        finishRetirement(keep: true)
                        updateResponder()
                    }
                } else {
                    retirementFrame = link.targetTimestamp
                }
            }
            paint()
            link.isPaused = !precision.needsFrame && !frames.pending && !cursor.correcting && targetPan == nil && retiring == nil
        }
        func flush(edge: Bool = true, at now: UInt64 = Mono.ns) {
            if let padLease, padLease != input.lease {
                frames = PointerFrames()
                return
            }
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
            nativePointerVisible = false
            lastMove = 0
            following = false
            focusPoint = nil
            if targetPan == nil && retiring == nil { clock?.isPaused = true }
            paint()
        }
        func paint() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if !nativePointerVisible, mode == .trackpad, let p = cursor.marker(in: viewport, radius: 9, following: following) {
                marker.position = p
                marker.isHidden = false
                input.dock.track(convert(p, to: window))
            } else {
                marker.isHidden = true
                input.dock.track(nil)
            }
            CATransaction.commit()
        }
        func detach() {
            cancel()
            endKeyboard()
            resetTravel()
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
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidHide),
                                                   name: UIResponder.keyboardDidHideNotification, object: nil)
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
            addGestureRecognizer(hover)
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
            // No finger pans or button drags. UIKit supplies indirect wheels
            // and trackpad scroll gestures without any direct touches.
            scroll.allowedTouchTypes = []
            scroll.allowedScrollTypesMask = .all
            scroll.cancelsTouchesInView = false
            addGestureRecognizer(scroll)
            NotificationCenter.default.addObserver(self, selector: #selector(lostKeyWindow(_:)),
                                                   name: UIWindow.didResignKeyNotification, object: nil)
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
        override var canBecomeFirstResponder: Bool {
            mode != .inspect && keyboard == nil && retiring == nil && waitingForHide == nil &&
                !input.keyboardOpen && !input.editingLocally
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            keyboard?.layoutGuideMoved()
            paint()
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            marker.contentsScale = traitCollection.displayScale
            if window == nil { endKeyboard(); cancel(); clock?.invalidate(); clock = nil }
            if window != nil && (frames.pending || cursor.correcting) { wake() }
            updateResponder()
        }
        func updateResponder() {
            guard keyboard == nil, retiring == nil, waitingForHide == nil else { return }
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
        @objc private func lostKeyWindow(_ notification: Notification) {
            guard let lost = notification.object as? UIWindow, lost === window else { return }
            cancel()
            if keyboard == nil { input.releaseLocal() }
        }
        @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
            switch gesture.state {
            case .began, .changed:
                if pointingTouch == nil { devicePointer(at: gesture.location(in: self)) }
            default:
                if !input.deviceDragging { nativePointerVisible = false; paint() }
            }
        }
        @objc private func scrolled(_ pan: UIPanGestureRecognizer) {
            let p = pan.location(in: self)
            let delta = pan.translation(in: self)
            pan.setTranslation(.zero, in: self)
            if pan.state == .began {
                deviceScroll = (try? viewport.content(at: p)) != nil
            }
            if deviceScroll, pan.state == .began || pan.state == .changed || pan.state == .ended {
                devicePointer(at: p, wheel: delta)
            }
            if pan.state != .began && pan.state != .changed { deviceScroll = false }
        }
        /// The same presentation transform that Metal paints is used for
        /// hover, wheel, contacts and button fences, even in a split window.
        func devicePointer(at point: CGPoint, buttons: Int? = nil, wheel: CGPoint = .zero) {
            guard mode != .inspect, window?.isKeyWindow == true, contacts.isEmpty,
                  !input.editingLocally, !input.keyboardOpen, let lease = input.lease else {
                if buttons == 0 { input.releaseDeviceButtons() }
                return
            }
            // A mouse, trackpad wheel or Pencil takes over from touch inertia.
            // End that phase before a hardware edge can cross the same grant.
            if padLease != nil { cancelTrackpad() }
            let target = try? viewport.content(at: point)
            if !nativePointerVisible {
                cancelTap()
                flush()
                following = false
                targetPan = nil
                nativePointerVisible = true
                paint()
            }
            if let target { focusPoint = target }
            if let buttons {
                flush()
                input.deviceButtons(mask: buttons, at: target, expected: lease)
            } else if let target {
                frames.position(target)
                if wheel == .zero { wake() }
                else {
                    flush()
                    input.move(wheel, scroll: true)
                }
            }
        }
        private func apply(_ actions: [MobileGesture.Action]) {
            for action in actions {
                switch action {
                case .pan(let factor, let focus, let offset):
                    following = false
                    targetPan = nil
                    if keyboard == nil { unobscured = nil }
                    if let next = try? viewport.adjusted(factor: factor, focus: focus, translation: offset) {
                        setViewport(next)
                    }
                case .absolute(let point):
                    if let target = try? viewport.content(at: point) {
                        focusPoint = target
                        frames.position(target)
                        wake()
                    }
                case .click(let point, let secondary):
                    flush()
                    if mode == .trackpad && !secondary {
                        input.click(secondary: false)
                    } else {
                        resolveTap(point, secondary: secondary)
                    }
                case .move(let delta, let elapsed):
                    if let scaled = try? viewport.trackpad(delta, elapsedMS: elapsed, logicalWidth: logicalWidth,
                                                            sensitivity: preferences.speed) {
                        frames.move(scaled)
                        cursor.move(scaled, logicalWidth: logicalWidth,
                                    logicalHeight: logicalWidth * viewport.geometry.height / max(viewport.geometry.width, 1))
                        following = true
                        followCursor()
                        paint()
                        wake()
                    }
                case .scroll(let delta):
                    flush()
                    input.move(delta, scroll: true)
                case .toggleKeyboard:
                    if mode != .inspect && input.lease != nil { input.toggleKeyboard() }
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
        func cancelTap() {
            delayedTap?.task.cancel()
            delayedTap = nil
        }
        /// A tap on Keyboard rules out a second tap on the desktop. Complete
        /// the pending field selection before the first IME character arrives.
        func commitFieldTap() {
            guard mode == .touch, let pending = delayedTap, !pending.secondary else { return }
            cancelTap()
            pending.commit()
        }
        /// Local double taps must never produce a stray click on the Mac.
        /// Trackpad primary clicks keep their immediate double-click/drag semantics.
        private func resolveTap(_ point: CGPoint, secondary: Bool) {
            let last = delayedTap
            cancelTap()
            if let last, last.secondary == secondary, hypot(point.x - last.point.x, point.y - last.point.y) < 45 {
                if secondary {
                    toggleChrome?()
                } else if let next = try? viewport.adjusted(factor: viewport.zoom > 1 ? 1 / viewport.zoom : 2,
                                                            focus: point, translation: .zero) {
                    following = false
                    targetPan = nil
                    if keyboard == nil { unobscured = nil }
                    setViewport(next)
                }
                return
            }
            // A rapid second tap on a different control is a distinct click.
            // Preserve the first target in its original projection and lease.
            last?.commit()
            let base = viewport, originalMode = mode, lease = input.lease
            let commit = { [weak self] in
                guard let self, let lease, self.input.lease == lease, self.mode == originalMode,
                      self.mode != .inspect, !self.input.editingLocally, self.window != nil else { return }
                let target: ContentPoint?
                if self.mode == .touch {
                    guard let projected = try? base.content(at: point) else { return }
                    target = projected
                    self.focusPoint = target
                    if let top = self.keyboardTop { self.keyboardChanged(top: top, force: true) }
                } else { target = nil }
                self.input.click(at: target, secondary: secondary, expected: lease)
            }
            let task = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.delayedTap = nil
                commit()
            }
            delayedTap = (point, secondary, task, commit)
        }
        private var points: [CGPoint] {
            let current = contacts.map { $0.location(in: self) }
            return lifted.isEmpty ? current : current + lifted
        }
        private func applyTrackpad(_ effects: [TrackpadContacts.Effect]) {
            guard let lease = padLease, lease == input.lease, mode == .trackpad else {
                frames = PointerFrames()
                _ = precision.cancel()
                precisionActive = false
                padLease = nil
                return
            }
            for effect in effects {
                guard lease == input.lease else { break }
                switch effect {
                case .move(let delta, let elapsed):
                    apply([.move(delta, milliseconds: elapsed)])
                case .click:
                    input.click(at: nil, secondary: false, expected: lease)
                case .keyboard:
                    input.toggleKeyboard()
                case .zoom(let factor, let focus, let offset):
                    apply([.pan(factor: factor, focus: focus, offset: offset)])
                case .send(let data, let haptic):
                    flush()
                    if input.sendGesture(data, expected: lease), haptic {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
                    }
                }
            }
            if precision.needsFrame { wake() }
        }
        func cancelTrackpad() {
            guard padLease != nil else { return }
            let wasActive = precisionActive
            precisionActive = false
            flush()
            applyTrackpad(precision.cancel())
            padLease = nil
            if wasActive {
                contacts.removeAll()
                lifted.removeAll()
            }
        }
        func cancel() {
            cancelTrackpad()
            cancelTap()
            flush()
            deviceScroll = false
            pointingTouch = nil
            input.releaseDeviceButtons()
            contacts.removeAll()
            lifted.removeAll()
            apply(gesture.cancel())
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let touch = touches.first(where: { $0.type == .indirectPointer || $0.type == .pencil }) {
                guard pointingTouch == nil, contacts.isEmpty else { return }
                cancelTrackpad()
                pointingTouch = touch
                let mask = touch.type == .pencil ? 1 : Int(event?.buttonMask.rawValue ?? 0)
                devicePointer(at: touch.location(in: self), buttons: mask == 0 ? 1 : mask)
                return
            }
            guard pointingTouch == nil else { return }
            if nativePointerVisible { flush(); nativePointerVisible = false; paint() }
            let first = contacts.isEmpty
            // After the first lift we stop tracking the entire chord. A new
            // finger landing while a survivor is still on this view cannot
            // turn the tail of a swipe into a fresh click or drag.
            if first, let current = event?.touches(for: self), current.contains(where: {
                $0.type == .direct && !touches.contains($0) && $0.phase != .ended && $0.phase != .cancelled
            }) { return }
            contacts.formUnion(touches)
            guard lifted.isEmpty else { cancelTap(); cancelTrackpad(); apply(gesture.cancel()); return }
            let time = event?.timestamp ?? ProcessInfo.processInfo.systemUptime
            if first {
                preferences = .read()
                if mode == .trackpad, input.gesturePlatform != nil, let lease = input.lease,
                   !input.dragging, !input.deviceDragging {
                    if padLease != lease { cancelTrackpad() }
                    padLease = lease
                    precisionActive = true
                } else {
                    cancelTrackpad()
                }
            }
            if precisionActive, let platform = input.gesturePlatform {
                cancelTap()
                applyTrackpad(precision.begin(points, time: time, preferences: preferences, platform: platform,
                                              reduceMotion: UIAccessibility.isReduceMotionEnabled))
                return
            }
            if contacts.count >= 3 { cancelTap() }
            apply(gesture.begin(points, time: time, mode: mode, zoomed: viewport.zoom > 1))
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let touch = pointingTouch, touches.contains(touch) {
                // The last coalesced sample replaces earlier motion this frame.
                let latest = event?.coalescedTouches(for: touch)?.last ?? touch
                devicePointer(at: latest.location(in: self))
                return
            }
            guard !touches.isDisjoint(with: contacts) else { return }
            if precisionActive {
                applyTrackpad(precision.move(points, time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime))
                return
            }
            let actions = gesture.move(points, time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime)
            if !actions.isEmpty { cancelTap() }
            apply(actions)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let touch = pointingTouch, touches.contains(touch) {
                devicePointer(at: touch.location(in: self), buttons: 0)
                pointingTouch = nil
                return
            }
            guard !touches.isDisjoint(with: contacts) else { return }
            flush()
            let time = event?.timestamp ?? ProcessInfo.processInfo.systemUptime
            if precisionActive {
                // The first lift ends the whole gesture, including a held
                // window switcher. A remaining finger cannot start a click.
                precisionActive = false
                applyTrackpad(precision.end(time: time))
                contacts.removeAll()
                lifted.removeAll()
                return
            }
            let chord = contacts.count + lifted.count >= 3
            if chord { apply(gesture.move(points, time: time)) }
            lifted.append(contentsOf: contacts.intersection(touches).map { $0.location(in: self) })
            contacts.subtract(touches)
            if contacts.isEmpty { lifted.removeAll() }
            if !chord || contacts.isEmpty {
                apply(gesture.end(time: time, includeInspectionTaps: true))
            }
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancel() }
        override func resignFirstResponder() -> Bool {
            cancel()
            if keyboard == nil { input.releaseLocal() }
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

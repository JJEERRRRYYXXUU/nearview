import AppKit
import ClientCore
import InputCore
import SharedProtocol
import SwiftUI

/// Only the focused responder in the active session handles keyboard input.
/// No global event taps or system input-monitoring permission are needed.
struct MacInputSurface: NSViewRepresentable {
    let input: MacRemoteInput
    let dimensions: Geometry
    let localControls: [CGRect]
    @Binding var localViewport: Viewport?
    let fps: () -> Int
    let failure: () -> Void

    func makeNSView(context: Context) -> Responder {
        let view = Responder()
        view.allowedTouchTypes = [.indirect]
        view.configure(self)
        return view
    }
    func updateNSView(_ view: Responder, context: Context) { view.configure(self) }
    static func dismantleNSView(_ view: Responder, coordinator: ()) { view.clear() }

    final class Responder: NSView {
        private var configuration: MacInputSurface?
        private var area: NSTrackingArea?
        private var pointer = PointerFrames()
        private var flush: DispatchWorkItem?

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        private var enabled: Bool {
            NSApp.isActive && window?.isKeyWindow == true && configuration?.input.active == true
        }
        func configure(_ next: MacInputSurface) {
            if configuration?.input !== next.input {
                release()
                configuration = next
                focus()
            } else {
                configuration = next
            }
        }
        private func focus() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.enabled, let window = self.window,
                      !(window.firstResponder is NSTextView) else { return }
                window.makeFirstResponder(self)
            }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            guard let window else { release(); return }
            NotificationCenter.default.addObserver(self, selector: #selector(release),
                                                    name: NSWindow.didResignKeyNotification, object: window)
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            setAccessibilityLabel("Interactive host display")
            setAccessibilityHelp("Click inside the video to focus keyboard input. Escape disconnects.")
            focus()
        }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let next = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(next)
            area = next
        }
        private func target(_ event: NSEvent) -> ContentPoint? {
            guard enabled, let configuration, let window, window === event.window else { return nil }
            let crop = configuration.localViewport.flatMap { view in
                view.size == bounds.size && view.geometry == configuration.dimensions ? view.frame : nil
            }
            guard let projection = DesktopProjection(size: bounds.size, geometry: configuration.dimensions,
                                                     scale: window.backingScaleFactor, content: crop) else { return nil }
            return projection.project(convert(event.locationInWindow, from: nil), excluding: configuration.localControls)
        }
        private func check(_ sent: Bool) {
            guard !sent, let configuration else { return }
            DispatchQueue.main.async { configuration.failure() }
        }
        @objc private func release() {
            multi = false
            flush?.cancel()
            flush = nil
            pointer = PointerFrames()
            if let input = configuration?.input { check(input.release()) }
        }
        func clear() {
            release()
            configuration = nil
        }
        override func resignFirstResponder() -> Bool {
            release()
            return super.resignFirstResponder()
        }
        private func sendPending(edge: Bool) {
            guard enabled, let configuration else { release(); return }
            let fps = configuration.fps()
            if case .absolute(let point) = pointer.take(at: Mono.ns, fps: fps, edge: edge) {
                check(configuration.input.move(to: point))
            }
            if !pointer.pending {
                flush?.cancel()
                flush = nil
            } else if flush == nil {
                let scheduled = DispatchWorkItem { [weak self] in
                    self?.flush = nil
                    self?.sendPending(edge: true)
                }
                flush = scheduled
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(fps > 60 ? 9 : 17), execute: scheduled)
            }
        }
        private func position(_ event: NSEvent) {
            guard let point = target(event) else { return }
            pointer.position(point)
            sendPending(edge: false)
        }
        override func mouseMoved(with event: NSEvent) { position(event) }
        override func mouseDragged(with event: NSEvent) { position(event) }
        override func rightMouseDragged(with event: NSEvent) { position(event) }
        override func otherMouseDragged(with event: NSEvent) {
            if event.buttonNumber == 2 { position(event) } else { super.otherMouseDragged(with: event) }
        }
        private func mouse(_ event: NSEvent, _ id: ButtonID, down: Bool) {
            cancelContacts()
            guard enabled, let configuration else { release(); return }
            let point = target(event)
            if down {
                guard point != nil else { return }
                guard window?.makeFirstResponder(self) == true else { return }
                guard configuration.input.prepare(event.modifierFlags) else { check(false); return }
            }
            // The exact position and button edge travel under one lease.
            pointer = PointerFrames()
            flush?.cancel()
            flush = nil
            check(configuration.input.button(id, down: down, at: point))
        }
        override func mouseDown(with event: NSEvent) { mouse(event, .primary, down: true) }
        override func mouseUp(with event: NSEvent) { mouse(event, .primary, down: false) }
        override func rightMouseDown(with event: NSEvent) { mouse(event, .secondary, down: true) }
        override func rightMouseUp(with event: NSEvent) { mouse(event, .secondary, down: false) }
        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber == 2 { mouse(event, .middle, down: true) } else { super.otherMouseDown(with: event) }
        }
        override func otherMouseUp(with event: NSEvent) {
            if event.buttonNumber == 2 { mouse(event, .middle, down: false) } else { super.otherMouseUp(with: event) }
        }
        private var settings = TrackpadPreferences.read()
        private var multi = false
        private func cancelContacts() {
            multi = false
            if let input = configuration?.input { check(input.finishGesture(cancelled: true)) }
        }
        private func touches(_ event: NSEvent, began: Bool) {
            guard let input = configuration?.input, input.gesturePlatform != nil, enabled,
                  window?.firstResponder === self, NSEvent.pressedMouseButtons == 0 else {
                cancelContacts()
                return
            }
            let contacts = event.touches(matching: .touching, in: self)
            guard (3...4).contains(contacts.count) else {
                if multi { cancelContacts() }
                return
            }
            if began {
                guard target(event) != nil else { cancelContacts(); return }
                sendPending(edge: true)
                if !multi { settings = .read() }
                multi = true
            }
            guard multi else { return }
            let points = contacts.map { touch in
                let p = touch.normalizedPosition
                return CGPoint(x: p.x * touch.deviceSize.width, y: (1 - p.y) * touch.deviceSize.height)
            }
            check(input.indirect(points, began: began, at: event.timestamp, preferences: settings))
        }
        override func touchesBegan(with event: NSEvent) { touches(event, began: true) }
        override func touchesMoved(with event: NSEvent) { touches(event, began: false) }
        override func touchesEnded(with event: NSEvent) {
            guard multi, let input = configuration?.input else { return }
            multi = false
            check(input.finishGesture(at: event.timestamp, cancelled: !enabled))
        }
        override func touchesCancelled(with event: NSEvent) { cancelContacts() }
        override func magnify(with event: NSEvent) {
            guard !multi, let configuration, let point = target(event), enabled,
                  NSEvent.pressedMouseButtons == 0, !event.phase.contains(.cancelled) else {
                cancelContacts()
                return
            }
            let input = configuration.input
            if event.phase.contains(.began) {
                cancelContacts()
                settings = .read()
                pointer.position(point)
                sendPending(edge: true)
            }
            let factor = 1 + event.magnification
            if settings.localPinch || input.gesturePlatform == nil {
                guard let base = configuration.localViewport ??
                    (try? Viewport(size: bounds.size, geometry: configuration.dimensions)),
                      let view = try? base.adjusted(factor: factor, focus: convert(event.locationInWindow, from: nil),
                                                   translation: .zero) else { return }
                configuration.localViewport = view.zoom > 1 ? view : nil
            } else {
                check(input.magnify(by: factor, at: event.timestamp))
                if event.phase.contains(.ended) || event.phase.isEmpty {
                    check(input.finishGesture(at: event.timestamp))
                }
            }
        }
        override func smartMagnify(with event: NSEvent) {
            if target(event) != nil { configuration?.localViewport = nil }
        }
        override func scrollWheel(with event: NSEvent) {
            guard let point = target(event), let configuration, !configuration.input.inGesture else { return }
            if event.phase == .began || event.phase.isEmpty && event.momentumPhase.isEmpty {
                settings = .read()
                pointer.position(point)
                sendPending(edge: true)
            }
            let sign = event.isDirectionInvertedFromDevice == settings.natural ? 1.0 : -1.0
            let gain = event.hasPreciseScrollingDeltas ? sign * settings.speed : 12.0
            configuration.input.scroll(x: event.scrollingDeltaX * gain, y: event.scrollingDeltaY * gain)
        }
        override func flagsChanged(with event: NSEvent) {
            guard enabled, window?.firstResponder === self, let input = configuration?.input,
                  let usage = MacKeyboard.usage(for: event.keyCode) else { return }
            cancelContacts()
            sendPending(edge: true)
            check(input.flags(usage, event.modifierFlags))
        }
        private func sendKey(_ event: NSEvent, down: Bool) -> Bool {
            guard enabled, window?.firstResponder === self, let input = configuration?.input,
                  let usage = MacKeyboard.usage(for: event.keyCode) else { return false }
            cancelContacts()
            if MacKeyboard.isLocal(event.keyCode, flags: event.modifierFlags) {
                release()
                return false
            }
            sendPending(edge: true)
            // AppKit can suppress key-up for a Command equivalent. Complete
            // its physical key immediately while leaving modifiers tracked.
            let chord = event.modifierFlags.contains(.command)
            if down && event.isARepeat && chord { return true }
            if down && !event.isARepeat && !input.prepare(event.modifierFlags) {
                check(false)
                return true
            }
            check(input.key(usage, down: down, repeating: !chord && event.isARepeat))
            if chord && down { check(input.key(usage, down: false)) }
            return true
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown, event.modifierFlags.contains(.command) else { return false }
            return sendKey(event, down: true)
        }
        override func keyDown(with event: NSEvent) {
            if !sendKey(event, down: true) { super.keyDown(with: event) }
        }
        override func keyUp(with event: NSEvent) {
            if !sendKey(event, down: false) { super.keyUp(with: event) }
        }
    }
}

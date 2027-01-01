#if os(macOS)
import AppKit
import CoreGraphics

/// Both endpoints use the same physical key positions. Host keyboard layout,
/// input language and shortcut interpretation stay under macOS control.
public enum MacKeyboard {
    /// USB HID Keyboard/Keypad page to public macOS virtual key codes. Unsupported usages fail closed.
    private static let byUsage: [UInt16: CGKeyCode] = {
        var map = [UInt16: CGKeyCode]()
        let letters: [CGKeyCode] = [
            0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
        ]
        let digits: [CGKeyCode] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
        let punctuation: [CGKeyCode] = [36, 53, 51, 48, 49, 27, 24, 33, 30, 42, 10, 41, 39, 50, 43, 47, 44, 57]
        let fn: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        let navigation: [CGKeyCode] = [114, 115, 116, 117, 119, 121, 124, 123, 125, 126]
        let mods: [CGKeyCode] = [59, 56, 58, 55, 62, 60, 61, 54]
        for (start, codes) in [(4, letters), (30, digits), (40, punctuation), (58, fn), (73, navigation), (224, mods)] {
            for (i, k) in codes.enumerated() { map[UInt16(start + i)] = k }
        }
        return map
    }()
    private static let byCode = Dictionary(uniqueKeysWithValues: byUsage.map { ($1, $0) })
    public static func keyCode(for usage: UInt16) -> CGKeyCode? {
        RemoteAction.validUSB(usage) ? byUsage[usage] : nil
    }
    public static func usage(for code: CGKeyCode) -> UInt16? {
        guard let key = byCode[code], RemoteAction.validUSB(key) else { return nil }
        return key
    }
    public static func modifier(for usage: UInt16) -> NSEvent.ModifierFlags? {
        switch usage {
        case 224, 228: return .control
        case 225, 229: return .shift
        case 226, 230: return .option
        case 227, 231: return .command
        default: return nil
        }
    }
    /// Safety commands and local menu actions take precedence over forwarding.
    public static func isLocal(_ code: CGKeyCode, flags: NSEvent.ModifierFlags) -> Bool {
        let keys = flags.intersection([.shift, .control, .command, .option])
        if code == 53 { return true } // Escape
        if keys == [.command] && [12, 4, 46, 13].contains(code) { return true } // Quit, Hide, Minimize, Close
        if keys == [.command, .option] && [9, 34, 17].contains(code) { return true } // VSync, HUD, toolbar
        if keys == [.shift, .command] && code == 14 { return true } // Report
        return keys == [.control, .command] && code == 3 // Full screen
    }
}

/// One responder under one authorization. AppKit may omit key-ups for
/// command equivalents or deliver mouse-up outside the window. Every exit
/// drains this ledger and no deferred release may enter a replacement grant.
@MainActor public final class MacRemoteInput {
    private let remote: RemoteController
    public let lease: RemoteController.Lease
    private let held = MobileHeld()
    private var modifiers = Set<UInt16>()

    public init?(_ remote: RemoteController) {
        guard let current = remote.lease else { return nil }
        self.remote = remote
        lease = current
    }
    public var active: Bool { remote.lease == lease }
    public var gesturePlatform: String? { active ? remote.trackpadPlatform : nil }

    // AppKit owns ordinary cursor movement and click synthesis. Indirect
    // three/four-touch groups and magnification share the mobile recognizer.
    private let contacts = TrackpadContacts()
    private var contactCount = 0
    private var magnificationSpan: CGFloat = 0
    public var inGesture: Bool { contactCount > 0 || magnificationSpan > 0 }

    private func emit(_ effects: [TrackpadContacts.Effect]) -> Bool {
        for effect in effects {
            guard case .send(let payload, _) = effect, remote.trackpad(payload, expected: lease) else { return false }
        }
        return true
    }
    public func indirect(_ points: [CGPoint], began: Bool, at time: Double, preferences: TrackpadPreferences) -> Bool {
        guard let host = gesturePlatform, modifiers.isEmpty, (3...4).contains(points.count) else {
            return finishGesture(at: time, cancelled: true)
        }
        if began {
            if magnificationSpan > 0 && !finishGesture(at: time, cancelled: true) { return false }
            contactCount = points.count
            var settings = preferences
            if settings.threeTap == .keyboard { settings.threeTap = .middle }
            return emit(contacts.begin(points, time: time, preferences: settings, platform: host, reduceMotion: true))
        }
        guard contactCount == points.count else { return finishGesture(at: time, cancelled: true) }
        return emit(contacts.move(points, time: time))
    }
    public func magnify(by factor: CGFloat, at time: Double) -> Bool {
        guard let host = gesturePlatform, modifiers.isEmpty, contactCount == 0,
              factor.isFinite, factor > 0 else { return finishGesture(at: time, cancelled: true) }
        // AppKit supplies a fractional scale change without a span. A fixed
        // centroid and a reference span keep the same lock and zoom limits.
        func span(_ width: CGFloat) -> [CGPoint] { [CGPoint(x: -width / 2, y: 0), CGPoint(x: width / 2, y: 0)] }
        if magnificationSpan == 0 {
            magnificationSpan = 160
            guard emit(contacts.begin(span(magnificationSpan), time: time, preferences: .init(),
                                      platform: host, reduceMotion: true)) else { return false }
        }
        magnificationSpan = max(8, min(8192, magnificationSpan * factor))
        return emit(contacts.move(span(magnificationSpan), time: time))
    }
    @discardableResult public func finishGesture(at time: Double = 0, cancelled: Bool = false) -> Bool {
        guard inGesture else { return true }
        contactCount = 0
        magnificationSpan = 0
        let effects = cancelled ? contacts.cancel() : contacts.end(time: time)
        return !active || emit(effects)
    }
    @discardableResult public func key(_ key: UInt16, down: Bool, repeating: Bool = false) -> Bool {
        guard active, RemoteAction.validUSB(key) else { return false }
        let id = Int32(key)
        if repeating {
            // A native repeat is represented by a balanced up/down. Never
            // restart a key merely because it was held through a cutoff.
            guard down, key < 224, held.change(id, down: false), held.change(id, down: true)
            else { return true }
            return remote.sequence([.key(key, false), .key(key, true)], expected: lease)
        }
        guard held.change(id, down: down) else { return true }
        if key >= 224 {
            if down { modifiers.insert(key) } else { modifiers.remove(key) }
        }
        return remote.sequence([.key(key, down)], expected: lease)
    }
    @discardableResult public func flags(_ usage: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
        guard let flag = MacKeyboard.modifier(for: usage) else { return true }
        // Both physical keys can share a flag. Releasing one side leaves
        // the aggregate bit set only while the other side stays depressed.
        if flags.contains(flag) { return key(usage, down: !modifiers.contains(usage)) }
        for code in modifiers.filter({ MacKeyboard.modifier(for: $0) == flag }) {
            if !key(code, down: false) { return false }
        }
        return true
    }
    /// AppKit may focus the surface between a flags-changed event and
    /// the next click or key-down. Never send an unmodified key in place
    /// of a shortcut. Existing left/right modifier choices stay intact.
    @discardableResult public func prepare(_ flags: NSEvent.ModifierFlags) -> Bool {
        guard active else { return false }
        for usage: UInt16 in 224...227 {
            guard let flag = MacKeyboard.modifier(for: usage) else { return false }
            let current = modifiers.contains(usage) || modifiers.contains(usage + 4)
            if flags.contains(flag), !current {
                guard key(usage, down: true), modifiers.contains(usage) else { return false }
            } else if !flags.contains(flag), current {
                guard self.flags(usage, flags) else { return false }
            }
        }
        return true
    }
    @discardableResult public func move(to point: ContentPoint) -> Bool {
        remote.sequence([.absolute(point)], expected: lease)
    }
    @discardableResult public func button(_ button: ButtonID, down: Bool, at target: ContentPoint?) -> Bool {
        guard active else { return false }
        if button == .middle && !remote.supportsMiddleButton { return true }
        if down && target == nil { return true }
        guard held.change(button.ledgerCode, down: down) else { return true }
        var actions = [RemoteAction]()
        if let target { actions.append(.absolute(target)) }
        actions.append(.button(button, down))
        return remote.sequence(actions, expected: lease)
    }
    public func scroll(x: Double, y: Double) {
        remote.delta(x: x, y: y, scroll: true, expected: lease)
    }
    @discardableResult public func release() -> Bool {
        let cancelled = finishGesture(cancelled: true)
        modifiers.removeAll()
        let actions = held.release()
        guard active else { return cancelled }
        for offset in stride(from: 0, to: actions.count, by: 10) {
            guard remote.sequence(Array(actions.dropFirst(offset).prefix(10)), expected: lease) else { return false }
        }
        return cancelled
    }
}
#endif

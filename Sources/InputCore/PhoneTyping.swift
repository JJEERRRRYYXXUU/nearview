import Foundation
import SharedProtocol
#if NEARVIEW_NATIVE_PEER
import NearviewCore
#endif

/// A local draft is never a macro. Validate it completely before sending
/// any character, keeping single-line snippet restrictions unchanged.
public enum PhoneTyping {
    public static func compose(_ text: String) throws -> [RemoteAction] {
        guard (1...8192).contains(text.utf8.count) else { throw Fault.bounds }
        #if NEARVIEW_NATIVE_PEER
        let parts = try composeParts(text: text)
        #else
        // The source-only Apple test build has no UniFFI framework.
        var parts = [String](), chunk = ""
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for scalar in normalized.unicodeScalars {
            let special = scalar == "\n" || scalar == "\t"
            if !chunk.isEmpty && (special || chunk.utf8.count + scalar.utf8.count > 1024) {
                parts.append(chunk)
                chunk = ""
            }
            if special { parts.append(String(scalar)) } else { chunk.unicodeScalars.append(scalar) }
            guard parts.count <= 64 else { throw Fault.bounds }
        }
        if !chunk.isEmpty { parts.append(chunk) }
        #endif
        var actions = [RemoteAction]()
        for part in parts {
            if part == "\n" || part == "\t" {
                let key: UInt16 = part == "\n" ? 40 : 43
                actions += [.key(key, true), .key(key, false)]
            } else {
                guard RemoteAction.validText(part) else { throw Fault.bounds }
                actions.append(.text(part))
            }
        }
        guard (1...64).contains(actions.count) else { throw Fault.bounds }
        return actions
    }

    public static func valid(_ text: String) -> Bool {
        #if NEARVIEW_NATIVE_PEER
        return text.utf8.count <= 8192 && composeValid(text: text)
        #else
        return (try? compose(text)) != nil
        #endif
    }

    public static func usage(for text: String) -> UInt16? {
        #if NEARVIEW_NATIVE_PEER
        return shortcutUsage(text: text)
        #else
        guard let code = text.lowercased().first?.asciiValue, text.utf8.count == 1 else { return nil }
        if (97...122).contains(code) { return UInt16(code - 97) + 4 }
        let keys = ["1!", "2@", "3#", "4$", "5%", "6^", "7&", "8*", "9(", "0)", "\r\n", "", "", "\t",
                    " ", "-_", "=+", "[{", "]}", "\\|", "", ";:", "'\"", "\u{60}~", ",<", ".>", "/?"]
        return keys.firstIndex(where: { $0.utf8.contains(code) }).map { UInt16($0 + 30) }
        #endif
    }

    public enum Modifier: UInt8, Sendable { case off, once, locked }
    public static func tap(_ state: Modifier, intervalMS: UInt64) -> Modifier {
        #if NEARVIEW_NATIVE_PEER
        Modifier(rawValue: stickyTap(held: state != .off, locked: state == .locked, intervalMs: intervalMS)) ?? .off
        #else
        state == .off ? .once : state == .once && intervalMS <= 320 ? .locked : .off
        #endif
    }

    public struct Shortcut: Equatable, Sendable {
        public let name: String
        public let key: UInt16
        public let modifiers: [UInt16]
        fileprivate let gesture: TrackpadShortcut?
        private init(_ name: String, _ key: UInt16, _ modifiers: [UInt16], _ gesture: TrackpadShortcut? = nil) {
            self.gesture = gesture
            self.name = name
            self.key = key
            self.modifiers = modifiers
        }
        public static let command = [
            Shortcut("Copy", 6, [227]), Shortcut("Paste", 25, [227]), Shortcut("Undo", 29, [227]),
            Shortcut("Search", 44, [227]), Shortcut("Apps", 43, [227]), Shortcut("Save", 22, [227]),
            Shortcut("Cut", 27, [227]), Shortcut("Redo", 29, [227, 225]), Shortcut("All", 4, [227]),
            Shortcut("Close", 26, [227]),
        ]
        public static let windows = [
            Shortcut("Snap Left", 80, [227], .snapLeft), Shortcut("Snap Right", 79, [227], .snapRight),
            Shortcut("Maximize", 82, [227], .maximize), Shortcut("Task View", 43, [227], .allWindows),
            Shortcut("Copy", 6, [224]), Shortcut("Paste", 25, [224]), Shortcut("Undo", 29, [224]),
            Shortcut("Search", 22, [227], .search), Shortcut("Apps", 43, [226]),
        ]
        public static let control = [
            Shortcut("^C", 6, [224]), Shortcut("^D", 7, [224]), Shortcut("^Z", 29, [224]),
            Shortcut("^L", 15, [224]), Shortcut("^R", 21, [224]),
        ]
    }
}

/// One instance belongs to one visible software keyboard and input lease.
/// Dismissal invalidates it before the view or a repeat timer can run again.
@MainActor public final class TypingSession {
    private let remote: RemoteController
    private let lease: RemoteController.Lease
    private let ledger = MobileHeld()
    private var order: [UInt16] = []
    private var lastTap: (key: UInt16, ms: UInt64)?
    private var closed = false
    public private(set) var modifiers: [UInt16: PhoneTyping.Modifier] = [:]
    public var active: Bool { !closed && remote.lease == lease }
    public var windows: Bool { remote.trackpadPlatform == "windows" }
    public var shortcuts: [PhoneTyping.Shortcut] {
        if windows { return PhoneTyping.Shortcut.windows.filter { allows($0) } }
        if modifiers[227] != nil { return PhoneTyping.Shortcut.command.filter { allows($0) } }
        if modifiers[224] != nil { return PhoneTyping.Shortcut.control.filter { allows($0) } }
        return []
    }
    public init?(_ remote: RemoteController) {
        guard let lease = remote.lease else { return nil }
        self.remote = remote
        self.lease = lease
    }
    private func allows(_ shortcut: PhoneTyping.Shortcut) -> Bool {
        order.allSatisfy { shortcut.modifiers.contains($0) }
    }
    private func send(_ actions: [RemoteAction]) -> Bool {
        guard active, remote.sequence(actions, expected: lease) else {
            close()
            return false
        }
        return true
    }
    @discardableResult public func modifier(_ key: UInt16, nowMS: UInt64 = Mono.ns / 1_000_000) -> Bool {
        guard active, (224...227).contains(key) else { return false }
        let before = modifiers[key] ?? .off
        let interval = lastTap.flatMap { previous -> UInt64? in
            guard previous.key == key, nowMS >= previous.ms else { return nil }
            return nowMS - previous.ms
        } ?? .max
        let next = PhoneTyping.tap(before, intervalMS: interval)
        if before == .off || next == .off {
            let down = next != .off
            guard ledger.change(Int32(key), down: down), send([.key(key, down)]) else { return false }
            if down { order.append(key) } else { order.removeAll { $0 == key } }
        }
        modifiers[key] = next == .off ? nil : next
        lastTap = (key, nowMS)
        return true
    }
    /// A named shortcut may add a temporary Shift for Redo. Unexpected
    /// modifiers cannot change a named action into a different command.
    public func shortcut(_ value: PhoneTyping.Shortcut) -> Bool {
        guard active, shortcuts.contains(value) else { return false }
        // A latched Win key already owns the down edge. Use the normal key
        // path in that case so one-shot and locked modifiers keep their owner.
        if order.isEmpty, let payload = value.gesture?.payload {
            lastTap = nil
            return send([.trackpad(payload)])
        }
        return press(value.key, extra: value.modifiers.filter { modifiers[$0] == nil })
    }
    @discardableResult public func press(_ key: UInt16) -> Bool { press(key, extra: []) }
    private func press(_ key: UInt16, extra: [UInt16]) -> Bool {
        guard active, key < 224, RemoteAction.validUSB(key) else { return false }
        let once = order.reversed().filter { modifiers[$0] == .once }
        let edges = extra.map { RemoteAction.key($0, true) } + [.key(key, true), .key(key, false)]
            + extra.reversed().map { RemoteAction.key($0, false) } + once.map { RemoteAction.key($0, false) }
        guard send(edges) else { return false }
        lastTap = nil
        for usage in once {
            _ = ledger.change(Int32(usage), down: false)
            modifiers[usage] = nil
            order.removeAll { $0 == usage }
        }
        return true
    }
    /// Accept only committed text from the platform IME. A non-US phrase
    /// never becomes an accidental shortcut while a modifier is armed.
    @discardableResult public func insert(_ text: String) -> Bool {
        guard active else { return false }
        if modifiers.isEmpty { return remote.compose(text, expected: lease) }
        guard let key = PhoneTyping.usage(for: text) else { return false }
        return press(key)
    }
    public func sendDraft(_ text: String) -> Bool {
        guard active, modifiers.isEmpty else { return false }
        return remote.compose(text, expected: lease)
    }
    public func releaseModifiers() {
        let actions = ledger.release()
        lastTap = nil
        modifiers.removeAll()
        order.removeAll()
        if !actions.isEmpty && remote.lease == lease {
            _ = remote.sequence(actions, expected: lease)
        }
    }
    public func close() {
        closed = true
        releaseModifiers()
    }
}

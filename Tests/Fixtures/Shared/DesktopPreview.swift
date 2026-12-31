import AppKit
import ClientCore
import SharedProtocol
import SwiftUI

public struct ThemePreview<Content: View>: View {
    @State private var dark = false
    private let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        if Preview.enabled {
            content.environment(\.colorScheme, dark ? .dark : .light)
                .allowsHitTesting(Preview.session && CommandLine.arguments.contains("--local-clicks"))
                .transaction { if dark { $0.disablesAnimations = true } }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NearviewFixtureTheme"))) { n in
                    dark = (n.object as? String) != "light"
                }
        } else {
            content
        }
    }
}

/// Writes only this app's own SwiftUI content in a synthetic preview process.
@MainActor public enum Preview {
    public static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--fixture") }
    public static var session: Bool { enabled && ProcessInfo.processInfo.arguments.contains("--session") }
    public static var retry: Bool { enabled && ProcessInfo.processInfo.arguments.contains("--retry") }
    static func write(_ view: NSView, name: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(3) }
        view.cacheDisplay(in: view.bounds, to: rep)
        do {
            guard let png = rep.representation(using: .png, properties: [:]) else { exit(4) }
            try png.write(to: URL(fileURLWithPath: ".build/\(name).png"))
        } catch { exit(5) }
    }
    static func reports(_ role: SessionRole) -> SessionReports {
        SessionReports(role, directory: URL(fileURLWithPath: ".build/fixture-reports", isDirectory: true)) {
            ReportEnvironment(
                version: OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0),
                brand: "Apple M4", screenRecording: role == .host, accessibility: false, thermal: .nominal)
        }
    }

    /// SwiftUI can omit its virtual tree when assistive technology is off.
    /// Inspect only this preview’s own accessibility objects when available.
    static func localControl(_ label: String, in window: NSWindow) -> NSAccessibilityProtocol? {
        func search(_ node: NSAccessibilityProtocol, _ depth: Int) -> NSAccessibilityProtocol? {
            guard depth < 48 else { return nil }
            if node.accessibilityLabel() == label || node.accessibilityTitle() == label { return node }
            for case let child as NSAccessibilityProtocol in node.accessibilityChildren() ?? [] {
                if let match = search(child, depth + 1) { return match }
            }
            return nil
        }
        guard enabled, let content = window.contentView else { exit(46) }
        guard content.accessibilityChildren()?.isEmpty == false else {
            print("SwiftUI AX children unavailable in fixture for", label)
            return nil
        }
        guard let item = search(content, 0), !item.accessibilityFrame().isEmpty,
            window.frame.intersects(item.accessibilityFrame())
        else { print("Missing or off-screen fixture action", label); exit(46) }
        return item
    }

    static func pressLocal(_ label: String, in window: NSWindow) async {
        guard session && CommandLine.arguments.contains("--local-clicks") else { exit(47) }
        let area = window.contentLayoutRect
        let center: NSPoint
        if let control = localControl(label, in: window) {
            let frame = window.convertFromScreen(control.accessibilityFrame())
            center = NSPoint(x: frame.midX, y: frame.midY)
        } else {
            // Hit the same points measured in the compact fixture captures.
            // Every caller checks the resulting application state.
            switch label {
            case "Stop" where window.level == .statusBar:
                center = NSPoint(x: area.maxX - 46, y: area.midY + 10)
            case "Stop":
                center = NSPoint(x: area.maxX - 54, y: area.minY + 32)
            case "Show Telemetry HUD":
                center = NSPoint(x: area.midX + 98, y: area.maxY - 32)
            case "Clipboard Sync":
                center = NSPoint(x: area.midX + 63, y: area.maxY - 32)
            default: exit(47)
            }
        }
        guard area.contains(center) else { exit(47) }
        await click(center, in: window)
        print("Dispatched fixture window click", label)
    }

    private static func click(_ center: NSPoint, in window: NSWindow) async {
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        // In-process AppKit events addressed solely to this generated window.
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        window.sendEvent(event(.leftMouseDown))
        try? await Task.sleep(for: .milliseconds(350))
    }

    static func pressToolbar(_ label: String, in window: NSWindow) async {
        guard let items = window.toolbar?.visibleItems else { exit(20) }
        for item in items where item.isEnabled {
            guard
                item.label == label || item.toolTip?.hasPrefix(label) == true
                    || (item.label == "Saved" && label == "Export Session Report"), let view = item.view,
                view.window === window
            else { continue }
            let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            await click(center, in: window)
            print("Dispatched fixture toolbar click", label)
            return
        }
        print("Missing toolbar action", label, items.map { ($0.label, $0.toolTip ?? "-") })
        exit(21)
    }

    /// Send only into this fixture's own AppKit menu. No system event posting.
    static func shortcut(_ key: String, in window: NSWindow) async {
        let flags: NSEvent.ModifierFlags = key == "e" ? [.command, .shift] : [.command, .option]
        let code: UInt16 = key == "v" ? 9 : key == "i" ? 34 : key == "t" ? 17 : 14
        guard
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key == "e" ? "E" : key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code),
            let menu = NSApp.mainMenu?.item(withTitle: "Session")?.submenu
        else { exit(10) }
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        guard menu.items.contains(where: { $0.keyEquivalent == key && $0.isEnabled }) else { exit(10) }
        guard menu.performKeyEquivalent(with: event) else {
            print("Unmatched fixture shortcut", key, menu.items.map { $0.title })
            exit(11)
        }
        try? await Task.sleep(for: .milliseconds(350))
        print("Verified local Session menu shortcut", key)
    }
    public static func snapshot(
        _ role: String, inspect: ((NSWindow, String) async -> Void)? = nil,
        afterSnapshots: (() async -> Void)? = nil, afterEscape: (() -> Bool)? = nil
    ) {
        let name = role + (session ? "-session" : (retry ? "-retry" : ""))
        guard enabled else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard
                let window = NSApp.windows.first(where: { $0.isVisible && $0.level == .normal && $0.contentView != nil }
                ), let view = window.contentView
            else { exit(2) }
            if session && role == "viewer" {
                window.level = .floating
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                window.center()
            }
            window.orderFrontRegardless()
            var sizes = [("light", 620, 660), ("dark", 500, 590)]
            if session { sizes.append(("compact", 480, role == "viewer" ? 320 : 520)) }
            if session && role == "viewer" && CommandLine.arguments.contains("--wide") {
                sizes[0] = ("light", 920, 628)
            }
            for (theme, w, h) in sizes {
                NSApp.appearance = NSAppearance(named: theme == "light" ? .aqua : .darkAqua)
                window.appearance = NSApp.appearance
                view.appearance = NSApp.appearance
                NotificationCenter.default.post(name: Notification.Name("NearviewFixtureTheme"), object: theme)
                window.setContentSize(NSSize(width: w, height: h))
                window.orderFrontRegardless()
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(nanoseconds: 350_000_000)
                if let inspect { await inspect(window, theme) }
                write(view.superview ?? view, name: "\(name)-\(theme)")
                if role == "host" && session {
                    guard
                        let panel = NSApp.windows.first(where: { $0.level == .statusBar && $0.isVisible })?.contentView
                    else { exit(6) }
                    write(panel, name: "indicator-\(theme)")
                }
            }
            if let afterSnapshots { await afterSnapshots() }
            if session, let afterEscape {
                guard
                    let escape = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
                        charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)
                else { exit(7) }
                _ = window.performKeyEquivalent(with: escape)
                try? await Task.sleep(nanoseconds: 175_000_000)
                guard afterEscape() else { exit(8) }
                print("Escape and session cleanup passed")
            }
            exit(0)
        }
    }
}

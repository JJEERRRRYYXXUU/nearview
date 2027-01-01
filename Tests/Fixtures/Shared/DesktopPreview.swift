import AppKit
import ClientCore
import SharedProtocol
import SwiftUI
import TransportCore
import Vision

public struct ThemePreview<Content: View>: View {
    @State private var dark = false
    private let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        if Preview.enabled {
            content.environment(\.colorScheme, dark ? .dark : .light)
                .allowsHitTesting(Preview.session && CommandLine.arguments.contains("--local-clicks")
                                  || Preview.studio && CommandLine.arguments.contains("--device-actions"))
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
    nonisolated static let relayProbes = Locked(0)
    nonisolated static let invitation = String(repeating: "unusable-fixture-code-", count: 7)
    static var studio: Bool { enabled && CommandLine.arguments.contains("--studio") }
    static var ready: Bool { studio && CommandLine.arguments.contains("--ready") }
    static var missing: Bool { studio && CommandLine.arguments.contains("--missing") }
    public static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--fixture") }
    public static var session: Bool { enabled && ProcessInfo.processInfo.arguments.contains("--session") }
    public static var retry: Bool { enabled && ProcessInfo.processInfo.arguments.contains("--retry") }
    @discardableResult static func write(_ view: NSView, name: String) -> CGImage? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(3) }
        view.cacheDisplay(in: view.bounds, to: rep)
        do {
            guard let png = rep.representation(using: .png, properties: [:]) else { exit(4) }
            try png.write(to: URL(fileURLWithPath: ".build/\(name).png"))
        } catch { exit(5) }
        return rep.cgImage
    }
    /// Recognize only the disposable fixture bitmap, not pixels from any
    /// other window. This checks what was actually visible after layout,
    /// including when SwiftUI withholds the virtual accessibility children.
    private static func verifyLayout(_ image: CGImage?, frame: CGRect, name: String) async {
        guard studio, CommandLine.arguments.contains("--verify-layout"), !name.hasSuffix("-large"),
              name.hasPrefix("host-") || name.hasPrefix("viewer-") && !session else { return }
        guard let image, frame.width == 700, frame.height == 470 else { exit(58) }
        // Vision can compile a model on first use. Preserve the bitmap first
        // and leave the main actor free for the panel and menu during OCR.
        let lines = await Task.detached(priority: .utility) { () -> [(String, CGRect)] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.recognitionLanguages = ["en-US"]
            do { try VNImageRequestHandler(cgImage: image).perform([request]) }
            catch { print("Cannot check synthetic labels"); exit(58) }
            return (request.results ?? []).compactMap { row -> (String, CGRect)? in
                guard let result = row.topCandidates(1).first else { return nil }
                let box = row.boundingBox
                let rect = CGRect(x: box.minX * frame.width, y: (1 - box.maxY) * frame.height,
                                  width: box.width * frame.width, height: box.height * frame.height)
                let text = result.string.lowercased().filter { $0.isLetter || $0.isNumber }
                return (text, rect)
            }
        }.value
        guard !lines.contains(where: { text, _ in
            text.contains("n0publish") || text.contains("endpointid") || text.contains("https")
                || text.range(of: "[0-9a-f]{32}", options: .regularExpression) != nil
        }) else { print("Unexpected technical detail on a primary surface"); exit(59) }
        func box(_ label: String, in region: CGRect) -> CGRect {
            guard let item = lines.first(where: { $0.0.contains(label) && region.contains($0.1) }) else {
                print("Missing or clipped", label, name, lines.map { $0.0 })
                exit(60)
            }
            return item.1
        }
        let left = CGRect(x: 16, y: 68, width: 328, height: 386)
        let right = CGRect(x: 356, y: 68, width: 328, height: 386)
        if name.hasPrefix("host-") {
            let window = !session && CommandLine.arguments.contains("--window")
            let empty = missing || CommandLine.arguments.contains("--empty")
            let picker = box(window ? "designdraft" : empty ? "chooseadisplay" : "builtin", in: left)
            let toggle = box(window ? "windowsareviewonly" : "allowdisplayswitching", in: left)
            let mode = box("window", in: left)
            guard mode.maxY + 4 < picker.minY, picker.maxY + 4 < toggle.minY,
                  picker.height >= 9, toggle.maxY + 28 < left.maxY else { exit(61) }
            _ = box(session ? "stop" : "startsharing", in: right)
            _ = box("pairdevice", in: right)
            if studio && !ready && !session && !retry {
                _ = box("nodevicespaired", in: right)
                guard !lines.contains(where: { $0.0.contains("remove") || $0.0.contains("verifyid") })
                else { exit(84) }
            }
            _ = box("screen", in: CGRect(x: 356, y: 418, width: 328, height: 36))
            print("Visible picker", picker.integral, "between selector and toggle", name)
        } else if ready && !CommandLine.arguments.contains("--single") {
            _ = box("studiomac", in: left)
            _ = box("macbookpro", in: right)
            _ = box("directp2p", in: left)
            _ = box("wifi", in: right)
            let one = box("connect", in: left), two = box("connect", in: right)
            guard abs(one.midY - two.midY) < 4 else { exit(61) }
            print("Two visible saved computer cards with aligned Connect actions", name)
        } else {
            _ = box(ready ? "connect" : "paircomputer", in: frame.insetBy(dx: 16, dy: 16))
        }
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
        let probe = studio && window.isSheet && label == "Test Relays" && CommandLine.arguments.contains("--probe")
        guard probe || session && CommandLine.arguments.contains("--local-clicks") else { exit(47) }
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
                center = NSPoint(x: area.maxX - 180, y: area.maxY - 149)
            case "Test Relays" where probe:
                center = NSPoint(x: area.minX + 84, y: area.maxY - 262)
            case "Stats":
                center = NSPoint(x: area.midX + 13, y: area.maxY - 37)
            case "More":
                center = NSPoint(x: area.midX + 149, y: area.maxY - 37)
            default: exit(47)
            }
        }
        guard area.contains(center) else { exit(47) }
        await click(center, in: window)
        print("Dispatched fixture window click", label)
    }

    static func click(_ center: NSPoint, in window: NSWindow) async {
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
                    || (label == "Export Session Report" && (item.label == "Saved"
                        || item.toolTip?.hasPrefix("Session report saved") == true)), let view = item.view,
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
        let shifted = key == "e" || key == "n"
        let flags: NSEvent.ModifierFlags = shifted ? [.command, .shift] : [.command, .option]
        let codes: [String: UInt16] = ["v": 9, "i": 34, "t": 17, "n": 45, "e": 14]
        guard let code = codes[key],
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: shifted ? key.uppercased() : key, charactersIgnoringModifiers: key,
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
            if role == "host" || role == "viewer" && !session {
                sizes = [("light", 700, 470), ("dark", 700, 470)]
                if studio && CommandLine.arguments.contains("--large") { sizes.append(("large", 1140, 752)) }
            }
            if session {
                sizes.append(role == "viewer" ? ("compact", 480, 320) : ("compact", 700, 470))
            }
            if session && role == "viewer" && CommandLine.arguments.contains("--wide") {
                sizes[0] = ("light", 920, 628)
            }
            for (theme, w, h) in sizes {
                NSApp.appearance = NSAppearance(named: theme == "light" ? .aqua : .darkAqua)
                window.appearance = NSApp.appearance
                view.appearance = NSApp.appearance
                NotificationCenter.default.post(name: Notification.Name("NearviewFixtureTheme"), object: theme)
                if role == "host" || role == "viewer" && !session {
                    window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: w, height: h)), display: true)
                } else {
                    window.setContentSize(NSSize(width: w, height: h))
                }
                window.orderFrontRegardless()
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(nanoseconds: 350_000_000)
                if role == "host" || role == "viewer" && !session {
                    print("Studio window", role, theme, window.frame.size, "layout", window.contentLayoutRect.size)
                    guard window.frame.size == NSSize(width: w, height: h) else { exit(52) }
                }
                if let inspect { await inspect(window, theme) }
                let scope = view.superview ?? view
                let file = "\(name)-\(theme)"
                let image = write(scope, name: file)
                await verifyLayout(image, frame: scope.bounds, name: file)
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

/// Disposable presentation-only data. Explicitly cannot dial, listen,
/// approve, resolve a real code or probe a relay.
private struct StudioPeers: PeerEngine {
    func generate() -> Data { Data(repeating: 0, count: 32) }
    func restore(_ data: Data) throws -> any PeerSecret { StudioSecret() }
    func preview(_ code: String) throws -> PeerOffer { throw Fault.unsupported }
    func target(_ saved: String) throws -> PeerTarget {
        guard saved == "fixture-peer" else { throw Fault.unsupported }
        return PeerTarget(pin: try Fingerprint(String(repeating: "F1E3", count: 8)), record: saved)
    }
    func valid(policy: String) -> Bool {
        ["auto", "direct_only"].contains(policy) || policy.hasPrefix("https://")
    }
    func probe(_ urls: [String]) throws -> [UInt32?] {
        Preview.relayProbes.withLock { $0 += 1 }
        return urls.indices.map { $0 == 0 ? 24 : nil }
    }
}

private final class StudioSecret: PeerSecret {
    let pin = try! Fingerprint(String(repeating: "7A0C", count: 8))
    func pairing(host: Bool, policy: String) throws -> any PairingEndpoint { StudioEndpoint(pin: pin) }
    func listen(for target: PeerTarget, policy: String) throws -> any DirectListener { throw Fault.unsupported }
    func listen(for target: PeerTarget, on route: LAN) throws -> any DirectListener { throw Fault.unsupported }
    func connect(to target: PeerTarget, policy: String) throws -> any DirectTransport { throw Fault.unsupported }
}

private final class StudioApproval: PeerApproval {
    let viewerKind: HostViewer.Kind = .androidTablet
    let candidate = try! StudioPeers().target("fixture-peer")
    let current = true
    func approve() throws { throw Fault.unsupported }
    func deny() {}
}

private final class StudioEndpoint: PairingEndpoint {
    let pin: Fingerprint
    let closed = DispatchSemaphore(value: 0)
    init(pin: Fingerprint) { self.pin = pin }
    func issue() throws -> PeerOffer {
        PeerOffer(pin: pin, expires: UInt64(Date().timeIntervalSince1970) + 120,
                  code: Preview.invitation, hasLAN: false)
    }
    func request() throws -> any PeerApproval {
        if CommandLine.arguments.contains("--approval") { return StudioApproval() }
        _ = closed.wait(timeout: .now() + 15)
        throw Fault.closed
    }
    func enroll(_ offer: PeerOffer) throws -> PeerTarget { throw Fault.unsupported }
    func shutdown() { closed.signal() }
}

extension Preview {
    static func studioPairing(_ role: Enrollment.Role, paired: Bool) throws -> Pairing {
        let engine = StudioPeers()
        let vault = Enrollment.inMemory()
        _ = try vault.peerKey(using: engine)
        if paired {
            try vault.pair(engine.target("fixture-peer"), using: engine)
            try vault.rememberPolicy("auto")
            if role == .host && CommandLine.arguments.contains("--multi") {
                _ = try vault.addViewer(DeviceIdentity.ephemeral().pin, target: nil, kind: .android, using: engine)
                _ = try vault.addViewer(DeviceIdentity.ephemeral().pin, target: nil, kind: .computer, using: engine)
            }
            if role == .mac && !CommandLine.arguments.contains("--single") {
                let local = Pairing(.mac, vault: vault)
                local.load()
                local.peerText = try DeviceIdentity.ephemeral().pin.display
                local.pair()
                guard local.rename("MacBook Pro") else { throw Fault.validation }
                let address = [192, 168, 20, 2].map(String.init).joined(separator: ".")
                local.rememberConnection(route: .lan, address: address)
            }
        }
        let pairing = Pairing(role, vault: vault, engine: engine)
        if !paired && CommandLine.arguments.contains("--first-launch") { return pairing }
        pairing.selectDirect(true)
        if paired {
            guard pairing.rename(role == .host ? "Paired iPhone" : "Studio Mac") else { throw Fault.validation }
            pairing.rememberConnection(route: .direct)
        }
        return pairing
    }
}

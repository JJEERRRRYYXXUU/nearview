#if os(iOS) && targetEnvironment(simulator)
@testable import ClientCore
import Foundation
import InputCore
import MediaCore
import NativePeer
import QuartzCore
import SharedProtocol
import SwiftUI
import TransportCore
import UIKit

/// Disposable Simulator only. Drive the production phone scene with in-memory
/// enrollment, and observe the real lifecycle callbacks without invoking them.
@main struct PeerStreamProbeApp: App {
    @UIApplicationDelegateAdaptor(PhoneOrientation.self) private var orientation
    @StateObject var test = DirectCheck()
    var body: some Scene {
        WindowGroup {
            PhoneScene(model: test.phone, pairing: test.pairing)
                .overlay(alignment: .top) {
                    if !test.command.isEmpty {
                        Text(test.command).foregroundStyle(.white).allowsHitTesting(false)
                    }
                }
                .task { await test.run() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) {
                    _ in
                    test.background()
                }
        }
    }
}

@MainActor final class DirectCheck: ObservableObject {
    let phone = PhoneModel()
    let pairing = Pairing(.phone, vault: .inMemory(), engine: NativePeers.engine,
                          tablet: UIDevice.current.userInterfaceIdiom == .pad)
    private var once = false
    @Published var command = ""
    private let tablet = UIDevice.current.userInterfaceIdiom == .pad
    var pauses = 0
    var stage = "start"
    func url(_ name: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("nvcheck-" + name) }
    func send(_ name: String, _ value: String = "ok") {
        do { try Data(value.utf8).write(to: url(name), options: .atomic) } catch {
            fatalError("Could not signal test driver")
        }
    }
    func wait(_ name: String, _ ready: () -> Bool) async throws {
        stage = name
        for _ in 0..<650 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(60))
        }
        throw Fault.timeout
    }
    func file(_ name: String) async throws -> String {
        try await wait(name) { FileManager.default.fileExists(atPath: url(name).path) }
        let path = url(name)
        let value = try String(contentsOf: path, encoding: .utf8)
        try FileManager.default.removeItem(at: path)
        return value
    }
    func background() {
        pauses += 1
        send(
            "covered-\(pauses)",
            (phone.veiled && phone.receiver == nil && phone.geometry == nil && !phone.interactive
                && phone.input.sticky.isEmpty && !phone.input.dragging) ? "ok" : "failed")
    }
    func rotate(_ rx: Receiver, cycle: Int) async throws {
        guard let pad = phone.input.pad, let window = pad.window, let lease = phone.input.lease,
              let source = phone.geometry, let screen = window.windowScene?.screen else { throw Fault.state }
        func layer(in node: UIView) -> CAMetalLayer? {
            if let canvas = node as? VideoCanvas {
                return canvas.layer.sublayers?.first { $0 is CAMetalLayer } as? CAMetalLayer
            }
            for child in node.subviews {
                if let found = layer(in: child) { return found }
            }
            return nil
        }
        guard let original = layer(in: window) else { throw Fault.missing }
        defer {
            command = ""
            if !tablet { PhoneOrientation.set(PhoneOrientation.automatic, window: window) }
        }
        var steps = ["landscape", "portrait"]
        if tablet && cycle == 5 { steps.append("resize") }
        for step in steps {
            let wide = step == "landscape"
            if tablet { command = "\(step) \(cycle)" }
            else { PhoneOrientation.set(wide ? .landscapeRight : .portrait, window: window) }
            try await wait(step) {
                let frame = window.bounds
                return (frame.width > frame.height) == wide && frame.size == pad.bounds.size
                    && (step != "resize" || frame.width < 600)
                    && self.phone.viewport.mode == (wide || self.tablet ? .fit : .readable)
                    && original.drawableSize == CGSize(width: frame.width * screen.scale, height: frame.height * screen.scale)
            }
            let rendered = rx.trace.total(.gpuDone), audio = rx.trace.total(.audioDecode)
            try await wait("post-rotation-media") {
                rx.trace.total(.gpuDone) > rendered + 3 && rx.trace.total(.audioDecode) > audio + 3
            }
            guard phone.receiver === rx, phone.geometry == source, rx.active,
                  phone.input.lease == lease, phone.input.pad === pad, layer(in: window) === original,
                  rx.videoSpec?.width == source.width, rx.videoSpec?.height == source.height
            else { throw Fault.validation }
            if step == "resize" { send("resized") }
        }
    }
    /// Synthetic contacts, real Swift → QUIC → host authority. Run after
    /// each reconnect and display change before using the keyboard proxy.
    func gesturesIntoRecorder() throws {
        stage = "trackpad"
        guard let lease = phone.input.lease, phone.input.gesturePlatform == "macos" else { throw Fault.state }
        let pad = TrackpadContacts()
        var prefs = TrackpadPreferences()
        prefs.swipe = .windows
        func send(_ effects: [TrackpadContacts.Effect]) throws {
            for effect in effects {
                guard case .send(let payload, _) = effect,
                      phone.input.sendGesture(payload, expected: lease) else { throw Fault.validation }
            }
        }
        func points(_ count: Int, _ x: Int = 0, _ y: Int = 0) -> [CGPoint] {
            (0..<count).map { CGPoint(x: 50 + 30 * $0 + x, y: 100 + y) }
        }
        func start(_ count: Int, _ time: Double) throws {
            try send(pad.begin(points(count), time: time, preferences: prefs, platform: "macos", reduceMotion: true))
        }
        try start(2, 1)
        try send(pad.end(time: 1.1))
        try start(2, 2)
        try send(pad.move(points(2, 12, -8), time: 2.02))
        try send(pad.end(time: 2.04))
        try start(3, 3)
        try send(pad.move(points(3, 48), time: 3.05))
        try send(pad.cancel())
        try start(4, 4)
        try send(pad.move(points(4, -48), time: 4.06))
        try send(pad.end(time: 4.08))
    }
    func typeIntoRecorder() throws {
        stage = "native-keyboard"
        phone.input.openKeyboard()
        guard let pad = phone.input.pad, let dock = pad.subviews.compactMap({ $0 as? TypingDock }).first,
            let proxy = dock.subviews.compactMap({ $0 as? UITextView }).first, proxy.isFirstResponder
        else { throw Fault.state }
        dock.toggle(227)
        proxy.insertText("c")
        proxy.insertText("é漢🎹")
        proxy.insertText("\n")
        dock.toggle(224)
        pad.dismissKeyboard()
        guard !phone.input.keyboardOpen && phone.interactive else { throw Fault.validation }
        phone.input.toggleDev()
    }
    func run() async {
        guard !once else { return }
        once = true
        do {
            try await wait("renderer") { phone.rendererReady && !phone.veiled && pairing.supportsDirect }
            send("ready")
            let code = try await file("code")
            pairing.review(code)
            pairing.relay = .direct
            guard let host = pairing.directOffer?.pin, let pin = pairing.localPin, pairing.direct,
                pairing.directOffer?.hasLAN == true, pairing.validPolicy
            else { throw Fault.state }
            send("host", host.display)
            send("viewer", pin.display)
            guard try await file("review") == "match" else { throw Fault.unauthorized }
            pairing.joinDirect()
            try await wait("pair") { !pairing.busy && pairing.saved == host }
            send("paired")
            guard try await file("armed") == "ok" else { throw Fault.state }
            phone.connect(pairing)
            var sharing: UInt64?
            weak var previous: Receiver?
            for cycle in 0...5 {
                try await wait("connect-\(cycle)") {
                    guard let rx = self.phone.receiver, rx !== previous else { return false }
                    return rx.active && rx.isDirect && self.phone.geometry != nil && !self.phone.veiled
                        && rx.sharingGeneration != nil && rx.clock != nil
                }
                guard let rx = phone.receiver, let generation = rx.sharingGeneration, generation > 0,
                    sharing == nil || generation == sharing
                else { throw Fault.unauthorized }
                sharing = generation
                previous = rx
                try await wait("media-\(cycle)") {
                    guard let path = rx.trace.features.path.transport else { return false }
                    return path.route != .relay && rx.trace.total(.gpuDone) > 20 && rx.trace.total(.audioDecode) > 15
                        && self.phone.info.contains(path.route.rawValue)
                }
                #if NEARVIEW_VIEW_ONLY_TEST
                guard !phone.interactive && phone.input.sticky.isEmpty && !phone.input.dragging,
                      phone.input.gesturePlatform == nil else {
                    throw Fault.unauthorized
                }
                #else
                if cycle == 0 {
                    guard !phone.interactive else { throw Fault.unauthorized }
                    send("view-only")
                }
                try await wait("grant-\(cycle)") { self.phone.interactive && self.phone.quality?.preset == .sharpText }
                guard !phone.input.dragging && phone.input.sticky.isEmpty else { throw Fault.validation }
                if cycle == 0 {
                    phone.input.mode = .direct
                    phone.input.toggleDev()
                }
                guard phone.input.mode == .direct && phone.input.showDev else { throw Fault.validation }
                if cycle == 0 || cycle == 5 {
                    try await rotate(rx, cycle: cycle)
                    try await wait("displays-\(cycle)") { self.phone.displays?.displays.count == 2 }
                    for (id, width) in [(UInt32(2), 1024), (UInt32(1), 960)] {
                        let prior = phone.geometry?.generation
                        let audio = rx.trace.total(.audioDecode)
                        phone.viewport.zoomIn()
                        guard phone.viewport.zoom > 1, rx.selectDisplay(id) else { throw Fault.state }
                        try await wait("display-\(cycle)-\(id)") {
                            self.phone.displays?.active.id == id && self.phone.geometry?.generation != prior
                                && self.phone.geometry?.width == width && rx.videoSpec?.width == width
                                && self.phone.viewport.mode == (self.tablet ? .fit : .readable)
                                && self.phone.viewport.zoom == (self.tablet ? 1 : 2)
                        }
                        let rendered = rx.trace.total(.gpuDone)
                        try await wait("picture-\(cycle)-\(id)") {
                            rx.trace.total(.gpuDone) > rendered && rx.trace.total(.audioDecode) > audio + 3
                                && self.phone.interactive
                        }
                        if id == 2 {
                            for choice in [ViewingQuality.dataSaver, .balanced, .sharpText] {
                                let old = phone.geometry?.generation
                                guard rx.selectQuality(choice) else { throw Fault.state }
                                try await wait("quality-\(cycle)-\(choice.label)") {
                                    self.phone.geometry?.generation != old && self.phone.interactive
                                        && self.phone.quality?.preset == choice
                                        && rx.videoSpec?.width == (choice == .dataSaver ? 960 : 1024)
                                        && rx.videoSpec?.height == (choice == .dataSaver ? 720 : 768)
                                }
                            }
                        }
                        guard phone.receiver === rx, rx.sharingGeneration == sharing, phone.interactive,
                            rx.trace.total(.audioUnavailable) == 0 else { throw Fault.validation }
                    }
                }
                try gesturesIntoRecorder()
                try typeIntoRecorder()
                phone.input.toggle(227)
                phone.input.toggleDrag()
                guard phone.input.sticky.contains(227), phone.input.dragging, phone.interactive else { throw Fault.state }
                #endif
                guard rx.trace.total(.failure) == 0 && phone.receiver === rx && !phone.veiled else { throw Fault.state }
                send(
                    "view-\(cycle)",
                    "\(rx.trace.total(.gpuDone)) \(rx.trace.total(.audioDecode)) \(phone.info.contains("LAN") ? "LAN":"direct")"
                )
                if cycle < 5 {
                    if tablet { command = "background \(cycle)" }
                    try await wait("background-\(cycle)") { self.pauses > cycle }
                    command = ""
                }
            }
            try await wait("final-stop") {
                phone.receiver == nil && !phone.reconnecting && !phone.interactive && phone.geometry == nil
                    && phone.message == "Sharing ended on the host."
            }
            send("stopped")
            if tablet { command = "stopped" }
        } catch { send("error", stage) }
    }
}
#endif

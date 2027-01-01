#if canImport(Testing) && os(macOS)
import AppKit
@testable import ClientCore
import HostCore
import InputCore
import NativePeer
import SharedProtocol
import SwiftUI
import Testing
import TransportCore
@testable import Verification

extension VerificationTests {
    @Test func computerNamesAndHostPresentationWiring() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        for folder in ["Apps/PhoneViewer", "Apps/MacViewer", "Apps/AndroidViewer/app/src/main"] {
            let contents = try #require(FileManager.default.enumerator(at: root.appendingPathComponent(folder),
                                                                      includingPropertiesForKeys: nil))
            var combined = ""
            for case let path as URL in contents where ["swift", "kt", "plist", "xml"].contains(path.pathExtension) {
                combined += try String(contentsOf: path, encoding: .utf8)
            }
            for copy in ["Nearby Mac", "Paired Mac", "Saved Macs", "Approve on Mac", "Pair Mac", "Scan Mac QR"] {
                #expect(!combined.contains(copy))
            }
            #expect(combined.contains("Saved Computers") && combined.contains("Pair Computer"))
            #expect(combined.contains("Nearby Computers"))
            #expect(combined.contains("Approve on Host"))
        }
        let host = try String(contentsOf: root.appendingPathComponent("Apps/Host/NearviewHost.swift"), encoding: .utf8)
        #expect(host.components(separatedBy: ".sheet(").count == 2)
        #expect(!host.contains(".alert(") && !host.contains(".confirmationDialog("))
        #expect(host.contains("No devices paired") && host.contains("viewer.id == model.connectedViewer"))
        #expect(!host.contains("Button(role: .destructive) { model.presentation.requestRemoval"))
    }

    @Test func desktopHostWindowAndMenuAgree() {
        func state(_ active: Bool, _ viewing: Bool, _ interactive: Bool, _ returning: Bool,
                   _ authorized: Bool, _ pairing: Bool = true) -> HostDashboard {
            HostDashboard(active: active, viewing: viewing, interactive: interactive, returning: returning,
                          authorized: authorized, canPair: pairing)
        }
        let idle = state(false, false, false, false, false)
        #expect(idle.title == "Ready" && !idle.canStop && !idle.canRevoke && idle.canPair)
        #expect(!state(false, false, false, false, false, false).canPair)
        let armed = state(true, false, false, false, false)
        #expect(armed.phase == .armed && armed.menuTitle == "Armed" && armed.canStop && armed.canPair)
        let watching = state(true, true, false, true, false)
        #expect(watching.title == "Live • View Only" && watching.menuTitle == "Live")
        let controlling = state(true, true, true, true, true)
        #expect(controlling.title == "Live • Control" && controlling.menuTitle == "Control")
        let paused = state(true, true, false, true, true)
        let returning = state(true, false, false, true, true)
        #expect(paused.phase == .viewing && returning.phase == .waiting)
        for snapshot in [controlling, paused, returning] {
            #expect(snapshot.canStop && snapshot.canRevoke && snapshot.canPair)
        }
    }

    @Test @MainActor func desktopRosterSurvivesMigrationAndTargetedRemoval() async throws {
        let storage = Enrollment.inMemory()
        let cold = Pairing(.host, vault: storage)
        await cold.restoreIfPaired()
        #expect(cold.viewers.isEmpty && cold.saved == nil && cold.localPin == nil)
        let local = try storage.identity()
        let a = try DeviceIdentity.ephemeral(), b = try DeviceIdentity.ephemeral(), c = try DeviceIdentity.ephemeral()
        try storage.pair(a.pin)
        var card = SavedPeerCard(a.pin)
        card.name = "iPhone"
        try storage.saveCard(card, for: a.pin, direct: false)
        let host = Pairing(.host, vault: storage)
        await host.restoreIfPaired()
        #expect(host.viewers.count == 1 && host.saved == a.pin && host.savedName == "iPhone")
        #expect(host.localPin == local.pin)
        _ = try storage.addViewer(b.pin, target: nil, kind: .android, using: nil)
        _ = try storage.addViewer(c.pin, target: nil, kind: .computer, using: nil)
        host.refreshViewers()
        #expect(host.viewers.map(\.name) == ["iPhone", "Android", "Laptop"])
        let original = host.viewers[0], second = host.viewers[1]
        host.connected(second)
        #expect(host.viewers[1].lastConnected != nil && host.viewers[0].lastConnected == nil)
        #expect(host.removeViewer(original))
        #expect(host.viewers.map(\.pin) == [b.pin,c.pin] && host.saved == b.pin)
        #expect(try storage.savedPeer() == nil)
        let restarted = Pairing(.host, vault: storage)
        await restarted.restoreIfPaired()
        #expect(restarted.viewers == host.viewers)
        #expect(!restarted.removeViewer(original) && !restarted.rename(original, to: "Stale"))
        for entry in restarted.viewers { #expect(restarted.removeViewer(entry)) }
        #expect(restarted.viewers.isEmpty && restarted.saved == nil)
        let last = Pairing(.host, vault: storage)
        await last.restoreIfPaired()
        #expect(last.viewers.isEmpty && last.saved == nil && last.selectedViewer == nil)
    }

    @Test @MainActor func oneHostPresenterForIdleLiveAndMenu() throws {
        let vault = Enrollment.inMemory()
        let record = try vault.addViewer(DeviceIdentity.ephemeral().pin, target: nil, kind: .tablet, using: nil)[0]
        for live in [false, true] {
            let state = HostDashboard(active: live, viewing: live, interactive: live, returning: false,
                                      authorized: live, canPair: true)
            var panel = HostPresentation()
            panel.verify(nil)
            panel.requestRemoval(nil)
            #expect(panel.sheet == nil && panel.confirmation == nil)
            panel.openPairing(when: state)
            #expect(panel.sheet == .pair)
            panel.sheet = nil
            panel.verify(record)
            #expect(panel.sheet == .verify && panel.inspected == record)
            panel.requestRemoval(record)
            panel.openPairing(when: state)
            #expect(panel.confirmation == .remove(record) && panel.sheet == .verify)
            panel.cancelConfirmation()
            #expect(panel.sheet == .verify && panel.confirmation == nil)
            panel.sheet = .settings
            panel.openPairing(when: state)
            #expect(panel.sheet == .pair && panel.inspected == nil)
            panel.sheet = nil
            panel.requestRemoval(record)
            #expect(panel.sheet == .confirm && panel.confirmation == .remove(record))
            panel.cancelConfirmation()
            #expect(panel == HostPresentation())
        }
    }

    @Test @MainActor func oneInitialPreviewPerForegroundSelection() async throws {
        let preview = SourcePreview()
        func automatic(_ allowed: Bool, front: Bool = true, loading: Bool = false) -> Bool {
            preview.shouldLoad(screen: allowed, foreground: front, console: true, sharing: false, loading: loading)
        }
        #expect(!automatic(false) && !automatic(true, front: false) && !automatic(true, loading: true))
        var captures = 0
        for choice: SourcePreview.Source in [.display(1), .window(8), .display(2)] {
            preview.clear()
            try #require(automatic(true))
            preview.refresh(choice, while: { true }) {
                captures += 1
                return try #require(ImageRenderer(content: Color.black.frame(width: 32, height: 22)).cgImage)
            }
            #expect(!automatic(true))
            for _ in 0..<30 where preview.phase == .loading { try await Task.sleep(for: .milliseconds(5)) }
            #expect(preview.source == choice && preview.image != nil && !automatic(true))
        }
        #expect(captures == 3)
    }

    @Test func desktopStudioWindowsAndPermissionStates() {
        let content = HostStudioLayout.minimum
        #expect(content.width == 700 && content.height + 52 == 470)
        for size in [content, CGSize(width: 883, height: 586), CGSize(width: 1512, height: 900)] {
            let studio = HostStudioLayout(size: size)
            let safe = CGRect(origin: .zero, size: size).insetBy(dx: 16, dy: 16)
            #expect(safe.contains(studio.source))
            #expect(safe.contains(studio.status))
            #expect(studio.source.height == studio.status.height && studio.source.height >= 386)
            #expect(studio.source.width >= 328 && studio.status.width >= 328)
            #expect(studio.status.minX - studio.source.maxX == 12)
        }
        for accessibility in [false, true] {
            for posting in [false, true] {
                let permissions = HostPermissions(screen: true, accessibility: accessibility, posting: posting)
                #expect(permissions.control == (accessibility && posting))
            }
        }
    }

    @Test @MainActor func desktopStudioLabelContrast() throws {
        func rgb(_ value: Color, _ appearance: NSAppearance) throws -> [Double] {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = NSColor(value).usingColorSpace(.sRGB)
            }
            let color = try #require(resolved)
            return [color.redComponent, color.greenComponent, color.blueComponent].map { Double($0) }
        }
        func lightness(_ rgb: [Double]) -> Double {
            zip(rgb, [0.2126, 0.7152, 0.0722]).reduce(0) { result, pair in
                let c = pair.0
                let linear = c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
                return result + pair.1 * linear
            }
        }
        func contrast(_ a: [Double], _ b: [Double]) -> Double {
            let first = lightness(a), second = lightness(b)
            return (max(first, second) + 0.05) / (min(first, second) + 0.05)
        }
        for name: NSAppearance.Name in [.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            let card = try rgb(NearviewStyle.studioCard, appearance)
            let base = try rgb(NearviewStyle.studioCanvas, appearance)
            for label in [NearviewStyle.studioAction, NearviewStyle.studioDetail, NearviewStyle.studioLive] {
                let ink = try rgb(label, appearance)
                #expect(contrast(ink, base) >= 4.5 && contrast(ink, card) >= 4.5)
                let badge = zip(ink, card).map { $0 * 0.09 + $1 * 0.91 }
                #expect(contrast(ink, badge) >= 4.5)
            }
            let white = [1.0, 1.0, 1.0]
            #expect(try contrast(white, rgb(NearviewStyle.accentFill, appearance)) >= 4.5)
            #expect(try contrast(rgb(NearviewStyle.canvas, appearance), rgb(NearviewStyle.controlFill, appearance)) >= 4.5)
            // The brightest possible backdrop for a translucent session dock.
            let overlay = try rgb(NearviewStyle.panel, appearance).map { $0 * 0.92 + 0.08 }
            #expect(contrast(white, overlay) >= 4.5)
            #expect(try contrast(rgb(NearviewStyle.exit, appearance), overlay) >= 4.5)
        }
    }

    @Test func desktopStudioConnectionLabels() {
        #expect(TransportRoute.direct.desktopLabel == "Direct P2P")
        #expect(TransportRoute.lan.desktopLabel == "Wi-Fi")
        #expect(TransportRoute.customRelay.desktopLabel == "Custom Relay")
        #expect(TransportRoute.relay.desktopLabel == "Relay")
        #expect(RelayChoice.automatic.desktopLabel == "Auto")
        #expect(RelayChoice.custom.desktopLabel == "Custom")
        #expect(RelayChoice.direct.desktopLabel == "Off")
    }

    @Test @MainActor func compactTelemetryAndReportKeepOnePathReading() throws {
        let trace = try Trace()
        let channel = ClipboardChannel(trace: trace)
        let tools = SessionTools()
        trace.features.path.receive(try PathStatistics(
            link: .wan, targetKbps: 2800, latestUS: 98_000, minimumUS: 81_000,
            smoothedUS: 95_000, jitterUS: 8400, freshnessDrops: 52))
        tools.attach(channel, statistics: trace.features)
        let path = "WAN / Overlay · RTT 98.0 ms"
        let compact = tools.videoReadings(includingPath: false)
        #expect(!compact.contains(path))
        #expect(tools.videoReadings.filter { $0 == path }.count == 1)
        #expect(tools.videoReadings.filter { $0 != path } == compact)
        let report = tools.videoReport.components(separatedBy: "\n")
        #expect(report.filter { $0 == path }.count == 1)
        #expect(report.contains("Target 2800 kb/s"))
        tools.detach()
        #expect(tools.videoReadings.isEmpty && tools.videoReport.isEmpty)
    }

    @Test @MainActor func desktopPreviewPreservesAspectAndBounds() throws {
        for size in [CGSize(width: 2476, height: 1600), CGSize(width: 1080, height: 1920),
                     CGSize(width: 500, height: 300), CGSize(width: 16384, height: 8192)] {
            let result = try SourcePreview.dimensions(size)
            #expect(result.width <= min(size.width, 680) && result.height <= min(size.height, 460))
            #expect(abs(result.width / size.width - result.height / size.height) < 0.001)
        }
        #expect(throws: Fault.self) { try SourcePreview.dimensions(.zero) }
        #expect(throws: Fault.self) { try SourcePreview.dimensions(CGSize(width: 16385, height: 1)) }
        #expect(throws: Fault.self) { try SourcePreview.dimensions(CGSize(width: CGFloat.nan, height: 1)) }
    }

    @Test @MainActor func desktopPreviewCancelsStaleImagesAndDeniesPermissionLoss() async throws {
        func sample(_ width: Int) throws -> CGImage {
            let surface = try #require(CGContext(data: nil, width: width, height: 8, bitsPerComponent: 8,
                                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            return try #require(surface.makeImage())
        }
        func waitUntil(_ ready: () -> Bool) async throws {
            let deadline = Mono.ns + 2_000_000_000
            while !ready() {
                guard Mono.ns < deadline else { throw Fault.timeout }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        let preview = SourcePreview()
        let before = try sample(12)
        let after = try sample(26)
        var pending: CheckedContinuation<Void, Never>?
        var returned = false
        preview.refresh(.display(1), while: { true }) {
            await withCheckedContinuation { pending = $0 }
            returned = true
            return before
        }
        try await waitUntil { pending != nil }
        #expect(preview.phase == .loading && preview.image == nil)
        preview.refresh(.window(2), while: { true }) { after }
        try await waitUntil { preview.phase == .ready }
        pending?.resume()
        try await waitUntil { returned }
        #expect(preview.source == .window(2) && preview.image?.width == 26)
        preview.clear()
        #expect(preview.image == nil && preview.phase == .empty && preview.source == nil)

        var captures = 0
        preview.refresh(.display(9), while: { false }) {
            captures += 1
            return before
        }
        #expect(preview.phase == .empty && captures == 0)
        var permission = true
        preview.refresh(.display(3), while: { permission }) {
            captures += 1
            permission = false
            return before
        }
        try await waitUntil { preview.phase == .empty }
        #expect(captures == 1 && preview.image == nil && preview.source == nil)
        preview.refresh(.window(7), while: { true }) { throw Fault.stale }
        try await waitUntil { preview.phase == .unavailable }
        #expect(preview.image == nil && preview.source == .window(7))
        returned = false
        pending = nil
        preview.refresh(.display(4), while: { true }) {
            await withCheckedContinuation { pending = $0 }
            returned = true
            return before
        }
        try await waitUntil { pending != nil }
        preview.clear()
        pending?.resume()
        try await waitUntil { returned }
        #expect(preview.phase == .empty && preview.image == nil && preview.source == nil)
    }

    @Test func desktopChromeInterruptionAndFocus() {
        var state = DesktopChrome()
        #expect(state.visible && state.mayHide)
        state.expire(state.revision)
        #expect(!state.visible)
        #expect(state.shouldReveal(atTopDistance: 0) && state.shouldReveal(atTopDistance: 14))
        #expect(!state.shouldReveal(atTopDistance: 15) && !state.shouldReveal(atTopDistance: -1))
        #expect(!state.shouldReveal(atTopDistance: .nan))
        state.reveal()
        #expect(!state.shouldReveal(atTopDistance: 2))
        for cause: DesktopChrome.Hold in [.hover, .focus, .clipboard, .hud, .menu, .accessibility] {
            let old = state.revision
            state.hold(cause, true)
            state.expire(state.revision)
            #expect(!state.mayHide && state.visible)
            state.hold(cause, false)
            state.expire(old)
            #expect(state.visible && state.mayHide)
            state.expire(state.revision)
            #expect(!state.visible)
        }
        state.hold(.menu, true)
        state.hold(.focus, true)
        state.hold(.menu, false)
        #expect(!state.mayHide)
        state.hold(.focus, false)
        let pending = state.revision
        state.reveal()
        state.expire(pending)
        #expect(state.visible)
        #expect(DesktopChrome.idleMS == 2500 && DesktopChrome.fadeMS == 140)
        #expect(DesktopChrome.fadeDuration(reduceMotion: true) == nil)
        #expect(DesktopChrome.fadeDuration(reduceMotion: false) == 0.14)
    }

    @Test func desktopPointerUsesOnlyFittedPixels() throws {
        for video in [try Geometry(9, width: 2476, height: 1600), try Geometry(10, width: 1080, height: 1920)] {
            for size in [CGSize(width: 480, height: 320), CGSize(width: 621, height: 661), CGSize(width: 980, height: 420)] {
                for scale: CGFloat in [1, 2] {
                    let projection = try #require(DesktopProjection(size: size, geometry: video, scale: scale))
                    let center = CGPoint(x: projection.frame.midX, y: projection.frame.midY)
                    let target = try #require(projection.project(center, excluding: []))
                    #expect(target.x == 0.5 && target.y == 0.5 && target.generation == video.generation)
                    #expect(projection.project(.zero, excluding: []) == nil)
                    let hud = CGRect(x: center.x - 5, y: center.y - 4, width: 10, height: 8)
                    #expect(projection.project(center, excluding: [hud]) == nil)
                    let canvas = CGRect(origin: .zero, size: size)
                    let layout = try #require(RetinaLayout(bounds: canvas, content: projection.frame, scale: scale))
                    #expect(layout.pixels == CGSize(width: size.width * scale, height: size.height * scale))
                }
            }
        }
    }

    @Test func desktopPhysicalKeyMapAndLocalShortcuts() {
        for code in UInt16(0)...UInt16(255) {
            let mapped = MacKeyboard.keyCode(for: code)
            #expect((mapped != nil) == RemoteAction.validUSB(code))
            if let mapped { #expect(MacKeyboard.usage(for: mapped) == code) }
        }
        #expect(MacKeyboard.usage(for: 57) == nil) // A remote Caps Lock cannot be latched.
        #expect(MacKeyboard.isLocal(53, flags: []))
        #expect(MacKeyboard.isLocal(34, flags: [.command, .option]))
        #expect(MacKeyboard.isLocal(9, flags: [.command, .option]))
        #expect(MacKeyboard.isLocal(14, flags: [.command, .shift]))
        #expect(!MacKeyboard.isLocal(8, flags: [.command]))
        #expect(!MacKeyboard.isLocal(9, flags: [.command]))
    }

    private func desktopChannel(_ injector: MockInputInjector, reply: UInt64 = 1) throws -> (RemoteController, InputAuthority) {
        let trace = try Trace()
        let host = try InputAuthority(session: 31, geometry: 12, injector: injector, trace: trace)
        let remote = RemoteController(session: 31, trace: trace) { host.receive($0, now: 2, permitted: true) }
        remote.setGeometry(12)
        let sample = PipelineSample(datagrams: true, queue: 0, codecUS: 5, stale: 0, fps: 60, kbps: 0, pointerHz: 0)
        try remote.receive(Packet(.pipeline, session: 31, id: reply, body: sample.wire))
        try remote.receive(host.enableLocally(now: 1, permitted: true))
        return (remote, host)
    }

    @Test @MainActor func tabletButtonNegotiationAndFocusRelease() throws {
        let ledger = MobileHeld()
        for code: Int32 in [227, -1, -3, -2] { #expect(ledger.change(code, down: true)) }
        #expect(!ledger.change(-4, down: true))
        #expect(ledger.release() == [.button(.secondary, false), .button(.middle, false),
                                     .button(.primary, false), .key(227, false)])
        for id in [PipelineSample.offer, PipelineSample.offer | 1, PipelineSample.middleButtonReply,
                   PipelineSample.middleButtonReply | 1] {
            let sink = MockInputInjector()
            let (remote, host) = try desktopChannel(sink, reply: id)
            let supported = id & 2 != 0
            #expect(remote.supportsMiddleButton == supported)
            #expect(remote.sequence([.button(.middle, true)]) == supported)
            #expect(host.held == (supported ? 1 : 0))
            #expect(remote.interactive)
            host.revoke(.local)
            #expect(host.held == 0)
            #expect(sink.events == (supported ? [.button(.middle, true), .button(.middle, false)] : []))
        }
    }

    @Test @MainActor func desktopKeyboardTrackpadAndFocusRelease() throws {
        let injector = MockInputInjector()
        let (remote, host) = try desktopChannel(injector)
        let input = try #require(MacRemoteInput(remote))
        let target = try ContentPoint(x: 0.125, y: 0.5, generation: 12)
        #expect(input.button(.primary, down: true, at: nil) && injector.events.isEmpty)
        #expect(input.flags(227, .command))
        #expect(input.key(6, down: true) && input.key(6, down: false))
        #expect(input.flags(227, []))
        #expect(injector.events == [.key(227, true), .key(6, true), .key(6, false), .key(227, false)])
        #expect(input.key(4, down: true))
        #expect(input.key(4, down: true, repeating: true))
        #expect(Array(injector.events.suffix(3)) == [.key(4, true), .key(4, false), .key(4, true)])
        #expect(input.button(.secondary, down: true, at: target))
        #expect(input.move(to: target))
        input.scroll(x: 1.25, y: -4.5)
        #expect(injector.events.last == .scroll(1.25, -4.5))
        #expect(host.held == 2)
        #expect(input.release() && input.release() && host.held == 0)
        #expect(Array(injector.events.suffix(2)) == [.button(.secondary, false), .key(4, false)])
        let previous = injector.events.count
        #expect(input.key(4, down: true, repeating: true) && injector.events.count == previous)
        for code in UInt16(4)...UInt16(21) { #expect(input.key(code, down: true)) }
        #expect(host.held == 18 && input.release() && host.held == 0)
        #expect(host.releaseFailures == 0)
    }

    @Test @MainActor func desktopModifierStateAtFirstFocus() throws {
        let injector = MockInputInjector()
        let (remote, host) = try desktopChannel(injector)
        let input = try #require(MacRemoteInput(remote))
        #expect(input.prepare([.shift, .command]))
        #expect(input.prepare([.shift, .command]) && host.held == 2)
        #expect(input.key(6, down: true) && input.key(6, down: false))
        #expect(input.flags(231, [.shift, .command]) && host.held == 3)
        #expect(input.flags(227, [.shift, .command]) && host.held == 2)
        #expect(input.prepare([.command]) && host.held == 1)
        #expect(input.prepare([]) && host.held == 0)
        #expect(injector.events == [.key(225, true), .key(227, true), .key(6, true), .key(6, false),
                                    .key(231, true), .key(227, false), .key(225, false), .key(231, false)])
        #expect(remote.setInputEnabled(false) && !input.prepare(.command) && host.held == 0)
    }

    @Test @MainActor func desktopLeaseBlocksStaleReleaseAndCompositionAfterResume() throws {
        let injector = MockInputInjector()
        let (remote, host) = try desktopChannel(injector)
        let old = try #require(MacRemoteInput(remote))
        #expect(old.key(224, down: true) && host.held == 1)
        #expect(remote.setInputEnabled(false) && host.held == 0 && remote.lease == nil)
        #expect(remote.setInputEnabled(true))
        let current = try #require(MacRemoteInput(remote))
        #expect(current.lease != old.lease)
        #expect(current.key(224, down: true))
        let before = injector.events
        #expect(old.release())
        #expect(!old.key(224, down: false))
        #expect(!remote.sequence([.key(224, false)], expected: old.lease))
        #expect(!remote.compose("stale", expected: old.lease))
        old.scroll(x: 10, y: 10)
        #expect(injector.events == before && host.held == 1)
        #expect(current.release() && host.held == 0)
        remote.setGeometry(13)
        #expect(remote.lease == nil && !current.active)
    }

    @Test func desktopReliableCompositionsReleaseOnPartialSend() throws {
        let injector = MockInputInjector()
        let (remote, host) = try desktopChannel(injector)
        let ticket = try #require(remote.lease)
        #expect(!remote.sequence(Array(repeating: .text("a"), count: 11), expected: ticket))
        #expect(!remote.compose(String(repeating: "\n", count: 33), expected: ticket))
        #expect(injector.events.isEmpty)
        #expect(remote.compose("中文🙂\r\nsecond\tline", expected: ticket))
        #expect(injector.events == [.text("中文🙂"), .key(40, true), .key(40, false), .text("second"),
                                    .key(43, true), .key(43, false), .text("line")])
        #expect(remote.compose(String(repeating: "\n", count: 32), expected: ticket))
        #expect(host.held == 0)
        let trace = try Trace()
        let gate = try InputAuthority(session: 11, geometry: 22, injector: injector, trace: trace)
        let interrupted = RemoteController(session: 11, trace: trace) { packet in
            if packet.kind == .input && packet.id == 2 { return false }
            return gate.receive(packet, now: 2, permitted: true)
        }
        interrupted.setGeometry(22)
        try interrupted.receive(gate.enableLocally(now: 1, permitted: true))
        #expect(!interrupted.compose("\nend"))
        #expect(gate.held == 0 && interrupted.lease == nil && injector.events.last == .key(40, false))
    }

    @Test @MainActor func desktopSavedCardsRemainBoundToOnePinAndRoute() async throws {
        let store = Enrollment.inMemory()
        let model = Pairing(.mac, vault: store)
        await model.restoreIfPaired()
        #expect(model.identity == nil && model.saved == nil)
        model.load()
        let first = try DeviceIdentity.ephemeral().pin
        model.peerText = first.display
        model.pair()
        #expect(model.saved == first)
        #expect(model.rename("   Studio Mac    "))
        #expect(!model.rename("") && !model.rename("split\nline") && !model.rename(String(repeating: "x", count: 49)))
        #expect(!model.rename("Spoof\u{202E}name"))
        let address = [192, 168, 99, 7].map(String.init).joined(separator: ".")
        model.rememberConnection(route: .lan, address: address, port: 49990)
        let reopened = Pairing(.mac, vault: store)
        await reopened.restoreIfPaired()
        #expect(!reopened.busy && reopened.identity?.pin == model.identity?.pin)
        #expect(reopened.saved == first && reopened.savedName == "Studio Mac" && reopened.lastRoute == .lan)
        #expect(reopened.savedAddress == address && reopened.savedPort == 49990)
        let second = try DeviceIdentity.ephemeral().pin
        #expect(try store.card(for: second, direct: false) == nil)
        #expect(try store.card(for: first, direct: true) == nil)
        reopened.revoke()
        #expect(!model.rename("Stale window"))
        #expect(try store.savedPeer() == nil)
        #expect(try store.card(for: first, direct: false) == nil)
        #expect(reopened.lastRoute == nil && reopened.savedAddress.isEmpty && reopened.savedName.isEmpty)
    }

    #if NEARVIEW_NATIVE_PEER
    @Test @MainActor func desktopDirectMacApprovalAndIndependentSavedCards() async throws {
        try await verifySavedMacSwitching(.mac)
    }

    @Test @MainActor func desktopDirectPhoneApprovalAndIndependentSavedCards() async throws {
        try await verifySavedMacSwitching(.phone)
    }

    @MainActor private func verifySavedMacSwitching(_ role: Enrollment.Role) async throws {
        let engine = try #require(NativePeers.engine)
        let store = Enrollment.inMemory()
        let legacy = try DeviceIdentity.ephemeral().pin
        try store.pair(legacy)
        let host = Pairing(.host, vault: .inMemory(), engine: engine)
        let viewer = Pairing(role, vault: store, engine: engine)
        #expect(host.otherMac() == nil && viewer.otherMac() == nil)
        defer { host.cancelInvitation(); viewer.cancelInvitation() }
        func waitUntil(_ ready: () -> Bool) async throws {
            let deadline = Mono.ns + 8_000_000_000
            while !ready() {
                guard Mono.ns < deadline else { throw Fault.timeout }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        host.selectDirect(true)
        host.relay = .direct
        host.createPairingCode(on: .loopbackOnly)
        try await waitUntil { host.directOffer != nil || !host.busy }
        let offer = try #require(host.directOffer)
        viewer.review(offer.code)
        #expect(viewer.direct && viewer.saved == nil && viewer.directOffer?.pin == host.localPin)
        viewer.relay = .direct
        viewer.joinDirect()
        try await waitUntil { host.candidate != nil }
        #expect(host.saved == nil && viewer.saved == nil && host.candidate == viewer.localPin)
        host.approveCandidate()
        try await waitUntil { !host.busy && !viewer.busy }
        #expect(viewer.saved == host.localPin && host.saved == viewer.localPin)
        #expect(try viewer.preparePeer().target.pin == host.localPin)
        #expect(host.rename("Desk viewer"))
        #expect(viewer.rename("Studio"))
        viewer.rememberConnection(route: .direct)
        #expect(viewer.otherMac()?.pin == legacy)
        viewer.selectDirect(false)
        #expect(viewer.saved == legacy && viewer.savedName.isEmpty)
        #expect(viewer.otherMac()?.direct == true && viewer.otherMac()?.pin == host.localPin)
        #expect(viewer.otherMac()?.card.route == .direct && viewer.otherMac()?.card.name == "Studio")
        viewer.selectDirect(true)
        let stale = Pairing(role, vault: store, engine: engine)
        stale.selectDirect(true)
        #expect(stale.savedName == "Studio")
        viewer.revoke()
        #expect(!stale.rename("Stale"))
        #expect(viewer.saved == nil && viewer.otherMac()?.pin == legacy)
        host.revoke()
    }
    #endif
}
#endif

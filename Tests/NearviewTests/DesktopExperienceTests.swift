#if canImport(Testing) && os(macOS)
import AppKit
@testable import ClientCore
import HostCore
import InputCore
import NativePeer
import SharedProtocol
import Testing
import TransportCore
@testable import Verification

extension VerificationTests {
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
        #expect(armed.phase == .armed && armed.menuTitle == "Armed" && armed.canStop && !armed.canPair)
        let watching = state(true, true, false, true, false)
        #expect(watching.title == "Sharing — View Only" && watching.menuTitle == "Sharing")
        let controlling = state(true, true, true, true, true)
        #expect(controlling.title == "Sharing — Interactive" && controlling.menuTitle == "Interactive")
        let paused = state(true, true, false, true, true)
        let returning = state(true, false, false, true, true)
        #expect(paused.phase == .viewing && returning.phase == .waiting)
        for snapshot in [controlling, paused, returning] {
            #expect(snapshot.canStop && snapshot.canRevoke && !snapshot.canPair)
        }
    }

    @Test func desktopChromeInterruptionAndFocus() {
        var state = DesktopChrome()
        #expect(state.visible && state.mayHide)
        state.expire(state.revision)
        #expect(!state.visible)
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

    private func desktopChannel(_ injector: MockInputInjector) throws -> (RemoteController, InputAuthority) {
        let trace = try Trace()
        let host = try InputAuthority(session: 31, geometry: 12, injector: injector, trace: trace)
        let remote = RemoteController(session: 31, trace: trace) { host.receive($0, now: 2, permitted: true) }
        remote.setGeometry(12)
        let sample = PipelineSample(datagrams: true, queue: 0, codecUS: 5, stale: 0, fps: 60, kbps: 0, pointerHz: 0)
        try remote.receive(Packet(.pipeline, session: 31, id: 1, body: sample.wire))
        try remote.receive(host.enableLocally(now: 1, permitted: true))
        return (remote, host)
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

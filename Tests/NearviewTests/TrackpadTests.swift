#if canImport(Testing) && NEARVIEW_NATIVE_PEER
import AppKit
import ClientCore
import Foundation
@testable import HostCore
@testable import InputCore
import SharedProtocol
import Testing
import TransportCore

private final class PadSink: InputInjector {
    var events = [Injection]()
    var failAt: Int?
    func apply(_ event: Injection) -> Bool {
        events.append(event)
        return events.count != failAt
    }
}

/// The live host path prepares Quartz events, but this sink records them
/// without posting system-wide shortcuts into somebody's foreground app.
private final class ZoomSink: InputInjector {
    struct Edge {
        let kind: CGEventType
        let key: Int64
        let flags: CGEventFlags
        let inputQueue: Bool
        let time: UInt64
    }
    let zoom = MacAppZoom()
    let events = Locked([Edge]())
    func apply(_ event: Injection) -> Bool { apply(event, until: .max) }
    func apply(_ event: Injection, until deadline: UInt64) -> Bool {
        guard case .appZoom(let increase) = event,
              let source = CGEventSource(stateID: .privateState) else { return false }
        return zoom.send(increase: increase, source: source, until: deadline) { cg in
            let edge = Edge(kind: cg.type, key: cg.getIntegerValueField(.keyboardEventKeycode),
                            flags: cg.flags, inputQueue: InputDispatch.onInputQueue, time: Mono.ns)
            events.withLock { $0.append(edge) }
        }
    }
}

private func pinchPacket(_ phase: UInt8, _ delta: Int32) -> Data {
    var body = Bytes()
    body.append(Data([7, 1, 2, phase]))
    body.put(delta)
    body.put(Int32(0))
    return body.data
}

private func contacts(_ count: Int, x: Double = 0, y: Double = 0, span: Double = 50) -> [CGPoint] {
    (0..<count).map { CGPoint(x: x + (Double($0) - Double(count - 1) / 2) * span, y: y) }
}
private func bytes(_ events: [TrackpadContacts.Effect]) throws -> Data {
    guard case .send(let payload, _) = events.first else { throw Fault.malformed }
    return payload
}

extension VerificationTests {
    @Test func trackpadContactLockAndCancellation() throws {
        let pad = TrackpadContacts()
        let settings = TrackpadPreferences()
        func begin(_ n: Int, _ time: Double) {
            _ = pad.begin(contacts(n), time: time, preferences: settings, platform: "macos", reduceMotion: false)
        }
        begin(1, 0)
        #expect(pad.end(time: 0.08) == [.click])
        begin(1, 0.2)
        let drag = pad.move(contacts(1, x: 5), time: 0.25)
        #expect(drag.first == .send(Data([7, 1, 5, 1]), haptic: true))
        #expect(try bytes(pad.cancel()) == Data([7, 1, 5, 4]))
        #expect(pad.cancel().isEmpty && !pad.needsFrame)
        begin(2, 1)
        #expect(pad.move(contacts(2, x: 1, span: 52), time: 1.01).isEmpty)
        #expect(pad.end(time: 1.1) == [.send(Data([7, 1, 3]), haptic: true)])
        let mapper = TrackpadTranslator(platform: "macos")
        begin(2, 2)
        let scroll = try bytes(pad.move(contacts(2, x: -10, y: 9, span: 52), time: 2.02))
        #expect(try mapper.translate(scroll) == [.scroll(-10, 9)])
        let locked = try bytes(pad.move(contacts(2, x: -11, y: 12, span: 91), time: 2.04))
        #expect(try mapper.translate(locked) == [.scroll(-1, 3)])
        _ = pad.end(time: 2.05)
        #expect(pad.needsFrame)
        let momentum = try bytes(pad.frame(time: 2.07))
        #expect(momentum.prefix(4) == Data([7, 1, 1, 5]))
        let cancel = pad.begin(contacts(2), time: 2.08, preferences: settings, platform: "macos", reduceMotion: false)
        #expect(try mapper.translate(bytes(cancel)).isEmpty)
        let zoom = try bytes(pad.move(contacts(2, span: 60), time: 2.1))
        #expect(try mapper.translate(zoom) == [.appZoom(increase: true)])
        #expect(pad.move(contacts(2, x: 21, span: 60), time: 2.12).isEmpty)
        #expect(try mapper.translate(bytes(pad.end(time: 2.14))).isEmpty)
        var local = settings
        local.localPinch = true
        _ = pad.begin(contacts(2), time: 3, preferences: local, platform: "macos", reduceMotion: false)
        let resize = pad.move(contacts(2, x: 1, span: 65), time: 3.02)
        #expect(resize == [.zoom(1.3, .zero, CGSize(width: 1, height: 0))])
        #expect(pad.cancel().isEmpty)
    }

    @Test func trackpadPinchTravelAndResetViaNativeBridge() async throws {
        let pad = TrackpadContacts(), host = TrackpadTranslator(platform: "macos")
        for time in [0.0, 2.0] {
            if time > 0 { try await Task.sleep(for: .milliseconds(120)) }
            _ = pad.begin(contacts(2, span: 7), time: time, preferences: .init(), platform: "macos", reduceMotion: false)
            var count = 0
            for frame in 1...36 {
                let effects = pad.move(contacts(2, span: 7 + 8 * Double(frame)), time: time + Double(frame) / 60)
                for effect in effects {
                    let actions = try host.translate(bytes([effect]))
                    count += actions.filter { $0 == .appZoom(increase: true) }.count
                    #expect(actions.count <= 1)
                }
            }
            // Synthetic contact time cannot advance the host's real clock.
            #expect(count == 1)
            let end = time == 0 ? pad.end(time: time + 1) : pad.cancel()
            #expect(try host.translate(bytes(end)).isEmpty)
            #expect(!host.active && !pad.needsFrame)
        }
    }

    @Test func trackpadPinchUsesIncrementalLogScaleAndClosesOnCancellation() throws {
        let pad = TrackpadContacts()
        _ = pad.begin(contacts(2, span: 100), time: 0, preferences: .init(), platform: "macos", reduceMotion: false)
        func check(_ effects: [TrackpadContacts.Effect], _ phase: UInt8, _ delta: Int32, _ velocity: Int32) throws {
            #expect(effects.count == 1)
            let data = try bytes(effects)
            #expect(data.prefix(4) == Data([7, 1, 2, phase]))
            var values = Reader(data.dropFirst(4))
            #expect(try values.read(Int32.self) == delta)
            #expect(try values.read(Int32.self) == velocity)
            #expect(values.left == 0)
        }
        try check(pad.move(contacts(2, span: 108), time: 0.02), 1, 76_961, 3_848)
        #expect(pad.move(contacts(2, x: 20, span: 109), time: 0.025).isEmpty)
        #expect(pad.move(contacts(2, x: 31, span: 110), time: 0.03).isEmpty)
        try check(pad.frame(time: 0.04), 2, 18_349, 917)
        #expect(pad.move(contacts(2, span: 118), time: 0.048).isEmpty)
        #expect(pad.needsFrame)
        try check(pad.cancel(), 4, 0, 0)
        #expect(pad.frame(time: 0.12).isEmpty && !pad.needsFrame)
        #expect(pad.end(time: 0.15).isEmpty)
    }

    @Test func trackpadPinchNeedsFreshTravelToReverseAfterAStalledTouch() throws {
        let pad = TrackpadContacts()
        _ = pad.begin(contacts(2, span: 100), time: 0, preferences: .init(), platform: "macos", reduceMotion: false)
        let begin = try bytes(pad.move(contacts(2, span: 132), time: 0.02))
        #expect(begin.prefix(4) == Data([7, 1, 2, 1]))
        #expect(pad.move(contacts(2, span: 80), time: 0.04).isEmpty)
        #expect(pad.frame(time: 0.12).isEmpty && !pad.needsFrame)
        #expect(pad.move(contacts(2, span: 80), time: 0.13).isEmpty)
        #expect(pad.move(contacts(2, span: 132), time: 0.14).isEmpty)
        #expect(pad.move(contacts(2, span: 124), time: 0.16).isEmpty)
        #expect(pad.move(contacts(2, span: 116), time: 0.18).isEmpty)
        let reverse = try bytes(pad.move(contacts(2, span: 106), time: 0.20))
        #expect(reverse.prefix(4) == Data([7, 1, 2, 2]))
        var fields = Reader(reverse.dropFirst(4))
        #expect(try fields.read(Int32.self) == -115_000)
        #expect(try fields.read(Int32.self) == -1150)
        #expect(try bytes(pad.end(time: 0.21)) == pinchPacket(3, 0))
    }

    @Test @MainActor func trackpadPinchStormPacesQuartzOnTheInputQueue() async throws {
        let sink = ZoomSink(), lane = InputDispatch()
        let host = try InputAuthority(session: 5, geometry: 7, injector: sink, trace: Trace())
        var grant = Reader(try host.enableLocally(now: Mono.ns, permitted: true).body)
        let token = try grant.read(UInt64.self)
        let accepted = Locked(false)
        func deliver(_ packet: Packet) -> Bool {
            lane.edge {
                let ok = host.receive(packet, now: Mono.ns, permitted: true, trackpadEnabled: true)
                accepted.withLock { $0 = ok }
            }
            return accepted.snapshot
        }
        func send(_ id: UInt64, _ phase: UInt8, _ delta: Int32) throws {
            let packet = try RemoteAction.trackpad(pinchPacket(phase, delta)).message(
                session: 5, grant: token, geometry: 7, event: id)
            let count = sink.events.snapshot.count
            try #require(deliver(packet))
            #expect([0, 2].contains(sink.events.snapshot.count - count))
            #expect(host.held == 0)
        }
        #expect(!sink.apply(.appZoom(increase: true))) // UI cannot post.
        let origin = Mono.ns
        for i in UInt64(0)..<200 {
            let target = origin + i * 1_000_000_000 / 120
            let now = Mono.ns
            if target > now { try await Task.sleep(nanoseconds: target - now) }
            if let pulse = host.tick(now: Mono.ns, localConsent: true, permitted: true) {
                let heartbeat = try Packet(.heartbeat, session: 5, id: pulse.id, body: pulse.body)
                try #require(deliver(heartbeat))
            }
            try send(i + 1, i == 0 ? 1 : 2, (i / 20).isMultiple(of: 2) ? 500_000 : -500_000)
        }
        try send(201, 3, 0)
        let events = sink.events.snapshot
        try #require(events.count.isMultiple(of: 2) && events.count >= 4)
        #expect(events.count / 2 <= 1 + Int((Mono.ns - origin) / 100_000_000))
        #expect(Set(events.map(\.key)) == [24, 27])
        for i in stride(from: 0, to: events.count, by: 2) {
            let down = events[i], up = events[i + 1]
            #expect(down.inputQueue && up.inputQueue)
            #expect(down.kind == .keyDown && up.kind == .keyUp && down.key == up.key)
            #expect(down.flags == .maskCommand && up.flags == .maskCommand)
            if i > 0 { #expect(down.time - events[i - 1].time >= 100_000_000) }
        }
        try await Task.sleep(for: .milliseconds(270))
        #expect(host.held == 0 && host.releaseFailures == 0 && sink.events.snapshot.count == events.count)
        print("Pinch replay: 200 packets, \(events.count / 2) shortcuts, \(events.count) Quartz events")
    }

    @Test func trackpadTapSwipeAndSwitcherRouting() throws {
        let pad = TrackpadContacts()
        for n in [3, 4] {
            func begin(_ platform: String = "macos") {
                _ = pad.begin(contacts(n), time: 1, preferences: .init(), platform: platform, reduceMotion: false)
            }
            begin()
            #expect(try bytes(pad.end(time: 1.11)) == Data([7, 1, n == 3 ? 4 : 12]))
            for (dx, dy, opcode) in [(0.0, -41.0, UInt8(8)), (0, 45, 9), (46, 0, n == 3 ? 6 : 10)] {
                begin()
                let effect = pad.move(contacts(n, x: dx, y: dy), time: 1.1)
                #expect(try bytes(effect)[2] == opcode)
                #expect(pad.move(contacts(n, x: -dx, y: -dy), time: 1.2).isEmpty)
                #expect(pad.end(time: 1.28).isEmpty)
            }
            begin()
            #expect(try bytes(pad.move(contacts(n, span: 80), time: 1.1)) == Data([7, 1, 11]))
            _ = pad.cancel()
        }
        _ = pad.begin(contacts(3), time: 2, preferences: .init(), platform: "windows", reduceMotion: false)
        #expect(try bytes(pad.move(contacts(3, x: -33), time: 2.1)) == Data([7, 1, 7, 1, 1]))
        #expect(try bytes(pad.move(contacts(3, x: 20), time: 2.2)) == Data([7, 1, 7, 2, 2]))
        #expect(try bytes(pad.cancel()) == Data([7, 1, 7, 2, 4]))
    }

    @Test func trackpadLeaseOwnershipAndFailedInjection() throws {
        let sink = PadSink(), trace = try Trace()
        let host = try InputAuthority(session: 9, geometry: 1, injector: sink, trace: trace)
        var supported = false
        var sent = [Packet]()
        let remote = RemoteController(session: 9, trace: trace) { packet in
            sent.append(packet)
            return host.receive(packet, now: 3, permitted: true, trackpadEnabled: supported)
        }
        remote.setGeometry(1)
        let body = trace.features.pipeline.local().wire
        try remote.receive(Packet(.pipeline, session: 9, id: PipelineSample.middleButtonReply, body: body))
        let right = Data([7, 1, 3])
        let grant = try host.enableLocally(now: 1, permitted: true)
        try remote.receive(grant)
        let original = try #require(remote.lease)
        #expect(!remote.trackpad(right, expected: original) && sent.isEmpty)
        try remote.receive(Packet(.pipeline, session: 9, id: PipelineSample.macTrackpadReply, body: body))
        try remote.receive(Packet(.pipeline, session: 9, id: PipelineSample.trackpadOffer | 2, body: body))
        #expect(remote.trackpadPlatform == "macos")
        let token = try grant.body.prefix(8).withUnsafeBytes { raw in
            guard raw.count == 8 else { throw Fault.malformed }
            return UInt64(bigEndian: raw.loadUnaligned(as: UInt64.self))
        }
        let unnegotiated = try RemoteAction.trackpad(right).message(session: 9, grant: token, geometry: 1, event: 1)
        #expect(!host.receive(unnegotiated, now: 2, permitted: true))
        supported = true
        #expect(remote.trackpad(Data([7, 1, 5, 1]), expected: original))
        remote.delta(x: 11, y: 2, expected: original)
        #expect(host.held == 1)
        #expect(remote.setInputEnabled(false))
        #expect(sink.events == [.button(.primary, true), .move(11, 2), .button(.primary, false)])
        #expect(!host.receive(unnegotiated, now: 4, permitted: true, trackpadEnabled: true))
        #expect(remote.setInputEnabled(true))
        #expect(!remote.trackpad(right, expected: original))
        let renewed = try #require(remote.lease)
        #expect(remote.trackpad(Data([7, 1, 7, 2, 1]), expected: renewed))
        #expect(host.held == 1)
        host.revoke(.stop, terminal: true)
        #expect(host.held == 0 && sink.events.last == .key(227, false))
        #expect(!remote.trackpad(right, expected: renewed))
        let failure = try InputAuthority(session: 5, geometry: 3, injector: sink, trace: trace)
        var reader = Reader(try failure.enableLocally(now: 1, permitted: true).body)
        let packet = try RemoteAction.trackpad(Data([7, 1, 8])).message(
            session: 5, grant: reader.read(UInt64.self), geometry: 3, event: 1)
        sink.failAt = sink.events.count + 2
        #expect(!failure.receive(packet, now: 3, permitted: true, trackpadEnabled: true))
        #expect(failure.held == 0 && failure.permission == .viewOnly)
        #expect(sink.events.suffix(2).elementsEqual([.key(82, false), .key(224, false)]))
    }

    @Test func trackpadQuartzPixelAxesAndShortcuts() throws {
        let source = try #require(CGEventSource(stateID: .privateState))
        let event = try #require(MacGestureEvents.scroll(source: source, dx: -7, dy: 13))
        #expect(event.type == .scrollWheel)
        #expect(event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1)
        #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 13)
        #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -7)
        #expect(MacGestureEvents.keyFlags(82).contains(.maskNumericPad))
        let mapper = TrackpadTranslator(platform: "macos")
        for (command, key) in [(TrackpadShortcut.allWindows, UInt16(82)), (.expose, 81), (.spaceLeft, 80), (.spaceRight, 79)] {
            let bytes = try #require(command.payload)
            #expect(try mapper.translate(bytes) == [.key(224, true), .key(key, true), .key(key, false), .key(224, false)])
        }
        var taps = ClickSequence()
        for (i, expected) in [1, 2, 1].enumerated() {
            for down in [true, false] {
                let count = taps.count(button: .primary, down: down, location: .zero, now: UInt64(i * 50_000_000))
                #expect(count == expected)
            }
        }
    }

    @Test @MainActor func trackpadMacIndirectInputAndMagnifiedProjection() throws {
        let trace = try Trace()
        let sink = PadSink()
        let host = try InputAuthority(session: 8, geometry: 3, injector: sink, trace: trace)
        let remote = RemoteController(session: 8, trace: trace) { packet in
            host.receive(packet, now: 2, permitted: true, trackpadEnabled: true)
        }
        remote.setGeometry(3)
        for id in [PipelineSample.middleButtonReply, PipelineSample.macTrackpadReply] {
            try remote.receive(Packet(.pipeline, session: 8, id: id, body: trace.features.pipeline.local().wire))
        }
        try remote.receive(host.enableLocally(now: 1, permitted: true))
        let input = try #require(MacRemoteInput(remote))
        var pref = TrackpadPreferences()
        pref.swipe = .windows
        #expect(input.indirect(contacts(3), began: true, at: 1, preferences: pref))
        #expect(input.indirect(contacts(3, x: 48), began: false, at: 1.08, preferences: pref))
        #expect(host.held == 1 && input.inGesture)
        #expect(input.release() && host.held == 0 && !input.inGesture)
        #expect(sink.events.suffix(3) == [.key(41, true), .key(41, false), .key(227, false)])
        #expect(input.magnify(by: 1.01, at: 2))
        #expect(input.magnify(by: 1.15, at: 2.02))
        #expect(input.finishGesture(at: 2.1))
        #expect(sink.events.last == .appZoom(increase: true))
        #expect(host.held == 0)
        let size = CGSize(width: 911, height: 609)
        let geometry = try Geometry(3, width: 2476, height: 1600)
        let base = try Viewport(size: size, geometry: geometry)
        let focus = CGPoint(x: 384, y: 302)
        let zoom = try base.adjusted(factor: 2.1, focus: focus, translation: .zero)
        let projection = try #require(DesktopProjection(size: size, geometry: geometry, scale: 2, content: zoom.frame))
        let expected = try base.content(at: focus)
        let actual = try #require(projection.project(focus, excluding: []))
        #expect(abs(expected.x - actual.x) < 0.0006 && abs(expected.y - actual.y) < 0.0006)
        #expect(projection.project(focus, excluding: [CGRect(origin: .zero, size: size)]) == nil)
        host.revoke(.stop)
    }

    @Test @MainActor func trackpadSettingsGuideAndWindowsStrip() throws {
        let suite = "TrackpadTests-\(nonce())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var value = TrackpadPreferences.read(defaults)
        #expect(value.natural && !value.localPinch && value.threeTap == .middle)
        let mac = TrackpadGuide(platform: .macos, settings: value)
        let pc = TrackpadGuide(platform: .windows, settings: value)
        #expect(mac.horizontal == "Switch Spaces" && mac.up == "Mission Control" && mac.down == "App Exposé")
        #expect(pc.horizontal == "Switch Windows" && pc.up == "Task View" && pc.down == "Show Desktop")
        #expect(pc.rows.count == 4 && mac.rows.count == 4)
        value.natural = false
        value.localPinch = true
        value.threeTap = .keyboard
        value.swipe = .windows
        for speed in [0.5, 1, 1.5, 2] {
            value.speed = speed
            value.save(defaults)
            #expect(TrackpadPreferences.read(defaults) == value)
        }
        let trace = try Trace()
        var actions = [RemoteAction]()
        let remote = RemoteController(session: 10, trace: trace) { p in
            if let action = try? RemoteAction.unpack(p, grant: 3, geometry: 4) { actions.append(action) }
            return true
        }
        remote.setGeometry(4)
        for id in [PipelineSample.middleButtonReply, PipelineSample.trackpadOffer | 2] {
            try remote.receive(Packet(.pipeline, session: 10, id: id, body: trace.features.pipeline.local().wire))
        }
        try remote.receive(Packet(.grant, session: 10, id: 1, body: words(3, 4)))
        let keyboard = try #require(TypingSession(remote))
        #expect(keyboard.windows)
        #expect(keyboard.shortcuts.map(\.name).prefix(7) == ["Snap Left", "Snap Right", "Maximize", "Task View", "Copy", "Paste", "Undo"])
        let snap = try #require(keyboard.shortcuts.first)
        let expected: [[UInt8]] = [[7, 1, 13, 1], [7, 1, 13, 2], [7, 1, 13, 3], [7, 1, 8], [7, 1, 14]]
        for (item, bytes) in zip([0, 1, 2, 3, 7], expected) {
            #expect(keyboard.shortcut(keyboard.shortcuts[item]))
            #expect(actions.removeLast() == .trackpad(Data(bytes)))
        }
        #expect(keyboard.modifier(227))
        #expect(keyboard.shortcut(snap))
        #expect(actions == [.key(227, true), .key(80, true), .key(80, false), .key(227, false)])
        #expect(keyboard.modifiers.isEmpty)
        keyboard.close()
    }
}
#endif

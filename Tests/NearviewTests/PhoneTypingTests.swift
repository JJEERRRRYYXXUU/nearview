#if canImport(Testing)
import ClientCore
import Foundation
import InputCore
import SharedProtocol
import Testing
import Verification

extension VerificationTests {
    @Test func sharedTrackpadRingStaysInsideAllFourEdges() throws {
        let geometry = try Geometry(8, width: 1920, height: 1080)
        let zoom = try Viewport(size: CGSize(width: 390, height: 844), geometry: geometry, zoom: 2)
        for sign: CGFloat in [-1, 1] {
            var cursor = TrackpadCursor(generation: 8)
            cursor.move(CGPoint(x: 4000 * sign, y: 4000 * sign), logicalWidth: 1920, logicalHeight: 1080)
            let point = try #require(cursor.point)
            #expect(point.x == (sign > 0 ? 1 : 0) && point.y == point.x)
            #expect(cursor.marker(in: zoom, radius: 9, following: false) == nil)
            let settled = try zoom.following(point)
            let ring = try #require(cursor.marker(in: settled, radius: 9, following: false))
            #expect(ring.x == (sign > 0 ? 381 : 9))
            #expect(ring == cursor.marker(in: zoom, radius: 9, following: true))
            let truePoint = try #require(cursor.local(in: settled))
            #expect(truePoint.x == (sign > 0 ? 390 : 0))
            #expect(try settled.content(at: truePoint) == point)
        }
    }

    @Test @MainActor func sharedOneShotLockedAndShortcutSafety() throws {
        let sink = MockInputInjector(), trace = try Trace()
        let host = try InputAuthority(session: 8, geometry: 7, injector: sink, trace: trace)
        let time = Mono.ns
        let remote = RemoteController(session: 8, trace: trace) { host.receive($0, now: time + 5, permitted: true) }
        remote.setGeometry(7)
        #expect(TypingSession(remote) == nil)
        try remote.receive(Packet(.pipeline, session: 8, id: 1, body: trace.features.pipeline.local().wire))
        try remote.receive(host.enableLocally(now: time, permitted: true))
        let keys = try #require(TypingSession(remote))
        #expect(keys.modifier(227, nowMS: 10))
        #expect(keys.modifiers[227] == .once && host.held == 1)
        #expect(keys.shortcuts.map(\.name) == ["Copy", "Paste", "Cut", "Undo", "Redo", "All",
                                                "Spotlight", "Switch App", "Save", "Close"])
        #expect(keys.insert("c"))
        #expect(sink.events == [.key(227, true), .key(6, true), .key(6, false), .key(227, false)])
        #expect(host.held == 0 && keys.modifiers.isEmpty)
        #expect(keys.modifier(227, nowMS: 20))
        #expect(keys.modifier(226, nowMS: 30))
        #expect(keys.modifier(227, nowMS: 40))
        #expect(keys.modifiers == [226: .once] && host.held == 1)
        #expect(keys.modifier(226, nowMS: 50))
        #expect(keys.modifier(225, nowMS: 70))
        #expect(keys.modifier(225, nowMS: 69))
        #expect(keys.modifiers.isEmpty && host.held == 0)
        #expect(keys.modifier(227, nowMS: 110))
        #expect(keys.modifier(227, nowMS: 220))
        #expect(keys.modifiers[227] == .locked && host.held == 1)
        #expect(!keys.insert("中文") && !keys.sendDraft("draft"))
        for shortcut in keys.shortcuts { #expect(keys.shortcut(shortcut)) }
        #expect(host.held == 1)
        #expect(keys.modifier(227, nowMS: 230))
        #expect(host.held == 0)
        #expect(keys.modifier(224, nowMS: 300))
        #expect(keys.shortcuts.map(\.name) == ["Ctrl+C", "Ctrl+D", "Ctrl+Z", "Ctrl+L", "Ctrl+R"])
        #expect(keys.shortcut(PhoneTyping.Shortcut.control[0]))
        for key: UInt16 in [40,41,42,43,79,80,81,82,76,74,77,75,78] + Array(58...69) {
            #expect(keys.press(key))
        }
        #expect(keys.modifier(225))
        #expect(keys.modifier(226))
        keys.close()
        keys.close()
        #expect(!keys.press(43))
        #expect(host.held == 0 && keys.modifiers.isEmpty && host.releaseFailures == 0)
        let next = try #require(TypingSession(remote))
        #expect(next.modifier(227))
        #expect(remote.setInputEnabled(false))
        #expect(host.held == 0 && !next.active)
        #expect(remote.setInputEnabled(true))
        #expect(!next.insert("s"))
        next.close()
        #expect(host.held == 0 && remote.interactive)
    }

    @Test @MainActor func sharedComposeUnicodeExplicitNewlinesAndCutoff() throws {
        let sink = MockInputInjector(), trace = try Trace()
        let host = try InputAuthority(session: 15, geometry: 2, injector: sink, trace: trace)
        let now = Mono.ns
        let remote = RemoteController(session: 15, trace: trace) { host.receive($0, now: now + 50, permitted: true) }
        remote.setGeometry(2)
        try remote.receive(host.enableLocally(now: now, permitted: true))
        let keyboard = try #require(TypingSession(remote))
        #expect(keyboard.insert("é🙂"))
        #expect(keyboard.sendDraft("你好\r\nA\tB"))
        #expect(sink.events == [.text("é🙂"), .text("你好"), .key(40,true), .key(40,false), .text("A"),
                                .key(43,true), .key(43,false), .text("B")])
        let count = sink.events.count
        for invalid in ["", "\0", "before\u{1B}after", String(repeating: "\n", count: 33),
                        String(repeating: "🎹", count: 2049)] {
            #expect(!PhoneTyping.valid(invalid))
            #expect(!keyboard.sendDraft(invalid))
        }
        #expect(sink.events.count == count)
        let draft = String(repeating: "élève🙂漢字", count: 400)
        #expect(keyboard.sendDraft(draft))
        let restored = sink.events.dropFirst(count).compactMap { if case .text(let value) = $0 { value } else { nil } }
        #expect(restored.joined() == draft)
        #expect(keyboard.modifier(227))
        host.revoke(.locked, terminal: true)
        remote.invalidate()
        keyboard.close()
        #expect(host.held == 0 && host.releaseFailures == 0)
        #expect(!keyboard.sendDraft("later"))
    }
}
#endif

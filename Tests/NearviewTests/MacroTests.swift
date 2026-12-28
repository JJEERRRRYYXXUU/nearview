#if canImport(Testing)
import Foundation
import InputCore
import SharedProtocol
import Testing
import Verification

extension VerificationTests {
    @Test func macroSerialization() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/macros-\(nonce())")
        let store = MacroStore(directory: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        var list = try store.load()
        #expect(list == DevMacro.defaults)
        let text = DevMacro(name: "Status", action: .snippet("git status"))
        list.insert(text, at: 1)
        list[0].name = "Interrupt"
        list.swapAt(1, 3)
        list.removeLast()
        try store.save(list)
        #expect(try store.load() == list)
        #expect(throws: Fault.bounds) { try store.save([text, text]) }
        for separator in ["\n", "\r", "\r\n", "\u{0085}", "\u{2028}", "\u{2029}"] {
            #expect(!DevAction.snippet("line" + separator + "second").valid)
            #expect(!DevMacro(name: "one" + separator + "two", action: .snippet("pwd")).valid)
        }
        #expect(!DevAction.snippet(String(repeating: "🎹", count: 129)).valid)
        #expect(!DevAction.chord(key: 57, modifiers: []).valid)
        #expect(!DevAction.chord(key: 7, modifiers: [224, 224]).valid)
        #expect(try store.load() == list)
        try store.save([])
        #expect(try store.load().isEmpty)
    }

    @Test func viewOnlyAndStickyOverlap() throws {
        let mock = MockInputInjector()
        let trace = try Trace()
        let host = try InputAuthority(session: 1, geometry: 2, injector: mock, trace: trace)
        let remote = RemoteController(session: 1, trace: trace) { host.receive($0, now: Mono.ns, permitted: true) }
        remote.setGeometry(2)
        var dev = DeveloperKeys()
        func toggle(_ key: UInt16, physical: Set<UInt16> = []) -> Bool {
            dev.toggle(key, physical: physical, remote: remote)
        }
        #expect(!toggle(224))
        #expect(!dev.tap(41, physical: [], remote: remote))
        #expect(!dev.perform(DevMacro.defaults[0].action, physical: [], remote: remote))
        #expect(mock.events.isEmpty)
        try remote.receive(host.enableLocally(now: Mono.ns, permitted: true))
        #expect(toggle(224))
        #expect(dev.perform(DevMacro.defaults[0].action, physical: [], remote: remote))
        #expect(!dev.perform(.snippet("git status"), physical: [], remote: remote))
        #expect(mock.events == [.key(224, true), .key(6, true), .key(6, false)])
        #expect(dev.sticky == [224] && host.held == 1)
        #expect(toggle(224, physical: [224]))
        #expect(host.held == 1 && dev.sticky.isEmpty)
        #expect(remote.submit(.key(224, false)))
        #expect(dev.perform(.snippet("git status"), physical: [], remote: remote))
        #expect(mock.events.last == .text("git status"))
        for macro in DevMacro.defaults { #expect(dev.perform(macro.action, physical: [], remote: remote)) }
        for key: UInt16 in [41, 43, 40, 79, 80, 81, 82] { #expect(dev.tap(key, physical: [], remote: remote)) }
        #expect(host.held == 0)
    }

    @Test func macroCutoffsAndPartialSends() throws {
        for cutoff in [Cutoff.stop, .disconnect, .locked, .background, .sleep, .userSwitch, .geometry] {
            for interrupt in 0...4 {
                let mock = MockInputInjector()
                let trace = try Trace()
                let host = try InputAuthority(session: 1, geometry: 2, injector: mock, trace: trace)
                let remote = RemoteController(session: 1, trace: trace) { packet in
                    if interrupt > 0 && packet.kind == .input && packet.id == interrupt { return false }
                    return host.receive(packet, now: Mono.ns, permitted: true)
                }
                remote.setGeometry(2)
                try remote.receive(host.enableLocally(now: Mono.ns, permitted: true))
                var dev = DeveloperKeys()
                if interrupt == 0 {
                    for key: UInt16 in 224...227 { _ = dev.toggle(key, physical: [], remote: remote) }
                    #expect(host.held == 4)
                } else {
                    #expect(!dev.perform(.chord(key: 43, modifiers: [227]), physical: [], remote: remote))
                    #expect(host.held == 0)
                }
                remote.invalidate()
                dev.clear()
                host.revoke(cutoff, terminal: true)
                #expect(host.held == 0 && host.releaseFailures == 0 && dev.sticky.isEmpty)
                #expect(!dev.tap(40, physical: [], remote: remote))
                var down = Set<UInt16>()
                for case .key(let key, let pressed) in mock.events {
                    if pressed { down.insert(key) } else { down.remove(key) }
                }
                #expect(down.isEmpty)
            }
        }
    }
}
#endif

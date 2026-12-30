import Foundation
import HostCore
import InputCore
import MediaCore
import SharedProtocol
@testable import TransportCore
import Verification

/// Only linked in the test peer. Pipes carry fresh in-memory pins and the
/// one-time offer, never real desktop data, input, identities or saved trust.
@main @MainActor enum CorePeer {
    nonisolated static func reply(_ message: String) {
        FileHandle.standardOutput.write(Data((message + "\n").utf8))
    }
    static func line() async throws -> String {
        guard let text = await Task.detached(operation: { readLine() }).value else { throw Fault.missing }
        return text
    }
    static func expect(_ message: String) async throws {
        guard try await line() == message else { throw Fault.validation }
    }
    static func until(_ condition: () -> Bool) async throws {
        let deadline = Mono.ns + 6_000_000_000
        while !condition() {
            guard Mono.ns < deadline else { throw Fault.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    static func main() async {
        do {
            guard CommandLine.arguments.count == 2, isatty(STDIN_FILENO) == 0, isatty(STDOUT_FILENO) == 0
            else { throw Fault.validation }
            let mode = CommandLine.arguments[1]
            let identity = try DeviceIdentity.ephemeral()
            reply(identity.pin.display)
            let peer = try await Fingerprint(line())
            switch mode {
            case "pair": try await enrollment(identity, peer)
            case "wrong-pin", "wrong-client", "legacy": try await legacy(identity, peer, mode)
            case "h264", "hevc", "displays", "stale-share", "lock", "disconnect", "pause": try await attended(identity, peer, mode)
            default: throw Fault.validation
            }
            reply("confirmed")
        } catch {
            reply("failed")
            exit(1)
        }
    }

    static func enrollment(_ identity: DeviceIdentity, _ peer: Fingerprint) async throws {
        let offer = try Invitation.issue(addresses: ["test.local"], port: 49514, host: identity.pin)
        let exchange = try InvitationExchange.listening(offer, route: .loopbackOnly, identity: identity, port: 0)
        var saved: Fingerprint?
        exchange.onCandidate = { [weak exchange] candidate in
            if candidate == peer { exchange?.approve(candidate) }
        }
        exchange.onListening = { port in
            reply(String(port))
            reply(offer.compact)
        }
        exchange.onFinish = { result in saved = try? result.get() }
        exchange.start()
        defer { exchange.cancel() }
        try await until { saved == peer }
        // Network.framework queues the connection close after accepting the
        // receipt. Like a real host, stay alive until the client observes it.
        try await expect("enrolled")
    }

    static func legacy(_ identity: DeviceIdentity, _ peer: Fingerprint, _ mode: String) async throws {
        let spec = try VideoSpec(width: 960, height: 540)
        let trace = try Trace()
        let publisher = try Publisher(
            source: SyntheticFrameSource(spec, trace: trace), spec: spec, lan: .loopbackOnly,
            port: 0, identity: identity, peer: peer, trace: trace, revisions: [.legacy])
        publisher.onListening = { reply(String($0)) }
        publisher.start()
        defer { publisher.stop() }
        try await expect("finish")
        if mode == "wrong-pin" || mode == "wrong-client" {
            guard publisher.session == 0, trace.total(.captured) == 0 else { throw Fault.validation }
        } else {
            guard publisher.hardware == true, trace.total(.f4) >= 20,
                  publisher.negotiated.isSubset(of: .legacy) else { throw Fault.validation }
        }
    }

    static func attended(_ identity: DeviceIdentity, _ peer: Fingerprint, _ mode: String) async throws {
        let host = try ArmedHost(lan: .loopbackOnly, port: 0, identity: identity, peer: peer)
        let spec = try VideoSpec(width: 960, height: 540, preset: mode == "hevc" ? .hevcRealtime : .h264Realtime)
        let current = Locked<InputAuthority?>(nil)
        var report: Trace?
        host.start { arm in
            let trace = try Trace()
            report = trace
            let desktop = try ToneSource(video: SyntheticFrameSource(spec, trace: trace))
            let source: any FrameSource
            if mode == "displays" {
                source = try GeneratedDisplays(source: desktop,
                    alternate: SyntheticFrameSource(VideoSpec(width: 1024, height: 768)).frame(id: 1))
            } else {
                source = desktop
            }
            let pub = try Publisher(
                source: source, spec: spec,
                lan: .loopbackOnly, identity: identity, peer: peer, trace: trace, sharing: arm)
            let authority = Locked<InputAuthority?>(nil)
            pub.onViewing = { [weak pub] session in
                guard let pub else { return }
                let ledger = try? InputAuthority(
                    session: session, geometry: pub.geometry.generation, injector: MockInputInjector(), trace: trace)
                authority.withLock { $0 = ledger }
                current.withLock { $0 = ledger }
            }
            pub.onControl = { _ = authority.snapshot?.receive($0, now: Mono.ns, permitted: true) }
            pub.onTick = { [weak pub] now in
                if let challenge = authority.snapshot?.tick(now: now, localConsent: true, permitted: true) {
                    try? pub?.send(.challenge, id: challenge.id, body: challenge.body)
                }
            }
            pub.onStop = { _ in authority.snapshot?.revoke(.disconnect, terminal: true) }
            return pub
        }
        defer { host.stop() }
        try await until { host.port != nil }
        guard let port = host.port else { throw Fault.missing }
        reply(String(port))
        if mode == "stale-share" {
            reply(String(host.generation))
            try await expect("rejected")
            try await until { report != nil && host.phase == .waiting }
            guard current.snapshot == nil, let trace = report, trace.total(.captured) == 0,
                trace.total(.audioEncode) == 0 else { throw Fault.validation }
            return
        }
        if mode == "displays" {
            guard let stale = try await UInt64(line()), let live = host.viewer,
                live.geometry.generation != stale else { throw Fault.validation }
            try live.send(.grant, id: nonce(), body: words(nonce(), stale))
            reply("delayed")
            try await expect("switched")
            guard let pub = host.viewer, pub.negotiated.contains([.multiDisplay, .audioOpusV1, .feedbackStreamV1]),
                pub.hardware == true, pub.geometry.width == 960, pub.geometry.height == 540,
                current.snapshot?.permission == .viewOnly, report?.total(.audioUnavailable) == 0
            else { throw Fault.validation }
            return
        }
        try await expect("approve")
        guard let pub = host.viewer, let ledger = current.snapshot, ledger.permission == .viewOnly,
            pub.negotiated.contains([.sessionStateV1, .audioOpusV1, .feedbackStreamV1, .interaction, .pathStatsV1]),
            !pub.negotiated.contains(.clipboardTextV1), pub.hardware == true,
            let trace = report, trace.total(.f4) >= 20, trace.total(.audioEncode) > 0
        else { throw Fault.validation }
        let grant = try ledger.enableLocally(now: Mono.ns, permitted: true)
        try pub.send(.grant, id: grant.id, body: grant.body)
        if mode == "pause" {
            for _ in 0..<5 {
                try await expect("holding")
                try await until { ledger.held == 2 }
                reply("held")
                try await expect("paused")
                try await until { ledger.held == 0 && !ledger.viewerInputEnabled }
                guard ledger.hostInteractiveAuthorized, ledger.releaseFailures == 0 else { throw Fault.validation }
                reply("empty")
            }
            try await expect("revoke")
            try await until { ledger.viewerInputEnabled }
            ledger.revoke(.local)
            try pub.send(.revoke, id: nonce(), body: Data(grant.body.prefix(8)))
            try await expect("finish")
            guard !ledger.hostInteractiveAuthorized else { throw Fault.validation }
            return
        }
        if mode == "lock" || mode == "disconnect" {
            try await expect("first-hold")
            try await until { ledger.held == 2 }
            ledger.revoke(.local)
            try pub.send(.revoke, id: nonce(), body: Data(grant.body.prefix(8)))
            guard ledger.held == 0, ledger.permission == .viewOnly, ledger.releaseFailures == 0 else {
                throw Fault.validation
            }
            try await expect("approve-again")
            let next = try ledger.enableLocally(now: Mono.ns, permitted: true)
            try pub.send(.grant, id: next.id, body: next.body)
            try await expect("second-hold")
            try await until { ledger.held == 2 }
            reply("held")
            try await expect("closed")
            try await until { host.phase == .waiting }
            guard ledger.held == 0, ledger.permission == .viewOnly, ledger.releaseFailures == 0 else {
                throw Fault.validation
            }
            return
        }
        try await expect("check")
        guard ledger.held == 2, ledger.permission == .interactive,
            trace.total(.i4) >= 7, trace.total(.f4) >= 60 else { throw Fault.validation }
        reply("held")
        if mode == "h264" {
            try await expect("background")
            try await until { host.phase == .waiting }
            guard ledger.held == 0, ledger.releaseFailures == 0 else { throw Fault.validation }
            reply("cleared")
            try await expect("return")
            guard let fresh = current.snapshot, fresh.session != ledger.session, fresh.held == 0,
                  fresh.permission == .viewOnly else { throw Fault.validation }
        }
        try await expect("stop")
        host.stop()
        guard ledger.held == 0, ledger.releaseFailures == 0 else { throw Fault.validation }
        try await Task.sleep(for: .milliseconds(400))
    }
}

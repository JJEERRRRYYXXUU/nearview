#if canImport(Testing)
import ClientCore
import CoreImage
import CryptoKit
import Foundation
#if NEARVIEW_NATIVE_PEER
import func NearviewCore.peerPreviewAt
import func NearviewCore.peerTarget
#endif
import InputCore
import SharedProtocol
import Testing
@testable import TransportCore
import Verification

private struct CoreVectors: Decodable {
    struct Frame: Decodable {
        let kind: UInt8, session: UInt64, id: UInt64, body: String, hex: String
        let min, max: Int
        let host, viewer, feedback: Bool
    }
    struct Dependency: Decodable {
        let sequence, now: UInt64
        let sync: Bool
        let decision: String
    }
    struct Direct: Decodable {
        struct Record: Decodable { let lan, relay, valid, saved: String }
        let now, expires: UInt64
        let publicKey, fingerprint: String
        let valid: [Record], invalid: [String]
    }
    let peerV3: Direct
    struct Pair: Decodable {
        let now: UInt64, expires: UInt64
        let host: String, viewer: String, proof: String, valid: String
        let invalid: [String], addresses: [String: Bool]
    }
    /// Positive values are USB keyboard usages, negative values are pointer buttons.
    struct Ledger: Decodable { let press: [Int], release: [Int] }
    struct Budget: Decodable { let kbps, window, picture, refine, quantum: Int, duration: UInt64 }
    struct LinkStep: Decodable {
        let t: UInt64, ms, age, loss: Double, heat: Int, active, wan: Bool
        let rate, limit: Int, refine: Bool, backlogUS: Int
    }
    let transition: [LinkStep]
    struct Sample: Decodable {
        let t: UInt64, ms: Double, kbps: Int, minimum, srtt, jitter: UInt32, queue: Int
    }
    let reject: [String: String], continuity: [Dependency]
    let frames: [Frame], pair: Pair, ledger: [Ledger], budgets: [Budget], abr: [Sample]

    static func read() throws -> CoreVectors {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/CoreParity.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }
}

private func hexVector(_ value: Data) -> String {
    value.map { String(format: "%02x", $0) }.joined()
}

private func vectorBytes(_ value: String) throws -> Data {
    var bytes = Data()
    var cursor = value[...]
    while !cursor.isEmpty {
        guard cursor.count >= 2, let byte = UInt8(cursor.prefix(2), radix: 16) else { throw Fault.format }
        bytes.append(byte)
        cursor = cursor.dropFirst(2)
    }
    return bytes
}

extension VerificationTests {
    @Test func sharedFramingVectors() throws {
        let rows = try CoreVectors.read().frames
        #expect(rows.map(\.kind) == Kind.allCases.map(\.rawValue))
        for row in rows {
            let bytes = try vectorBytes(row.hex)
            let packet = try Packet(
                #require(Kind(rawValue: row.kind)), session: row.session, id: row.id, body: vectorBytes(row.body))
            #expect(packet.encoded == bytes)
            #expect(packet.kind.fromHost == row.host)
            #expect(packet.kind.fromClient == row.viewer)
            #expect(packet.kind.usesFeedback == row.feedback)
            #expect(packet.kind.range == row.min...row.max)
            for split in 0...bytes.count {
                var framer = Framer()
                let messages = try framer.push(Data(bytes.prefix(split))) + framer.push(Data(bytes.dropFirst(split)))
                try framer.finish()
                #expect(messages == [packet])
            }
            switch packet.kind {
            case .accepted:
                let (view, selected) = try WireRevision.current.parse(packet, offered: .known)
                #expect(view.generation == 9 && view.width == 960 && view.height == 540)
                #expect(selected.rawValue == 0x181f)
            case .view:
                let (_, selected) = try WireRevision.legacy.parse(packet, offered: .known)
                #expect(selected == .legacy)
            case .input:
                let key = try RemoteAction.key(224, true).message(session: 7, grant: 18, geometry: 9, event: 2)
                #expect(key == packet)
            case .motion:
                let move = try RemoteAction.relative(-100, 4096).message(session: 7, grant: 18, geometry: 9, event: 3)
                #expect(move == packet)
            default: break
            }
        }
    }

    @Test func sharedRejectedFrames() throws {
        for (reason, hex) in try CoreVectors.read().reject {
            let bytes = try vectorBytes(hex)
            for split in 0...bytes.count {
                #expect(throws: (any Error).self, "Malformed stream accepted for \(reason)") {
                    var framer = Framer()
                    _ = try framer.push(Data(bytes.prefix(split)))
                    _ = try framer.push(Data(bytes.dropFirst(split)))
                    try framer.finish()
                }
            }
        }
    }

    @Test func sharedDependencyRecovery() throws {
        var continuity = Continuity()
        for step in try CoreVectors.read().continuity {
            let action = continuity.receive(sequence: step.sequence, sync: step.sync, now: step.now)
            let name = switch action {
            case .requestIDR: "refresh"
            case .skip: "skip"
            case .decode: "decode"
            }
            #expect(name == step.decision)
        }
    }

    @Test func sharedPairingVectors() throws {
        let row = try CoreVectors.read().pair
        let offer = try Invitation(row.valid, at: row.now)
        #expect(offer.compact == row.valid && offer.addresses.count == 5 && offer.port == 49514)
        #expect(offer.expires == row.expires && !offer.valid(at: row.expires))
        let host = try Fingerprint(row.host)
        #expect(offer.host == host)
        let proof = try InvitationGate.proof(offer, viewer: Fingerprint(row.viewer))
        #expect(hexVector(proof) == row.proof)
        for invalid in row.invalid { #expect(throws: (any Error).self) { try Invitation(invalid, at: row.now) } }
        for (candidate, expected) in row.addresses { #expect(LAN.validCandidate(candidate) == expected) }
    }

    @Test func sharedPeerV3CodesAndRenderedQR() throws {
        // Independently construct the canonical bytes. The binding smoke test
        // and native clients use Rust for untrusted input.
        let row = try CoreVectors.read().peerV3
        let key = try vectorBytes(row.publicKey)
        let digest = Data(SHA256.hash(data: key).prefix(16))
        #expect(hexVector(digest).uppercased() == row.fingerprint.replacingOccurrences(of: " ", with: ""))
        func base64URL(_ bytes: Data) -> String {
            bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        for fixture in row.valid {
            var target = key
            for value in [fixture.lan, fixture.relay] {
                target.append(UInt8(value.utf8.count))
                target.append(contentsOf: value.utf8)
            }
            #expect("nv3." + base64URL(target) == fixture.saved)
            var packet = Data("NVP3".utf8) + target
            withUnsafeBytes(of: row.expires.bigEndian) { packet.append(contentsOf: $0) }
            packet.append(contentsOf: UInt8(0)..<24)
            let code = "nearview://pair/3/" + base64URL(packet)
            #expect(code == fixture.valid)
            let image = try #require(PairingQR.image(forCode: code))
            #expect(PairingQR.read(CIImage(cgImage: image)) == code)
            #expect(throws: (any Error).self) { try Invitation(code, at: row.now) }
            #if NEARVIEW_NATIVE_PEER
            let checked = try peerPreviewAt(code: code, now: row.now)
            #expect(checked.expires == row.expires && checked.fingerprint == row.fingerprint)
            #expect(checked.lan == !fixture.lan.isEmpty && checked.relay == !fixture.relay.isEmpty)
            #expect(try peerTarget(saved: fixture.saved).fingerprint == row.fingerprint)
            #expect(throws: (any Error).self) { try peerPreviewAt(code: code, now: row.expires) }
            #endif
        }
        #if NEARVIEW_NATIVE_PEER
        for code in row.invalid {
            #expect(throws: (any Error).self) { try peerPreviewAt(code: code, now: row.now) }
        }
        #endif
    }

    @Test func sharedLedgerVectors() throws {
        for row in try CoreVectors.read().ledger {
            for reason: Cutoff in [.disconnect, .background, .stop, .locked] {
                let recorder = MockInputInjector()
                let authority = try InputAuthority(session: 7, geometry: 9, injector: recorder, trace: Trace())
                let now = Mono.ns
                let client = try RemoteController(session: 7, trace: Trace()) { packet in
                    authority.receive(packet, now: now + 1, permitted: true)
                }
                client.setGeometry(9)
                #expect(authority.permission == .viewOnly)
                try client.receive(authority.enableLocally(now: now, permitted: true))
                for id in row.press {
                    let action: RemoteAction
                    if id > 0 { action = .key(UInt16(id), true) }
                    else { action = .button(try #require(ButtonID(rawValue: UInt8(-id))), true) }
                    #expect(client.submit(action))
                }
                authority.revoke(reason, terminal: true)
                authority.revoke(reason, terminal: true)
                let released = recorder.events.dropFirst(row.press.count).map { action -> Int in
                    switch action {
                    case .key(let key, false): return Int(key)
                    case .button(let button, false): return -Int(button.rawValue)
                    default: return 0
                    }
                }
                #expect(released == row.release)
                #expect(authority.held == 0 && authority.permission == .viewOnly)
            }
        }
    }

    @Test func sharedLanWanRecovery() throws {
        var path = PathController(ceilingMbps: 15, overlay: false)
        for step in try CoreVectors.read().transition {
            let now = step.t * 1_000_000
            path.sample(step.ms, at: now, active: step.active)
            if step.active {
                path.pressure(
                    Feedback(rttMS: step.ms, ageMS: step.age, loss: step.loss, thermal: step.heat), at: now)
            }
            let backlog = path.backlog(waitingMS: 95, overdueMS: 3, fallbackRTT: 8)
            #expect((path.rtt.link == .wan) == step.wan)
            #expect(path.targetKbps == step.rate)
            #expect(path.flightLimit == step.limit)
            #expect(path.allowsRefinement == step.refine)
            #expect(Int((backlog * 1000).rounded()) == step.backlogUS)
        }
    }

    @Test func sharedPathVectors() throws {
        let vectors = try CoreVectors.read()
        var controller = PathController(ceilingMbps: 15, overlay: true)
        for step in vectors.abr {
            controller.sample(step.ms, at: step.t * 1_000_000)
            let path = controller.statistics
            #expect(controller.targetKbps == step.kbps)
            #expect(path.minimumUS == step.minimum && path.smoothedUS == step.srtt)
            #expect(path.jitterUS == step.jitter)
            #expect(Int((controller.rtt.queueDelay * 1000).rounded()) == step.queue)
        }
        for row in vectors.budgets {
            let budget = WANBudget(kbps: row.kbps)
            #expect(budget.pictureBytes == row.picture && budget.windowBytes == row.window)
            #expect(budget.refinementBytes == row.refine && budget.quantum == row.quantum)
            #expect(budget.durationNS(bytes: 1200) == row.duration)
        }
    }
}
#endif

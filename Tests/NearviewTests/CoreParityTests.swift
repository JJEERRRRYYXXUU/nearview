#if canImport(Testing)
@testable import ClientCore
import SwiftUI
#if NEARVIEW_NATIVE_PEER
import NativePeer
#endif
import CoreImage
import CryptoKit
import Foundation
#if NEARVIEW_NATIVE_PEER
import func NearviewCore.displayInventory
import func NearviewCore.selectDisplayPayload
import func NearviewCore.displaySwitched
import func NearviewCore.peerPreviewAt
import func NearviewCore.peerTarget
#endif
import InputCore
import SharedProtocol
import Testing
@testable import TransportCore
@testable import Verification

struct CoreVectors: Decodable {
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
    struct Multi: Decodable {
        let origins: [String]
        let valid, saved: String
    }
    let peerV4: Multi
    struct View: Decodable {
        let screen, video, pan, rect, point, unit, delta, result: [Double]
        let elapsed, sensitivity, scale: Double
        let logicalWidth: Int
    }
    let viewport: [View]
    struct PhoneView: Decodable {
        let mode: String
        let screen, video, focus, size, follow, keyboard: [Double]
        let density, scale, inset: Double
    }
    struct Window: Decodable {
        let screen: [Double]
        let tablet: Bool
        let mode: String
    }
    let initialViewport: [Window]
    let phoneViewport: [PhoneView]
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
                #expect(selected.rawValue == 0x981f)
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

    @Test func sharedDisplayAndMobileProjection() throws {
        let data = try CoreVectors.read()
        let bodies = try data.frames.dropFirst(31).prefix(3).map { try vectorBytes($0.body) }
        let list = try DisplayInventory(wire: bodies[0])
        let selection = try SelectDisplay(wire: bodies[1])
        let result = try DisplaySwitched(wire: bodies[2])
        #expect(list.active.id == 1 && list.active.scaleFactor == 2 && list.active.isBuiltIn)
        #expect(list.wire == bodies[0] && selection.wire == bodies[1] && result.wire == bodies[2])
        #expect(!list.permits(1) && list.permits(selection.id) && result.id == selection.id)
        #expect(throws: Fault.malformed) { try DisplayInventory(displays: [list.active, list.active]) }
        #if NEARVIEW_NATIVE_PEER
        let ffi = try displayInventory(bytes: bodies[0])
        #expect(ffi.map(\.displayId) == list.displays.map(\.id))
        #expect(ffi.first?.scaleFactor == 2 && ffi.first?.label == "Display 1 (Built-in)")
        #expect(try selectDisplayPayload(displayId: selection.id) == bodies[1])
        #expect(try displaySwitched(bytes: bodies[2]).width == UInt16(result.width))
        #endif
        for row in data.viewport {
            let size = CGSize(width: row.screen[0], height: row.screen[1])
            let geometry = try Geometry(9, width: Int(row.video[0]), height: Int(row.video[1]))
            let fit = try Viewport(size: size, geometry: geometry)
            let view = try fit.adjusted(factor: row.scale, focus: CGPoint(x: size.width / 2, y: size.height / 2),
                                        translation: CGSize(width: row.pan[0], height: row.pan[1]))
            #expect(view.frame == CGRect(x: row.rect[0], y: row.rect[1], width: row.rect[2], height: row.rect[3]))
            let p = try view.content(at: CGPoint(x: row.point[0], y: row.point[1]))
            #expect([p.x, p.y] == row.unit)
            let delta = try view.trackpad(CGPoint(x: row.delta[0], y: row.delta[1]), elapsedMS: row.elapsed,
                                          logicalWidth: row.logicalWidth, sensitivity: row.sensitivity)
            #expect(abs(delta.x - row.result[0]) < 1e-8 && abs(delta.y - row.result[1]) < 1e-8)
        }
        let held = MobileHeld()
        for code: Int32 in [227, 224, 225, 226, 41, 43, 80, 58, -1] {
            #expect(held.change(code, down: true))
            #expect(!held.change(code, down: true))
        }
        #expect(held.release() == [
            .button(.primary, false), .key(58, false), .key(80, false), .key(43, false), .key(41, false),
            .key(226, false), .key(225, false), .key(224, false), .key(227, false),
        ])
        #expect(held.release().isEmpty)
    }

    @Test func sharedInitialModeInSplitAndExpandedWindows() throws {
        let windows = try CoreVectors.read().initialViewport
        #expect(windows.count >= 10)
        for row in windows {
            let size = CGSize(width: row.screen[0], height: row.screen[1])
            #expect(PhoneFit.initial(for: size, tablet: row.tablet).label == row.mode)
        }
    }

    @Test func sharedPhoneFitCursorKeyboardAndDrawable() throws {
        for row in try CoreVectors.read().phoneViewport {
            let size = CGSize(width: row.screen[0], height: row.screen[1])
            let geometry = try Geometry(4, width: Int(row.video[0]), height: Int(row.video[1]))
            let base = try Viewport(size: size, geometry: geometry)
            let preset = try #require(PhoneFit(rawValue: row.mode == "Actual" ? "1×" : row.mode))
            let view = try base.selecting(preset, density: row.density)
            #expect(abs(view.zoom - row.scale) < 1e-8)
            func check(_ value: CGSize, _ expected: [Double]) {
                #expect(abs(value.width - expected[0]) < 1e-8 && abs(value.height - expected[1]) < 1e-8)
            }
            check(view.frame.size, row.size)
            let cursor = try ContentPoint(x: row.focus[0], y: row.focus[1], generation: geometry.generation)
            let edge = try view.following(cursor)
            check(edge.pan, row.follow)
            let keyboard = try view.avoidingKeyboard(insetPixels: row.inset, density: row.density, focus: cursor)
            check(keyboard.pan, row.keyboard)
            let restored = try keyboard.advancing(to: view.pan, elapsedMS: 16, density: row.density, reduceMotion: true)
            #expect(restored.frame == view.frame)
            #expect(try view.avoidingKeyboard(insetPixels: 0, density: row.density, focus: cursor).frame == view.frame)
            let bounds = CGRect(origin: .zero, size: size)
            for state in [base, view, edge, keyboard, restored] {
                let layout = try #require(RetinaLayout(bounds: bounds, content: state.frame, scale: row.density))
                #expect(layout.pixels == CGSize(width: (size.width * row.density).rounded(),
                                                height: (size.height * row.density).rounded()))
                let intersection = bounds.intersection(state.frame)
                let click = CGPoint(x: intersection.midX, y: intersection.midY)
                let result = try state.local(state.content(at: click))
                #expect(hypot(result.x - click.x, result.y - click.y) < 1e-8)
            }
        }
        #expect(PhoneFit.initial(for: CGSize(width: 390, height: 844)) == .readable)
        #expect(PhoneFit.initial(for: CGSize(width: 844, height: 390)) == .fit)
        #expect(PhoneFit.fit.next.next.next == .fit)
    }

    @Test func sharedActualRetainsPixelsOutsideGestureLimits() throws {
        // The source can be either smaller than Fit or larger than 4× at
        // native scale. Panning alone must not silently change that scale.
        for (pixels, bounds, density) in [
            (CGSize(width: 640, height: 360), CGSize(width: 390, height: 844), CGFloat(3)),
            (CGSize(width: 2560, height: 1600), CGSize(width: 300, height: 568), CGFloat(2)),
        ] {
            let source = try Geometry(11, width: Int(pixels.width), height: Int(pixels.height))
            let base = try Viewport(size: bounds, geometry: source)
            let actual = try base.selecting(.actual, density: density)
            #expect(actual.zoom < 1 || actual.zoom > 4)
            let focus = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            let moved = try actual.adjusted(factor: 1, focus: focus, translation: CGSize(width: 2000, height: -2000))
            #expect(moved.zoom == actual.zoom)
            #expect(abs(moved.frame.width * density - pixels.width) < 1e-8)
            #expect(abs(moved.frame.height * density - pixels.height) < 1e-8)
            let point = try moved.content(at: focus)
            let roundTrip = try moved.local(point)
            #expect(hypot(roundTrip.x - focus.x, roundTrip.y - focus.y) < 1e-8)
            let pinch = try moved.adjusted(factor: 1.05, focus: focus, translation: .zero)
            #expect((1...4).contains(pinch.zoom))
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

    @Test func sharedMultiRelayQRAndSavedRecord() throws {
        let vectors = try CoreVectors.read()
        let multi = vectors.peerV4
        var destination = try vectorBytes(vectors.peerV3.publicKey)
        destination.append(contentsOf: [0, UInt8(multi.origins.count)])
        for value in multi.origins {
            destination.append(UInt8(value.utf8.count))
            destination.append(contentsOf: value.utf8)
        }
        func base64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        #expect("nv4." + base64(destination) == multi.saved)
        var packet = Data("NVP4".utf8) + destination
        withUnsafeBytes(of: vectors.peerV3.expires.bigEndian) { packet.append(contentsOf: $0) }
        packet.append(contentsOf: UInt8(0)..<24)
        #expect("nearview://pair/4/" + base64(packet) == multi.valid)
        let image = try #require(PairingQR.image(forCode: multi.valid))
        #expect(PairingQR.read(CIImage(cgImage: image)) == multi.valid)
        #if NEARVIEW_NATIVE_PEER
        let preview = try peerPreviewAt(code: multi.valid, now: vectors.peerV3.now)
        #expect(preview.customRelays == multi.origins)
        #expect(try peerTarget(saved: multi.saved).fingerprint == vectors.peerV3.fingerprint)
        #endif
    }

    #if os(macOS) && NEARVIEW_NATIVE_PEER
    /// Send only an expired public golden vector, never a live pairing code,
    /// to the Android camera decoder in the cross-platform build.
    @Test @MainActor func sharedDarkHostCardForAndroid() throws {
        let vectors = try CoreVectors.read()
        let value = try #require(vectors.peerV3.valid.first).valid + "?host_platform=windows"
        let content = HostCodeCard(code: value).frame(width: 538).padding(18)
            .background(NearviewStyle.studioCanvas).environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let decoded = try #require(PairingQR.read(CIImage(cgImage: image)))
        try #require(decoded == value)
        let preview = try peerPreviewAt(code: decoded, now: vectors.peerV3.now)
        #expect(preview.hostPlatform == "windows" && preview.fingerprint == vectors.peerV3.fingerprint)
        guard let path = ProcessInfo.processInfo.environment["NEARVIEW_TEST_QR"] else { return }
        let output = URL(fileURLWithPath: path).standardizedFileURL
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build")
        try #require(output.deletingLastPathComponent().path == root.path && output.lastPathComponent.hasPrefix("qr-test."))
        let w = image.width, h = image.height
        let gray = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        gray.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var frame = Data()
        for value in [w, h] {
            withUnsafeBytes(of: UInt32(value).bigEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(Data(bytes: try #require(gray.data), count: w * h))
        try frame.write(to: output, options: .atomic)
    }

    @Test @MainActor func sharedDenseRelayCodePrefillsReviewWithoutEnrollment() throws {
        let key = try vectorBytes(CoreVectors.read().peerV3.publicKey)
        let engine = try #require(NativePeers.engine)
        for count in [1, 2, 8] {
            let origins = (0..<count).map { "https://" + String(repeating: "a", count: 56) + "\($0).invalid/" }
            let version = count == 1 ? 3 : 4
            var raw = Data("NVP\(version)".utf8) + key
            raw.append(0)
            if count > 1 { raw.append(UInt8(count)) }
            for origin in origins {
                raw.append(UInt8(origin.utf8.count))
                raw.append(contentsOf: origin.utf8)
            }
            let expiry = UInt64(Date().timeIntervalSince1970) + 110
            withUnsafeBytes(of: expiry.bigEndian) { raw.append(contentsOf: $0) }
            raw.append(contentsOf: UInt8(0)..<24)
            let code = "nearview://pair/\(version)/" + raw.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            for scale: CGFloat in [1, 2] {
                let symbol = DirectInvitationSymbol(code: code).environment(\.colorScheme, scale == 1 ? .light : .dark)
                let renderer = ImageRenderer(content: symbol)
                renderer.scale = scale
                let image = try #require(renderer.cgImage)
                #expect(image.width <= Int(410 * scale))
                let scanned = try #require(PairingQR.read(CIImage(cgImage: image)))
                #expect(scanned == code)
                let vault = Enrollment.inMemory()
                let viewer = Pairing(.phone, vault: vault, engine: engine)
                viewer.selectDirect(true)
                viewer.relay = .direct
                viewer.customRelay = "https://previous.invalid"
                viewer.review(scanned)
                #expect(viewer.direct && viewer.validPolicy && viewer.relay == .custom)
                #expect(viewer.customRelay == origins.joined(separator: "\n"))
                #expect(viewer.directOffer?.customRelays == origins)
                #expect(!viewer.waiting && viewer.saved == nil)
                #expect(try vault.relayPolicy() == nil)
                viewer.cancelInvitation()
                #expect(!viewer.busy && viewer.relay == .direct)
                #expect(viewer.customRelay == "https://previous.invalid")
                #expect(try vault.relayPolicy() == nil)
            }
        }
    }
    #endif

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

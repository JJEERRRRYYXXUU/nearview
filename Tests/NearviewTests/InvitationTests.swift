#if canImport(Testing)
@testable import ClientCore
import CoreImage
import Foundation
import Network
import SharedProtocol
import SwiftUI
import Testing
@testable import TransportCore
@testable import Verification

// Construct synthetic RFC 6598 and overlay test cases without storing fleet addresses.
func sharedAddress(_ second: UInt8, _ third: UInt8, _ fourth: UInt8) -> String {
    [100, second, third, fourth].map(String.init).joined(separator: ".")
}

let overlaySuffix = ".ts.net"

extension VerificationTests {
    @Test func privateEndpoints() throws {
        for name in [
            "10.0.0.4", "172.16.0.1", "172.31.255.1", "192.168.1.1", sharedAddress(64, 0, 0),
            sharedAddress(127, 255, 255), "fc00::4", "fdff:aaaa::1", "dev.example" + overlaySuffix, "mac.local",
            "work.lan", "mac.home.arpa", "Node.Internal",
        ] {
            #expect(LAN.validCandidate(name))
        }
        for name in [
            "", " ", sharedAddress(63, 255, 255), sharedAddress(128, 0, 0), [172, 32, 0, 1].map(String.init).joined(separator: "."), "203.0.113.8", "127.0.0.1",
            "127.1", "localhost", "::1", "::ffff:127.0.0.1", "fe80::1", "ff00::2", "fd00::1%en1",
            "fd00::1\0", "malware.net", "x." + overlaySuffix, "-foo" + overlaySuffix, "a" + overlaySuffix + "/path", "@x" + overlaySuffix,
            "192.168.1.4:99", "K" + overlaySuffix, "https://host" + overlaySuffix, "1.0.0.01", "fc00::0:2%1",
        ] {
            #expect(!LAN.validCandidate(name))
        }
        let local = try #require(
            LAN.candidate(address: "192.168.1.4", interface: "en1", mask: Data([255, 255, 255, 0])))
        let vpn = try #require(
            LAN.candidate(address: sharedAddress(70, 0, 1), interface: "utun7", mask: Data(repeating: 255, count: 4)))
        let v6 = try #require(
            LAN.candidate(address: "fd00::3", interface: "utun8", mask: Data(repeating: 255, count: 16)))
        let corporate = try #require(
            LAN.candidate(address: "10.2.0.3", interface: "utun9", mask: Data(repeating: 255, count: 4)))
        let otherULA = try #require(
            LAN.candidate(
                address: "fd12:3456:789a::3", interface: "utun6",
                mask: Data(repeating: 255, count: 16)))
        #expect(LAN.select([sharedAddress(104, 3, 1)], on: [corporate, vpn])?.route == vpn)
        #expect(LAN.select(["10.2.0.4"], on: [vpn, corporate])?.route == corporate)
        #expect(LAN.select(["fd12:3456:789a::29"], on: [v6, otherULA])?.route == otherULA)
        #expect(!local.overlay && !local.allows("192.168.1.255") && !local.allows("192.168.3.1"))
        #expect(vpn.overlay && vpn.allows(sharedAddress(121, 0, 8)) && !vpn.allows("192.0.2.1"))
        #expect(v6.allows("fd01::34") && !v6.allows("::1"))
        #expect(LAN.select([sharedAddress(90, 0, 1), "192.168.1.2"], on: [local])?.route == local)
        #expect(LAN.select(["fd01::34", sharedAddress(90, 0, 1)], on: [local, vpn, v6])?.route == v6)
        #expect(LAN.select(["192.168.1.2"], on: [vpn, local])?.route == local)
        #expect(LAN.select(["127.0.0.1", "192.168.1.4"], on: [local, vpn]) == nil)
        #expect(throws: Fault.unauthorized) { try Discovery.service(on: vpn, port: QUICLink.port, enabled: true) }
    }

    @Test func observedNetworkSwitchRequiresFreshAttempt() {
        typealias Path = MobilePathState.Observation
        let wifi = Path.path(wifi: true, cellular: false, other: false, expensive: false, available: true)
        let cellular = Path.path(wifi: false, cellular: true, other: false, expensive: true, available: true)
        let tunnel = Path.path(wifi: false, cellular: false, other: true, expensive: false, available: true)
        var lan = MobilePathState(tunnel: false)
        #expect(lan.needsReconnect(after: wifi) == false)
        #expect(lan.needsReconnect(after: cellular) == true)
        #expect(lan.needsReconnect(after: wifi) == true)
        var vpn = MobilePathState(tunnel: true)
        #expect(vpn.needsReconnect(after: cellular) == false)
        #expect(vpn.needsReconnect(after: cellular) == false)
        #expect(vpn.needsReconnect(after: wifi) == true)
        for up in [false, true] {
            var overlay = MobilePathState(tunnel: true)
            #expect(overlay.needsReconnect(after: tunnel) == false)
            #expect(overlay.needsReconnect(after: .wifiAvailable(up)) == false)
            #expect(overlay.needsReconnect(after: tunnel) == false)
            #expect(overlay.needsReconnect(after: .wifiAvailable(!up)) == true)
            #expect(overlay.needsReconnect(after: tunnel) == true)
        }
        var disconnected = MobilePathState(tunnel: true)
        #expect(
            disconnected.needsReconnect(
                after: .path(
                    wifi: false, cellular: false,
                    other: true, expensive: false, available: false)) == true)
    }

    @Test func invitationWireAndExpiry() throws {
        let a = try DeviceIdentity.ephemeral()
        let names = ["host.example" + overlaySuffix, sharedAddress(64, 5, 2), "fd00::2"]
        let offer = try Invitation.issue(addresses: names, port: 49514, host: a.pin)
        let parsed = try Invitation(offer.compact)
        #expect(parsed == offer && parsed.addresses == names)
        #expect(parsed.valid(at: offer.expires - 1))
        #expect(!parsed.valid(at: offer.expires))
        #expect(!parsed.valid(at: offer.expires - 121))
        for s in [
            "", "nearview://pair/", offer.compact + "=", String(offer.compact.dropLast(2)),
            offer.compact + "a", "other:" + offer.compact,
        ] {
            #expect(throws: (any Error).self) { try Invitation(s) }
        }
        for deadline in [Invitation.now - 1, Invitation.now + 150] {
            let expired = try Invitation(
                addresses: names, port: 49514, host: a.pin, expires: deadline, token: offer.token)
            #expect(throws: Fault.stale) { try Invitation(expired.compact) }
        }
        for addresses in [[], ["127.0.0.1"], ["bad.example"], ["fd00::1", "fd00:0:0:0::1"]] {
            #expect(throws: Fault.bounds) { try Invitation.issue(addresses: addresses, port: 49514, host: a.pin) }
        }
        for bytes in [Data(count: 24), Data(count: 23), Data(repeating: 5, count: 25)] {
            #expect(throws: Fault.bounds) {
                try Invitation(addresses: names, port: 1, host: a.pin, expires: offer.expires, token: bytes)
            }
        }
    }

    @Test func nativeQRCode() throws {
        let identity = try DeviceIdentity.ephemeral()
        let code = try Invitation.issue(
            addresses: ["mac.example" + overlaySuffix, "fd00::9", sharedAddress(87, 9, 2)],
            port: QUICLink.port, host: identity.pin)
        let image = try #require(PairingQR.image(for: code))
        let text = try #require(PairingQR.read(CIImage(cgImage: image)))
        #expect(try Invitation(text) == code)
        #expect(!String(reflecting: code).contains(text))
    }

    @Test @MainActor func scanDisplayedInvitation() throws {
        let identity = try DeviceIdentity.ephemeral()
        for address in [sharedAddress(78, 92, 15), "fd12:3456:789a:ffff:abcd:dead:1234:beef"] {
            let code = try Invitation.issue(addresses: [address], port: QUICLink.port, host: identity.pin)
            for scale: CGFloat in [1, 2] {
                let symbol = InvitationSymbol(offer: code).environment(\.colorScheme, scale == 1 ? .light : .dark)
                let renderer = ImageRenderer(content: symbol)
                renderer.scale = scale
                let image = try #require(renderer.cgImage)
                #expect(image.width >= Int(220 * scale) && image.height == image.width)
                let readback = PairingQR.read(CIImage(cgImage: image))
                #expect(readback.map { $0 == code.compact } == true)
            }
        }
    }

    @Test func supplementalWiFiListenerScope() throws {
        let subnet = Data([255, 255, 255, 128])
        let wifi = try #require(LAN.candidate(address: "192.168.5.3", interface: "en0", mask: subnet))
        #expect(wifi.directPrefix == 25)
        #expect(LAN.loopbackOnly.directPrefix == nil)
        #expect(LAN.candidate(address: wifi.address, interface: "utun4", mask: subnet)?.directPrefix == nil)
        #expect(LAN.candidate(address: "192.168.5.127", interface: "en0", mask: subnet)?.directPrefix == nil)
        for mask: [UInt8] in [[255, 0, 0, 0], [255, 255, 0, 128], [255, 255, 255, 255]] {
            let invalid = try #require(LAN.candidate(address: wifi.address, interface: "en0", mask: Data(mask)))
            #expect(invalid.directPrefix == nil)
        }
    }

    @Test @MainActor func optionalComputerPlatformAndNearbyHints() throws {
        let address = "10.0.0.2"
        let pin = try DeviceIdentity.ephemeral().pin
        let legacy = try Invitation.issue(addresses: [address], port: QUICLink.port, host: pin)
        #expect(try Invitation(legacy.compact).hostPlatform == nil)
        #expect(try Discovery.platform(in: Discovery.record(address: address)) == .macos)
        #expect(HostPlatform.allCases.map(\.title) == ["Mac", "Windows PC", "Linux PC", "Computer"])
        #expect(Discovery.nearby([(address, .windows), (address, .linux)])[address] == .unknown)
        #expect(Discovery.nearby([(address, .macos), (address, .macos)])[address] == .macos)
        for kind in HostPlatform.allCases {
            let offer = try Invitation.issue(addresses: [address], port: QUICLink.port, host: pin, hostPlatform: kind)
            let hint = try Discovery.record(address: address, platform: kind)
            #expect(Discovery.address(in: hint) == address && Discovery.platform(in: hint) == kind)
            for role: Enrollment.Role in [.phone, .mac] {
                let client = Pairing(role, vault: .inMemory())
                client.review("  " + offer.compact + "\n")
                #expect(client.invite?.hostPlatform == kind && client.invite?.host == pin)
                #expect(client.saved == nil && client.invitationText.isEmpty)
                client.cancelInvitation()
            }
            var saved = SavedPeerCard(pin)
            saved.platform = kind
            #expect(try JSONDecoder().decode(SavedPeerCard.self, from: JSONEncoder().encode(saved)).platform == kind)
        }
        for bad in ["?host_platform=bad", "?host_platform=linux&ip=test", "?name=macos"] {
            #expect(throws: Fault.self) { try Invitation(legacy.compact + bad) }
        }
        #expect(Discovery.address(in: NWTXTRecord(["ip":address, "v":"1", "host_platform":"extra"])) == nil)
    }

    @Test func oneUseProof() throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let c = try DeviceIdentity.ephemeral()
        let offer = try Invitation.issue(addresses: ["10.0.0.2"], port: 49514, host: a.pin)
        let gate = InvitationGate(offer)
        let proof = InvitationGate.proof(offer, viewer: b.pin)
        #expect(!gate.consume(proof, viewer: c.pin))
        #expect(!gate.consume(Data(count: 32), viewer: b.pin))
        #expect(gate.consume(proof, viewer: b.pin))
        #expect(!gate.consume(proof, viewer: b.pin))
        #expect(!gate.consume(InvitationGate.proof(offer, viewer: c.pin), viewer: c.pin))
    }

    @MainActor @Test func viewerReviewExpiryAndCancellation() async throws {
        let host = try DeviceIdentity.ephemeral()
        let viewer = Pairing(.phone, vault: .inMemory())
        viewer.review("invalid")
        #expect(viewer.identity == nil && !viewer.busy)
        let offer = try Invitation.issue(addresses: ["fd00::2"], port: 49514, host: host.pin)
        viewer.review(offer.compact)
        #expect(viewer.busy && viewer.saved == nil && viewer.invitationText.isEmpty)
        viewer.cancelInvitation()
        #expect(viewer.invite == nil && !viewer.busy && viewer.saved == nil)
        let soon = try Invitation(
            addresses: offer.addresses, port: offer.port, host: host.pin,
            expires: Invitation.now + 2, token: offer.token)
        viewer.review(soon.compact)
        try #require(viewer.busy)
        for _ in 0..<70 where viewer.busy { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!viewer.busy && viewer.saved == nil && viewer.invite == nil)
        #expect(!viewer.notice.contains(offer.compact))
    }

    @MainActor @Test func declinedInvitationCannotEnroll() async throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let offer = try Invitation.issue(addresses: ["10.0.0.2"], port: 49514, host: a.pin)
        let server = try InvitationExchange.listening(offer, route: .loopbackOnly, identity: a, port: 0)
        var port: UInt16?
        var candidate: Fingerprint?
        var finished = false
        var saved = false
        server.onListening = { port = $0 }
        server.onCandidate = { candidate = $0 }
        server.start()
        defer { server.cancel() }
        for _ in 0..<200 where port == nil { try await Task.sleep(for: .milliseconds(20)) }
        let viewer = try InvitationExchange.connecting(
            offer, identity: b, address: LAN.loopbackOnly.address,
            port: #require(port))
        viewer.onFinish = { result in
            saved = (try? result.get()) != nil
            finished = true
        }
        viewer.start()
        defer { viewer.cancel() }
        for _ in 0..<200 where candidate == nil && !finished { try await Task.sleep(for: .milliseconds(20)) }
        try #require(candidate == b.pin && !finished)
        server.cancel()
        server.approve(b.pin)
        for _ in 0..<200 where !finished { try await Task.sleep(for: .milliseconds(20)) }
        #expect(finished && !saved)
    }

    @MainActor @Test func attendedInvitationExchange() async throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let offer = try Invitation.issue(addresses: ["10.0.0.2"], port: 49514, host: a.pin)
        let server = try InvitationExchange.listening(offer, route: .loopbackOnly, identity: a, port: 0)
        var port: UInt16?
        var candidate: Fingerprint?
        var received: Fingerprint?
        var approved: Fingerprint?
        var failed = false
        server.onListening = { port = $0 }
        server.onCandidate = { candidate = $0 }
        server.onFinish = { result in
            if case .failure(let fault) = result {
                Issue.record("invitation server \(fault)")
                failed = true
            }
            approved = try? result.get()
        }
        server.start()
        defer { server.cancel() }
        for _ in 0..<150 where port == nil && !failed { try await Task.sleep(for: .milliseconds(20)) }
        let viewer = try InvitationExchange.connecting(
            offer, identity: b, address: LAN.loopbackOnly.address, port: #require(port))
        viewer.onFinish = { result in
            if case .failure(let fault) = result {
                Issue.record("invitation client \(fault)")
                failed = true
            }
            received = try? result.get()
        }
        viewer.start()
        defer { viewer.cancel() }
        for _ in 0..<200 where candidate == nil && !failed { try await Task.sleep(for: .milliseconds(20)) }
        try #require(candidate == b.pin)
        server.approve(a.pin)
        try await Task.sleep(for: .milliseconds(60))
        #expect(received == nil && approved == nil)
        server.approve(b.pin)
        for _ in 0..<200 where (received == nil || approved == nil) && !failed {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(received == a.pin && approved == b.pin)
    }
}
#endif

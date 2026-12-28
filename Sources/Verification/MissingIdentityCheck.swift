import Foundation
import Network
import Security
import SharedProtocol
import TransportCore

/// This test is the only client without a certificate. Its endpoints are restricted to loopback.
enum MissingIdentityCheck {
    static func run() throws {
        let expected = try DeviceIdentity.ephemeral()
        let server = try DeviceIdentity.ephemeral()
        let listener = try QUICHost(lan: .loopbackOnly, port: 0, identity: server, peer: expected.pin)
        let ready = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let received = Locked(false)
        let authenticatedHost = Locked(false)
        let port = Locked<UInt16?>(nil)
        listener.onReady = { n in
            port.withLock { $0 = n }
            ready.signal()
        }
        listener.onAccept = { link in
            link.onPacket = { _ in
                received.withLock { $0 = true }
                finished.signal()
            }
            link.start()
        }
        listener.start()
        defer { listener.stop() }
        guard ready.wait(timeout: .now() + 5) == .success, let number = port.snapshot,
            let destination = NWEndpoint.Port(rawValue: number)
        else { throw Fault.timeout }
        let q = DispatchQueue(label: "nearview.verify.missingIdentity")
        let quic = NWProtocolQUIC.Options(alpn: ["nearview/1"])
        quic.direction = .bidirectional
        let tls = quic.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(tls, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(tls, true)
        sec_protocol_options_set_tls_resumption_enabled(tls, false)
        sec_protocol_options_set_challenge_block(tls, { _, finish in finish(nil) }, q)
        let pin = server.pin
        sec_protocol_options_set_verify_block(
            tls,
            { _, request, finish in
                let trust = sec_trust_copy_ref(request).takeRetainedValue()
                let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
                let valid = chain?.first.map { Fingerprint(certificate: $0) == pin } ?? false
                authenticatedHost.withLock { $0 = valid }
                finish(valid)
            }, q)
        let settings = NWParameters(quic: quic)
        settings.requiredInterfaceType = .loopback
        let connection = NWConnection(host: .ipv4(.loopback), port: destination, using: settings)
        defer { connection.cancel() }
        let hello = try Packet(.hello, session: nonce(), id: 1, body: Capabilities.viewer.wire).encoded
        connection.stateUpdateHandler = { [weak connection] status in
            switch status {
            case .ready:
                connection?.send(
                    content: hello,
                    completion: .contentProcessed { error in
                        if error != nil { finished.signal() }
                    })
                connection?.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, end, error in
                    if end || error != nil { finished.signal() }
                }
            case .failed, .cancelled: finished.signal()
            default: break
            }
        }
        connection.start(queue: q)
        try require(
            finished.wait(timeout: .now() + 5) == .success && authenticatedHost.snapshot && !received.snapshot,
            "unauthenticated loopback client must be refused")
        print("rejected noClient (server pin verified, no client certificate)")
    }
}

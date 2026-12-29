import Foundation

/// Standalone macOS probe, outside the Apple app targets. The test never
/// prints the key record or the generated fingerprint.
@main enum BindingCheck {
    enum CheckFailure: Error { case invalidResult }
    static func main() throws {
        let device = try Device.generate()
        var data = device.recordForKeystore()
        defer { data.resetBytes(in: data.indices) }
        let restored = try Device.restore(record: data)
        guard restored.fingerprint() == device.fingerprint() else { throw CheckFailure.invalidResult }
        let peer = try reviewedPeer(address: "Lab.LOCAL", port: 49514, fingerprint: device.fingerprint())
        guard peer.address == "lab.local" else { throw CheckFailure.invalidResult }
        do {
            _ = try reviewedPeer(address: "127.0.0.1", port: 49514, fingerprint: device.fingerprint())
            throw CheckFailure.invalidResult
        } catch ViewerError.Address {}
        do {
            _ = try device.connect(peer: peer, hevc: false, audio: false, returning: nil)
            throw CheckFailure.invalidResult
        } catch ViewerError.Trust {}
        struct Vectors: Decodable {
            struct PeerRow: Decodable {
                struct Entry: Decodable { let valid, saved: String }
                let now, expires: UInt64
                let fingerprint: String
                let valid: [Entry], invalid: [String]
            }
            let peerV3: PeerRow
        }
        let source = URL(fileURLWithPath: "Tests/Fixtures/CoreParity.json")
        let row = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: source)).peerV3
        for entry in row.valid {
            let preview = try peerPreviewAt(code: entry.valid, now: row.now)
            guard preview.fingerprint == row.fingerprint, preview.expires == row.expires,
                  try peerTarget(saved: entry.saved).fingerprint == row.fingerprint
            else { throw CheckFailure.invalidResult }
        }
        for code in row.invalid {
            guard (try? peerPreviewAt(code: code, now: row.now)) == nil else { throw CheckFailure.invalidResult }
        }
        print("Swift binding round trip, v3 pairing vectors and private-route checks passed")
    }
}

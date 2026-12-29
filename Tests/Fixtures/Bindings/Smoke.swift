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
        print("Swift binding round trip and private-route checks passed")
    }
}

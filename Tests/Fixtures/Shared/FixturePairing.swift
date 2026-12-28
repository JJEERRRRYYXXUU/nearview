import ClientCore
import SharedProtocol
import TransportCore

@MainActor func fixturePairing(_ role: Enrollment.Role, paired: Bool) throws -> Pairing {
    let pairing = Pairing(role, vault: .inMemory())
    pairing.load()
    guard pairing.identity != nil else { throw Fault.validation }
    pairing.peerText = try DeviceIdentity.ephemeral().pin.display
    if paired {
        pairing.pair()
        guard pairing.saved != nil else { throw Fault.validation }
    }
    return pairing
}

#if canImport(Testing) && NEARVIEW_NATIVE_PEER
@testable import ClientCore
import Foundation
import NativePeer
import SharedProtocol
import Testing
import TransportCore
@testable import Verification

private final class PeerRecords: EnrollmentStore {
    var records: [String: Data] = [:]
    var rejectUpdate = false
    func read(_ name: String) throws -> Data? { records[name] }
    func save(_ data: Data, to name: String) throws {
        guard records[name] == nil else { throw Fault.unauthorized }
        records[name] = data
    }
    func update(_ data: Data, at name: String) throws {
        guard !rejectUpdate, records[name] != nil else { throw Fault.unauthorized }
        records[name] = data
    }
    func delete(_ name: String) throws { records[name] = nil }
}

extension VerificationTests {
    @MainActor private func waitForPairing(_ stage: String, _ condition: () -> Bool) async throws {
        let deadline = Mono.ns + 8_000_000_000
        while !condition() {
            guard Mono.ns < deadline else { throw CheckError("Pairing timeout at \(stage)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test @MainActor func irohOneScanApprovalRestorationAndRemoval() async throws {
        let engine = try #require(NativePeers.engine)
        let mac = Enrollment.inMemory()
        let records = PeerRecords()
        let mobile = Enrollment(store: records)
        let host = Pairing(.host, vault: mac, engine: engine)
        let viewer = Pairing(.phone, vault: mobile, engine: engine)
        defer {
            host.cancelInvitation()
            viewer.cancelInvitation()
        }
        host.selectDirect(true)
        host.relay = .direct
        host.startDirectPairing()
        try await waitForPairing("QR") { host.directOffer != nil || !host.busy }
        try #require(host.directOffer != nil, "Pairing could not start. \(host.notice)")
        let offer = try #require(host.directOffer)
        #expect(offer.hasLAN && host.busy && !viewer.direct)
        viewer.review(offer.code)
        #expect(viewer.direct && viewer.busy && viewer.directOffer?.pin == host.localPin)
        viewer.relay = .custom
        viewer.customRelay = "https://relay.invalid/not-an-origin"
        #expect(!viewer.validPolicy)
        viewer.joinDirect()
        #expect(!viewer.waiting)
        viewer.relay = .direct
        viewer.joinDirect()
        try await waitForPairing("request") { host.candidate != nil }
        #expect(host.saved == nil && viewer.saved == nil && host.candidate == viewer.localPin)
        #expect(try mac.savedTarget(using: engine) == nil)
        #expect(try mobile.savedTarget(using: engine) == nil)
        host.approveCandidate()
        try await waitForPairing("approval") { !host.busy && !viewer.busy }
        try #require(host.saved == viewer.localPin && viewer.saved == host.localPin)
        #expect(host.directOffer == nil && viewer.directOffer == nil)
        let ready = try host.preparePeer()
        let listener = try await ready.listen()
        listener.stopAdmission()
        await Task.detached { listener.shutdown() }.value
        let restored = Pairing(.phone, vault: mobile, engine: engine)
        restored.selectDirect(true)
        #expect(restored.saved == host.localPin && restored.localPin == viewer.localPin && restored.relay == .direct)
        restored.review(offer.code)
        #expect(!restored.busy && restored.directOffer == nil)
        let saved = try restored.preparePeer().target
        #expect(saved.record == viewer.destination && !saved.record.contains(offer.code))
        records.rejectUpdate = true
        restored.relay = .automatic
        #expect(throws: Fault.unauthorized) { try restored.preparePeer() }
        #expect(try mobile.relayPolicy() == "direct_only")
        records.rejectUpdate = false
        restored.relay = .custom
        restored.customRelay = "https://relay.invalid"
        _ = try restored.preparePeer()
        #expect(try mobile.relayPolicy() == "https://relay.invalid")
        let seed = records.records.removeValue(forKey: "identity.v3")
        #expect(throws: Fault.unauthorized) { try mobile.peerKey(using: engine) }
        #expect(records.records["identity.v3"] == nil)
        records.records["identity.v3"] = seed
        // The legacy enrollment is independent of the v3 pin.
        let old = try DeviceIdentity.ephemeral().pin
        try mobile.pair(old)
        restored.revoke()
        #expect(try mobile.savedTarget(using: engine) == nil)
        #expect(throws: Fault.unauthorized) { try viewer.preparePeer() }
        restored.selectDirect(false)
        #expect(restored.saved == old)
        restored.selectDirect(true)
        #expect(restored.saved == nil && restored.localPin == viewer.localPin)
        host.revoke()
    }

    @Test @MainActor func irohCancelledEnrollmentCannotAuthorizeLateApproval() async throws {
        let engine = try #require(NativePeers.engine)
        let mac = Enrollment.inMemory()
        let mobile = Enrollment.inMemory()
        let host = Pairing(.host, vault: mac, engine: engine)
        let viewer = Pairing(.phone, vault: mobile, engine: engine)
        defer {
            host.cancelInvitation()
            viewer.cancelInvitation()
        }
        host.selectDirect(true)
        host.relay = .direct
        host.startDirectPairing()
        try await waitForPairing("code") { host.directOffer != nil }
        let offer = try #require(host.directOffer)
        viewer.review(offer.code)
        viewer.relay = .direct
        viewer.joinDirect()
        try await waitForPairing("cancel") { host.candidate != nil }
        viewer.cancelInvitation()
        host.approveCandidate()
        try await waitForPairing("decline") { !host.busy && !viewer.busy }
        #expect(host.saved == nil && viewer.saved == nil)
        #expect(try mac.savedTarget(using: engine) == nil)
        #expect(try mobile.savedTarget(using: engine) == nil)
        #expect(viewer.invitationText.isEmpty && viewer.directOffer == nil)
    }
}
#endif

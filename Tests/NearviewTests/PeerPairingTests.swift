#if canImport(Testing) && NEARVIEW_NATIVE_PEER
@testable import ClientCore
import Foundation
import AppKit
import CoreImage
import SwiftUI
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

    @Test @MainActor func migrateBothTrustSlotsAndRetryLockedRemoval() async throws {
        let engine = try #require(NativePeers.engine)
        let records = PeerRecords()
        let vault = Enrollment(store: records)
        let certificate = try vault.identity().pin
        let local = try vault.peerKey(using: engine).pin
        let phone = try DeviceIdentity.ephemeral().pin
        let saved = try #require(CoreVectors.read().peerV3.valid.first).saved
        let direct = try engine.target(saved)
        try vault.pair(phone)
        try vault.pair(direct, using: engine)
        try vault.rememberPolicy("direct_only")
        let host = Pairing(.host, vault: vault, engine: engine)
        await host.restoreIfPaired()
        try #require(host.viewers.count == 2)
        let a = host.viewers[0], b = host.viewers[1]
        #expect(a.pin == phone && b.target == direct)
        #expect(try host.viewerIdentity(for: a) == certificate)
        #expect(try host.viewerIdentity(for: b) == local)
        #expect(try vault.savedPeer() == phone)
        #expect(try vault.savedTarget(using: engine) == direct)
        let third = try DeviceIdentity.ephemeral().pin
        _ = try vault.addViewer(third, target: nil, kind: .computer, using: engine)
        host.refreshViewers()
        records.rejectUpdate = true
        #expect(!host.removeViewer(b) && host.removalFailed)
        #expect(host.viewers.count == 3)
        #expect(throws: Fault.unauthorized) { try host.confirmedViewers() }
        records.rejectUpdate = false
        #expect(host.removeViewer(b) && !host.removalFailed)
        #expect(try vault.savedTarget(using: engine) == nil)
        #expect(try vault.savedPeer() == phone)
        #expect(try vault.relayPolicy() == "direct_only")
        let restored = Pairing(.host, vault: vault, engine: engine)
        await restored.restoreIfPaired()
        #expect(try restored.confirmedViewers().map(\.pin) == [phone, third])
        // A stale confirmation for an earlier pairing must not revoke a
        // subsequent pairing with the same authenticated endpoint.
        _ = try vault.addViewer(direct.pin, target: direct, kind: .android, using: engine)
        restored.refreshViewers()
        #expect(!restored.removeViewer(b))
        #expect(try restored.confirmedViewers().last?.target == direct)
        let key = records.records.removeValue(forKey: "identity.v3")
        #expect(throws: Fault.unauthorized) { try vault.peerKey(using: engine) }
        #expect(records.records["identity.v3"] == nil)
        records.records["identity.v3"] = key
        #expect(try vault.peerKey(using: engine).pin == local)
    }

    @Test @MainActor func darkHostQRToPhoneAndDesktopWhileArmed() async throws {
        let engine = try #require(NativePeers.engine)
        let vault = Enrollment.inMemory()
        let host = Pairing(.host, vault: vault, engine: engine)
        host.selectDirect(true)
        host.relay = .direct
        var live: QUICHost?
        var codes = Set<String>()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); live?.stop(); host.cancelInvitation() }
        let kinds: [HostViewer.Kind] = [.phone, .mac, .ipad]
        for kind in kinds {
            let role: Enrollment.Role = kind == .mac ? .mac : .phone
            let store = Enrollment.inMemory()
            let viewer = Pairing(role, vault: store, engine: engine, tablet: kind == .ipad)
            defer { viewer.cancelInvitation() }
            host.beginHostInvitation()
            host.createPairingCode(on: .loopbackOnly, live: live)
            try await waitForPairing("fresh code") { host.directOffer != nil || !host.busy }
            let offer = try #require(host.directOffer)
            try #require(codes.insert(offer.code).inserted)
            #expect(host.copyInvitation(to: board))
            let copied = try #require(board.string(forType: .string))
            for scale: CGFloat in [1, 2] {
                let card = HostCodeCard(code: offer.code).frame(width: 538).padding(18)
                    .background(NearviewStyle.studioCanvas).environment(\.colorScheme, .dark)
                let renderer = ImageRenderer(content: card)
                renderer.scale = scale
                let image = try #require(renderer.cgImage)
                let payload = try #require(PairingQR.read(CIImage(cgImage: image)))
                try #require(payload == offer.code && copied == payload)
                viewer.review(payload)
                try #require(viewer.directOffer?.pin == host.localPin && viewer.direct && viewer.saved == nil)
                if scale == 1 { viewer.cancelInvitation() }
            }
            let prior = host.viewers
            viewer.relay = .direct
            viewer.joinDirect()
            try await waitForPairing("local review") { host.candidate != nil }
            #expect(host.candidate == viewer.localPin && host.viewers == prior)
            #expect(host.viewerKind == kind)
            host.approveCandidate()
            try await waitForPairing("approved") { !host.busy && !viewer.busy }
            #expect(viewer.saved == host.localPin && viewer.savedPlatform == .macos)
            #expect(host.justPaired?.pin == viewer.localPin && host.viewers.count == prior.count + 1)
            #expect(try host.confirmedViewers() == host.viewers)
            let reopened = Pairing(role, vault: store, engine: engine)
            reopened.selectDirect(true)
            #expect(reopened.saved == host.localPin && reopened.savedName == "Mac")
            if live == nil {
                live = try await QUICHost(direct: host.prepareHostPeer().listen())
                live?.start()
            }
            try live?.setViewers(host.viewers)
        }
        let restored = Pairing(.host, vault: vault, engine: engine)
        restored.selectDirect(true)
        #expect(restored.viewers == host.viewers && restored.viewers.count == 3)
        #expect(restored.viewers.map(\.kind) == kinds)
        #expect(restored.viewers.map(\.name) == ["iPhone", "Mac", "iPad"])
        let first = restored.viewers[0]
        #expect(restored.removeViewer(first))
        try live?.setViewers(restored.viewers)
        #expect(live?.permits(first.pin) == false)
        #expect(restored.viewers.allSatisfy { live?.permits($0.pin) == true })
        #expect(try vault.hostViewers(using: engine).count == 2)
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
        // A previously saved pin can be reviewed again after host-side removal.
        // Review alone must not erase it, send a request, or change transport hints.
        #expect(restored.directOffer?.pin == host.localPin && !restored.waiting && restored.saved == host.localPin)
        restored.cancelInvitation()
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

    @Test @MainActor func freshCodeRestoresRemovedViewerWithoutForgettingHost() async throws {
        let engine = try #require(NativePeers.engine)
        let hostStore = Enrollment.inMemory(), viewerStore = Enrollment.inMemory()
        let host = Pairing(.host, vault: hostStore, engine: engine)
        host.selectDirect(true)
        host.relay = .direct
        defer { host.cancelInvitation() }
        for attempt in 0...1 {
            let phone = Pairing(.phone, vault: viewerStore, engine: engine)
            defer { phone.cancelInvitation() }
            host.beginHostInvitation()
            host.startDirectPairing()
            try await waitForPairing("new approval code") { host.directOffer != nil }
            let offer = try #require(host.directOffer)
            phone.review(" \n" + offer.code + "?host_platform=windows\n")
            try #require(phone.directOffer?.pin == host.localPin && !phone.waiting)
            if attempt == 1 {
                try #require(phone.saved == host.localPin && phone.savedName == "Office")
            }
            phone.relay = .direct
            phone.joinDirect()
            try await waitForPairing("one reviewed request") { host.candidate != nil }
            host.approveCandidate()
            // This callback has not yet received a mutual confirmation. A cold
            // launch in this interval must not trust the pending candidate.
            #expect(try hostStore.hostViewers(using: engine).isEmpty)
            try await waitForPairing("approval persisted") { !phone.busy && !host.busy }
            try #require(phone.enrollments == 1 && phone.saved == host.localPin && host.viewers.count == 1)
            #expect(phone.savedPlatform == .windows)
            #expect(phone.savedName == (attempt == 0 ? "Windows PC" : "Office"))
            let reopened = Pairing(.phone, vault: viewerStore, engine: engine)
            reopened.selectDirect(true)
            #expect(reopened.savedPlatform == .windows && reopened.savedName == phone.savedName)
            let viewer = try #require(host.viewers.first)
            #expect(viewer.pin == phone.localPin)
            if attempt == 0 {
                try #require(phone.rename("Office"))
                try #require(host.removeViewer(viewer))
            }
        }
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
        #expect(try mac.hostViewers(using: engine).isEmpty)
        #expect(try mac.savedTarget(using: engine) == nil)
        #expect(try mobile.savedTarget(using: engine) == nil)
        #expect(viewer.invitationText.isEmpty && viewer.directOffer == nil)
    }
}
#endif

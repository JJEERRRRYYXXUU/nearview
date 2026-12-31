import Foundation
import SharedProtocol
import SwiftUI
import TransportCore

@MainActor public final class Pairing: ObservableObject {
    public let role: Enrollment.Role
    private let vault: Enrollment
    @Published public private(set) var loadFailed = false
    @Published public private(set) var removalFailed = false
    public private(set) var identity: DeviceIdentity?
    @Published public private(set) var code = ""
    @Published public private(set) var saved: Fingerprint? {
        didSet {
            guard let saved else { card = nil; return }
            card = (try? vault.card(for: saved, direct: direct)) ?? SavedPeerCard(saved)
        }
    }
    @Published private var card: SavedPeerCard?
    public var lastRoute: TransportRoute? { card?.route }
    public var savedAddress: String { card?.address ?? "" }
    public var savedPort: UInt16 { card?.port ?? QUICLink.port }
    public var savedName: String { card?.name ?? "" }

    /// Restoring an existing pairing never creates identity material on first launch.
    /// Keep routing and new enrollment actions disabled until the pin is rechecked.
    public func restoreIfPaired() async {
        guard !direct, !busy, saved == nil, identity == nil, !removalFailed else { return }
        let pin: Fingerprint
        do {
            guard let stored = try vault.savedPeer() else { return }
            pin = stored
        } catch {
            notice = "Unlock the Keychain to open saved devices."
            return
        }
        restoring = true
        defer { restoring = false }
        do {
            let local = try await vault.returningIdentity()
            guard !Task.isCancelled, !direct, saved == nil, identity == nil,
                try vault.savedPeer() == pin else { return }
            loaded(local, peer: pin)
        } catch {
            if !Task.isCancelled { identityFailed() }
        }
    }

    /// Only record an observed transport after the paired stream is live.
    /// No invitations, direct endpoint records or relay origins enter the card.
    public func rememberConnection(route: TransportRoute?, address: String = "", port: UInt16 = QUICLink.port) {
        guard let saved, var next = card, !busy, !removalFailed else { return }
        if let route { next.route = route }
        if role != .host, !direct, LAN.validCandidate(address), port > 0 {
            next.address = address
            next.port = port
        }
        guard next != card else { return }
        // Unavailable optional metadata must never interrupt a live session.
        card = next
        try? vault.saveCard(next, for: saved, direct: direct, using: engine)
    }

    @discardableResult public func rename(_ value: String) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let saved, var next = card, !busy, !removalFailed,
            !name.isEmpty, SavedPeerCard.validName(name)
        else { return false }
        next.name = name
        do {
            try vault.saveCard(next, for: saved, direct: direct, using: engine)
            card = next
            return true
        } catch { return false }
    }
    @Published public var peerText = ""
    @Published public var notice = ""
    @Published public var invitationText = ""
    static let emptyCode = "Enter the pairing code from your Mac first."
    static let invalidCode = "Invalid or expired code. Try a new one."
    public var invitationError: Bool { notice == Self.invalidCode || notice == Self.emptyCode }
    @Published private(set) var invite: Invitation?
    @Published private(set) var candidate: Fingerprint?
    @Published private(set) var waiting = false
    private let engine: (any PeerEngine)?
    private let preferences: UserDefaults?
    private var routeKey: String { "nearview.lastDirect." + role.rawValue }
    @Published public private(set) var direct = false
    @Published public var relay = RelayChoice.automatic
    @Published public var customRelay = ""
    @Published private(set) var directOffer: PeerOffer?
    // A scanned list belongs only to this review until the owner approves.
    private var beforeReview: (choice: RelayChoice, origins: String)?
    private var provisional = false
    private var approval: (any PeerApproval)?
    private var service: (any PairingEndpoint)?
    private var key: (any PeerSecret)?
    private var target: PeerTarget?
    public var supportsDirect: Bool { engine != nil }
    public var localPin: Fingerprint? { direct ? key?.pin : identity?.pin }
    public var destination: String? { target?.record }
    private var peerPolicy: String {
        switch relay {
        case .automatic: return "auto"
        case .direct: return "direct_only"
        case .custom: return customRelay.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    func validOrigins(_ urls: [String]) -> Bool {
        guard (1...8).contains(urls.count), urls.allSatisfy({ $0.hasPrefix("https://") && !$0.contains("\n") }) else {
            return false
        }
        return engine?.valid(policy: urls.joined(separator: "\n")) == true
    }
    func testRelays(_ urls: [String]) async throws -> [UInt32?] {
        guard let engine, validOrigins(urls) else { throw Fault.format }
        return try await peerWork { try engine.probe(urls) }
    }
    var missingHint: Bool { direct && relay == .direct && directOffer?.hasLAN == false }
    public var validPolicy: Bool {
        !direct
            || (!missingHint && (relay != .custom || peerPolicy.hasPrefix("https://"))
                && engine?.valid(policy: peerPolicy) == true)
    }
    public func selectDirect(_ selected: Bool) {
        guard supportsDirect, !busy, !removalFailed, direct != selected else { return }
        // Only remember the selected mode. Never persist a code or endpoint here.
        preferences?.set(selected, forKey: routeKey)
        direct = selected
        identity = nil
        key = nil
        target = nil
        peerText = ""
        invitationText = ""
        saved = nil
        code = ""
        notice = ""
        load()
    }
    private func loadDirect() throws {
        guard let engine else { throw Fault.unsupported }
        let local = try vault.peerKey(using: engine)
        relay = .automatic
        customRelay = ""
        let remote = try vault.savedTarget(using: engine)
        if let policy = try vault.relayPolicy() {
            guard engine.valid(policy: policy) else { throw Fault.unauthorized }
            switch policy {
            case "auto": relay = .automatic
            case "direct_only": relay = .direct
            default:
                customRelay = policy
                relay = .custom
            }
        } else if remote != nil {
            throw Fault.unauthorized
        }
        key = local
        code = local.pin.display
        target = remote
        saved = remote?.pin
        notice = ""
        loadFailed = false
        removalFailed = false
    }
    public func preparePeer() throws -> PreparedPeer {
        guard direct, let key, let target, let engine, saved == target.pin, !busy, !removalFailed,
            validPolicy, try vault.savedTarget(using: engine) == target
        else { throw Fault.unauthorized }
        try vault.rememberPolicy(peerPolicy)
        return PreparedPeer(key: key, target: target, policy: peerPolicy)
    }

    private func expire(_ offer: PeerOffer) {
        directOffer = offer
        reviewExpiry?.cancel()
        let delay = max(0, Double(offer.expires) - Date().timeIntervalSince1970)
        reviewExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.cancelInvitation()
            self.notice = "Code expired. Create a new one on the Mac."
        }
    }

    func startDirectPairing() {
        guard direct, !busy, saved == nil, !removalFailed, validPolicy, let key, role == .host else { return }
        waiting = true
        notice = ""
        let policy = peerPolicy
        resolution = Task { [weak self] in
            do {
                let node = try await peerWork { try key.pairing(host: true, policy: policy) }
                guard let self, !Task.isCancelled else {
                    DispatchQueue.global().async { node.shutdown() }
                    return
                }
                self.service = node
                let offer = try await peerWork { try node.issue() }
                guard !Task.isCancelled, offer.pin == key.pin else { throw Fault.unauthorized }
                self.expire(offer)
                self.waiting = false
                let request = try await peerWork { try node.request() }
                guard !Task.isCancelled, offer.valid, request.current else {
                    request.deny()
                    throw Fault.unauthorized
                }
                self.approval = request
                self.candidate = request.candidate.pin
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.cancelInvitation()
                self.notice = "Couldn’t open the pairing channel. Check the route, then create a new code."
            }
        }
    }

    private func approveDirect() {
        guard role == .host, direct, let engine, let approval, approval.current, directOffer?.valid == true,
            !provisional, saved == nil, candidate == approval.candidate.pin, !removalFailed
        else {
            cancelInvitation()
            notice = "Pairing ended. Create a new code."
            return
        }
        do {
            guard let node = service else { throw Fault.closed }
            try vault.rememberPolicy(peerPolicy)
            try vault.pair(approval.candidate, using: engine)
            provisional = true
            waiting = true
            candidate = nil
            resolution = Task { [weak self] in
                do {
                    try await peerWork {
                        try approval.approve()
                        // Free the stable port before enabling Start Sharing.
                        node.shutdown()
                    }
                    guard let self, !Task.isCancelled else { return }
                    self.service = nil
                    self.provisional = false
                    self.target = approval.candidate
                    self.saved = approval.candidate.pin
                    self.cancelInvitation()
                    self.notice = "Paired. Choose a source and start sharing."
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    self.cancelInvitation()
                    self.notice = "The viewer didn’t confirm. Create a new code."
                }
            }
        } catch {
            cancelInvitation()
            notice = "Couldn’t save the viewer. Check the Keychain and pair again."
        }
    }

    func joinDirect() {
        guard !waiting, role != .host, direct, let offer = directOffer, offer.valid,
            let engine, let key, saved == nil, validPolicy, !removalFailed
        else { return }
        waiting = true
        let policy = peerPolicy
        resolution = Task { [weak self] in
            do {
                let node = try await peerWork { try key.pairing(host: false, policy: policy) }
                guard let self, !Task.isCancelled else {
                    DispatchQueue.global().async { node.shutdown() }
                    return
                }
                self.service = node
                let peer = try await peerWork { try node.enroll(offer) }
                guard !Task.isCancelled, offer.valid, self.saved == nil, peer.pin == offer.pin else {
                    throw Fault.unauthorized
                }
                try self.vault.rememberPolicy(policy)
                try self.vault.pair(peer, using: engine)
                self.target = peer
                self.saved = peer.pin
                self.beforeReview = nil
                self.cancelInvitation()
                self.notice = "Paired. Connect when sharing starts on the Mac."
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.cancelInvitation()
                self.notice = "Couldn’t pair. Check the relay policy and both codes, then try again."
            }
        }
    }

    private var exchange: InvitationExchange?
    private var resolution: Task<Void, Never>?
    private var reviewExpiry: Task<Void, Never>?
    @Published private var restoring = false
    public var busy: Bool { restoring || exchange != nil || service != nil || waiting || invite != nil || directOffer != nil }
    public var canPair: Bool {
        !direct && !busy && !code.isEmpty && (try? Fingerprint(peerText)) != nil
            && (try? Fingerprint(peerText).display) != code
    }
    public init(
        _ role: Enrollment.Role, vault: Enrollment? = nil, engine: (any PeerEngine)? = nil,
        preferences: UserDefaults? = nil
    ) {
        self.preferences = preferences
        self.engine = engine
        self.role = role
        self.vault = vault ?? Enrollment(role)
        if supportsDirect && preferences?.bool(forKey: routeKey) == true {
            direct = true
            load()
        }
    }
    public func load() {
        guard !busy else { return }
        do {
            if direct {
                try loadDirect()
                return
            }
            let local = try vault.identity()
            loaded(local, peer: try vault.savedPeer())
        } catch { identityFailed() }
    }
    private func loaded(_ local: DeviceIdentity, peer: Fingerprint?) {
        identity = local
        code = local.pin.display
        saved = peer
        notice = ""
        loadFailed = false
        removalFailed = false
    }
    private func identityFailed() {
        identity = nil
        key = nil
        target = nil
        code = ""
        saved = nil
        loadFailed = true
        notice = "Couldn’t open this device’s identity. Unlock the Keychain, check the date and try again."
    }
    public func resetFailedIdentity() {
        guard loadFailed, identity == nil, saved == nil else { return }
        do {
            if direct { try vault.resetPeerKey() } else { try vault.resetLocalIdentity() }
            peerText = ""
            load()
        } catch { notice = "Couldn’t reset the device code. Unlock the Keychain and try again." }
    }
    public func pair() {
        guard !removalFailed, saved == nil else { return }
        do {
            guard identity != nil, canPair else { throw Fault.format }
            let pin = try Fingerprint(peerText)
            try vault.pair(pin)
            saved = pin
            peerText = ""
            notice = ""
        } catch { notice = "Compare all eight groups with the other device and try again." }
    }
    public func cancelInvitation() {
        let old = exchange
        exchange = nil
        reviewExpiry?.cancel()
        reviewExpiry = nil
        resolution?.cancel()
        resolution = nil
        old?.cancel()
        if let service { DispatchQueue.global(qos: .userInitiated).async { service.shutdown() } }
        service = nil
        approval?.deny()
        approval = nil
        directOffer = nil
        if let beforeReview {
            relay = beforeReview.choice
            customRelay = beforeReview.origins
            self.beforeReview = nil
        }
        if provisional {
            do { try vault.forgetTarget() } catch { removalFailed = true }
            provisional = false
        }
        invite = nil
        candidate = nil
        invitationText = ""
        waiting = false
    }
    /// A viewer can show both independently enrolled transport families at
    /// once. Selecting a card reloads its identity and rechecks the pin.
    public struct SavedMac: Equatable {
        public let pin: Fingerprint
        public let card: SavedPeerCard
        public let direct: Bool
    }
    public func otherMac() -> SavedMac? {
        guard role != .host, let engine else { return nil }
        let pin: Fingerprint?
        if direct { pin = try? vault.savedPeer() }
        else { pin = try? vault.savedTarget(using: engine)?.pin }
        guard let pin else { return nil }
        let card = (try? vault.card(for: pin, direct: !direct)) ?? SavedPeerCard(pin)
        return SavedMac(pin: pin, card: card, direct: !direct)
    }
    #if os(macOS)
    public func createPairingCode(on route: LAN) {
        guard role == .host, !busy, saved == nil, !removalFailed, validPolicy else { return }
        if direct { startDirectPairing() }
        else if !route.loopback { createInvitation(on: route) }
        else {
            notice = supportsDirect ? "Choose Direct P2P or a private network address to create a code."
                : "Choose a private network address to create a code."
        }
    }
    #endif

    func createInvitation(on route: LAN) {
        guard !direct, role == .host, !route.loopback, !busy, !removalFailed else { return }
        if identity == nil { load() }
        guard let identity, saved == nil else { return }
        do {
            let offer = try Invitation.issue(addresses: [route.address], port: QUICLink.port, host: identity.pin)
            let channel = try InvitationExchange.host(offer, route: route, identity: identity)
            notice = ""
            waiting = true
            exchange = channel
            channel.onListening = { [weak self, weak channel] _ in
                guard let self, let channel, self.exchange === channel else { return }
                self.invite = offer
                self.waiting = false
            }
            channel.onCandidate = { [weak self, weak channel] pin in
                guard let self, let channel, self.exchange === channel else { return }
                self.candidate = pin
            }
            channel.onFinish = { [weak self, weak channel] result in
                guard let self, let channel, self.exchange === channel else { return }
                self.cancelInvitation()
                switch result {
                case .success: self.notice = "Paired. Choose a source and start sharing when ready."
                case .failure:
                    self.notice =
                        self.saved == nil
                        ? "Pairing ended. Check the address and create a new code."
                        : "Viewer did not confirm. Check both device codes before sharing."
                }
            }
            channel.start()
        } catch { notice = "Check the selected address and try creating a new code." }
    }
    func approveCandidate() {
        if direct {
            approveDirect()
            return
        }
        guard role == .host, saved == nil, !removalFailed, let candidate, let exchange,
            invite?.valid == true
        else { return }
        do {
            try vault.pair(candidate)
            saved = candidate
            exchange.approve(candidate)
        } catch {
            cancelInvitation()
            notice = "Couldn’t save the viewer. Check the Keychain and start pairing again."
        }
    }
    public func review(_ raw: String) {
        guard role != .host, !busy, !removalFailed else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        invitationText = ""
        do {
            if trimmed.hasPrefix("nearview://pair/3/") || trimmed.hasPrefix("nearview://pair/4/"), let engine, supportsDirect {
                let offer = try engine.preview(trimmed)
                if !direct { selectDirect(true) }
                guard let key, key.pin != offer.pin, saved == nil else {
                    notice = "Check the saved pairing before adding a Mac."
                    return
                }
                if !offer.customRelays.isEmpty {
                    guard validOrigins(offer.customRelays) else { throw Fault.format }
                    beforeReview = (relay, customRelay)
                    customRelay = offer.customRelays.joined(separator: "\n")
                    relay = .custom
                }
                notice = ""
                expire(offer)
                return
            }
            let offer = try Invitation(trimmed)
            if direct { selectDirect(false) }
            if identity == nil { load() }
            guard let identity, saved == nil else {
                if saved != nil { notice = "Check the saved pairing before adding a Mac." }
                return
            }
            guard identity.pin != offer.host else { throw Fault.unauthorized }
            invite = offer
            notice = ""
            let now = UInt64(Date().timeIntervalSince1970)
            let delay = min(Invitation.lifetime, offer.expires - min(offer.expires, now))
            reviewExpiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.invite == offer, self.exchange == nil else { return }
                self.cancelInvitation()
                self.notice = "Code expired. Create a new one on the Mac."
            }
        } catch { notice = Self.invalidCode }
    }
    func requestPairing(setEndpoint: @escaping (String, UInt16) -> Void) {
        guard !waiting, role != .host, let offer = invite, let identity, saved == nil else { return }
        guard offer.valid else {
            cancelInvitation()
            notice = "Code expired. Create a new one on the Mac."
            return
        }
        waiting = true
        resolution = Task { [weak self] in
            do {
                let (channel, address) = try await InvitationExchange.join(offer, identity: identity)
                guard let self, !Task.isCancelled, self.invite == offer else { return }
                self.exchange = channel
                channel.onFinish = { [weak self, weak channel] result in
                    guard let self, let channel, self.exchange === channel else { return }
                    self.cancelInvitation()
                    do {
                        let host = try result.get()
                        guard self.saved == nil, host == offer.host else { throw Fault.unauthorized }
                        try self.vault.pair(host)
                        self.saved = host
                        self.peerText = ""
                        setEndpoint(address, offer.port)
                        self.notice = "Paired. Connect after the host starts sharing."
                    } catch { self.notice = "Pairing didn’t finish. Check both device codes and try again." }
                }
                channel.start()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.cancelInvitation()
                self.notice = "No private route to this host. Check Wi-Fi or your VPN and try again."
            }
        }
    }
    public func revoke() {
        cancelInvitation()
        saved = nil
        peerText = ""
        do {
            if direct {
                target = nil
                try vault.forgetTarget()
            } else {
                try vault.forget()
            }
            removalFailed = false
            notice = "Device removed. Pair again before connecting."
        } catch {
            removalFailed = true
            notice = "Connection stopped. Unlock the Keychain and retry removing the device."
        }
    }
}

public struct DevicePairing: View {
    @ObservedObject private var model: Pairing
    private let revoke: () -> Void
    private let active: Bool
    private let route: LAN?
    private let offersRelaySettings: Bool
    private let offersInvitation: Bool
    private let manualFocus: FocusState<Bool>.Binding?
    @FocusState private var localFocus: Bool
    private let setEndpoint: ((String, UInt16) -> Void)?
    @State private var confirmReset = false
    public init(
        _ model: Pairing, active: Bool, route: LAN? = nil, setEndpoint: ((String, UInt16) -> Void)? = nil,
        offersRelaySettings: Bool = true, offersInvitation: Bool = true,
        manualFocus: FocusState<Bool>.Binding? = nil, revoke: @escaping () -> Void
    ) {
        self.manualFocus = manualFocus
        self.offersRelaySettings = offersRelaySettings
        self.offersInvitation = offersInvitation
        self.route = route
        self.setEndpoint = setEndpoint
        self.model = model
        self.active = active
        self.revoke = revoke
    }
    private var peer: String { model.role == .host ? "viewer" : "host" }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            #if os(macOS)
            let heading = model.saved == nil ? (model.role == .host ? "Pair a viewer" : "Verify your host") : "Paired \(peer)"
            #else
            let heading = model.saved == nil ? "Device pairing" : "Paired \(peer)"
            #endif
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    pairingTitle(heading).fixedSize()
                    Spacer(minLength: 0)
                    removeButton.fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    pairingTitle(heading)
                    removeButton
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if offersRelaySettings && model.direct && !active
                && (!model.busy || (model.role != .host && model.directOffer != nil && !model.waiting))
            {
                RelayPicker(model: model)
            }
            if offersInvitation && !active && !model.removalFailed && model.saved == nil {
                InvitationPanel(model: model, route: route, setEndpoint: setEndpoint)
            }
            if model.busy && model.saved == nil {
                if model.role != .host { CodeLine(name: "This device", code: model.code) }
            } else if model.removalFailed {
                Button("Retry removing device", role: .destructive, action: revoke)
            } else if model.direct && !model.code.isEmpty && model.saved == nil {
                #if os(macOS)
                Text(model.role == .host ? "Scan or paste the code on your viewer, then compare the fingerprints." : "Choose the QR image or paste your host’s pairing URI.")
                    .font(.callout).foregroundStyle(Color.nearviewDetail).fixedSize(horizontal: false, vertical: true)
                #endif
            } else if model.code.isEmpty {
                #if os(macOS)
                Button("Open my device code", action: model.load)
                    .help("Pair manually by comparing the device codes in person")
                #else
                Text("Already paired or using manual codes? Open this device’s code.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Open my device code", action: model.load).buttonStyle(.borderedProminent).controlSize(.large)
                #endif
                if model.loadFailed && !active {
                    Button("Reset this device code…", role: .destructive) { confirmReset = true }
                        .alert("Replace this device’s identity?", isPresented: $confirmReset) {
                            Button("Cancel", role: .cancel) {}
                            Button("Reset device code", role: .destructive) { model.resetFailedIdentity() }
                        } message: {
                            Text(
                                "Only reset an expired or unusable identity. This removes the local pairing and replaces the device code. Both devices must pair again."
                            )
                        }
                }
            } else {
                if let saved = model.saved {
                    CodeLine(name: peer.capitalized, code: saved.display)
                } else {
                    CodeLine(name: "This device", code: model.code)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(peer.capitalized) code").font(.subheadline).foregroundStyle(.secondary)
                        #if os(iOS)
                        TextField("8 groups of 4 characters", text: $model.peerText, axis: .vertical)
                            .lineLimit(2...5).textInputAutocapitalization(.characters).keyboardType(.asciiCapable)
                            .focused(manualFocus ?? $localFocus)
                            .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled().accessibilityLabel("\(peer.capitalized) device code")
                            .frame(minHeight: 44)
                        #else
                        TextField("8 groups of 4 characters", text: $model.peerText)
                            .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled().accessibilityLabel("\(peer.capitalized) device code")
                            .onSubmit { if model.canPair { model.pair() } }
                        #endif
                        if !model.peerText.isEmpty && !model.canPair {
                            Text("Use all 32 hexadecimal digits from the other device.").font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("Pair \(peer)", action: model.pair).buttonStyle(.borderedProminent).disabled(
                        !model.canPair || active
                    ).controlSize(.large)
                }
                if model.saved != nil {
                    DisclosureGroup("My device code") {
                        CodeLine(name: "This device", code: model.code).padding(.top, 8)
                    }
                }
            }
            if !model.notice.isEmpty {
                Text(model.notice).foregroundStyle(Color.nearviewDetail).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func pairingTitle(_ title: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: model.saved == nil ? "lock" : "lock.fill")
                .accessibilityHidden(true)
                #if os(iOS)
            .foregroundStyle(Color.nearviewAction)
                #else
            .foregroundStyle(.tint)
                #endif
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }.font(.headline)
    }
    @ViewBuilder private var removeButton: some View {
        if model.saved != nil {
            Button("Remove device", role: .destructive, action: revoke)
                #if os(iOS)
                .frame(minHeight: 44).tint(.nearviewDisconnect).buttonStyle(.borderless)
                #endif
                .accessibilityHint("Ends the session and removes this pairing")
        }
    }
    private struct CodeLine: View {
        let name: String, code: String
        private var displayCode: String {
            #if os(iOS)
            return String(code.prefix(19)) + "\n" + String(code.suffix(19))
            #else
            return code
            #endif
        }
        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.subheadline).foregroundStyle(.secondary)
                Text(displayCode).font(.system(.body, design: .monospaced).weight(.medium))
                    .fixedSize(horizontal: false, vertical: true).accessibilityLabel(code)
            }
        }
    }
}

#if os(macOS)
import AppKit
public struct DesktopShell<Content: View, Actions: View>: View {
    let title: String, sub: String, icon: String, error: String
    let liveViewer: Bool
    private let content: Content, actions: Actions
    public init(
        _ title: String, subtitle: String, icon: String, error: String, liveViewer: Bool = false,
        @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions
    ) {
        self.title = title
        sub = subtitle
        self.icon = icon
        self.error = error
        self.liveViewer = liveViewer
        self.content = content()
        self.actions = actions()
    }
    public var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: liveViewer ? 12 : 20) {
                    HStack(spacing: 16) {
                        Image(systemName: icon).font(.system(size: 26, weight: .medium))
                            .foregroundStyle(.white).frame(width: 54, height: 54)
                            .background(Color(nsColor: .systemBlue).gradient, in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title).font(.system(size: 22, weight: .semibold))
                                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                            Text(sub).foregroundStyle(Color.nearviewDetail).fixedSize(horizontal: false, vertical: true)
                            if liveViewer {
                                DesktopBadge("1 viewer connected", symbol: "person.fill", tone: .live)
                            }
                        }
                    }
                    content
                }.frame(maxWidth: 590, alignment: .leading).padding(.horizontal, 24).padding(.vertical, liveViewer ? 16 : 20)
                    .frame(maxWidth: .infinity)
            }
            Divider()
            if !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 12)
                    .accessibilityElement(children: .combine)
            }
            HStack(spacing: 12) { actions }.controlSize(.large).padding(.horizontal, 24).padding(.vertical, 16)
                .background(.bar)
        }.frame(minWidth: 480, minHeight: 490).background(Color(nsColor: .windowBackgroundColor))
    }
}

#endif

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
    @Published public private(set) var saved: Fingerprint?
    @Published public var peerText = ""
    @Published public var notice = ""
    @Published public var invitationText = ""
    @Published private(set) var invite: Invitation?
    @Published private(set) var candidate: Fingerprint?
    @Published private(set) var waiting = false
    private var exchange: InvitationExchange?
    private var resolution: Task<Void, Never>?
    private var reviewExpiry: Task<Void, Never>?
    public var busy: Bool { exchange != nil || waiting || invite != nil }
    public var canPair: Bool {
        !busy && !code.isEmpty && (try? Fingerprint(peerText)) != nil && (try? Fingerprint(peerText).display) != code
    }
    public init(_ role: Enrollment.Role, vault: Enrollment? = nil) {
        self.role = role
        self.vault = vault ?? Enrollment(role)
    }
    public func load() {
        do {
            let local = try vault.identity()
            let peer = try vault.savedPeer()
            identity = local
            code = local.pin.display
            saved = peer
            notice = ""
            loadFailed = false
            removalFailed = false
        } catch {
            identity = nil
            code = ""
            saved = nil
            loadFailed = true
            notice = "Couldn’t open this device’s identity. Unlock the Keychain, check the date and try again."
        }
    }
    public func resetFailedIdentity() {
        guard loadFailed, identity == nil, saved == nil else { return }
        do {
            try vault.resetLocalIdentity()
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
        invite = nil
        candidate = nil
        invitationText = ""
        waiting = false
    }
    func createInvitation(on route: LAN) {
        guard role == .host, !route.loopback, !busy, !removalFailed else { return }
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
        invitationText = ""
        do {
            let offer = try Invitation(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            if identity == nil { load() }
            guard let identity, saved == nil else { return }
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
        } catch { notice = "Invalid or expired code. Create a new code on the host." }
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
            try vault.forget()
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
    private let setEndpoint: ((String, UInt16) -> Void)?
    @State private var confirmReset = false
    public init(
        _ model: Pairing, active: Bool, route: LAN? = nil, setEndpoint: ((String, UInt16) -> Void)? = nil,
        revoke: @escaping () -> Void
    ) {
        self.route = route
        self.setEndpoint = setEndpoint
        self.model = model
        self.active = active
        self.revoke = revoke
    }
    private var peer: String { model.role == .host ? "viewer" : "host" }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(
                    model.saved == nil ? "Device pairing" : "Paired \(peer)",
                    systemImage: model.saved == nil ? "lock" : "lock.fill"
                )
                .font(.headline)
                Spacer()
                if model.saved != nil {
                    Button("Remove device", role: .destructive, action: revoke)
                        .accessibilityHint("Ends the session and removes this pairing")
                }
            }
            if !active && !model.removalFailed && model.saved == nil {
                InvitationPanel(model: model, route: route, setEndpoint: setEndpoint)
            }
            if model.busy && model.saved == nil {
                if model.role != .host { CodeLine(name: "This device", code: model.code) }
            } else if model.removalFailed {
                Button("Retry removing device", role: .destructive, action: revoke)
            } else if model.code.isEmpty {
                Text("Already paired or using manual codes? Open this device’s code.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Open my device code", action: model.load).buttonStyle(.borderedProminent).controlSize(.large)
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
                Text(model.notice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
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
    private let content: Content, actions: Actions
    public init(
        _ title: String, subtitle: String, icon: String, error: String,
        @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions
    ) {
        self.title = title
        sub = subtitle
        self.icon = icon
        self.error = error
        self.content = content()
        self.actions = actions()
    }
    public var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 16) {
                        Image(systemName: icon).font(.system(size: 26, weight: .medium))
                            .foregroundStyle(.white).frame(width: 54, height: 54)
                            .background(Color(nsColor: .systemBlue).gradient, in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title).font(.system(size: 22, weight: .semibold))
                            Text(sub).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                    content
                }.frame(maxWidth: 590, alignment: .leading).padding(.horizontal, 28).padding(.vertical, 24)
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

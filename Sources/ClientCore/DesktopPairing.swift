#if os(macOS)
import SwiftUI
import SharedProtocol
import TransportCore

/// Each network family has one independent pin. Opening, changing the
/// network or cancelling this sheet never removes an existing pairing.
public struct DesktopPairing: View {
    @ObservedObject private var model: Pairing
    private let route: LAN?
    private let setEndpoint: ((String, UInt16) -> Void)?
    @State private var manual = false
    @State private var replacement: Fingerprint?
    @State private var reset = false
    @State private var began = false
    @State private var submitted = false
    @FocusState private var entry: Bool
    private var host: Bool { model.role == .host }
    private var canIssue: Bool { host && (model.direct || route?.loopback == false) && model.validPolicy }

    public init(_ model: Pairing, route: LAN? = nil, setEndpoint: ((String, UInt16) -> Void)? = nil) {
        self.model = model
        self.route = route
        self.setEndpoint = setEndpoint
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.removalFailed {
                hint("Unlock the Keychain and retry removal before pairing.")
                Button("Retry Removal", role: .destructive) { model.revoke() }
            } else if model.loadFailed {
                identityFailure
            } else if let pin = model.saved, !model.busy {
                occupied(pin)
            } else if let candidate = model.candidate, host {
                approval(candidate)
            } else if model.waiting {
                Label(host ? "Preparing code…" : "Waiting for approval…", systemImage: "clock")
                if !host { VerificationID(label: "This Mac", code: model.code) }
                cancel
            } else if let offer = model.directOffer {
                if host { code(offer.code, pin: offer.pin) }
                else { review(offer.pin) }
            } else if let invite = model.invite {
                if host { code(invite.compact, pin: invite.host) }
                else { review(invite.host) }
            } else if model.busy {
                Label("Preparing…", systemImage: "clock")
                cancel
            } else if manual {
                manualPairing
            } else if host {
                if canIssue {
                    Button(action: issue) { Label("Create Code", systemImage: "qrcode") }
                        .buttonStyle(DesktopAction(.primary, wide: true))
                } else {
                    if !model.direct && model.supportsDirect {
                        DesktopCard {
                            VStack(alignment: .leading, spacing: 12) {
                                Label("Pair with a QR code", systemImage: "qrcode").font(.headline)
                                hint("Anywhere uses public discovery and can relay encrypted traffic. To stay local, choose your Wi-Fi address above.")
                                Button { model.selectDirect(true) } label: {
                                    Label("Use Anywhere", systemImage: "globe")
                                }.buttonStyle(DesktopAction(.primary, wide: true))
                            }
                        }
                    } else {
                        hint(model.direct ? "Choose a working relay setting first."
                             : "Choose a Wi-Fi address to create a code. On this Mac, compare device codes instead.")
                    }
                }
                if !model.direct { manualButton }
            } else {
                viewerEntry
            }
            if !model.notice.isEmpty {
                Text(model.notice).font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            guard !began else { return }
            began = true
            if model.saved == nil && !model.busy && !model.removalFailed && canIssue { issue() }
        }
        .onChange(of: model.direct) { _, _ in
            manual = false
            submitted = false
            if host && canIssue { issue() }
        }
        .onChange(of: route) { _, _ in
            if host && !model.direct && canIssue { issue() }
        }
        .onDisappear {
            model.cancelInvitation()
            model.peerText = ""
        }
    }

    private func issue() {
        guard let route, canIssue, !model.loadFailed, model.saved == nil else { return }
        model.createPairingCode(on: route)
    }
    private func hint(_ message: String) -> some View {
        Text(message).foregroundStyle(NearviewStyle.studioDetail).fixedSize(horizontal: false, vertical: true)
    }
    private var cancel: some View {
        Button("Cancel Pairing") { model.cancelInvitation() }.buttonStyle(DesktopAction(.secondary))
    }
    private var identityFailure: some View {
        HStack {
            Button("Try Again", action: model.load)
            Button("Reset ID", role: .destructive) { reset = true }
                .alert("Replace this device’s identity?", isPresented: $reset) {
                    Button("Cancel", role: .cancel) {}
                    Button("Reset ID", role: .destructive) { model.resetFailedIdentity() }
                } message: { Text("This removes the local pairing. You must pair again on both devices.") }
        }
    }
    private func occupied(_ pin: Fingerprint) -> some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 12) {
                Label(submitted ? "Paired" : "Already paired", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(NearviewStyle.studioLive)
                VerificationID(label: host ? "Paired device" : "Paired Mac", code: pin.display)
                if !submitted {
                    hint(model.supportsDirect ? "Choose the other network to keep this pairing, or replace it here."
                         : "Replace this pairing to use another device.")
                    Button(role: .destructive) { replacement = pin } label: {
                        Label(host ? "Replace Device" : "Replace Mac", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .alert("Replace this pairing?", isPresented: Binding(
                        get: { replacement != nil }, set: { if !$0 { replacement = nil } }
                    ), presenting: replacement) { existing in
                        Button("Cancel", role: .cancel) {}
                        Button("Remove and Pair", role: .destructive) {
                            guard model.saved == existing, !model.busy else { return }
                            model.revoke()
                            guard !model.removalFailed else { return }
                            model.notice = ""
                            submitted = false
                            if canIssue { issue() }
                        }
                    } message: { _ in
                        Text("This removes the saved pairing on this network now. Cancelling the next step won’t restore it.")
                    }
                }
            }
        }
    }
    private func code(_ value: String, pin: Fingerprint) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 16) {
                DirectInvitationSymbol(code: value).fixedSize()
                instructions(pin).frame(width: 192)
            }
            VStack(alignment: .leading, spacing: 12) {
                DirectInvitationSymbol(code: value).frame(maxWidth: .infinity)
                instructions(pin)
            }
        }.frame(maxWidth: .infinity)
    }
    private func instructions(_ pin: Fingerprint) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Scan with the viewer").font(.headline)
            hint("Single use. Expires in two minutes.")
            Text(pin.display.split(separator: " ").enumerated().map { index, group in
                (index == 0 ? "" : index == 4 ? "\n" : " ") + group
            }.joined())
                .font(.system(size: 12, weight: .medium, design: .monospaced)).textSelection(.enabled)
                .accessibilityLabel("This Mac, " + pin.display)
            Button(action: model.copyInvitation) { Label("Copy Code", systemImage: "doc.on.doc") }
                .buttonStyle(DesktopAction(.primary, wide: true))
                .help("Copy this single-use code")
            cancel
        }
    }
    private func approval(_ pin: Fingerprint) -> some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Verify before pairing").font(.headline)
                hint("Compare all eight groups on the viewer. Approve only if every group matches.")
                VerificationID(label: "Viewer", code: pin.display)
                HStack {
                    Button("Reject", role: .destructive) { model.cancelInvitation() }
                    Spacer()
                    Button { submitted = true; model.approveCandidate() } label: {
                        Label("Approve", systemImage: "checkmark")
                    }.buttonStyle(DesktopAction(.primary))
                }
            }
        }
    }
    private var viewerEntry: some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 12) {
                Button(action: model.chooseQRImage) { Label("Scan QR", systemImage: "qrcode.viewfinder") }
                    .buttonStyle(DesktopAction(.primary, wide: true)).help("Choose a QR image from this Mac")
                HStack(spacing: 8) {
                    SecureField("Paste Code", text: $model.invitationText).controlSize(.large)
                        .textFieldStyle(.roundedBorder).focused($entry)
                        .onSubmit { model.review(model.invitationText) }
                    Button { model.review(model.invitationText) } label: {
                        Label("Review", systemImage: "checkmark.shield")
                    }.buttonStyle(DesktopAction(.secondary)).disabled(model.invitationText.isEmpty)
                }
                hint("Choose an image of the host’s QR code or paste its pairing code. Compare the IDs before connecting.")
                if !model.direct { manualButton }
            }
        }
    }
    private func review(_ pin: Fingerprint) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            hint("Compare these IDs on both Macs before requesting approval.")
            VerificationID(label: "Host Mac", code: pin.display)
            VerificationID(label: "This Mac", code: model.code)
            if model.direct { DesktopRelaySettings(model) }
            else if let invite = model.invite {
                Text(invite.addresses.joined(separator: ", ")).font(.callout.monospaced())
            }
            HStack {
                cancel
                Spacer()
                Button {
                    submitted = true
                    if model.direct { model.joinDirect() }
                    else if let setEndpoint { model.requestPairing(setEndpoint: setEndpoint) }
                } label: { Label("Pair", systemImage: "link") }
                .buttonStyle(DesktopAction(.primary)).disabled(!model.validPolicy)
            }
        }
    }
    private var manualButton: some View {
        Button {
            if model.code.isEmpty { model.load() }
            manual = true
        } label: {
            Label("Device Codes", systemImage: "number")
        }.buttonStyle(DesktopAction(.link))
    }
    private var manualPairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            VerificationID(label: "This Mac", code: model.code)
            TextField(host ? "Viewer code" : "Host code", text: $model.peerText).textFieldStyle(.roundedBorder)
                .controlSize(.large).font(.body.monospaced())
            hint("Compare all eight groups with the other device.")
            HStack {
                Button("Back") { manual = false; model.peerText = "" }
                Spacer()
                Button { submitted = true; model.pair() } label: { Label("Pair", systemImage: "link") }
                    .buttonStyle(DesktopAction(.primary)).disabled(!model.canPair)
            }
        }
    }
}
#endif

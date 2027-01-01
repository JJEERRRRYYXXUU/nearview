#if os(macOS)
import SwiftUI
import SharedProtocol
import TransportCore

/// This exact symbol and guidance are also rendered by the end-to-end
/// image tests. The code is private and is never an accessibility value.
struct HostCodeCard: View {
    let code: String
    var body: some View {
        VStack(spacing: 14) {
            DirectInvitationSymbol(code: code)
            VStack(alignment: .leading, spacing: 5) {
                Text("1. Open Nearview on your phone, tablet, or computer → Scan QR.")
                Text("2. Point camera here.")
            }.font(.system(size: 14, weight: .medium))
        }
        .frame(maxWidth: .infinity)
    }
}

public struct HostInvitation: View {
    @ObservedObject private var model: Pairing
    private let route: LAN
    private let listener: QUICHost?
    private let active: Bool
    private let local: () -> Bool
    private let reset: () -> Void
    private let done: () -> Void
    @State private var copied = false
    @State private var began = false
    @State private var manual = false

    public init(_ model: Pairing, route: LAN, listener: QUICHost?, active: Bool, local: @escaping () -> Bool,
                reset: @escaping () -> Void, done: @escaping () -> Void) {
        self.model = model
        self.route = route
        self.listener = listener
        self.active = active
        self.local = local
        self.reset = reset
        self.done = done
    }

    public var body: some View {
        VStack(spacing: 14) {
            if let viewer = model.justPaired {
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 48))
                        .foregroundStyle(NearviewStyle.studioLive).accessibilityHidden(true)
                    Text("Paired!").font(.title.bold())
                    Text(viewer.name).font(.headline)
                    Text(active ? "Connect when the current viewer disconnects." : "Start sharing when you’re ready.")
                        .foregroundStyle(NearviewStyle.studioDetail)
                }
                .padding(.top, 90)
                .task(id: viewer.id) {
                    try? await Task.sleep(for: .milliseconds(1400))
                    if !Task.isCancelled && model.justPaired?.id == viewer.id { done() }
                }
            } else if model.removalFailed {
                Text("Unlock the Keychain and retry removal on the dashboard.")
            } else if model.loadFailed {
                Text("Unlock the Keychain to open this identity.")
                HStack {
                    Button("Try Again") { model.load(); issue() }
                    if !active { Button("Reset ID", action: reset) }
                }
            } else if let candidate = model.candidate {
                approval(candidate)
            } else if model.waiting {
                ProgressView(model.finishing ? "Finishing pairing…" : "Preparing code…").padding(.top, 80)
            } else if let offer = model.directOffer {
                invitation(offer.code, pin: offer.pin, expires: offer.expires)
            } else if let offer = model.invite {
                invitation(offer.compact, pin: offer.host, expires: offer.expires)
            } else if manual {
                VerificationID(label: "This Mac", code: model.code)
                TextField("Viewer code", text: $model.peerText).textFieldStyle(.roundedBorder).controlSize(.large)
                Text("Compare all eight groups on both devices.")
                HStack {
                    Button("Back") {
                        model.peerText = ""
                        manual = false
                        if !route.loopback { issue() }
                    }
                    Button("Pair") { if authorized() { model.pair() } }.disabled(!model.canPair)
                }
            } else {
                if !model.direct && route.loopback {
                    Label("No private Wi-Fi address", systemImage: "wifi.slash").font(.headline)
                    Text("Join Wi-Fi and reopen Pair Device to create a local code.")
                    if !active && model.supportsDirect {
                        Text("Anywhere uses public discovery and can relay encrypted traffic.")
                        Button("Use Anywhere") { model.selectDirect(true); issue() }.buttonStyle(DesktopAction(.primary))
                    }
                } else {
                    Button("New Code", action: issue).buttonStyle(DesktopAction(.primary))
                }
            }
            if !active && !model.direct && !manual && !model.waiting && !model.loadFailed
                && !model.removalFailed && model.candidate == nil && model.justPaired == nil {
                Button("Device Codes") {
                    model.cancelInvitation()
                    model.notice = ""
                    copied = false
                    manual = true
                }.buttonStyle(.link)
            }
            if !model.notice.isEmpty && model.justPaired == nil && !copied {
                Text(model.notice).font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear { if !began { began = true; issue() } }
        .onDisappear { model.peerText = "" }
    }

    private func issue() {
        guard !model.finishing, !model.removalFailed else { return }
        copied = false
        model.cancelInvitation()
        model.createPairingCode(on: route, live: listener)
    }
    private func authorized() -> Bool {
        if local() { return true }
        model.notice = "Use this Mac to approve the new device."
        return false
    }

    private func invitation(_ value: String, pin: Fingerprint, expires: UInt64) -> some View {
        VStack(spacing: 12) {
            HostCodeCard(code: value)
            HStack(spacing: 12) {
                Button {
                    if authorized() { copied = model.copyInvitation() }
                } label: {
                    Label(copied ? "Copied!" : "Copy Code", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(minWidth: 90)
                }.buttonStyle(DesktopAction(.primary)).help("Copy a single-use code on this Mac")
                Button(action: issue) { Label("New Code", systemImage: "arrow.clockwise") }
                    .buttonStyle(DesktopAction(.secondary))
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let left = max(0, Int(expires) - Int(context.date.timeIntervalSince1970))
                    Text(String(format: "%d:%02d", left / 60, left % 60))
                        .monospacedDigit().foregroundStyle(NearviewStyle.studioDetail)
                        .accessibilityLabel("Expires in \(left) seconds")
                }
            }
            Text("This Mac · " + pin.display).font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled).foregroundStyle(NearviewStyle.studioDetail)
            Text(model.direct ? "Anywhere · " + model.relay.desktopLabel : route.overlay ? "Private network" : "Local Wi-Fi")
                .font(.caption).foregroundStyle(NearviewStyle.studioDetail)
        }
    }

    private func approval(_ pin: Fingerprint) -> some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 16) {
                Text("Verify before pairing").font(.title2.weight(.semibold))
                Text("Compare all eight groups on each device. Approve only if both IDs match.")
                    .fixedSize(horizontal: false, vertical: true)
                VerificationID(label: "This Mac", code: model.code)
                VerificationID(label: "New viewer", code: pin.display)
                Picker("Device type", selection: $model.viewerKind) {
                    ForEach(HostViewer.Kind.allCases, id: \.self) { kind in
                        Label(kind.rawValue, systemImage: kind.symbol).tag(kind)
                    }
                }.frame(maxWidth: 260)
                HStack {
                    Button("Reject") { model.cancelInvitation(); done() }
                    Spacer()
                    Button {
                        if authorized() { model.approveCandidate() }
                    } label: { Label("Approve", systemImage: "checkmark") }.buttonStyle(DesktopAction(.primary))
                }
            }
        }
        .onAppear { copied = false }
    }
}

/// Each network family has one independent pin. Opening, changing the
/// network or cancelling this sheet never removes an existing pairing.
public struct DesktopPairing: View {
    @ObservedObject private var model: Pairing
    private let setEndpoint: ((String, UInt16) -> Void)?
    @State private var manual = false
    @State private var reset = false
    @FocusState private var entry: Bool
    public init(_ model: Pairing, setEndpoint: @escaping (String, UInt16) -> Void) {
        self.model = model
        self.setEndpoint = setEndpoint
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.removalFailed {
                hint("Unlock the Keychain and retry removal before pairing.")
                Button("Retry Removal") { model.revoke() }
            } else if model.loadFailed {
                identityFailure
            } else if let pin = model.saved, !model.busy {
                viewerEntry
                occupied(pin)
            } else if model.waiting {
                Label("Waiting for approval…", systemImage: "clock")
                VerificationID(label: "This Mac", code: model.code)
                cancel
            } else if let offer = model.directOffer {
                review(offer.pin)
            } else if let invite = model.invite {
                review(invite.host)
            } else if model.busy {
                Label("Preparing…", systemImage: "clock")
                cancel
            } else if manual {
                manualPairing
            } else {
                viewerEntry
            }
            if !model.notice.isEmpty {
                Text(model.notice).font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: model.direct) { _, _ in manual = false }
        .onDisappear {
            model.cancelInvitation()
            model.peerText = ""
        }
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
            Button("Reset ID") { reset = true }
                .alert("Replace this device’s identity?", isPresented: $reset) {
                    Button("Cancel", role: .cancel) {}
                    Button("Reset ID", role: .destructive) { model.resetFailedIdentity() }
                } message: { Text("This removes the local pairing. You must pair again on both devices.") }
        }
    }
    private func occupied(_ pin: Fingerprint) -> some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 12) {
                Label("Saved computer", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(NearviewStyle.studioLive)
                VerificationID(label: "Paired computer", code: pin.display)
                hint("Scan a fresh code to restore this computer’s approval. To change computers, open Verify ID and remove the current pairing.")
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
                if !model.direct && model.saved == nil { manualButton }
            }
        }
    }
    private func review(_ pin: Fingerprint) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            hint("Compare these IDs on both computers before requesting approval.")
            VerificationID(label: "Host computer", code: pin.display)
            VerificationID(label: "This Mac", code: model.code)
            if model.direct { DesktopRelaySettings(model) }
            else if let invite = model.invite {
                Text(invite.addresses.joined(separator: ", ")).font(.callout.monospaced())
            }
            HStack {
                cancel
                Spacer()
                Button {
                    if model.direct { model.joinDirect() }
                    else if let setEndpoint { model.requestPairing(setEndpoint: setEndpoint) }
                } label: { Label(model.saved == pin ? "Pair Again" : "Pair", systemImage: "link") }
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
            TextField("Host code", text: $model.peerText).textFieldStyle(.roundedBorder)
                .controlSize(.large).font(.body.monospaced())
            hint("Compare all eight groups with the other device.")
            HStack {
                Button("Back") { manual = false; model.peerText = "" }
                Spacer()
                Button { model.pair() } label: { Label("Pair", systemImage: "link") }
                    .buttonStyle(DesktopAction(.primary)).disabled(!model.canPair)
            }
        }
    }
}
#endif

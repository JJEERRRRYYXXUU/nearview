#if os(macOS)
import AppKit
import SharedProtocol
import SwiftUI
import TransportCore

/// Text and symbol always carry the outcome, including when color is unavailable.
public struct DesktopBadge: View {
    public enum Tone { case standard, live, attention, control }
    @Environment(\.colorScheme) private var scheme
    let text: String, symbol: String
    let tone: Tone

    public init(_ text: String, symbol: String, tone: Tone = .standard) {
        self.text = text
        self.symbol = symbol
        self.tone = tone
    }
    private var ink: Color {
        let dark = scheme == .dark
        switch tone {
        case .standard: return .primary
        case .live: return dark ? NearviewStyle.live : Color(red: 0.01, green: 0.36, blue: 0.23)
        case .attention: return dark ? NearviewStyle.warning : Color(red: 0.51, green: 0.26, blue: 0)
        case .control: return .white
        }
    }
    public var body: some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 12, weight: .medium)).lineLimit(1)
            .foregroundStyle(ink)
            .padding(.horizontal, 9).frame(minHeight: 24)
            .background(tone == .control ? NearviewStyle.interactive : ink.opacity(0.09), in: Capsule())
            .accessibilityElement(children: .combine)
    }
}

/// Reserves a boundary for one independently actionable object.
public struct DesktopCard<Content: View>: View {
    private let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false) }
    }
}

public struct DesktopDevice: View {
    @ObservedObject private var pairing: Pairing
    private let revoke: () -> Void
    @State private var renaming = false
    @State private var draft = ""
    @State private var failed = false
    @FocusState private var entry: Bool

    public init(_ pairing: Pairing, revoke: @escaping () -> Void) {
        self.pairing = pairing
        self.revoke = revoke
    }
    public var body: some View {
        if let pin = pairing.saved {
            let fallback = pairing.role == .host ? "Paired viewer" : "Paired Mac"
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label(pairing.savedName.isEmpty ? fallback : pairing.savedName,
                          systemImage: pairing.role == .host ? "rectangle.on.rectangle" : "desktopcomputer")
                        .font(.headline).lineLimit(1).truncationMode(.middle)
                        .help(pairing.savedName.isEmpty ? fallback : pairing.savedName)
                    Spacer(minLength: 0)
                    Button("Rename…") {
                        draft = pairing.savedName
                        failed = false
                        renaming = true
                    }
                    .popover(isPresented: $renaming) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Rename device").font(.headline)
                            TextField("Device name", text: $draft)
                                .textFieldStyle(.roundedBorder).focused($entry)
                                .onChange(of: draft) { _, _ in failed = false }
                            Text(failed ? "Couldn’t save. Unlock the Keychain and try again." :
                                   "Use up to 48 characters. This name stays on this Mac.")
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Spacer()
                                Button("Cancel") { renaming = false }.keyboardShortcut(.cancelAction)
                                Button("Save") {
                                    guard pairing.saved == pin else { renaming = false; return }
                                    if pairing.rename(draft) { renaming = false } else { failed = true }
                                }
                                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                          || !SavedPeerCard.validName(draft))
                                .keyboardShortcut(.defaultAction)
                            }
                        }
                        .frame(width: 272).padding(16).onAppear { entry = true }
                    }
                    Button("Revoke", role: .destructive, action: revoke)
                        .accessibilityHint("Stops this session and removes the pairing")
                }
                .controlSize(.regular)
                DisclosureGroup("Verification fingerprints") {
                    VStack(alignment: .leading, spacing: 6) {
                        fingerprint(pairing.role == .host ? "Viewer" : "Host", pin.display)
                        fingerprint("This Mac", pairing.code)
                    }.padding(.top, 8)
                }
                if !pairing.notice.isEmpty {
                    Text(pairing.notice).font(.callout).foregroundStyle(Color.nearviewDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
    private func fingerprint(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout).foregroundStyle(Color.nearviewDetail)
            Text(value).font(.system(.body, design: .monospaced).weight(.medium))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Results only describe the tested list. Editing, switching policy or
/// dismissing setup invalidates every response, including work in flight.
struct DesktopRelayCheck: View {
    @ObservedObject var model: Pairing
    @State private var results = [UInt32?]()
    @State private var probe: Task<Void, Never>?
    @State private var failed = false
    private var origins: [String] { model.customRelay.components(separatedBy: "\n") }

    var body: some View {
        ForEach(origins.indices, id: \.self) { index in
            HStack(spacing: 8) {
                Text(origins[index]).font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if results.indices.contains(index) {
                    if let ms = results[index] {
                        DesktopBadge("\(ms) ms", symbol: "checkmark.circle.fill", tone: .live)
                            .monospacedDigit().fixedSize()
                    } else {
                        DesktopBadge("Unreachable", symbol: "exclamationmark.triangle.fill", tone: .attention)
                            .fixedSize()
                    }
                }
            }
        }
        HStack(spacing: 8) {
            Button(probe == nil ? "Test Relays" : "Testing…") {
                let list = origins
                results = []
                failed = false
                probe = Task {
                    let readings = try? await model.testRelays(list)
                    guard !Task.isCancelled, list == origins else { return }
                    probe = nil
                    guard let readings, readings.count == list.count else { failed = true; return }
                    results = readings
                }
            }
            .disabled(probe != nil || !model.validOrigins(origins))
            .help("Contacts each relay in this list to measure its round-trip time")
            if failed { Text("Test failed. Check your connection.").font(.callout) }
        }
        .onChange(of: origins) { _, _ in invalidate() }
        .onDisappear(perform: invalidate)
    }
    private func invalidate() {
        probe?.cancel()
        probe = nil
        results = []
        failed = false
    }
}
#endif

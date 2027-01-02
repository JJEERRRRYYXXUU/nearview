#if os(macOS)
import SharedProtocol
import SwiftUI
import TransportCore

/// Only macOS application bundles include this resource. Settings never
/// open a browser or make a request until the user activates the link.
public struct DesktopSupport: View {
    public init() {}
    private static let destination: URL? = {
        guard let file = Bundle.main.url(forResource: "Support", withExtension: "txt"),
              let text = try? String(contentsOf: file, encoding: .utf8),
              let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host != nil
        else { return nil }
        return url
    }()

    public var body: some View {
        if let destination = Self.destination {
            HStack {
                Text("Nearview " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""))
                    .foregroundStyle(NearviewStyle.studioDetail)
                Spacer()
                Link(destination: destination) {
                    Label("Support Nearview", systemImage: "arrow.up.right.square")
                }.help("Open the project funding page in your browser")
            }.font(.callout)
        }
    }
}

public extension TransportRoute {
    var desktopLabel: String {
        switch self {
        case .lan: return "Wi-Fi"
        case .direct: return "Direct P2P"
        case .relay: return "Relay"
        case .customRelay: return "Custom Relay"
        }
    }
}

public extension RelayChoice {
    var desktopLabel: String {
        switch self {
        case .automatic: return "Auto"
        case .direct: return "Off"
        case .custom: return "Custom"
        }
    }
}

/// Keep label widths identical in menus, active buttons and static fallbacks.
/// The narrowest 480 pt session still shows all six primary controls.
public struct DesktopToolLabel: View {
    let name: String, symbol: String
    let width: CGFloat
    public init(_ name: String, symbol: String, width: CGFloat = 52) {
        self.name = name
        self.symbol = symbol
        self.width = width
    }
    public var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).frame(height: 18)
                .accessibilityHidden(true)
            Text(name).font(.system(size: 11, weight: .medium)).lineLimit(1)
        }
        .frame(width: width, height: 44)
        .contentShape(Rectangle())
    }
}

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
        switch tone {
        case .standard: return NearviewStyle.studioDetail
        case .live: return NearviewStyle.studioLive
        case .attention: return scheme == .dark ? NearviewStyle.warning : Color(red: 0.51, green: 0.26, blue: 0)
        case .control: return NearviewStyle.canvas
        }
    }
    public var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).imageScale(.small).accessibilityHidden(true)
            Text(text).lineLimit(1)
        }
        .font(.system(size: 12, weight: .medium)).foregroundStyle(ink)
        .padding(.horizontal, 9).frame(minHeight: 23)
        .background(tone == .control ? NearviewStyle.controlFill : ink.opacity(0.09), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

/// One physical pixel outlines the solid setup cards. The video dock owns
/// the only material surface in the desktop interface.
public struct DesktopCard<Content: View>: View {
    @Environment(\.displayScale) private var scale
    private let content: Content
    private let padding: CGFloat
    public init(padding: CGFloat = 16, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }
    public var body: some View {
        content.frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .background(NearviewStyle.studioCard, in: RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16).strokeBorder(NearviewStyle.studioBorder, lineWidth: 1 / max(1, scale))
                    .allowsHitTesting(false)
            }
    }
}

/// Equal segments preserve the entire hit area and keep a locked selection
/// legible after a share starts. Selecting an existing value is a no-op.
public struct DesktopSegments<Value: Equatable>: View {
    @Environment(\.displayScale) private var scale
    @Binding private var selection: Value
    private let name: String
    private let choices: [(String, String, Value)]
    private let control: Value?
    public init(_ name: String, selection: Binding<Value>, control: Value? = nil,
                choices: [(String, String, Value)]) {
        self.name = name
        _selection = selection
        self.control = control
        self.choices = choices
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(choices.indices, id: \.self) { index in
                let (label, symbol, value) = choices[index]
                let selected = selection == value
                let amber = selected && value == control
                Button {
                    if selection != value { selection = value }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: symbol).accessibilityHidden(true)
                        Text(label)
                    }
                    .lineLimit(1).font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .foregroundStyle(amber ? NearviewStyle.canvas
                            : selected ? NearviewStyle.studioAction : NearviewStyle.studioDetail)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(amber ? NearviewStyle.controlFill : NearviewStyle.studioCard)
                                .overlay { RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(NearviewStyle.studioBorder, lineWidth: 1 / max(1, scale)) }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(SegmentPress())
                .accessibilityLabel(label)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(2)
            .background(NearviewStyle.studioCanvas, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(name)
    }
    private struct SegmentPress: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.overlay {
                if configuration.isPressed {
                    RoundedRectangle(cornerRadius: 6).fill(NearviewStyle.studioAction.opacity(0.1))
                }
            }
        }
    }
}

public struct DesktopAction: ButtonStyle {
    public enum Tone { case primary, stop, secondary, link }
    private let tone: Tone
    private let wide: Bool
    @Environment(\.isEnabled) private var enabled
    public init(_ tone: Tone, wide: Bool = false) { self.tone = tone; self.wide = wide }
    private var fill: Color {
        switch tone {
        case .primary: return enabled ? NearviewStyle.accentFill : NearviewStyle.studioAction.opacity(0.09)
        case .stop: return Color(red: 0.77, green: 0.105, blue: 0.123)
        case .secondary: return NearviewStyle.studioDetail.opacity(0.10)
        case .link: return .clear
        }
    }
    private var ink: Color {
        guard enabled else { return NearviewStyle.studioDetail }
        switch tone {
        case .primary, .stop: return .white
        case .secondary: return .primary
        case .link: return NearviewStyle.studioAction
        }
    }
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: wide ? 14 : 12, weight: wide ? .semibold : .medium))
            .lineLimit(1).foregroundStyle(ink)
            .padding(.horizontal, tone == .link ? 0 : 10)
            .frame(maxWidth: wide ? .infinity : nil, minHeight: wide ? 36 : 28)
            .background(fill, in: RoundedRectangle(cornerRadius: wide ? 9 : 7))
            .overlay {
                if configuration.isPressed {
                    RoundedRectangle(cornerRadius: wide ? 9 : 7).fill(.black.opacity(0.13)).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
    }
}

/// A fixed heading and one compact reading column keep recovery actions
/// available even when many relays or diagnostic measurements are present.
public struct DesktopSheet<Content: View>: View {
    private let title: String, symbol: String
    private let content: Content
    private let stop: (() -> Void)?
    private let height: CGFloat
    @Environment(\.dismiss) private var dismiss
    public init(_ title: String, symbol: String, stop: (() -> Void)? = nil,
                height: CGFloat = 390, @ViewBuilder content: () -> Content) {
        self.height = height
        self.title = title
        self.symbol = symbol
        self.stop = stop
        self.content = content()
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(NearviewStyle.studioAction).accessibilityHidden(true)
                Text(title).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if let stop {
                    Button(action: stop) { Label("Stop", systemImage: "stop.fill") }.buttonStyle(DesktopAction(.stop))
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 20).frame(height: 54)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            }
        }
        .frame(width: 574, height: height)
        .background(NearviewStyle.studioCanvas)
    }
}

struct VerificationID: View {
    let label: String, code: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout.weight(.medium)).foregroundStyle(NearviewStyle.studioDetail)
            Text(code).font(.system(size: 13, weight: .medium, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}

public struct DesktopDevice: View {
    @ObservedObject private var pairing: Pairing
    private let revoke: () -> Void
    @State private var draft = ""
    @State private var failed = false
    @State private var saved = false
    @State private var confirm = false
    public init(_ pairing: Pairing, revoke: @escaping () -> Void) {
        self.pairing = pairing
        self.revoke = revoke
    }
    public var body: some View {
        if let pin = pairing.saved {
            DesktopCard {
                VStack(alignment: .leading, spacing: 12) {
                    VerificationID(label: pairing.role == .host ? "Paired device" : pairing.savedPlatform.title, code: pin.display)
                    VerificationID(label: "This Mac", code: pairing.code)
                    Text("Compare every group with the other device. Remove the pairing if any group differs.")
                        .font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                TextField("Device name", text: $draft).textFieldStyle(.roundedBorder).controlSize(.large)
                    .onChange(of: draft) { _, _ in failed = false; saved = false }
                Button(saved ? "Saved" : "Rename") {
                    guard pairing.saved == pin else { return }
                    saved = pairing.rename(draft)
                    failed = !saved
                }
                .buttonStyle(DesktopAction(.secondary))
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !SavedPeerCard.validName(draft))
            }
            .onAppear { draft = pairing.savedName }
            if failed { Text("Unlock the Keychain and try again.").font(.callout) }
            Button { confirm = true } label: {
                Label("Remove", systemImage: "trash")
            }.alert("Remove this pairing?", isPresented: $confirm) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) { if pairing.saved == pin { revoke() } }
            } message: {
                Text("This ends any current share. You’ll need to pair again before connecting.")
            }
        }
    }
}

public struct DesktopRelaySettings: View {
    @ObservedObject private var pairing: Pairing
    @State private var editing = false
    let heading: Bool
    private let edit: (() -> Void)?
    public init(_ pairing: Pairing, heading: Bool = true, edit: (() -> Void)? = nil) {
        self.edit = edit
        self.pairing = pairing
        self.heading = heading
    }
    public var body: some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 12) {
                if heading { Label("Relay Settings", systemImage: "network").font(.headline) }
                DesktopSegments("Relay", selection: $pairing.relay, choices: [
                    ("Auto", "globe", .automatic), ("Direct Only", "arrow.left.arrow.right", .direct),
                    ("Custom", "server.rack", .custom)
                ])
                switch pairing.relay {
                case .automatic:
                    hint(pairing.relay.explanation)
                case .direct:
                    hint(pairing.missingHint ? "Choose Auto or create a new code on the same network."
                         : "Connect directly over a reachable private network. No public lookup or relay.")
                case .custom:
                    hint("Only approved relays are used. Testing contacts each address in the list.")
                    if let edit {
                        Button(action: edit) { Label("Edit Relays", systemImage: "pencil") }
                    } else {
                        Button { editing = true } label: { Label("Edit Relays", systemImage: "pencil") }
                            .sheet(isPresented: $editing) { RelayEditor(pairing) }
                    }
                    if !pairing.customRelay.isEmpty { DesktopRelayCheck(model: pairing) }
                }
            }
        }
    }
    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(NearviewStyle.studioDetail).fixedSize(horizontal: false, vertical: true)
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
            Button {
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
            } label: {
                Label(probe == nil ? "Test Relays" : "Testing…", systemImage: "waveform.path.ecg")
            }
            .buttonStyle(DesktopAction(.secondary))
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

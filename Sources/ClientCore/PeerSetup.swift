import Foundation
import SharedProtocol
import SwiftUI
import TransportCore

public enum RelayChoice: String, CaseIterable {
    case automatic = "Auto"
    case direct = "Direct only"
    case custom = "Custom Relays"

    public var explanation: String {
        switch self {
        case .automatic:
            return
                "Try a direct connection first. Public discovery shares a device ID and relay address. Traffic stays encrypted."
        case .direct:
            return
                "Use the private address in the code. No relay or public lookup. Both devices need a reachable direct route."
        case .custom:
            return "Check the relay list on both devices. Only these relays will be used."
        }
    }
}

/// The bridge exposes synchronous I/O. Keep those waits off Swift's actor
/// executors, including while a person is comparing the codes.
func peerWork<T: Sendable>(_ block: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { result in
        DispatchQueue.global(qos: .userInitiated).async {
            result.resume(with: Result { try block() })
        }
    }
}

public struct PreparedPeer: Sendable {
    let key: any PeerSecret
    public let target: PeerTarget
    let policy: String
    let localRoute: LAN?
    public func listen() async throws -> any DirectListener {
        try await peerWork {
            if let localRoute { return try key.listen(for: target, on: localRoute) }
            return try key.listen(for: target, policy: policy)
        }
    }
    public func dial() async throws -> any DirectTransport {
        guard localRoute == nil else { throw Fault.state }
        return try await peerWork { try key.connect(to: target, policy: policy) }
    }
}

extension View {
    @ViewBuilder func pairingField() -> some View {
        #if os(iOS)
        self.textFieldStyle(.plain)
            .font(.body)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(Color(uiColor: .separator)).allowsHitTesting(false) }
        #else
        self.textFieldStyle(.roundedBorder)
        #endif
    }
}

public struct RelayPicker: View {
    @State private var editing = false
    @ObservedObject var model: Pairing
    private let showsExplanation: Bool
    public init(model: Pairing, showsExplanation: Bool = true) {
        self.model = model
        self.showsExplanation = showsExplanation
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(iOS)
            SetupMenu("Relay policy", selection: $model.relay, title: model.relay.rawValue) {
                ForEach(RelayChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            #else
            Picker("Relay policy", selection: $model.relay) {
                ForEach(RelayChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            #endif
            if model.relay == .custom {
                Button { editing = true } label: {
                    Label(model.customRelay.isEmpty ? "Configure relays" : "Edit and test relays",
                          systemImage: "network")
                          #if os(iOS)
                          .frame(minHeight: 44)
                          #endif
                }.sheet(isPresented: $editing) { RelayEditor(model) }
                if !model.customRelay.isEmpty {
                    #if os(macOS)
                    DesktopRelayCheck(model: model)
                    #else
                    Text(model.customRelay).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                    #endif
                }
            }
            if model.missingHint {
                Text("This code has no private address. Choose Auto or create a new code on the same LAN.")
                    .font(.callout).foregroundStyle(Color.nearviewDisconnect).fixedSize(
                        horizontal: false, vertical: true)
            }
            if showsExplanation {
                Text(model.relay.explanation).font(.callout).foregroundStyle(Color.nearviewDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#if os(iOS)
/// Keep the selected connection and relay visible even at AX5, with the
/// same menu, checkmark and accessibility value as the rest of the form.
public struct SetupMenu<Value: Hashable, Options: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let name: String, title: String
    @Binding var value: Value
    let options: Options
    public init(_ name: String, selection: Binding<Value>, title: String, @ViewBuilder options: () -> Options) {
        self.name = name
        self.title = title
        _value = selection
        self.options = options()
    }
    private var choice: some View {
        HStack(spacing: 6) {
            Text(title).fixedSize(horizontal: false, vertical: true)
            Image(systemName: "chevron.up.chevron.down").imageScale(.small).accessibilityHidden(true)
        }.foregroundStyle(Color.nearviewAction)
    }
    public var body: some View {
        Menu {
            Picker(name, selection: $value) { options }
        } label: {
            let stack = typeSize >= .xLarge
            let layout =
                stack ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Text(name).fixedSize(horizontal: false, vertical: true)
                if !stack { Spacer(minLength: 0) }
                choice
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(title)
    }
}
#endif

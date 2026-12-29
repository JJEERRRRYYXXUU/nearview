import Foundation
import SharedProtocol
import SwiftUI
import TransportCore

public enum RelayChoice: String, CaseIterable {
    case automatic = "Auto"
    case direct = "Direct only"
    case custom = "Custom relay"

    var explanation: String {
        switch self {
        case .automatic:
            return
                "Try a direct connection first. n0 publishes the endpoint ID and relay. Traffic stays encrypted."
        case .direct:
            return
                "Use the private address in the code. No relay or public lookup. Both devices need a reachable direct route."
        case .custom:
            return "Use the same trusted HTTPS relay on both devices. Leave out paths, credentials and query strings."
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
    public func listen() async throws -> any DirectListener {
        try await peerWork { try key.listen(for: target, policy: policy) }
    }
    public func dial() async throws -> any DirectTransport {
        try await peerWork { try key.connect(to: target, policy: policy) }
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

struct RelayPicker: View {
    @ObservedObject var model: Pairing
    var body: some View {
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
                TextField(
                    "HTTPS relay origin", text: $model.customRelay,
                    prompt: Text("https://…").foregroundColor(.nearviewDetail), axis: .vertical
                )
                .lineLimit(1...5)
                .pairingField().autocorrectionDisabled()
                .accessibilityLabel("HTTPS relay origin")
                #if os(iOS)
                .textInputAutocapitalization(.never).keyboardType(.URL).frame(minHeight: 44)
                #endif
                if !model.validPolicy && !model.customRelay.isEmpty {
                    Text("Enter a valid HTTPS origin.").font(.callout).foregroundStyle(Color.nearviewDisconnect)
                }
            }
            if model.missingHint {
                Text("This code has no private address. Choose Auto or create a new code on the same LAN.")
                    .font(.callout).foregroundStyle(Color.nearviewDisconnect).fixedSize(
                        horizontal: false, vertical: true)
            }
            Text(model.relay.explanation).font(.callout).foregroundStyle(Color.nearviewDetail)
                .fixedSize(horizontal: false, vertical: true)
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

import SharedProtocol
import SwiftUI

#if os(iOS)
private struct RelayActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? Color.nearviewAction : Color.nearviewDetail)
            .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}
#endif

/// Edit a copy. Scans can populate the review, but neither scanning nor
/// opening the sheet performs network I/O or changes a stored pairing.
public struct RelayEditor: View {
    @ObservedObject var model: Pairing
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [String]
    @State private var results = [UInt32?]()
    @State private var testing = false
    @State private var failure = false
    @FocusState private var field: Int?
    #if os(iOS)
    private let actionHeight: CGFloat = 44
    #else
    private let actionHeight: CGFloat = 24
    #endif

    public init(_ model: Pairing) {
        self.model = model
        _rows = State(initialValue: model.customRelay.components(separatedBy: "\n"))
    }
    private var urls: [String] { rows.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } }
    private var valid: Bool { model.validOrigins(urls) }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer(minLength: 4)
                Text("Custom Relays").font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Button("Save") {
                    model.customRelay = urls.joined(separator: "\n")
                    dismiss()
                }.disabled(!valid).keyboardShortcut(.defaultAction).fontWeight(valid ? .semibold : .regular)
            }.frame(minHeight: 52).padding(.horizontal, 16)
            #if os(iOS)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            #endif
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Enter up to eight trusted HTTPS origins. Check the list before pairing. Testing contacts each relay.")
                        .font(.callout).foregroundStyle(Color.nearviewDetail)
                    ForEach(rows.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text("Relay \(index + 1)").font(.headline)
                                Spacer()
                                if rows.count > 1 {
                                    Button {
                                        field = nil
                                        rows.remove(at: index)
                                    } label: {
                                        Image(systemName: "minus.circle").frame(width: actionHeight, height: actionHeight)
                                    }
                                    #if os(macOS)
                                    .buttonStyle(.borderless)
                                    #endif
                                    .accessibilityLabel("Remove relay \(index + 1)")
                                }
                            }
                            TextField("HTTPS relay origin", text: Binding(
                                get: { rows.indices.contains(index) ? rows[index] : "" },
                                set: { if rows.indices.contains(index) { rows[index] = $0 } }),
                                      prompt: Text("https://…").foregroundColor(.nearviewDetail), axis: .vertical)
                                .lineLimit(1...5).pairingField().autocorrectionDisabled()
                                .focused($field, equals: index)
                                .accessibilityLabel(index == 0 ? "HTTPS relay origin" : "HTTPS relay origin \(index + 1)")
                                #if os(iOS)
                                .textInputAutocapitalization(.never).keyboardType(.URL)
                                #endif
                            if results.indices.contains(index) {
                                if let ms = results[index] {
                                    Label("Reachable · \(ms) ms", systemImage: "checkmark.circle").monospacedDigit()
                                } else {
                                    Label("Unreachable", systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(Color.nearviewDisconnect)
                                }
                            }
                        }
                    }
                    if !valid && !rows.contains("") {
                        Text("Use distinct HTTPS origins without paths or credentials. Shorten the list if needed.")
                            .foregroundStyle(Color.nearviewDisconnect).font(.callout)
                    }
                    if rows.count < 8 {
                        Button { rows.append(""); field = rows.count - 1 } label: {
                            Label("Add relay", systemImage: "plus").frame(minHeight: actionHeight)
                        }
                    }
                    Button { test() } label: {
                        Label(testing ? "Testing…" : "Test Relays", systemImage: "network").frame(minHeight: actionHeight)
                    }.disabled(!valid || testing)
                    if failure { Text("Test failed. Check your connection and try again.").font(.callout) }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: rows) { _, _ in results = []; failure = false }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        .onChange(of: model.directOffer?.expires) { _, _ in dismiss() }
        #if os(iOS)
        .tint(Color.nearviewAction).buttonStyle(RelayActionStyle())
        #else
        .frame(width: 430, height: 388)
        #endif
    }
    private func test() {
        let original = urls
        testing = true
        field = nil
        failure = false
        results = []
        Task {
            defer { testing = false }
            do {
                let reply = try await model.testRelays(original)
                if urls == original { results = reply }
            } catch { if urls == original { failure = true } }
        }
    }
}

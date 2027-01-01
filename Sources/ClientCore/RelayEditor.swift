import SharedProtocol
import SwiftUI

#if os(iOS)
private struct PairingActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? Color.nearviewAction : Color.nearviewDetail)
            .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}
/// Keep the action in the form's safe area. A keyboard toolbar can be
/// shared by nested sheets and cover the focused field at larger sizes.
public extension View {
    func pairingKeyboardDone(when editing: Bool, action: @escaping () -> Void) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if editing {
                HStack {
                    Spacer()
                    Button("Done", action: action).fontWeight(.semibold).buttonStyle(PairingActionStyle())
                }
                .padding(.horizontal, 16).padding(.vertical, 4)
                .background(Color(uiColor: .systemBackground))
                .overlay(alignment: .top) { Divider() }
                .padding(.top, 6)
            }
        }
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
    @Environment(\.dynamicTypeSize) private var typeSize
    #else
    private let actionHeight: CGFloat = 24
    #endif

    @ViewBuilder private func title(_ text: String, icon: String) -> some View {
        #if os(iOS)
        if typeSize.isAccessibilitySize {
            Image(systemName: icon).font(.system(size: 21, weight: .semibold))
                .accessibilityLabel(text).accessibilityShowsLargeContentViewer()
        } else {
            Text(text).lineLimit(1).fixedSize()
        }
        #else
        Text(text)
        #endif
    }

    private var addRelay: some View {
        Button { rows.append(""); field = rows.count - 1 } label: {
            #if os(iOS)
            if typeSize.isAccessibilitySize {
                Image(systemName: "plus.circle").frame(width: actionHeight, height: actionHeight)
                    .accessibilityShowsLargeContentViewer { Label("Add relay", systemImage: "plus.circle") }
            } else {
                Label("Add relay", systemImage: "plus.circle").font(.subheadline.weight(.semibold))
                    .frame(minHeight: actionHeight).contentShape(.rect)
            }
            #else
            Label("Add relay", systemImage: "plus").frame(minHeight: actionHeight)
            #endif
        }
        .accessibilityLabel("Add relay")
    }

    public init(_ model: Pairing) {
        self.model = model
        _rows = State(initialValue: model.customRelay.components(separatedBy: "\n"))
    }
    private var urls: [String] { rows.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } }
    private var valid: Bool { model.validOrigins(urls) }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { dismiss() } label: { title("Cancel", icon: "xmark") }
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 4)
                Text("Custom Relays").font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                Spacer(minLength: 4)
                Button {
                    model.customRelay = urls.joined(separator: "\n")
                    dismiss()
                } label: { title("Save", icon: "checkmark") }
                .disabled(!valid).keyboardShortcut(.defaultAction).fontWeight(valid ? .semibold : .regular)
            }.frame(minHeight: 52).padding(.horizontal, 16)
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
                                #if os(iOS)
                                // Keep the controls beside the last relay, above
                                // wrapping addresses and validation feedback.
                                if index == rows.count - 1 && rows.count < 8 { addRelay }
                                #endif
                            }
                            TextField("HTTPS relay origin", text: Binding(
                                get: { rows.indices.contains(index) ? rows[index] : "" },
                                set: { if rows.indices.contains(index) { rows[index] = $0 } }),
                                      prompt: Text("https://…").foregroundColor(.nearviewDetail), axis: .vertical)
                                .lineLimit(5).fixedSize(horizontal: false, vertical: true)
                                .pairingField().autocorrectionDisabled()
                                .focused($field, equals: index)
                                .accessibilityLabel(index == 0 ? "HTTPS relay origin" : "HTTPS relay origin \(index + 1)")
                                #if os(iOS)
                                .textInputAutocapitalization(.never).keyboardType(.URL)
                                #endif
                            if results.indices.contains(index) {
                                if let ms = results[index] {
                                    #if os(macOS)
                                    DesktopBadge("Reachable · \(ms) ms", symbol: "checkmark.circle.fill", tone: .live)
                                        .monospacedDigit()
                                    #else
                                    Label("Reachable · \(ms) ms", systemImage: "checkmark.circle").monospacedDigit()
                                    #endif
                                } else {
                                    #if os(macOS)
                                    DesktopBadge("Unreachable", symbol: "exclamationmark.triangle.fill", tone: .attention)
                                    #else
                                    Label("Unreachable", systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(Color.nearviewDisconnect)
                                    #endif
                                }
                            }
                        }
                    }
                    if !valid && !rows.contains("") {
                        Text("Use distinct HTTPS origins without paths or credentials. Shorten the list if needed.")
                            .foregroundStyle(Color.nearviewDisconnect).font(.callout)
                    }
                    #if os(macOS)
                    if rows.count < 8 { addRelay }
                    #endif
                    Button { test() } label: {
                        Label(testing ? "Testing…" : "Test Relays", systemImage: "network").frame(minHeight: actionHeight)
                    }.disabled(!valid || testing)
                    if failure { Text("Test failed. Check your connection and try again.").font(.callout) }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: rows) { _, _ in results = []; failure = false }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            .pairingKeyboardDone(when: field != nil) { field = nil }
            #endif
        }
        .onChange(of: model.directOffer?.expires) { _, _ in dismiss() }
        #if os(iOS)
        .pairingKeyboardInset(when: field != nil)
        .tint(Color.nearviewAction).buttonStyle(PairingActionStyle())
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

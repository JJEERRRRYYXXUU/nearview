import ClientCore
import Foundation
import InputCore
import SharedProtocol
import SwiftUI
import UIKit

@MainActor final class MacroLibrary: ObservableObject {
    private let store: MacroStore
    @Published private(set) var items: [DevMacro]
    @Published private(set) var problem = ""
    init(store: MacroStore = MacroStore()) {
        self.store = store
        do { items = try store.load() } catch {
            items = DevMacro.defaults
            problem = "Couldn’t open your macros. Showing the built-in list."
        }
    }
    @discardableResult private func save(_ next: [DevMacro]) -> Bool {
        do {
            try store.save(next)
            items = next
            problem = ""
            return true
        } catch {
            problem = "Couldn’t save the list on this device. Check the entry and available space."
            return false
        }
    }
    @discardableResult func upsert(_ entry: DevMacro) -> Bool {
        var next = items
        if let index = next.firstIndex(where: { $0.id == entry.id }) { next[index] = entry } else { next.append(entry) }
        return save(next)
    }
    func displayTitle(_ item: DevMacro, abbreviated: Bool) -> String {
        guard abbreviated && DevMacro.defaults.contains(item) else { return item.name }
        switch item.id {
        case 1: return "⌃C"
        case 2: return "⌘K"
        case 3: return "⌘Tab"
        case 4: return "Approve ↵"
        default: return item.name
        }
    }
    func remove(_ indices: IndexSet) {
        var next = items
        next.remove(atOffsets: indices)
        save(next)
    }
    func move(_ indices: IndexSet, to destination: Int) {
        var next = items
        next.move(fromOffsets: indices, toOffset: destination)
        save(next)
    }
}

@MainActor final class MacroDraft: ObservableObject, Identifiable {
    let id: UInt64
    @Published var label = ""
    @Published var snippet = ""
    @Published var key: UInt16 = 40
    @Published var modifiers = Set<UInt16>()
    @Published var isText = false
    init(_ item: DevMacro? = nil) {
        id = item?.id ?? nonce()
        guard let item else { return }
        label = item.name
        switch item.action {
        case .snippet(let value):
            isText = true
            snippet = value
        case .chord(let code, let held):
            key = code
            modifiers = Set(held)
        }
    }
    var entry: DevMacro {
        DevMacro(
            id: id, name: label.trimmingCharacters(in: .whitespaces),
            action: isText ? .snippet(snippet) : .chord(key: key, modifiers: modifiers.sorted()))
    }
    func set(_ code: UInt16, enabled: Bool) {
        if enabled { modifiers.insert(code) } else { modifiers.remove(code) }
    }
    static let modifierNames: [(String, UInt16)] = [("Cmd", 227), ("Ctrl", 224), ("Opt", 226), ("Shift", 225)]
    static let keyNames: [(String, UInt16)] = {
        var list: [(String, UInt16)] = [
            ("Enter", 40), ("Esc", 41), ("Tab", 43), ("Space", 44), ("Backspace", 42),
            ("Left", 80), ("Up", 82), ("Down", 81), ("Right", 79),
        ]
        for (i, letter) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890".enumerated() {
            list.append((String(letter), UInt16(i + 4)))
        }
        for n in 1...12 { list.append(("F\(n)", UInt16(57 + n))) }
        for (index, symbol) in ["-", "=", "[", "]", "\\", "§", ";", "'", "\u{60}", ",", ".", "/"].enumerated() {
            list.append((symbol, UInt16(45 + index)))
        }
        list += [("Home", 74), ("End", 77), ("Page Up", 75), ("Page Down", 78), ("Delete", 76), ("Insert", 73)]
        return list
    }()
}

/// Fit the label and the hit target before sharing spare width. An equal-width
/// HStack can let long, fixed-size key names draw into the adjacent button.
private struct KeyRow: Layout {
    private func sizes(_ views: Subviews) -> [CGSize] {
        views.map {
            let ideal = $0.sizeThatFits(.unspecified)
            return CGSize(width: max(44, ceil(ideal.width)), height: max(44, ceil(ideal.height)))
        }
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let keys = sizes(subviews)
        let width = keys.reduce(CGFloat.zero) { $0 + $1.width }
        let offered = proposal.width ?? width
        return CGSize(
            width: offered.isFinite ? max(width, offered) : width,
            height: keys.map(\.height).max() ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let keys = sizes(subviews)
        let extra = max(0, bounds.width - keys.reduce(CGFloat.zero) { $0 + $1.width })
        let share = extra / CGFloat(max(1, keys.count))
        var x = bounds.minX
        for (key, size) in zip(subviews, keys) {
            let width = size.width + share
            key.place(
                at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

struct DevBar: View {
    @ObservedObject var input: PhoneInput
    @ObservedObject var library: MacroLibrary
    let disconnect: () -> Void
    @Environment(\.verticalSizeClass) private var vertical
    @Environment(\.dynamicTypeSize) private var typeSize
    private var compact: Bool { vertical == .compact }
    @Environment(\.colorScheme) private var scheme
    private var fill: Color { Color(white: scheme == .dark ? 0.17 : 0.90) }
    private let arrows: [(String, String, UInt16)] = [
        ("Left", "arrow.left", 80), ("Up", "arrow.up", 82), ("Down", "arrow.down", 81), ("Right", "arrow.right", 79),
    ]
    private func key(_ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name).fixedSize().padding(.horizontal, 5)
                .frame(minWidth: 40, minHeight: 44).frame(maxWidth: .infinity)
                .background(fill, in: RoundedRectangle(cornerRadius: 9))
                .padding(.horizontal, 2).contentShape(.rect)
        }.accessibilityLabel(name).accessibilityShowsLargeContentViewer()
    }
    @ViewBuilder private var basics: some View {
        key("Esc") { input.tapKey(41) }
        key("Tab") { input.tapKey(43) }
        key("Ctrl+C", input.interrupt)
        key("Enter") { input.tapKey(40) }
    }
    @ViewBuilder private var directions: some View {
        ForEach(arrows, id: \.2) { label, icon, key in
            Button {
                input.tapKey(key)
            } label: {
                Image(systemName: icon).frame(minWidth: 40, minHeight: 44).frame(maxWidth: .infinity)
                    .background(fill, in: RoundedRectangle(cornerRadius: 9))
                    .padding(.horizontal, 2).contentShape(.rect)
            }.accessibilityLabel("\(label) arrow").accessibilityShowsLargeContentViewer()
        }
    }
    @ViewBuilder private var stickyKeys: some View {
        ForEach(MacroDraft.modifierNames, id: \.1) { name, code in
            let held = input.sticky.contains(code)
            Button {
                input.toggle(code)
            } label: {
                Text(name).fixedSize().frame(minWidth: 40, minHeight: 44).frame(maxWidth: .infinity)
                    .foregroundStyle(held ? Color.white : Color(uiColor: .label))
                    .background(
                        held ? Color.nearviewSelected : fill, in: RoundedRectangle(cornerRadius: 9)
                    )
                    .overlay(alignment: .bottom) {
                        if held { Capsule().fill(.white).frame(width: 16, height: 2).padding(.bottom, 5) }
                    }
                    .padding(.horizontal, 2).contentShape(.rect)
            }.accessibilityValue(held ? "Held" : "Released")
                .accessibilityAddTraits(held ? .isSelected : []).accessibilityShowsLargeContentViewer()
        }
    }
    private var manage: some View {
        Button(action: input.manageMacros) {
            Image(systemName: "square.and.pencil").frame(minWidth: 40, minHeight: 44).frame(maxWidth: .infinity)
                .background(fill, in: RoundedRectangle(cornerRadius: 9))
                .padding(.horizontal, 2).contentShape(.rect)
        }.accessibilityLabel("Manage macros").accessibilityShowsLargeContentViewer()
    }
    @ViewBuilder private var favorites: some View {
        ForEach(library.items) { item in
            let short = typeSize.isAccessibilitySize || (!compact && typeSize >= .xxLarge)
            key(library.displayTitle(item, abbreviated: short)) { input.run(item) }
                .accessibilityLabel(item.name).accessibilityHint("Run macro")
        }
    }
    private func strip<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            KeyRow { content() }.padding(.horizontal, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                KeyRow { content() }.fixedSize().padding(.horizontal, 8)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
    var body: some View {
        VStack(spacing: 6) {
            if compact {
                strip {
                    basics
                    directions
                    stickyKeys
                }
                strip {
                    manage
                    favorites
                }
            } else {
                strip {
                    basics
                    manage
                }
                strip {
                    stickyKeys
                    directions
                }
                if !library.items.isEmpty { strip { favorites } }
            }
        }
        // Match the compact command bars, while the editing sheets below
        // retain the full Dynamic Type range.
        .buttonStyle(.plain).font(.subheadline.weight(.medium)).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.vertical, 6).frame(maxWidth: .infinity).background(.bar)
        .accessibilityElement(children: .contain).accessibilityLabel("Dev keys and macros")
        .sheet(isPresented: $input.managing) { MacroManager(library: library, disconnect: disconnect) }
    }
}

/// Keep the list’s safety action outside its scrolling rows.
private struct MacroDisconnect: View {
    let action: () -> Void
    var body: some View {
        Button(role: .destructive, action: action) {
            Label("Disconnect", systemImage: "xmark.circle")
                .font(.body.weight(.medium)).foregroundStyle(Color.nearviewDisconnect)
                .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
        }
        .buttonStyle(.plain).background(.bar).overlay(alignment: .top) { Divider() }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityShowsLargeContentViewer()
        .tint(Color.nearviewDisconnect).accessibilityIdentifier("macro-list-end")
    }
}

private struct MacroManager: View {
    @ObservedObject var library: MacroLibrary
    let disconnect: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: MacroDraft?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(library.items) { item in
                        Button {
                            draft = MacroDraft(item)
                        } label: {
                            HStack {
                                Text(item.name).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "pencil").accessibilityHidden(true)
                            }.contentShape(Rectangle())
                        }.accessibilityHint("Edit macro")
                    }.onMove(perform: library.move).onDelete(perform: library.remove)
                    Button {
                        draft = MacroDraft()
                    } label: {
                        HStack {
                            Image(systemName: "plus").accessibilityHidden(true)
                            Text("Add macro").fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }.disabled(library.items.count >= 32)
                } footer: {
                    Text("Tap to edit. Swipe to delete or use Edit to reorder. Macros stay on this device.")
                        .foregroundStyle(Color.nearviewDetail)
                }
                if !library.problem.isEmpty { Text(library.problem) }
            }
            .navigationTitle("Quick macros").navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) { MacroDisconnect(action: disconnect) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.tint(Color.nearviewAction)
                }
            }
            .sheet(item: $draft) { MacroEditor(draft: $0, library: library, disconnect: disconnect) }
        }
    }
}

private struct MacroEditor: View {
    @ObservedObject var draft: MacroDraft
    @ObservedObject var library: MacroLibrary
    let disconnect: () -> Void
    @Environment(\.dismiss) private var dismiss
    private enum Field: Hashable { case name, snippet }
    @FocusState private var focus: Field?
    @Environment(\.verticalSizeClass) private var heightClass
    @ScaledMetric(relativeTo: .body) private var fieldSize: CGFloat = 17
    // In landscape the keyboard's accessory strip sits above the reported
    // keys. Leave space for the full baseline and descenders on a small phone.
    private var entrySize: CGFloat { heightClass == .compact ? min(fieldSize, 32) : fieldSize }
    private var fieldAnchor: UnitPoint { heightClass == .compact ? .top : .center }
    private var fields: some View {
        Form {
            TextField("Name", text: $draft.label)
                .font(.system(size: entrySize))
                .focused($focus, equals: .name).id(Field.name)
                .accessibilityLabel("Macro name").accessibilityIdentifier("macro-name")
            Picker("Type", selection: $draft.isText) {
                Text("Keys").tag(false)
                Text("Snippet").tag(true)
            }.pickerStyle(.segmented)
            if draft.isText {
                Section {
                    TextField("Short command or text", text: $draft.snippet)
                        .focused($focus, equals: .snippet).id(Field.snippet)
                        .submitLabel(.done)
                        .accessibilityLabel("Short command or text").accessibilityIdentifier("macro-snippet")
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.system(size: entrySize, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                } footer: {
                    Text("Up to 512 UTF-8 bytes on one line. Enter is never added. Avoid saving secrets.")
                        .foregroundStyle(Color.nearviewDetail)
                }
            } else {
                Picker("Key", selection: $draft.key) {
                    ForEach(MacroDraft.keyNames, id: \.1) { name, key in Text(name).tag(key) }
                }
                Section("Modifiers") {
                    ForEach(MacroDraft.modifierNames, id: \.1) { name, key in
                        Toggle(
                            name,
                            isOn: Binding(
                                get: { draft.modifiers.contains(key) },
                                set: { draft.set(key, enabled: $0) }))
                    }
                }
            }
            if !library.problem.isEmpty { Text(library.problem) }
        }
        .onSubmit { focus = nil }
        .scrollDismissesKeyboard(.interactively)
    }
    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                fields
                    .onChange(of: focus) { _, current in
                        if let current { proxy.scrollTo(current, anchor: fieldAnchor) }
                    }
                    .onReceive(
                        NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)
                    ) { _ in
                        // The landscape keyboard can cover all but one row.
                        // Use the final frame to reveal the field and its hint.
                        if let focus { proxy.scrollTo(focus, anchor: fieldAnchor) }
                    }
            }
            .navigationTitle("Macro").navigationBarTitleDisplayMode(.inline)
            // A bottom toolbar can sit behind the software keyboard. Keep
            // the safety action pinned above both fields in every orientation.
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .destructive, action: disconnect) {
                        Text("Disconnect").foregroundStyle(Color.nearviewDisconnect)
                    }.accessibilityIdentifier("macro-editor-end")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly).tint(Color.nearviewAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") {
                        if library.upsert(draft.entry) { dismiss() }
                    }
                    .labelStyle(.iconOnly).tint(Color.nearviewSelected).disabled(!draft.entry.valid)
                }
            }
        }
    }
}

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

struct ModifierKeyAccessibility: ViewModifier {
    let code: UInt16
    let name: String
    let held: Bool
    func body(content: Content) -> some View {
        content
            .accessibilityIdentifier(name)
            .accessibilityLabel([224: "Control", 225: "Shift", 226: "Option", 227: "Command"][code] ?? name)
            .accessibilityValue(held ? "Held" : "Released")
            .accessibilityHint(held ? "Releases this modifier." : "Holds this modifier until released.")
            .accessibilityAddTraits(held ? .isSelected : [])
            .accessibilityShowsLargeContentViewer()
    }
}

struct DevBar: View {
    @ObservedObject var input: PhoneInput
    @ObservedObject var library: MacroLibrary
    @AccessibilityFocusState private var manageFocused: Bool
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
        }.accessibilityLabel(name).accessibilityHint("Sends this key to the Mac.")
            .accessibilityShowsLargeContentViewer()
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
            }.modifier(ModifierKeyAccessibility(code: code, name: name, held: held))
        }
    }
    private var manage: some View {
        Button(action: input.manageMacros) {
            Image(systemName: "square.and.pencil").frame(minWidth: 40, minHeight: 44).frame(maxWidth: .infinity)
                .background(fill, in: RoundedRectangle(cornerRadius: 9))
                .padding(.horizontal, 2).contentShape(.rect)
        }.accessibilityLabel("Manage macros").accessibilityShowsLargeContentViewer()
            .accessibilityFocused($manageFocused)
            .accessibilityHint("Edits local shortcuts and snippets. Releases held input.")
    }
    @ViewBuilder private var favorites: some View {
        ForEach(library.items) { item in
            let short = typeSize.isAccessibilitySize || (!compact && typeSize >= .xxLarge)
            key(library.displayTitle(item, abbreviated: short)) { input.run(item) }
                .accessibilityLabel(item.name).accessibilityHint("Runs this macro on the Mac.")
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
        .padding(.vertical, 6).frame(maxWidth: .infinity).background(Color(uiColor: .systemBackground))
        .accessibilityElement(children: .contain).accessibilityLabel("Dev keys and macros")
        .sheet(isPresented: $input.managing, onDismiss: { manageFocused = true }) {
            MacroManager(library: library, disconnect: disconnect)
        }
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
        .buttonStyle(.plain).background(Color(uiColor: .systemBackground)).overlay(alignment: .top) { Divider() }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityShowsLargeContentViewer()
        .tint(Color.nearviewDisconnect).accessibilityIdentifier("macro-list-end")
        .accessibilityHint("Ends this connection and releases held keys and buttons.")
    }
}

private struct MacroManager: View {
    @ObservedObject var library: MacroLibrary
    let disconnect: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: MacroDraft?
    @State private var editMode = EditMode.inactive
    var body: some View {
        VStack(spacing: 0) {
            SessionSheetHeader("Quick macros") {
                Button {
                    editMode = editMode.isEditing ? .inactive : .active
                } label: {
                    Text(editMode.isEditing ? "Finish" : "Edit").foregroundStyle(Color.nearviewAction)
                        .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                }.accessibilityHint("Toggles reordering and deletion.")
            } trailing: {
                Button { dismiss() } label: {
                    Text("Done").foregroundStyle(Color.nearviewAction)
                        .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                }.keyboardShortcut(.cancelAction)
            }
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
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.accessibilityHint("Edits this macro on this device.")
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
            .safeAreaInset(edge: .bottom, spacing: 0) { MacroDisconnect(action: disconnect) }
            .sheet(item: $draft) { MacroEditor(draft: $0, library: library, disconnect: disconnect) }
        }.environment(\.editMode, $editMode)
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
    private var compact: Bool { heightClass == .compact }
    // Keep the same field and first responder through rotation. Both editors
    // occupy the first line in compact height, even with the keyboard hidden.
    // No scroll animation or keyboard notification can move them under a strip.
    private var editors: some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            TextField("Name", text: $draft.label)
                .font(.system(size: compact ? min(fieldSize, 32) : fieldSize))
                .focused($focus, equals: .name)
                .accessibilityLabel("Macro name").accessibilityIdentifier("macro-name")
                .accessibilityHint("A local name of up to 28 characters.")
                .submitLabel(draft.isText ? .next : .done)
                .onSubmit { focus = draft.isText ? .snippet : nil }
                .frame(minHeight: 44).padding(.horizontal, 12).padding(.vertical, 4)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            if draft.isText {
                TextField("Snippet", text: $draft.snippet)
                    .font(.system(size: compact ? min(fieldSize, 32) : fieldSize, design: .monospaced))
                    .focused($focus, equals: .snippet)
                    .submitLabel(.done).onSubmit { focus = nil }
                    .accessibilityLabel("Short command or text").accessibilityIdentifier("macro-snippet")
                    .accessibilityHint("One line, 512 UTF-8 bytes max. No Return. Avoid secrets.")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .frame(minHeight: 44).padding(.horizontal, 12).padding(.vertical, 4)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .textFieldStyle(.plain)
        .padding(.horizontal, 16).padding(.top, 8)
    }
    private var actions: some View {
        SessionSheetHeader("Macro") {
            EndSessionButton(action: disconnect).accessibilityIdentifier("macro-editor-end")
        } trailing: {
            Button { dismiss() } label: {
                Image(systemName: "xmark").foregroundStyle(Color.nearviewAction)
                    .frame(width: 44, height: 44).contentShape(.rect)
            }
            .accessibilityLabel("Cancel").accessibilityHint("Discards unsaved changes.")
            .keyboardShortcut(.cancelAction)
            Button {
                if library.upsert(draft.entry) { dismiss() }
            } label: {
                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Color.nearviewSelected, in: Circle()).contentShape(.rect)
            }
            .accessibilityLabel("Save").accessibilityHint("Saves this macro on this device.")
            .disabled(!draft.entry.valid)
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            actions
            editors
            Picker("Type", selection: $draft.isText) {
                Text("Keys").tag(false)
                Text("Snippet").tag(true)
            }
            .pickerStyle(.segmented).controlSize(.large)
            .frame(minHeight: 44).padding(.horizontal, 16)
            .onChange(of: draft.isText) { _, enabled in focus = enabled ? .snippet : nil }
            if draft.isText {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !compact || focus == nil {
                            Text("One line, 512 UTF-8 bytes max. No Return. Avoid secrets.")
                                .font(.footnote).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                        }
                        if !library.problem.isEmpty { Text(library.problem) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16)
                }.scrollDismissesKeyboard(.immediately)
            } else {
                Form {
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
                    if !library.problem.isEmpty { Text(library.problem) }
                }.scrollDismissesKeyboard(.immediately)
            }
        }.background(Color(uiColor: .systemGroupedBackground))
    }
}

import SharedProtocol
import SwiftUI

public struct DisplaySwitcher: View {
    private let list: DisplayInventory
    private let choose: (UInt32) -> Void
    public init(_ list: DisplayInventory, choose: @escaping (UInt32) -> Void) {
        self.list = list
        self.choose = choose
    }
    public var body: some View {
        if list.displays.count > 1 {
            Menu {
                ForEach(list.displays) { display in
                    Button {
                        if !display.isActive { choose(display.id) }
                    } label: {
                        Label(list.label(for: display), systemImage: display.isActive ? "checkmark" : "display")
                    }
                    .accessibilityAddTraits(display.isActive ? .isSelected : [])
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "display.2")
                    Text("\((list.displays.firstIndex(of: list.active) ?? 0) + 1)").monospacedDigit()
                }.font(.subheadline.weight(.medium)).fixedSize()
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Switch display")
            .accessibilityValue(list.label(for: list.active))
            .help(list.label(for: list.active))
            #if os(iOS)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityShowsLargeContentViewer()
            #else
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.visible)
            .frame(minWidth: 44, minHeight: 44).contentShape(.rect).fixedSize()
            #endif
        }
    }
}

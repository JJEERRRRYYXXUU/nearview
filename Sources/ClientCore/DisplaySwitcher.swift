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

public struct QualitySwitcher: View {
    let status: QualityStatus
    let choose: (ViewingQuality) -> Void
    public init(_ status: QualityStatus, choose: @escaping (ViewingQuality) -> Void) {
        self.status = status
        self.choose = choose
    }
    public var body: some View {
        Menu {
            ForEach(ViewingQuality.allCases, id: \.self) { preset in
                Button {
                    if preset != status.preset { choose(preset) }
                } label: {
                    Label(preset.label, systemImage: preset == status.preset ? "checkmark" : "display")
                }
                .accessibilityAddTraits(preset == status.preset ? .isSelected : [])
            }
        } label: {
            Image(systemName: "textformat.size")
                .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
        }
        .accessibilityLabel("Video quality")
        .accessibilityValue(status.preset.label)
        .help("\(status.detailReading) · \(status.coded.label) · Up to \(status.ceilingMbps) Mb/s")
        #if os(iOS)
        .accessibilityShowsLargeContentViewer()
        #else
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.visible)
        .frame(minWidth: 44, minHeight: 44).contentShape(.rect).fixedSize()
        #endif
    }
}

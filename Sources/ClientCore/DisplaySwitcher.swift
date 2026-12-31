import SharedProtocol
import SwiftUI

#if os(iOS)
/// Keep menu launchers and adjacent actions on the same baseline and hit grid.
public struct MobileToolLabel: View {
    let title: String
    let symbol: String
    let active: Bool
    let tint: Color
    public init(_ title: String, _ symbol: String, active: Bool = false, tint: Color = .white) {
        self.title = title
        self.symbol = symbol
        self.active = active
        self.tint = tint
    }
    public var body: some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium)).frame(height: 21)
            Text(title).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.78)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .foregroundStyle(active ? NearviewStyle.canvas : tint)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 52)
        .background(active ? NearviewStyle.controlFill : .clear, in: RoundedRectangle(cornerRadius: 22))
        .contentShape(.rect)
    }
}
#endif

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
                #if os(macOS)
                DesktopToolLabel("Display", symbol: "display.2")
                #else
                MobileToolLabel("Display", "display.2")
                #endif
            }
            .accessibilityLabel("Switch display")
            .accessibilityValue(list.label(for: list.active))
            .help(list.label(for: list.active))
            #if os(iOS)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityShowsLargeContentViewer()
            #else
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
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
            #if os(macOS)
            DesktopToolLabel("Quality", symbol: "slider.horizontal.3")
            #else
            MobileToolLabel("Quality", "slider.horizontal.3")
            #endif
        }
        .accessibilityLabel("Video quality")
        .accessibilityValue(status.preset.label)
        .help("\(status.detailReading) · \(status.coded.label) · Up to \(status.ceilingMbps) Mb/s")
        #if os(iOS)
        .accessibilityShowsLargeContentViewer()
        #else
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(minWidth: 44, minHeight: 44).contentShape(.rect).fixedSize()
        #endif
    }
}

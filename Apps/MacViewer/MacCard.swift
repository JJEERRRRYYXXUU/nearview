import ClientCore
import SharedProtocol
import SwiftUI
import TransportCore

/// No retained screen image. Draw the emblem at the current backing scale
/// from simple vector shapes, using a different palette for local cards.
struct MacEmblem: View {
    let direct: Bool
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 230, size.height / 134)
            context.translateBy(x: (size.width - 230 * scale) / 2, y: (size.height - 134 * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            let metal = Gradient(colors: [Color(white: 0.47), Color(white: 0.83), Color(white: 0.65)])
            let stand = Path(roundedRect: CGRect(x: 99, y: 100, width: 32, height: 24), cornerRadius: 4)
            context.fill(stand, with: .linearGradient(metal, startPoint: CGPoint(x: 99, y: 105),
                                                   endPoint: CGPoint(x: 99, y: 125)))
            context.fill(Path(roundedRect: CGRect(x: 84, y: 122, width: 62, height: 4), cornerRadius: 2),
                         with: .color(.init(white: 0.74)))
            let shell = Path(roundedRect: CGRect(x: 22, y: 4, width: 186, height: 108), cornerRadius: 10)
            context.fill(shell, with: .color(.init(white: 0.10)))
            context.stroke(shell, with: .color(.init(white: 0.65)), lineWidth: 1)
            let screen = Path(roundedRect: CGRect(x: 28, y: 10, width: 174, height: 96), cornerRadius: 5)
            context.clip(to: screen)
            let sky: [Color] = direct
                ? [Color(red: 0.23, green: 0.28, blue: 0.79), Color(red: 0.27, green: 0.72, blue: 1)]
                : [Color(red: 0.02, green: 0.34, blue: 0.46), Color(red: 0.38, green: 0.84, blue: 0.75)]
            context.fill(screen, with: .linearGradient(Gradient(colors: sky), startPoint: CGPoint(x: 108, y: 10),
                                                      endPoint: CGPoint(x: 140, y: 98)))
            for layer in 0..<3 {
                let step = CGFloat(layer)
                var ridge = Path()
                ridge.move(to: CGPoint(x: 26, y: 36 + 16 * step))
                ridge.addCurve(to: CGPoint(x: 206, y: 24 + 27 * step),
                               control1: CGPoint(x: 104, y: 80 - 9 * step),
                               control2: CGPoint(x: 80 + 32 * step, y: 128 - 23 * step))
                ridge.addLine(to: CGPoint(x: 206, y: 112))
                ridge.addLine(to: CGPoint(x: 24, y: 112))
                ridge.closeSubpath()
                let start = layer == 0 ? Color.white.opacity(0.62) : sky[1]
                let end = direct ? Color(red: 0.025, green: 0.13, blue: 0.51) : Color(red: 0.01, green: 0.17, blue: 0.27)
                context.fill(ridge, with: .linearGradient(Gradient(colors: [start, end]),
                                                         startPoint: CGPoint(x: 200 - step * 80, y: 28),
                                                         endPoint: CGPoint(x: 84, y: 104)))
            }
        }.accessibilityHidden(true)
    }
}

struct SavedDesktop: Identifiable {
    let pin: Fingerprint
    let direct: Bool
    let name: String
    let platform: HostPlatform
    let route: TransportRoute?
    let address: String
    var id: String { (direct ? "direct" : "local") + pin.display }
    var title: String { name.isEmpty ? platform.title : name }
    var label: String { route?.desktopLabel ?? (direct ? "Anywhere" : address == LAN.loopbackOnly.address ? "This Mac" : "Wi-Fi") }
}

struct SavedDesktopCard: View {
    let desktop: SavedDesktop
    let connect: (Bool) -> Void
    let manage: () -> Void
    let editAddress: () -> Void
    let defaultAction: Bool
    @State private var control = false
    var body: some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 12) {
                MacEmblem(direct: desktop.direct)
                    .padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 98, maxHeight: .infinity)
                    .background(NearviewStyle.studioCanvas, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(alignment: .bottomLeading) {
                        Label(desktop.platform.title, systemImage: desktop.platform.symbol)
                            .font(.caption.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule()).padding(8)
                    }
                HStack {
                    Text(desktop.title).font(.system(size: 18, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).help(desktop.title)
                    Spacer(minLength: 4)
                    Button(action: manage) { Label("Verify ID", systemImage: "checkmark.shield") }
                        .buttonStyle(DesktopAction(.link)).fixedSize()
                        .help("Verify, rename or remove this computer")
                }
                HStack {
                    DesktopBadge(desktop.label, symbol: desktop.direct ? "globe" : "wifi",
                                 tone: desktop.route == .direct ? .live : .standard)
                        .accessibilityLabel((desktop.route == nil ? "Connection, " : "Last connection, ") + desktop.label)
                    Spacer()
                    if !desktop.direct {
                        Button(action: editAddress) { Label("Address", systemImage: "network") }
                            .buttonStyle(DesktopAction(.link))
                    }
                }
                .frame(height: 28)
                if desktop.direct || LAN.validCandidate(desktop.address) {
                    Toggle("Request control", isOn: $control)
                        .help("Allow keyboard and trackpad input only after approval on the host.")
                } else {
                    Text("View only").foregroundStyle(NearviewStyle.studioDetail)
                }
                Button { connect(control) } label: { Label("Connect", systemImage: "arrow.right.circle.fill") }
                    .buttonStyle(DesktopAction(.primary, wide: true))
                    .keyboardShortcut(defaultAction ? .defaultAction : nil)
                    .accessibilityLabel("Connect to " + desktop.title)
            }
        }
    }
}

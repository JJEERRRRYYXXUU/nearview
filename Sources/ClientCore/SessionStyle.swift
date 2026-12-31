import SwiftUI

/// Solid application surfaces adapt to appearance. Session tools are always
/// high-contrast over the video, independent of the desktop underneath.
public enum NearviewStyle {
    public static let canvas = Color(red: 14/255, green: 17/255, blue: 23/255)
    public static let panel = Color(red: 22/255, green: 27/255, blue: 36/255).opacity(0.92)
    public static let studioCanvas = adaptive(0xf5f7fa, 0x0e1117)
    public static let studioCard = adaptive(0xffffff, 0x161b24)
    public static let studioBorder = adaptive(0xd5dce6, 0x303846)
    public static let studioDetail = adaptive(0x4c596e, 0xb7c2d3)
    public static let studioLive = adaptive(0x096345, 0x70dfac)
    public static let studioAction = adaptive(0x084da9, 0xa1c5ff)
    public static let action = Color(red: 161/255, green: 197/255, blue: 1)
    public static let warning = Color(red: 1, green: 203/255, blue: 121/255)
    public static let controlFill = warning
    public static let exit = Color(red: 1, green: 173/255, blue: 170/255)
    public static let accentFill = Color(red: 18/255, green: 87/255, blue: 201/255)
    public static let interactive = accentFill
    public static let live = Color(red: 100/255, green: 231/255, blue: 174/255)

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
        #else
        return Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
        #endif
    }
}

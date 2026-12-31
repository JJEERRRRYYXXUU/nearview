import SwiftUI

/// Session controls always sit on a dark backing, even in light appearance.
/// The desktop can change color every frame, so material alone cannot ensure contrast.
public enum NearviewStyle {
    public static let canvas = Color(red: 11/255, green: 13/255, blue: 17/255)
    public static let panel = Color(red: 20/255, green: 26/255, blue: 36/255).opacity(0.92)
    public static let action = Color(red: 161/255, green: 197/255, blue: 1)
    public static let warning = Color(red: 1, green: 203/255, blue: 121/255)
    public static let exit = Color(red: 1, green: 173/255, blue: 170/255)
    public static let interactive = Color(red: 18/255, green: 87/255, blue: 201/255)
    public static let live = Color(red: 100/255, green: 231/255, blue: 174/255)
}

#if os(macOS)
import AVFoundation
import Foundation
import InputCore
import SharedProtocol

/// Invert the very same pixel-aligned fit used by VideoCanvas. In particular,
/// the letterbox is not a click target and local chrome cannot leak input.
public struct DesktopProjection {
    private let geometry: Geometry
    public let frame: CGRect
    public init?(size: CGSize, geometry: Geometry, scale: CGFloat, content: CGRect? = nil) {
        let bounds = CGRect(origin: .zero, size: size)
        guard !bounds.isEmpty && !bounds.isInfinite else { return nil }
        let fit = content ?? AVMakeRect(aspectRatio: CGSize(width: geometry.width, height: geometry.height), insideRect: bounds)
        guard let layout = RetinaLayout(bounds: bounds, content: fit, scale: scale) else { return nil }
        let destination = layout.destination
        frame = CGRect(x: destination.minX / scale, y: destination.minY / scale,
                       width: destination.width / scale, height: destination.height / scale)
        self.geometry = geometry
    }
    public func project(_ point: CGPoint, excluding chrome: [CGRect]) -> ContentPoint? {
        guard frame.contains(point), !chrome.contains(where: { $0.contains(point) }) else { return nil }
        return try? ContentPoint(x: (point.x - frame.minX) / frame.width,
                                 y: (point.y - frame.minY) / frame.height, generation: geometry.generation)
    }
}

/// The session owns a single idle timer. The media surface is never a
/// participant in this state machine or its opacity transition.
public struct DesktopChrome: Equatable, Sendable {
    public enum Hold: Hashable, Sendable { case hover, focus, clipboard, hud, menu, accessibility }
    public static let idleMS = 2500
    public static let fadeMS = 140
    public static func fadeDuration(reduceMotion: Bool) -> Double? {
        reduceMotion ? nil : Double(fadeMS) / 1000
    }
    public private(set) var visible = true
    public private(set) var revision: UInt64 = 0
    private var holds = Set<Hold>()
    public var mayHide: Bool { holds.isEmpty && visible }

    public init() {}
    public func shouldReveal(atTopDistance distance: CGFloat) -> Bool {
        !visible && (0...14).contains(distance)
    }
    public mutating func reveal() {
        visible = true
        revision &+= 1
    }
    public mutating func hold(_ reason: Hold, _ active: Bool) {
        guard active != holds.contains(reason) else { return }
        if active { holds.insert(reason) } else { holds.remove(reason) }
        reveal()
    }
    public mutating func expire(_ revision: UInt64) {
        guard mayHide, self.revision == revision else { return }
        visible = false
    }
}
#endif

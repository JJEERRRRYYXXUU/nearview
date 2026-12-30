import Foundation

/// Convert the viewport used for input into a display-pixel-aligned layer
/// and a normalized source rectangle. Offscreen pixels cost no drawables.
public struct RetinaLayout: Equatable, Sendable {
    public let frame: CGRect
    public let pixels: CGSize
    public let source: CGRect
    public init?(bounds: CGRect, content: CGRect, scale: CGFloat) {
        guard scale.isFinite, (1...8).contains(scale), !bounds.isEmpty, !content.isEmpty,
            !bounds.isInfinite, !content.isInfinite else { return nil }
        func snap(_ rect: CGRect) -> CGRect {
            let x = (rect.minX * scale).rounded(), y = (rect.minY * scale).rounded()
            return CGRect(x: x, y: y, width: (rect.maxX * scale).rounded() - x,
                          height: (rect.maxY * scale).rounded() - y)
        }
        let desktop = snap(content)
        let visible = desktop.intersection(snap(bounds))
        guard !visible.isNull, !visible.isEmpty else { return nil }
        pixels = visible.size
        frame = CGRect(x: visible.minX / scale, y: visible.minY / scale,
                       width: visible.width / scale, height: visible.height / scale)
        source = CGRect(x: (visible.minX - desktop.minX) / desktop.width,
                        y: (visible.minY - desktop.minY) / desktop.height,
                        width: visible.width / desktop.width, height: visible.height / desktop.height)
    }
}

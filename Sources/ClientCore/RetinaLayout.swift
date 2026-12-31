import Foundation

/// The drawable always spans the window. The visible part of the desktop
/// is drawn into an integral pixel viewport inside it, with no offscreen texture.
/// Only the source and destination change during pan, zoom and IME motion.
public struct RetinaLayout: Equatable, Sendable {
    public let frame: CGRect
    public let pixels: CGSize
    public let source: CGRect
    public let destination: CGRect
    public init?(bounds: CGRect, content: CGRect, scale: CGFloat) {
        guard scale.isFinite, (1...8).contains(scale), !bounds.isEmpty, !content.isEmpty,
            !bounds.isInfinite, !content.isInfinite else { return nil }
        func snap(_ rect: CGRect) -> CGRect {
            // A half-pixel origin can straddle zero when panning an even
            // source over an odd window. Round the extent independently so
            // the sampled pixel count never oscillates with the origin.
            CGRect(x: (rect.minX * scale).rounded(), y: (rect.minY * scale).rounded(),
                   width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
        }
        let desktop = snap(content)
        let canvas = snap(bounds)
        let visible = desktop.intersection(canvas)
        guard !visible.isNull, !visible.isEmpty else { return nil }
        pixels = canvas.size
        frame = CGRect(x: canvas.minX / scale, y: canvas.minY / scale,
                       width: canvas.width / scale, height: canvas.height / scale)
        destination = visible.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
        source = CGRect(x: (visible.minX - desktop.minX) / desktop.width,
                        y: (visible.minY - desktop.minY) / desktop.height,
                        width: visible.width / desktop.width, height: visible.height / desktop.height)
    }
}

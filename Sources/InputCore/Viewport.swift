import CoreGraphics
import Foundation
#if NEARVIEW_NATIVE_PEER
import NearviewCore
#endif
import SharedProtocol

public enum Turn: Int, CaseIterable { case zero, clockwise, half, counterclockwise }
public struct ContentPoint: Equatable {
    public let x: Double, y: Double, generation: UInt64
    public init(x: Double, y: Double, generation: UInt64) throws {
        guard generation > 0, x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
            throw Fault.bounds
        }
        self.x = x
        self.y = y
        self.generation = generation
    }
}

/// A posted pointer event need not be reflected in the next cursor query yet.
/// Use the last submitted location for a short burst, then resample the owner’s
/// cursor. A failed query must never turn a click into a press at the origin.
public struct DisplayPointer {
    private let bounds: CGRect
    private var last: (point: CGPoint, time: UInt64)?
    public init(bounds: CGRect) throws {
        guard bounds.width >= 1, bounds.height >= 1, bounds.minX.isFinite, bounds.minY.isFinite,
            bounds.maxX.isFinite, bounds.maxY.isFinite
        else { throw Fault.bounds }
        self.bounds = bounds
    }
    public func position(_ p: ContentPoint) -> CGPoint {
        CGPoint(x: bounds.minX + p.x * (bounds.width - 1), y: bounds.minY + p.y * (bounds.height - 1))
    }
    public func confined(_ p: CGPoint) -> CGPoint {
        CGPoint(x: max(bounds.minX, min(bounds.maxX - 1, p.x)), y: max(bounds.minY, min(bounds.maxY - 1, p.y)))
    }
    public mutating func submitted(_ p: CGPoint, at time: UInt64) { last = (confined(p), time) }
    public func current(at time: UInt64, releasing: Bool = false, sample: () -> CGPoint?) -> CGPoint? {
        if let last, time >= last.time, time - last.time < 33_333_334 { return last.point }
        guard let p = sample(), p.x.isFinite, p.y.isFinite else { return releasing ? last?.point : nil }
        return confined(p)
    }
}

/// View sizes and pans are in local points. Geometry dimensions refer to unrotated video pixels.
public struct Viewport {
    public let size: CGSize, geometry: Geometry, rotation: Turn
    public let zoom: CGFloat, pan: CGSize
    public let fit: CGSize
    public init(size: CGSize, geometry: Geometry, rotation: Turn = .zero, zoom: CGFloat = 1, pan: CGSize = .zero) throws
    {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
            size.width <= 65536, size.height <= 65536, zoom.isFinite, pan.width.isFinite, pan.height.isFinite
        else { throw Fault.bounds }
        self.size = size
        self.geometry = geometry
        self.rotation = rotation
        let odd = rotation.rawValue % 2 == 1
        let w = CGFloat(odd ? geometry.height : geometry.width)
        let h = CGFloat(odd ? geometry.width : geometry.height)
        let scale = min(size.width / w, size.height / h)
        fit = CGSize(width: w * scale, height: h * scale)
        self.zoom = max(1, min(4, zoom))
        let x = max(0, (fit.width * self.zoom - size.width) / 2)
        let y = max(0, (fit.height * self.zoom - size.height) / 2)
        self.pan = CGSize(width: min(x, max(-x, pan.width)), height: min(y, max(-y, pan.height)))
    }
    public var frame: CGRect {
        let w = fit.width * zoom
        let h = fit.height * zoom
        return CGRect(x: (size.width - w) / 2 + pan.width, y: (size.height - h) / 2 + pan.height, width: w, height: h)
    }
    public func content(at p: CGPoint) throws -> ContentPoint {
        guard p.x >= 0, p.y >= 0, p.x <= size.width, p.y <= size.height else { throw Fault.bounds }
        #if NEARVIEW_NATIVE_PEER
        if rotation == .zero {
            guard let point = try projectTouch(view: mobile, x: p.x, y: p.y) else { throw Fault.bounds }
            return try ContentPoint(x: point.x, y: point.y, generation: geometry.generation)
        }
        #endif
        let u = (p.x - frame.minX) / frame.width
        let v = (p.y - frame.minY) / frame.height
        guard (0...1).contains(u), (0...1).contains(v) else { throw Fault.bounds }
        let x: CGFloat
        let y: CGFloat
        switch rotation {
        case .zero: (x, y) = (u, v)
        case .clockwise: (x, y) = (v, 1 - u)
        case .half: (x, y) = (1 - u, 1 - v)
        case .counterclockwise: (x, y) = (1 - v, u)
        }
        return try ContentPoint(x: x, y: y, generation: geometry.generation)
    }
    public func local(_ point: ContentPoint) throws -> CGPoint {
        guard point.generation == geometry.generation else { throw Fault.stale }
        let x = point.x
        let y = point.y
        let u: Double
        let v: Double
        switch rotation {
        case .zero: (u, v) = (x, y)
        case .clockwise: (u, v) = (1 - y, x)
        case .half: (u, v) = (1 - x, 1 - y)
        case .counterclockwise: (u, v) = (y, 1 - x)
        }
        return CGPoint(x: frame.minX + u * frame.width, y: frame.minY + v * frame.height)
    }
    public func adjusted(factor: CGFloat, focus: CGPoint, translation: CGSize) throws -> Self {
        guard factor > 0, factor.isFinite, focus.x.isFinite, focus.y.isFinite else { throw Fault.bounds }
        #if NEARVIEW_NATIVE_PEER
        if rotation == .zero {
            let result = try adjustViewport(view: mobile, factor: factor, focusX: focus.x, focusY: focus.y,
                                            dx: translation.width, dy: translation.height)
            return try Self(size: size, geometry: geometry, zoom: result.scale,
                            pan: CGSize(width: result.panX, height: result.panY))
        }
        #endif
        let z = max(1, min(4, zoom * factor))
        let ratio = z / zoom
        let x = focus.x - size.width / 2
        let y = focus.y - size.height / 2
        let offset = CGSize(
            width: x - (x - pan.width) * ratio + translation.width,
            height: y - (y - pan.height) * ratio + translation.height)
        return try Self(size: size, geometry: geometry, rotation: rotation, zoom: z, pan: offset)
    }
}

/// Committed navigation in screen points. A rotation keeps magnification while
/// discarding the old screen's offset. A new source starts at aspect fit.
public struct ViewportState: Equatable {
    public private(set) var zoom: CGFloat = 1
    public private(set) var pan = CGSize.zero
    public init() {}
    public func resolve(size: CGSize, geometry: Geometry) throws -> Viewport {
        try Viewport(size: size, geometry: geometry, zoom: zoom, pan: pan)
    }
    public mutating func commit(_ next: Viewport) {
        zoom = next.zoom
        pan = next.pan
    }
    public mutating func recenter() { pan = .zero }
    public mutating func zoomIn() {
        let next = min(4, zoom + 1)
        // Keep the point at the center fixed, including after a pan.
        pan = CGSize(width: pan.width * next / zoom, height: pan.height * next / zoom)
        zoom = next
    }
}

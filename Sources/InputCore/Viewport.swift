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
    /// A presented transform may be outside gesture limits for native pixels
    /// or keyboard clearance. It is never clamped again during hit testing.
    fileprivate init(presented base: Viewport, zoom: CGFloat, pan: CGSize) {
        size = base.size
        rotation = base.rotation
        geometry = base.geometry
        fit = base.fit
        self.zoom = zoom
        self.pan = pan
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
            return presenting(result)
        }
        #endif
        guard translation.width.isFinite, translation.height.isFinite else { throw Fault.bounds }
        let z = factor == 1 ? zoom : max(1, min(4, zoom * factor))
        let ratio = z / zoom
        let x = focus.x - size.width / 2
        let y = focus.y - size.height / 2
        let offset = CGSize(
            width: x - (x - pan.width) * ratio + translation.width,
            height: y - (y - pan.height) * ratio + translation.height)
        guard offset.width.isFinite, offset.height.isFinite else { throw Fault.bounds }
        let limitX = max(0, (fit.width * z - size.width) / 2)
        let limitY = max(0, (fit.height * z - size.height) / 2)
        return Self(presented: self, zoom: z, pan: CGSize(
            width: min(limitX, max(-limitX, offset.width)), height: min(limitY, max(-limitY, offset.height))))
    }
}

public enum PhoneFit: String, CaseIterable, Sendable {
    case fit = "Fit", readable = "Readable", actual = "1×"
    public static func initial(for size: CGSize, tablet: Bool = false) -> Self {
        #if NEARVIEW_NATIVE_PEER
        return initialViewportMode(width: size.width, height: size.height, tablet: tablet) == .readable ? .readable : .fit
        #else
        return !tablet && (1..<600).contains(size.width) && size.height.isFinite && size.height > size.width
            ? .readable : .fit
        #endif
    }
    public var label: String { self == .actual ? "1:1" : rawValue }
    public var next: Self {
        switch self { case .readable: .fit; case .fit: .actual; case .actual: .readable }
    }
}

extension Viewport {
    #if NEARVIEW_NATIVE_PEER
    private func presenting(_ result: MobileFrame) -> Viewport {
        Viewport(presented: self, zoom: result.scale, pan: CGSize(width: result.panX, height: result.panY))
    }
    #endif

    public func selecting(_ mode: PhoneFit, density: CGFloat) throws -> Viewport {
        guard rotation == .zero, (0.5...8).contains(density) else { throw Fault.bounds }
        #if NEARVIEW_NATIVE_PEER
        let selected: ViewportMode = switch mode {
        case .fit: .fit
        case .readable: .readable
        case .actual: .actual
        }
        return presenting(try frameForMode(view: mobile, mode: selected, density: density))
        #else
        // Source-only builds without the optional native bridge.
        let scale: CGFloat = switch mode {
        case .fit: 1
        case .readable: size.width < size.height ? 2 : min(2.2, max(size.width / fit.width, size.height / fit.height))
        case .actual: CGFloat(geometry.width) / (density * fit.width)
        }
        return Viewport(presented: self, zoom: scale, pan: .zero)
        #endif
    }
    public func following(_ point: ContentPoint, edge: CGFloat = 0.18) throws -> Viewport {
        guard point.generation == geometry.generation, (0...0.45).contains(edge) else { throw Fault.bounds }
        #if NEARVIEW_NATIVE_PEER
        return presenting(try followCursor(view: mobile, unitX: point.x, unitY: point.y, edge: edge))
        #else
        guard zoom > 1 else { return self }
        let p = try local(point)
        func axis(_ current: Double, _ position: Double, _ span: Double, _ content: Double) -> Double {
            let limit = max(0, (content - span) / 2)
            let delta = min(span * (1 - edge), max(span * edge, position)) - position
            return min(limit, max(-limit, current + delta))
        }
        return Viewport(presented: self, zoom: zoom, pan: CGSize(
            width: axis(pan.width, p.x, size.width, frame.width), height: axis(pan.height, p.y, size.height, frame.height)))
        #endif
    }
    public func avoidingKeyboard(insetPixels: CGFloat, density: CGFloat, focus: ContentPoint) throws -> Viewport {
        guard focus.generation == geometry.generation, insetPixels.isFinite, insetPixels >= 0,
              (0.5...8).contains(density) else { throw Fault.bounds }
        #if NEARVIEW_NATIVE_PEER
        return presenting(try keyboardFrame(view: mobile, keyboardInsetPx: insetPixels,
                                             density: density, unitX: focus.x, unitY: focus.y))
        #else
        guard insetPixels > 0 else { return self }
        func axis(_ span: Double, _ full: Double, _ length: Double, _ unit: Double) -> Double {
            let slack = span - length
            let origin = min(max(0, slack), max(min(0, slack), span / 2 - unit * length))
            return origin - (full - length) / 2
        }
        let available = max(1, size.height - insetPixels / density)
        return Viewport(presented: self, zoom: zoom, pan: CGSize(
            width: axis(size.width, size.width, frame.width, focus.x),
            height: axis(available, size.height, frame.height, focus.y)))
        #endif
    }
    public func advancing(to target: CGSize, elapsedMS: Double, density: CGFloat, reduceMotion: Bool) throws -> Viewport {
        #if NEARVIEW_NATIVE_PEER
        return presenting(try stepPan(view: mobile, targetX: target.width, targetY: target.height,
                                        elapsedMs: elapsedMS, density: density, reduceMotion: reduceMotion))
        #else
        guard elapsedMS.isFinite, elapsedMS >= 0, target.width.isFinite, target.height.isFinite,
              (0.5...8).contains(density) else { throw Fault.bounds }
        let decay = reduceMotion ? 0 : exp(-elapsedMS / 45)
        func step(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let delta = (a - b) * decay
            return abs(delta) * density <= 0.5 ? b : b + delta
        }
        return Viewport(presented: self, zoom: zoom,
                        pan: CGSize(width: step(pan.width, target.width), height: step(pan.height, target.height)))
        #endif
    }
}

/// Storage is independent of chrome. Phone sessions choose a preset when the
/// actual window changes orientation or the host replaces the display.
public struct ViewportState: Equatable {
    public private(set) var zoom: CGFloat = 1
    public private(set) var pan = CGSize.zero
    public private(set) var mode: PhoneFit? = .fit
    public init() {}
    public func resolve(size: CGSize, geometry: Geometry) throws -> Viewport {
        let base = try Viewport(size: size, geometry: geometry)
        return Viewport(presented: base, zoom: zoom, pan: pan)
    }
    public mutating func select(_ preset: PhoneFit, in view: Viewport, density: CGFloat) {
        guard let next = try? view.selecting(preset, density: density) else { return }
        commit(next)
        mode = preset
    }
    /// Keep a chosen tablet mode during live resize. Recompute 1:1 at the
    /// new display density, and clamp a manual pan to the new projection.
    public mutating func resize(in view: Viewport, density: CGFloat, tablet: Bool, manual: Bool) {
        if !manual {
            select(.initial(for: view.size, tablet: tablet), in: view, density: density)
        } else if let mode {
            select(mode, in: view, density: density)
        } else if let clamped = try? view.adjusted(factor: 1, focus: .zero, translation: .zero) {
            commit(clamped)
        }
    }
    public mutating func commit(_ next: Viewport) {
        if zoom != next.zoom { mode = next.zoom == 1 ? .fit : nil }
        zoom = next.zoom
        pan = next.pan
    }
    public mutating func recenter() { pan = .zero }
    public mutating func zoomIn() {
        guard zoom < 4 else { return }
        mode = nil
        let next = min(4, zoom + 1)
        pan = CGSize(width: pan.width * next / zoom, height: pan.height * next / zoom)
        zoom = next
    }
}

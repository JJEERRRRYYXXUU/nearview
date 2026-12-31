import Foundation
import SharedProtocol

/// Display-clock admission, independent of UIKit's touch delivery rate.
/// An absolute point replaces its predecessor. Relative travel accumulates.
public struct PointerFrames {
    public enum Motion: Equatable { case absolute(ContentPoint), relative(CGPoint) }
    private var next: Motion?
    private var sent: UInt64?
    public init() {}
    public var pending: Bool { next != nil }
    public mutating func position(_ point: ContentPoint) { next = .absolute(point) }
    public mutating func move(_ delta: CGPoint) {
        guard delta.x.isFinite, delta.y.isFinite, delta != .zero else { return }
        var sum = delta
        if case .relative(let prior) = next {
            sum.x += prior.x
            sum.y += prior.y
        }
        next = sum == .zero ? nil : .relative(sum)
    }
    public mutating func take(at now: UInt64, fps: Int, edge: Bool = false) -> Motion? {
        guard let next else { return nil }
        let interval: UInt64 = fps > 60 ? 8_333_333 : 16_666_666
        if !edge, let sent, now >= sent, now - sent + 500_000 < interval { return nil }
        self.next = nil
        sent = now
        return next
    }
}

/// Normalized coordinates are independent of the current drawable and crop.
/// Only the selected display's logical size converts relative Mac points.
public struct TrackpadCursor {
    private var x = 0.5, y = 0.5
    private var target: CursorSample?
    private var width = 0, height = 0
    private var through: UInt32 = 0
    public let generation: UInt64
    public private(set) var visible = false
    public var correcting: Bool { target != nil }
    public init(generation: UInt64) { self.generation = generation }
    public mutating func move(_ delta: CGPoint, logicalWidth: Int, logicalHeight: Int) {
        guard delta.x.isFinite && delta.y.isFinite else { return }
        target = nil
        x = min(1, max(0, x + delta.x / Double(max(1, (width > 0 ? width : logicalWidth) - 1))))
        y = min(1, max(0, y + delta.y / Double(max(1, (height > 0 ? height : logicalHeight) - 1))))
        visible = true
    }
    public mutating func reconcile(_ sample: CursorSample, generation: UInt64, lastMove: UInt64, pending: Bool) {
        guard generation == self.generation, sample.through >= through else { return }
        width = sample.width
        height = sample.height
        through = sample.through
        guard !pending, UInt64(through) >= lastMove else { return }
        target = sample
        if !visible { step(reduceMotion: true) }
    }
    public mutating func step(reduceMotion: Bool = false) {
        guard let target else { return }
        if reduceMotion || max(abs(target.x - x) * Double(width), abs(target.y - y) * Double(height)) < 0.25 {
            x = target.x
            y = target.y
            self.target = nil
        } else {
            x += (target.x - x) * 0.42
            y += (target.y - y) * 0.42
        }
        visible = true
    }
    public var point: ContentPoint? {
        guard visible else { return nil }
        return try? ContentPoint(x: x, y: y, generation: generation)
    }
    /// The unit interval includes the last pixel on the right and bottom.
    /// Bring the ring just inside a screen edge, leaving the actual cursor,
    /// pointer payload and inverse hit test in precise desktop coordinates.
    public func marker(in viewport: Viewport, radius: CGFloat, following: Bool) -> CGPoint? {
        guard let p = local(in: viewport), radius.isFinite, radius >= 0 else { return nil }
        let size = viewport.size
        if !following && (p.x < -0.01 || p.y < -0.01 || p.x > size.width + 0.01 || p.y > size.height + 0.01) {
            return nil
        }
        let r = min(radius, size.width / 2, size.height / 2)
        return CGPoint(x: min(size.width - r, max(r, p.x)), y: min(size.height - r, max(r, p.y)))
    }
    public func local(in viewport: Viewport) -> CGPoint? {
        guard visible, viewport.geometry.generation == generation,
              let point = try? ContentPoint(x: x, y: y, generation: generation) else { return nil }
        return try? viewport.local(point)
    }
}

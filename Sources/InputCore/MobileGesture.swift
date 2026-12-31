import Foundation
import CoreGraphics

/// A change in contact count cannot turn a pan into a click or leave a
/// delayed finger-up owning a drag. Timestamps are monotonic seconds.
public struct MobileGesture {
    public enum Mode { case inspect, touch, trackpad }
    public enum Action: Equatable {
        case pan(factor: Double, focus: CGPoint, offset: CGSize)
        case absolute(CGPoint)
        case move(CGPoint, milliseconds: Double)
        case scroll(CGPoint)
        case click(CGPoint, secondary: Bool)
        case drag(Bool)
        case toggleKeyboard
    }
    private var fingers = 0
    private var firstDown = 0.0
    private var chord: [CGPoint] = []
    private var zoomed = false
    private var mode = Mode.inspect
    private var start = CGPoint.zero, previous = CGPoint.zero
    private var lastTap: (CGPoint, Double)?
    private var began = 0.0, last = 0.0, originalSpan = 0.0, span = 0.0
    private var moved = false, pinching = false, drag = false, candidate = false
    public init() {}
    private func distance(_ p: CGPoint, _ q: CGPoint) -> Double { hypot(p.x - q.x, p.y - q.y) }
    private func center(_ points: [CGPoint]) -> CGPoint {
        if points.count == 1 { return points[0] }
        return CGPoint(x: (points[0].x + points[1].x) / 2, y: (points[0].y + points[1].y) / 2)
    }
    public mutating func begin(_ points: [CGPoint], time: Double, mode: Mode, zoomed: Bool = false) -> [Action] {
        guard (1...3).contains(points.count), !drag, !moved else { return cancel() }
        if fingers == 0 { firstDown = time }
        if points.count == 3 {
            guard mode != .inspect, time >= firstDown, time - firstDown <= 0.22 else { return cancel() }
            chord = points
        }
        self.mode = mode
        self.zoomed = zoomed
        fingers = points.count
        began = time
        last = time
        start = center(points)
        previous = start
        span = fingers == 2 ? distance(points[0], points[1]) : 0
        originalSpan = span
        if fingers == 1, mode == .trackpad, let (p, t) = lastTap {
            candidate = time >= t && time - t <= 0.32 && distance(p, start) <= 28
        } else { candidate = false }
        lastTap = nil
        return []
    }
    public mutating func move(_ points: [CGPoint], time: Double) -> [Action] {
        guard fingers > 0, points.count == fingers else { return [] }
        if fingers == 3 {
            // UITouch sets have no iteration order. Match distinct contacts,
            // including at lift, so a swipe or pinch cannot become a toggle.
            let stayed = chord.indices.contains { i in
                let j = (i + 1) % 3, k = (i + 2) % 3
                return distance(chord[i], points[0]) <= 10 &&
                    ((distance(chord[j], points[1]) <= 10 && distance(chord[k], points[2]) <= 10) ||
                     (distance(chord[k], points[1]) <= 10 && distance(chord[j], points[2]) <= 10))
            }
            if !stayed { moved = true }
            return []
        }
        let p = center(points)
        let currentSpan = fingers == 2 ? distance(points[0], points[1]) : 0
        if abs(currentSpan - originalSpan) > 4 { pinching = true }
        guard moved || pinching || distance(p, start) >= 3 else { return [] }
        var actions = [Action]()
        if !moved && candidate {
            drag = true
            actions.append(.drag(true))
        }
        moved = true
        let delta = CGPoint(x: p.x - previous.x, y: p.y - previous.y)
        if mode == .inspect || (fingers == 2 && (mode == .touch || pinching || zoomed)) {
            let factor = pinching && span > 0 && currentSpan > 0 ? currentSpan / span : 1
            actions.append(.pan(factor: factor, focus: previous, offset: CGSize(width: delta.x, height: delta.y)))
        } else if fingers == 2 {
            actions.append(.scroll(delta))
        } else if mode == .touch {
            actions.append(.absolute(p))
        } else {
            actions.append(.move(delta, milliseconds: max(1, (time - last) * 1000)))
        }
        last = time
        previous = p
        span = currentSpan
        return actions
    }
    public mutating func end(time: Double, includeInspectionTaps: Bool = false) -> [Action] {
        guard fingers > 0 else { return [] }
        if fingers == 3 {
            let toggle = !moved && time >= began && time - firstDown <= 0.4
            _ = cancel()
            return toggle ? [.toggleKeyboard] : []
        }
        let tap = !moved && time - began < 0.45 && (mode != .inspect || includeInspectionTaps)
        let point = start, secondary = fingers == 2
        let release = cancel()
        if tap && !secondary { lastTap = (point, time) }
        return tap ? [.click(point, secondary: secondary)] : release
    }
    public mutating func cancel() -> [Action] {
        let held = drag
        self = Self()
        return held ? [.drag(false)] : []
    }
}

/// Measured in the same window coordinates as the projected cursor. Restoring
/// at the edge pins the controls until the cursor exits their actual bounds.
public struct DockProximity {
    public private(set) var dimmed = false
    private var restored = false
    public init() {}
    public mutating func update(cursor: CGPoint?, frame: CGRect, enabled: Bool) {
        guard enabled, let cursor, cursor.x.isFinite, cursor.y.isFinite,
              !frame.isEmpty, !frame.isInfinite, frame.contains(cursor) else {
            dimmed = false
            restored = false
            return
        }
        dimmed = !restored
    }
    public mutating func restore() {
        if dimmed {
            restored = true
            dimmed = false
        }
    }
}

import CoreGraphics
import Foundation
import SharedProtocol
#if NEARVIEW_NATIVE_PEER
import NearviewCore
#endif

extension Viewport {
    #if NEARVIEW_NATIVE_PEER
    var mobile: MobileViewport {
        MobileViewport(width: size.width, height: size.height,
                       videoWidth: Double(geometry.width), videoHeight: Double(geometry.height),
                       scale: zoom, panX: pan.width, panY: pan.height)
    }
    #endif

    public func trackpad(_ delta: CGPoint, elapsedMS: Double, logicalWidth: Int, sensitivity: Double = 1) throws -> CGPoint {
        #if NEARVIEW_NATIVE_PEER
        let offset = try trackpadDelta(view: mobile, dx: delta.x, dy: delta.y, elapsedMs: elapsedMS,
                                       sensitivity: sensitivity, logicalWidth: Double(logicalWidth))
        return CGPoint(x: offset.x, y: offset.y)
        #else
        // Mirrors the linked core for source-only fixtures.
        guard elapsedMS.isFinite, elapsedMS > 0, (1...16384).contains(logicalWidth),
              delta.x.isFinite, delta.y.isFinite, (0.1...5).contains(sensitivity) else { throw Fault.bounds }
        let speed = hypot(delta.x, delta.y) / max(1, elapsedMS)
        let gain = (1 + 0.35 * min(speed, 2)) * sensitivity * Double(logicalWidth) / frame.width
        guard abs(delta.x * gain) <= 16384, abs(delta.y * gain) <= 16384 else { throw Fault.bounds }
        return CGPoint(x: delta.x * gain, y: delta.y * gain)
        #endif
    }
}

/// The native Rust ledger tracks every held edge, including shared ownership
/// by the physical and sticky modifier controls. A fresh grant starts empty.
public final class MobileHeld {
    #if NEARVIEW_NATIVE_PEER
    private let native = MobileLedger()
    #else
    private var held = [Int32]()
    #endif
    public init() {}
    public func change(_ code: Int32, down: Bool) -> Bool {
        #if NEARVIEW_NATIVE_PEER
        return native.transition(code: code, down: down)
        #else
        guard (-3 ... -1).contains(code) || UInt16(exactly: code).map(RemoteAction.validUSB) == true,
              held.contains(code) != down, !down || held.count < 32 else { return false }
        if down { held.append(code) } else { held.removeAll { $0 == code } }
        return true
        #endif
    }
    public func release() -> [RemoteAction] {
        #if NEARVIEW_NATIVE_PEER
        let codes = native.releaseAll()
        #else
        let codes = Array(held.reversed())
        held.removeAll()
        #endif
        return codes.map { code in
            if code < 0, let button = ButtonID(rawValue: UInt8(-code)) { return .button(button, false) }
            return .key(UInt16(code), false)
        }
    }
}

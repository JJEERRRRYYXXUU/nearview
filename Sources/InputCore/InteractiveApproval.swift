import SharedProtocol
#if NEARVIEW_NATIVE_PEER
import NearviewCore
#endif

/// One instance per local Start. No viewer message can create or persist it.
/// The owner of the authenticated listener supplies the canonical pin.
public final class InteractiveApproval: @unchecked Sendable {
    #if NEARVIEW_NATIVE_PEER
    private let lease = ArmedApproval()
    #else
    // Source-only Mac builds use the same state transitions without Rust.
    private let state = Locked((binding: Optional<(UInt64, String)>.none, ended: false, paused: false))
    private func pin(_ peer: String) -> String? {
        let compact = peer.filter { !$0.isWhitespace && $0 != "-" }
        guard compact.utf8.count == 32, compact.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return compact.uppercased()
    }
    #endif
    public init() {}
    @discardableResult public func remember(_ generation: UInt64, peer: String) -> Bool {
        #if NEARVIEW_NATIVE_PEER
        return lease.remember(generation: generation, peer: peer)
        #else
        return state.withLock { s in
            guard generation != 0, !s.ended, let peer = pin(peer) else { return false }
            s.binding = (generation, peer)
            s.paused = false
            return true
        }
        #endif
    }
    public func permits(_ generation: UInt64, peer: String) -> Bool {
        #if NEARVIEW_NATIVE_PEER
        return lease.permits(generation: generation, peer: peer)
        #else
        return state.withLock { s in
            if s.binding?.0 != generation || s.binding?.1 != pin(peer) { s.binding = nil; s.paused = false }
            return s.binding != nil
        }
        #endif
    }
    @discardableResult public func setPaused(_ paused: Bool, generation: UInt64, peer: String) -> Bool {
        #if NEARVIEW_NATIVE_PEER
        return lease.setPaused(generation: generation, peer: peer, paused: paused)
        #else
        return state.withLock { s in
            guard s.binding?.0 == generation, s.binding?.1 == pin(peer) else {
                s.binding = nil; s.paused = false
                return false
            }
            s.paused = paused
            return true
        }
        #endif
    }
    public var paused: Bool {
        #if NEARVIEW_NATIVE_PEER
        return lease.paused()
        #else
        return state.snapshot.paused
        #endif
    }
    public func forget() {
        #if NEARVIEW_NATIVE_PEER
        lease.forget()
        #else
        state.withLock { $0.binding = nil; $0.paused = false }
        #endif
    }
    public func finish() {
        #if NEARVIEW_NATIVE_PEER
        lease.finish()
        #else
        state.withLock { $0.ended = true; $0.binding = nil; $0.paused = false }
        #endif
    }
}

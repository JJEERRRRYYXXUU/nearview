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
    private let state = Locked((binding: Optional<(UInt64, String)>.none, ended: false))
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
            return true
        }
        #endif
    }
    public func permits(_ generation: UInt64, peer: String) -> Bool {
        #if NEARVIEW_NATIVE_PEER
        return lease.permits(generation: generation, peer: peer)
        #else
        return state.withLock { s in
            if s.binding?.0 != generation || s.binding?.1 != pin(peer) { s.binding = nil }
            return s.binding != nil
        }
        #endif
    }
    public func forget() {
        #if NEARVIEW_NATIVE_PEER
        lease.forget()
        #else
        state.withLock { $0.binding = nil }
        #endif
    }
    public func finish() {
        #if NEARVIEW_NATIVE_PEER
        lease.finish()
        #else
        state.withLock { $0.ended = true; $0.binding = nil }
        #endif
    }
}

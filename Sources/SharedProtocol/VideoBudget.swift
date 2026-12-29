import Foundation

/// All bitrates are decimal kb/s. Byte buckets reserve 80 bytes inside a
/// 1280-byte tunnel MTU. QUIC owns packetization, retransmission and pacing.
public struct WANBudget: Equatable, Sendable {
    public static let payload = 1200
    public static let floorKbps = 1200, initialKbps = 4800, ceilingKbps = 14_000
    public let kbps: Int
    public init(kbps: Int) { self.kbps = min(Self.ceilingKbps, max(Self.floorKbps, kbps)) }
    /// 100 ms at 120% of the moving target, rounded down to whole payloads.
    public var windowBytes: Int { kbps * 15 / Self.payload * Self.payload }
    /// An intra picture may need several frame periods. Never reserve an
    /// entire large send queue for an IDR, even on fast paths.
    public var pictureBytes: Int { min(windowBytes, 80 * Self.payload) }
    /// A single paced IDR may exceed the multi-picture limit, but must fly
    /// alone. Reserve five extra payloads for ordinary frame size variation.
    public func admits(bytes: Int, outstanding: Int) -> Bool {
        guard bytes > 0, bytes <= pictureBytes, outstanding >= 0 else { return false }
        return outstanding == 0 || outstanding <= 45 * Self.payload - bytes
    }
    /// At most 20 ms of target delivery and never more than 14 payloads.
    public var refinementBytes: Int { min(14, kbps * 20 / (8 * Self.payload)) * Self.payload }
    /// One small write quantum. The encoder may produce a whole window at once.
    public var quantum: Int { min(7, max(1, kbps * 6 / (8 * Self.payload))) * Self.payload }
    public func durationNS(bytes: Int) -> UInt64 {
        UInt64(min(8 * 1024 * 1024, max(0, bytes))) * 8_000_000 / UInt64(kbps)
    }
}

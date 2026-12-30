import Foundation

/// All bitrates are decimal kb/s. Byte buckets reserve 80 bytes inside a
/// 1280-byte tunnel MTU. QUIC owns packetization, retransmission and pacing.
public struct WANBudget: Equatable, Sendable {
    public static let payload = 1200
    public static let floorKbps = 1200, initialKbps = 7000, ceilingKbps = 20_000
    public let kbps: Int
    public init(kbps: Int) { self.kbps = min(Self.ceilingKbps, max(Self.floorKbps, kbps)) }
    /// 100 ms at 120% of the moving target, rounded down to whole payloads.
    public var windowBytes: Int { kbps * 15 / Self.payload * Self.payload }
    /// The lowest H.264 quantizer budget may still require 40 payloads.
    /// Only an isolated sync may exceed the window, paced at the actual rate.
    public var pictureBytes: Int { min(max(windowBytes, 40 * Self.payload), 160 * Self.payload) }
    /// At most 64 ms of video in flight on faster paths.
    public var flightBytes: Int { max(40 * Self.payload, kbps * 8) }
    /// A single paced IDR may exceed the multi-picture limit, but must fly
    /// alone. Reserve five extra payloads for ordinary frame size variation.
    public func admits(bytes: Int, outstanding: Int) -> Bool {
        guard bytes > 0, bytes <= pictureBytes, outstanding >= 0 else { return false }
        return outstanding == 0 || outstanding <= flightBytes + 5 * Self.payload - bytes
    }
    /// One paced residual. At low rates reserve up to 15 payloads within the empty window.
    public var refinementBytes: Int { max(15, min(80, kbps * 60 / (8 * Self.payload))) * Self.payload }
    /// One small write quantum. The encoder may produce a whole window at once.
    public var quantum: Int { min(7, max(1, kbps * 6 / (8 * Self.payload))) * Self.payload }
    public func durationNS(bytes: Int) -> UInt64 {
        UInt64(min(8 * 1024 * 1024, max(0, bytes))) * 8_000_000 / UInt64(kbps)
    }
}

import Foundation
import SharedProtocol

public enum DeliveryMode: String, CaseIterable, Codable {
    case reliable, deadline
    /// Application-level admission before QUIC takes ownership. Previously submitted stream bytes cannot be skipped.
    public func admits(ageNS: UInt64, budgetNS: UInt64 = 20_000_000) -> Bool { self == .reliable || ageNS <= budgetNS }
}

/// Tracks coded sequence separately from the source ID. Skipping a raw capture is harmless.
/// Losing an encoded dependency poisons the prediction chain until a verified IDR arrives.
public struct Continuity {
    public enum Decision: Equatable { case decode, skip, requestIDR }
    private var last: UInt64 = 0, lastRequest: UInt64?
    public private(set) var waiting = true
    public let throttle: UInt64
    public init(throttle: UInt64 = 250_000_000) { self.throttle = throttle }
    public mutating func invalidate() { waiting = true }
    public mutating func request(now: UInt64) -> Decision {
        waiting = true
        if let t = lastRequest, now < t || now - t < throttle { return .skip }
        lastRequest = now
        return .requestIDR
    }
    public mutating func receive(sequence: UInt64, sync: Bool, now: UInt64) -> Decision {
        guard sequence > last else { return .skip }
        if sequence - last != 1 { waiting = true }
        last = sequence
        if sync { waiting = false }
        return waiting ? request(now: now) : .decode
    }
}

/// Serialize adjacent unsent motion updates. Reliable transitions are ordering barriers.
/// Slots stay charged through Network.framework's contentProcessed callback.
public struct OutboundMessages {
    public struct Item {
        public let packet: Packet
        public let budget: WANBudget?
        public let completion: (() -> Void)?
        public var size: Int { Packet.header + packet.body.count }
    }
    public enum Admission { case schedule, queued, merged, full }
    private var waiting = [Item]()
    public private(set) var bytes = 0, count = 0
    public var queued: Int { waiting.count }
    public init() {}
    public mutating func enqueue(_ packet: Packet, budget: WANBudget? = nil, completion: (() -> Void)? = nil)
        -> Admission
    {
        let item = Item(packet: packet, budget: budget, completion: completion)
        if let previous = waiting.last, completion == nil, previous.completion == nil,
            packet.canReplaceMotion(previous.packet)
        {
            waiting[waiting.count - 1] = item
            return .merged
        }
        guard count < 80, bytes + item.size <= 8 * 1024 * 1024 else { return .full }
        bytes += item.size
        count += 1
        waiting.append(item)
        return waiting.count == 1 ? .schedule : .queued
    }
    public mutating func next() -> Item? {
        waiting.isEmpty ? nil : waiting.removeFirst()
    }
    public mutating func completed(bytes n: Int) {
        precondition(n > 0 && count > waiting.count && n <= bytes)
        count -= 1
        bytes -= n
    }
    public mutating func discardWaiting() {
        for item in waiting { bytes -= item.size }
        count -= waiting.count
        waiting.removeAll()
    }
}

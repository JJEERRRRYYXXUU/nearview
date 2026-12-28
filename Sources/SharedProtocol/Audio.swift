import Foundation

/// audio_opus_v1 carries exactly 10 ms of stereo at 48 kHz per access unit.
public struct OpusPacket: Equatable, Sendable {
    public static let rate = 48_000, frames = 480, channels = 2, maximumBytes = 1275
    public static let durationNS: UInt64 = 10_000_000
    public let sequence: UInt64, timestamp: UInt64, data: Data
    public init(sequence: UInt64, timestamp: UInt64, data: Data) throws {
        guard sequence > 0, timestamp > 0, (1...Self.maximumBytes).contains(data.count) else { throw Fault.bounds }
        self.sequence = sequence
        self.timestamp = timestamp
        self.data = data
    }
    public init(_ packet: Packet) throws {
        guard packet.kind == .opus else { throw Fault.format }
        var r = Reader(packet.body)
        let timestamp = try r.read(UInt64.self)
        try self.init(sequence: packet.id, timestamp: timestamp, data: r.take(r.left))
    }
    public func packet(session: UInt64) throws -> Packet {
        try Packet(.opus, session: session, id: sequence, body: words(timestamp) + data)
    }
}

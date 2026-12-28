import Foundation

/// The only telemetry exchanged by two current Mac endpoints. No report text,
/// machine information, permissions or input values are representable here.
public enum CaptureKind: UInt8, Sendable {
    case unknown, window, display, windowBGRA, displayBGRA
}
public enum DisplayMode: UInt8, Sendable {
    case unknown, off, on, sampleBuffer
    public var metal: Bool { self == .on || self == .off }
}

extension Bytes {
    fileprivate mutating func hardware(_ value: Bool?) { u8(value.map { $0 ? 2 : 1 } ?? 0) }
}
extension Reader {
    fileprivate mutating func hardware() throws -> Bool? {
        switch try read(UInt8.self) {
        case 0: return nil
        case 1: return false
        case 2: return true
        default: throw Fault.bounds
        }
    }
}

public struct HostCounters: Equatable, Sendable {
    public internal(set) var captured: UInt32 = 0, encoded: UInt32 = 0, dropped: UInt32 = 0, cleanups: UInt32 = 0
    public internal(set) var hardware: Bool?
    public internal(set) var capture = CaptureKind.unknown
    init() {}
    public var wire: Data {
        var b = Bytes()
        b.put(captured)
        b.put(encoded)
        b.put(dropped)
        b.put(cleanups)
        b.hardware(hardware)
        b.u8(capture.rawValue)
        return b.data
    }
    public init(reading r: inout Reader) throws {
        captured = try r.read(UInt32.self)
        encoded = try r.read(UInt32.self)
        dropped = try r.read(UInt32.self)
        cleanups = try r.read(UInt32.self)
        hardware = try r.hardware()
        guard let kind = try CaptureKind(rawValue: r.read(UInt8.self)), encoded <= captured else { throw Fault.bounds }
        capture = kind
        try r.end()
    }
}

public struct ViewerCounters: Equatable, Sendable {
    public internal(set) var decoded: UInt32 = 0, presented: UInt32 = 0, dropped: UInt32 = 0
    public internal(set) var rttUS: UInt32?
    public internal(set) var hardware: Bool?
    public internal(set) var display = DisplayMode.unknown
    init() {}
    public var wire: Data {
        var b = Bytes()
        b.put(decoded)
        b.put(presented)
        b.put(dropped)
        b.put(rttUS ?? UInt32.max)
        b.hardware(hardware)
        b.u8(display.rawValue)
        return b.data
    }
    public init(reading r: inout Reader) throws {
        decoded = try r.read(UInt32.self)
        presented = try r.read(UInt32.self)
        dropped = try r.read(UInt32.self)
        let us = try r.read(UInt32.self)
        guard us == UInt32.max || us <= 30_000_000 else { throw Fault.bounds }
        rttUS = us == UInt32.max ? nil : us
        hardware = try r.hardware()
        guard let mode = try DisplayMode(rawValue: r.read(UInt8.self)), presented <= decoded,
            mode.metal || presented == 0
        else { throw Fault.bounds }
        display = mode
        try r.end()
    }
}

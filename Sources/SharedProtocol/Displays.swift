import Foundation

/// Protocol identifiers are scoped to a live inventory. Labels are derived
/// locally so a device name or serial can never appear in the payload.
public struct DisplayInfo: Equatable, Sendable, Identifiable {
    public let id: UInt32
    public let pixelWidth, pixelHeight, logicalWidth, logicalHeight: Int
    let scaleMilli: UInt16
    public var scaleFactor: Double { Double(scaleMilli) / 1000 }
    public let isPrimary, isActive, isBuiltIn: Bool

    public init(
        id: UInt32, pixelWidth: Int, pixelHeight: Int, logicalWidth: Int, logicalHeight: Int,
        scaleFactor: Double, isPrimary: Bool, isActive: Bool, isBuiltIn: Bool
    ) throws {
        let size = try DisplaySwitched(id: id, width: pixelWidth, height: pixelHeight, scaleFactor: scaleFactor)
        guard (1...16384).contains(logicalWidth), (1...16384).contains(logicalHeight) else { throw Fault.bounds }
        self.id = id
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        scaleMilli = size.scaleMilli
        self.isPrimary = isPrimary
        self.isActive = isActive
        self.isBuiltIn = isBuiltIn
    }
}

public struct DisplayInventory: Equatable, Sendable {
    public let displays: [DisplayInfo]
    public let active: DisplayInfo
    public var primary: DisplayInfo { displays.first(where: \.isPrimary)! }
    public init(displays: [DisplayInfo]) throws {
        guard (1...32).contains(displays.count), Set(displays.map(\.id)).count == displays.count,
            displays.filter(\.isPrimary).count == 1, displays.filter(\.isActive).count == 1,
            let active = displays.first(where: \.isActive)
        else { throw Fault.malformed }
        self.displays = displays
        self.active = active
    }
    public func label(for display: DisplayInfo) -> String {
        guard let index = displays.firstIndex(where: { $0.id == display.id }) else { return "Display" }
        return display.isBuiltIn
            ? String(localized: "Display \(index + 1) (Built-in)") : String(localized: "Display \(index + 1)")
    }
    public func permits(_ id: UInt32) -> Bool { displays.contains { $0.id == id && !$0.isActive } }

    public var wire: Data {
        var b = Bytes()
        b.u8(UInt8(displays.count))
        for d in displays {
            b.put(d.id)
            for n in [d.pixelWidth, d.pixelHeight, d.logicalWidth, d.logicalHeight] { b.put(UInt16(n)) }
            b.put(d.scaleMilli)
            b.u8((d.isPrimary ? 1 : 0) | (d.isActive ? 2 : 0) | (d.isBuiltIn ? 4 : 0))
        }
        return b.data
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        let count = Int(try r.read(UInt8.self))
        guard (1...32).contains(count), r.left == count * 15 else { throw Fault.bounds }
        var list = [DisplayInfo]()
        for _ in 0..<count {
            let id = try r.read(UInt32.self)
            let w = try r.read(UInt16.self), h = try r.read(UInt16.self)
            let lw = try r.read(UInt16.self), lh = try r.read(UInt16.self)
            let scale = try r.read(UInt16.self), flags = try r.read(UInt8.self)
            guard flags <= 7 else { throw Fault.malformed }
            list.append(try DisplayInfo(
                id: id, pixelWidth: Int(w), pixelHeight: Int(h), logicalWidth: Int(lw), logicalHeight: Int(lh),
                scaleFactor: Double(scale) / 1000, isPrimary: flags & 1 != 0, isActive: flags & 2 != 0,
                isBuiltIn: flags & 4 != 0))
        }
        try self.init(displays: list)
    }
}

public struct SelectDisplay: Equatable, Sendable {
    public let id: UInt32
    public init(id: UInt32) throws {
        guard id != 0 else { throw Fault.bounds }
        self.id = id
    }
    public var wire: Data {
        var b = Bytes()
        b.put(id)
        return b.data
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        try self.init(id: r.read(UInt32.self))
        try r.end()
    }
}

public struct DisplaySwitched: Equatable, Sendable {
    public let id: UInt32, width: Int, height: Int
    let scaleMilli: UInt16
    public var scaleFactor: Double { Double(scaleMilli) / 1000 }
    public init(id: UInt32, width: Int, height: Int, scaleFactor: Double) throws {
        guard id != 0, (1...16384).contains(width), (1...16384).contains(height),
            (0.25...8).contains(scaleFactor) else { throw Fault.bounds }
        self.id = id
        self.width = width
        self.height = height
        scaleMilli = UInt16((scaleFactor * 1000).rounded())
    }
    public var wire: Data {
        var b = Bytes()
        b.put(id)
        b.put(UInt16(width))
        b.put(UInt16(height))
        b.put(scaleMilli)
        return b.data
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        try self.init(id: r.read(UInt32.self), width: Int(r.read(UInt16.self)), height: Int(r.read(UInt16.self)),
                      scaleFactor: Double(r.read(UInt16.self)) / 1000)
        try r.end()
    }
}

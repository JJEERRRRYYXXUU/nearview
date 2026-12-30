import Foundation

public enum ViewingQuality: UInt8, CaseIterable, Sendable {
    case sharpText = 1, balanced, dataSaver

    public var label: String {
        switch self {
        case .sharpText: return "Sharp Text"
        case .balanced: return "Balanced"
        case .dataSaver: return "Data Saver"
        }
    }
    public var ceilingMbps: Int {
        switch self {
        case .sharpText: return 20
        case .balanced: return 10
        case .dataSaver: return 6
        }
    }
    var maximum: (long: Int, short: Int) {
        switch self {
        case .sharpText: return (2560, 1600)
        case .balanced: return (1920, 1080)
        case .dataSaver: return (1280, 720)
        }
    }
}

/// Native source and encoded sizes are pixels. Never infer a backing
/// resolution from the dimensions of the viewer or from a WAN bitrate.
public struct PixelSize: Equatable, Sendable {
    public let width, height: Int
    public var label: String { "\(width)×\(height)" }
    public init(_ width: Int, _ height: Int) throws {
        guard (64...16384).contains(width), (64...16384).contains(height) else { throw Fault.bounds }
        self.width = width
        self.height = height
    }
    public static func validVideo(_ width: Int, _ height: Int) -> Bool {
        min(width, height) >= 64 && min(width, height) <= 1600 && max(width, height) <= 2560
            && width.isMultiple(of: 2) && height.isMultiple(of: 2)
    }
    /// Older viewers have fixed landscape bounds, even for portrait sources.
    /// Scale in one pass and align the smaller axis to an even chroma sample.
    public func fitted(_ quality: ViewingQuality?) throws -> Self {
        let limits = (quality ?? .balanced).maximum
        let portrait = quality != nil && height > width
        let w = portrait ? limits.short : limits.long
        let h = portrait ? limits.long : limits.short
        let scale = min(1, Double(w) / Double(width), Double(h) / Double(height))
        func even(_ dimension: Int) -> Int {
            min(dimension / 2, Int((Double(dimension) * scale / 2).rounded())) * 2
        }
        return try Self(even(width), even(height))
    }
    public func spec(like base: VideoSpec, quality: ViewingQuality?) throws -> VideoSpec {
        let size = try fitted(quality)
        return try VideoSpec(width: size.width, height: size.height, fps: base.fps,
                             mbps: min(base.mbps, quality?.ceilingMbps ?? base.mbps),
                             preset: base.preset, fullRange: base.fullRange)
    }
}

extension ViewingQuality {
    // A valid v2 viewer statistics packet is harmless on earlier hosts. Its
    // otherwise opaque ID opts in without expanding the frozen Hello bitset.
    private static let offerBase: UInt64 = 0x4e56_5155_414c_0100
    public var offerID: UInt64 { Self.offerBase | UInt64(rawValue) }
    public init?(offer: UInt64) {
        guard offer & ~0xff == Self.offerBase else { return nil }
        self.init(rawValue: UInt8(truncatingIfNeeded: offer))
    }
}

extension Capabilities {
    public var allowsQualityOffer: Bool { contains([.sessionStateV1, .staticTextRefineV1]) }
}

public enum DetailState: UInt8, Sendable {
    case off, pending, deferred, refined, skipped
    public var label: String {
        switch self {
        case .off: return "Refinement off"
        case .pending: return "Waiting for stillness"
        case .deferred: return "Refinement delayed"
        case .refined: return "Text refined"
        case .skipped: return "Refinement skipped"
        }
    }
}

/// Host-selected geometry and rate ceiling. The stream's opaque generation
/// travels in the packet header and is never copied into a report.
public struct QualityStatus: Sendable, Equatable {
    public let preset: ViewingQuality
    public let capture, coded: PixelSize
    public let ceilingMbps: Int
    public var detail: DetailState

    public init(preset: ViewingQuality, capture: PixelSize, coded: PixelSize,
                ceilingMbps: Int, detail: DetailState) throws {
        guard try capture.fitted(preset) == coded, VideoSpec.ladder.contains(ceilingMbps),
            ceilingMbps <= preset.ceilingMbps, (preset == .dataSaver) == (detail == .off)
        else { throw Fault.format }
        self.preset = preset
        self.capture = capture
        self.coded = coded
        self.ceilingMbps = ceilingMbps
        self.detail = detail
    }
    public var wire: Data {
        var out = Bytes()
        out.u8(preset.rawValue)
        for n in [capture.width, capture.height, coded.width, coded.height] { out.put(UInt16(n)) }
        out.u8(UInt8(ceilingMbps))
        out.u8(detail.rawValue)
        return out.data
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        guard let quality = try ViewingQuality(rawValue: r.read(UInt8.self)) else { throw Fault.malformed }
        let capture = try PixelSize(Int(r.read(UInt16.self)), Int(r.read(UInt16.self)))
        let coded = try PixelSize(Int(r.read(UInt16.self)), Int(r.read(UInt16.self)))
        let limit = try Int(r.read(UInt8.self))
        guard let detail = try DetailState(rawValue: r.read(UInt8.self)) else { throw Fault.malformed }
        try r.end()
        try self.init(preset: quality, capture: capture, coded: coded, ceilingMbps: limit, detail: detail)
    }
    /// Receive-only compatibility with older v0.4 senders. Accept only this
    /// exact alternate fit, keeping the original geometry and pointer mapping.
    public var motionSize: PixelSize? {
        guard preset != .dataSaver, let size = try? coded.fitted(preset == .sharpText ? .balanced : .dataSaver),
              size != coded else { return nil }
        return size
    }
    public var resolutionReading: String { resolutionReading(nil) }
    public func resolutionReading(_ active: VideoSpec?) -> String {
        let actual = active.map { "\($0.width)×\($0.height)" } ?? coded.label
        return "Capture \(capture.label) · Decode \(actual)"
    }
    public var detailReading: String { "\(preset.label) · \(detail.label)" }
}

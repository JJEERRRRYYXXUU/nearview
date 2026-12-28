import Foundation

public struct VideoConfig: Equatable {
    public let spec: VideoSpec
    public let parameterSets: [Data]
    public init(spec: VideoSpec, parameterSets: [Data]) throws {
        let expected = spec.preset.hevc ? [32, 33, 34] : [7, 8]
        guard parameterSets.count == expected.count else { throw Fault.format }
        for (set, tag) in zip(parameterSets, expected) {
            guard (3...4096).contains(set.count), let byte = set.first, byte & 128 == 0,
                Int(spec.preset.hevc ? ((byte >> 1) & 63) : (byte & 31)) == tag
            else { throw Fault.format }
        }
        if !spec.preset.hevc {
            let sps = Array(parameterSets[0].prefix(4))
            guard sps.count == 4, [66, 77, 100].contains(sps[1]), sps[3] <= 52 else { throw Fault.format }
            let blocks = ((spec.width + 15) / 16) * ((spec.height + 15) / 16)
            if blocks * spec.fps > 245760 || blocks > 8192 {
                guard sps[3] >= 42 else { throw Fault.format }
            }
        }
        self.spec = spec
        self.parameterSets = parameterSets
    }
    public var level: Int? { spec.preset.hevc ? nil : Int(parameterSets[0].dropFirst(3).first!) }
}

public struct AccessUnit {
    public static let maxSize = 4 * 1024 * 1024
    public let id: UInt64
    public let sync: Bool
    public let bytes: Data
    public init(id: UInt64, sync: Bool, bytes: Data, hevc: Bool) throws {
        guard id > 0, id < UInt64(Int64.max), (5...Self.maxSize).contains(bytes.count) else { throw Fault.bounds }
        var offset = bytes.startIndex
        var count = 0
        var idr = false
        var vcl = false
        while offset < bytes.endIndex {
            count += 1
            guard count <= 1024, bytes.endIndex - offset >= 5 else { throw Fault.malformed }
            var length = 0
            for i in 0..<4 { length = (length << 8) | Int(bytes[offset + i]) }
            offset += 4
            guard length >= (hevc ? 2 : 1), length <= bytes.endIndex - offset, bytes[offset] & 128 == 0 else {
                throw Fault.bounds
            }
            let type = Int(hevc ? ((bytes[offset] >> 1) & 63) : bytes[offset] & 31)
            if hevc {
                guard type < 32 || [35, 38, 39, 40].contains(type) else { throw Fault.format }
                vcl = vcl || type < 32
                idr = idr || [19, 20].contains(type)
            } else {
                guard [1, 5, 6, 9, 12].contains(type) else { throw Fault.format }
                vcl = vcl || type == 1 || type == 5
                idr = idr || type == 5
            }
            offset += length
        }
        guard vcl, idr == sync else { throw Fault.format }
        self.id = id
        self.sync = sync
        self.bytes = bytes
    }
}

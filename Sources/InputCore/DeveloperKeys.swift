import Foundation
import SharedProtocol

public enum DevAction: Codable, Equatable, Sendable {
    case chord(key: UInt16, modifiers: [UInt16])
    case snippet(String)

    public var valid: Bool {
        switch self {
        case .chord(let key, let modifiers):
            return key < 224 && RemoteAction.validUSB(key) && modifiers.count <= 4
                && Set(modifiers).count == modifiers.count && modifiers.allSatisfy { (224...227).contains($0) }
        case .snippet(let value):
            return value.utf8.count <= 512 && RemoteAction.validText(value)
                && value.rangeOfCharacter(from: .newlines) == nil
        }
    }
}

public struct DevMacro: Codable, Equatable, Identifiable, Sendable {
    public var id: UInt64
    public var name: String
    public var action: DevAction
    public var valid: Bool {
        id != 0 && name.count <= 28 && !name.trimmingCharacters(in: .whitespaces).isEmpty
            && RemoteAction.validText(name) && name.rangeOfCharacter(from: .newlines) == nil && action.valid
    }
    public init(id: UInt64 = nonce(), name: String, action: DevAction) {
        self.id = id
        self.name = name
        self.action = action
    }
    public static let defaults = [
        Self(id: 1, name: "Ctrl+C", action: .chord(key: 6, modifiers: [224])),
        Self(id: 2, name: "Cmd+K", action: .chord(key: 14, modifiers: [227])),
        Self(id: 3, name: "Cmd+Tab", action: .chord(key: 43, modifiers: [227])),
        Self(id: 4, name: "Approve / Enter", action: .chord(key: 40, modifiers: [])),
    ]
}

/// Persist only locally authored controls. Nothing here is sent to a peer
/// until a foreground tap, and snippets never append a Return.
public struct MacroStore {
    private struct Record: Codable { let version: Int, items: [DevMacro] }
    private let directory: URL
    private var file: URL { directory.appendingPathComponent("macros-v1.json") }
    public init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory.appendingPathComponent("Nearview/LocalMacros")
    }
    public static func valid(_ items: [DevMacro]) -> Bool {
        items.count <= 32 && items.allSatisfy(\.valid) && Set(items.map(\.id)).count == items.count
    }
    public func load() throws -> [DevMacro] {
        guard FileManager.default.fileExists(atPath: file.path) else { return DevMacro.defaults }
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? .max) <= 256 * 1024
        else { throw Fault.bounds }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        guard record.version == 1, Self.valid(record.items) else { throw Fault.format }
        return record.items
    }
    public func save(_ items: [DevMacro]) throws {
        guard Self.valid(items) else { throw Fault.bounds }
        let data = try JSONEncoder().encode(Record(version: 1, items: items))
        guard data.count <= 256 * 1024 else { throw Fault.bounds }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        #if os(iOS)
        var folder = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
}

/// Owned by the foreground input model. A hardware key and a sticky button can
/// share a down transition. The final owner sends the matching up.
public struct DeveloperKeys {
    public private(set) var sticky = Set<UInt16>()
    public init() {}
    public mutating func clear() { sticky.removeAll() }
    @discardableResult public mutating func toggle(_ key: UInt16, physical: Set<UInt16>, remote: RemoteController?)
        -> Bool
    {
        guard let remote, remote.interactive, (224...227).contains(key) else { return false }
        let down = !sticky.contains(key)
        guard physical.contains(key) || remote.sequence([.key(key, down)]) else {
            clear()
            return false
        }
        if down { sticky.insert(key) } else { sticky.remove(key) }
        return true
    }

    public func tap(_ key: UInt16, physical: Set<UInt16>, remote: RemoteController?) -> Bool {
        guard key < 224, RemoteAction.validUSB(key), !physical.contains(key) else { return false }
        return remote?.sequence([.key(key, true), .key(key, false)]) == true
    }
    public func perform(_ action: DevAction, physical: Set<UInt16>, remote: RemoteController?) -> Bool {
        guard action.valid, let remote, remote.interactive else { return false }
        let held = physical.union(sticky)
        switch action {
        case .snippet(let text):
            return held.isEmpty && remote.sequence([.text(text)])
        case .chord(let key, let modifiers):
            // Never transform a named shortcut with an unexpected modifier or
            // release a modifier owned by the hardware keyboard.
            guard held.isSubset(of: Set(modifiers)) else { return false }
            let press = modifiers.filter { !held.contains($0) }
            let downs = press.map { RemoteAction.key($0, true) }
            let ups = press.reversed().map { RemoteAction.key($0, false) }
            return remote.sequence(downs + [.key(key, true), .key(key, false)] + ups)
        }
    }
}

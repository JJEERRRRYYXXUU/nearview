import Foundation
import SharedProtocol
#if NEARVIEW_NATIVE_PEER
import NearviewCore
#endif

/// Local preferences are never part of a grant or a saved computer's identity.
public struct TrackpadPreferences: Codable, Equatable, Sendable {
    public enum Tap: String, Codable, CaseIterable, Sendable {
        case middle = "Middle Click", keyboard = "Keyboard", search = "Search"
    }
    public enum Swipe: String, Codable, CaseIterable, Sendable {
        case automatic = "Automatic", spaces = "Switch Spaces", windows = "Switch Windows"
    }
    public var natural = true
    public var localPinch = false
    public var threeTap = Tap.middle
    public var swipe = Swipe.automatic
    public var speed = 1.0
    public init() {}
    public func switchWindows(_ platform: String) -> Bool {
        swipe == .windows || (swipe == .automatic && platform == "windows")
    }
    public static let key = "nearview.trackpad.v1"
    public static func read(_ defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key), let value = try? JSONDecoder().decode(Self.self, from: data),
              (0.5...2).contains(value.speed) else { return Self() }
        return value
    }
    public func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

public enum TrackpadShortcut: CaseIterable, Sendable {
    case snapLeft, snapRight, maximize, allWindows, desktop, notifications, search, expose, spaceLeft, spaceRight
    public var payload: Data? {
        #if NEARVIEW_NATIVE_PEER
        let command: PadShortcut
        switch self {
        case .snapLeft: command = .snapLeft
        case .snapRight: command = .snapRight
        case .maximize: command = .maximize
        case .allWindows: command = .allWindows
        case .desktop: command = .desktop
        case .notifications: command = .notifications
        case .search: command = .search
        case .expose: command = .expose
        case .spaceLeft: command = .spaceLeft
        case .spaceRight: command = .spaceRight
        }
        return padShortcut(action: command)
        #else
        return nil
        #endif
    }
}

public final class TrackpadContacts {
    public enum Effect: Equatable {
        case click, keyboard
        case move(CGPoint, milliseconds: Double)
        case zoom(Double, CGPoint, CGSize)
        case send(Data, haptic: Bool)
    }
    public private(set) var needsFrame = false
    public init() {}
    #if NEARVIEW_NATIVE_PEER
    public static let available = true
    private let engine = PadContacts()
    private func read(_ result: PadFrame) -> [Effect] {
        needsFrame = result.needsFrame
        return result.effects.map {
            switch $0 {
            case .click: return .click
            case .keyboard: return .keyboard
            case .move(let x, let y, let ms): return .move(CGPoint(x: x, y: y), milliseconds: ms)
            case .localZoom(let factor, let x, let y, let dx, let dy):
                return .zoom(factor, CGPoint(x: x, y: y), CGSize(width: dx, height: dy))
            case .send(let data, let haptic): return .send(data, haptic: haptic)
            }
        }
    }
    public func begin(_ points: [CGPoint], time: Double, preferences: TrackpadPreferences,
                      platform: String, reduceMotion: Bool) -> [Effect] {
        let tap: PadTap = switch preferences.threeTap {
        case .middle: .middle
        case .search: .search
        case .keyboard: .keyboard
        }
        let options = PadSettings(natural: preferences.natural, localPinch: preferences.localPinch,
                                  switchWindows: preferences.switchWindows(platform), threeTap: tap,
                                  reducedMotion: reduceMotion)
        return read(engine.begin(contacts: points.map { MobilePoint(x: $0.x, y: $0.y) }, time: time, options: options))
    }
    public func move(_ points: [CGPoint], time: Double) -> [Effect] {
        read(engine.update(contacts: points.map { MobilePoint(x: $0.x, y: $0.y) }, time: time))
    }
    public func end(time: Double) -> [Effect] { read(engine.end(time: time)) }
    public func frame(time: Double) -> [Effect] { read(engine.frame(time: time)) }
    public func cancel() -> [Effect] { read(engine.cancel()) }
    #else
    // Source-only fixtures have no bridge and never advertise the extension.
    public static let available = false
    public func begin(_ points: [CGPoint], time: Double, preferences: TrackpadPreferences,
                      platform: String, reduceMotion: Bool) -> [Effect] { [] }
    public func move(_ points: [CGPoint], time: Double) -> [Effect] { [] }
    public func end(time: Double) -> [Effect] { [] }
    public func frame(time: Double) -> [Effect] { [] }
    public func cancel() -> [Effect] { [] }
    #endif
}

/// The mapper stages an entire plan in Rust. Swift records each actual
/// post separately, including partial failure, before handing it to Quartz.
final class TrackpadTranslator {
    #if NEARVIEW_NATIVE_PEER
    private let mapper: PadMapper
    init(platform: String) { mapper = PadMapper(platform: platform) }
    var active: Bool { mapper.active() }
    func reset() { _ = mapper.reset() }
    func validate(_ data: Data) -> Bool { (try? mapper.translate(payload: data)) != nil }
    func translate(_ data: Data) throws -> [Injection] {
        try mapper.translate(payload: data).map {
            switch $0 {
            case .key(let key, let down): return .key(key, down)
            case .button(let number, let down):
                guard let button = ButtonID(rawValue: number) else { throw Fault.bounds }
                return .button(button, down)
            case .pixels(let x, let y): return .scroll(x, y)
            case .macNotificationCenter: return .notificationCenter
            case .macZoom(let increase): return .appZoom(increase: increase)
            case .wheel: throw Fault.unsupported
            }
        }
    }
    #else
    init(platform: String) {}
    var active: Bool { false }
    func reset() {}
    func validate(_ data: Data) -> Bool { false }
    func translate(_ data: Data) throws -> [Injection] { throw Fault.unsupported }
    #endif
}

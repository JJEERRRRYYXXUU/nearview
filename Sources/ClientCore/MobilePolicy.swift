import Foundation

public struct MobilePolicy {
    public private(set) var masked = true
    public private(set) var connected = false
    public private(set) var interactive = false
    public init() {}
    public enum Transition {
        case foreground, connected, localGrant, revoke, inactive, background, disconnected
        case network(wifi: Bool, cellular: Bool, available: Bool)
    }
    public enum Action: Equatable { case mask, release, disconnect, unmask }
    @discardableResult public mutating func apply(_ event: Transition) -> [Action] {
        switch event {
        case .foreground:
            masked = false
            return [.unmask]
        case .connected:
            guard !masked else { return [.disconnect] }
            connected = true
            interactive = false
            return []
        case .localGrant:
            if connected && !masked { interactive = true }
            return []
        case .revoke:
            interactive = false
            return []
        case .network(let wifi, let cellular, let available):
            if available && wifi && !cellular { return [] }
            fallthrough
        case .inactive, .background:
            let wasConnected = connected
            masked = true
            interactive = false
            connected = false
            return wasConnected ? [.mask, .release, .disconnect] : [.mask, .disconnect]
        case .disconnected:
            interactive = false
            connected = false
            return []
        }
    }
}

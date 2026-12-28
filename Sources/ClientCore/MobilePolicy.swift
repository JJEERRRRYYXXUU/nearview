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

/// In addition to the transport's address and interface checks, remember the
/// foreground network for one attempt. A later callback cannot revive it.
public struct MobilePathState {
    public enum Observation: Equatable, Sendable {
        case path(wifi: Bool, cellular: Bool, other: Bool, expensive: Bool, available: Bool)
        case wifiAvailable(Bool)
    }
    private let tunnel: Bool
    private var path: Observation?
    private var wifiAvailable: Bool?
    private var ended = false

    public init(tunnel: Bool) { self.tunnel = tunnel }

    public mutating func needsReconnect(after update: Observation) -> Bool {
        guard !ended else { return true }
        switch update {
        case .path(let wifi, let cellular, let other, _, let available):
            let direct = wifi && !cellular && !other
            ended = !available || (!tunnel && !direct) || (path != nil && path != update)
            path = update
        case .wifiAvailable(let up):
            ended = tunnel && wifiAvailable != nil && up != wifiAvailable
            wifiAvailable = up
        }
        return ended
    }
}

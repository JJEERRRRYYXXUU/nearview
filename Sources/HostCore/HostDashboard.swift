#if os(macOS)
import AppKit
import ApplicationServices

/// Use the same state for the window, menu and compact accessibility summary.
/// A paused viewer can stay approved while no input is flowing.
public struct HostDashboard: Equatable, Sendable {
    public enum Phase: Sendable { case ready, armed, waiting, viewing, interactive }
    public let phase: Phase
    public let canRevoke: Bool
    public let canPair: Bool
    public var canStop: Bool { phase != .ready }
    public init(active: Bool, viewing: Bool, interactive: Bool, returning: Bool, authorized: Bool, canPair: Bool) {
        if !active { phase = .ready }
        else if viewing { phase = interactive ? .interactive : .viewing }
        else { phase = returning ? .waiting : .armed }
        self.canRevoke = active && (authorized || (viewing && interactive))
        self.canPair = !active && canPair
    }
    public var title: String {
        switch phase {
        case .ready: return "Ready"
        case .armed: return "Waiting for a viewer"
        case .waiting: return "Waiting to reconnect"
        case .viewing: return "Sharing — View Only"
        case .interactive: return "Sharing — Interactive"
        }
    }
    public var menuTitle: String {
        switch phase {
        case .ready: return "Ready"
        case .armed: return "Armed"
        case .waiting: return "Reconnecting"
        case .viewing: return "Sharing"
        case .interactive: return "Interactive"
        }
    }
    public var symbol: String {
        switch phase {
        case .ready: return "display"
        case .armed, .waiting: return "clock"
        case .viewing: return "eye.fill"
        case .interactive: return "cursorarrow.rays"
        }
    }
}

public struct HostPermissions: Equatable, Sendable {
    public let screen: Bool, accessibility: Bool, posting: Bool
    public init(screen: Bool, accessibility: Bool, posting: Bool) {
        self.screen = screen
        self.accessibility = accessibility
        self.posting = posting
    }
    /// Preflight only. Posting permission can be requested only by the
    /// existing local Interactive grant action on an attended share.
    @MainActor public static func current() -> Self {
        Self(screen: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
             posting: CGPreflightPostEventAccess())
    }
}
#endif

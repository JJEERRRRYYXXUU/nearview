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
        case .armed: return "Waiting for viewer"
        case .waiting: return "Reconnecting"
        case .viewing: return "Live • View Only"
        case .interactive: return "Live • Control"
        }
    }
    public var menuTitle: String {
        switch phase {
        case .ready: return "Ready"
        case .armed: return "Armed"
        case .waiting: return "Reconnecting"
        case .viewing: return "Live"
        case .interactive: return "Control"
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
    public var control: Bool { accessibility && posting }
    /// Preflight only. Posting permission can be requested only by the
    /// existing local Interactive grant action on an attended share.
    @MainActor public static func current() -> Self {
        Self(screen: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
             posting: CGPreflightPostEventAccess())
    }
}

/// Window content coordinates, excluding the native title bar. At the
/// smallest size both columns remain visible and no footer covers controls.
public struct HostStudioLayout: Equatable, Sendable {
    public static let minimum = CGSize(width: 700, height: 418)
    public static let inset: CGFloat = 16
    public static let gap: CGFloat = 12
    public let source: CGRect, status: CGRect
    public init(size: CGSize) {
        let width = max(Self.minimum.width, size.width)
        let height = max(Self.minimum.height, size.height)
        let safe = CGRect(x: Self.inset, y: Self.inset, width: width - 2 * Self.inset, height: height - 2 * Self.inset)
        let right = min(410, (safe.width - Self.gap) / 2)
        source = CGRect(x: safe.minX, y: safe.minY, width: safe.width - Self.gap - right, height: safe.height)
        status = CGRect(x: safe.maxX - right, y: safe.minY, width: right, height: safe.height)
    }
}
#endif

#if os(macOS)
import AppKit
import Combine
import ScreenCaptureKit
import SharedProtocol

/// A single user-selected thumbnail, independent of SCStream and the video path.
/// A generation check also protects against a framework completing a cancelled request.
@MainActor public final class SourcePreview: ObservableObject {
    public enum Source: Equatable, Sendable { case display(UInt32), window(UInt32) }
    public enum Phase { case empty, loading, ready, unavailable }
    @Published public private(set) var phase: Phase = .empty
    @Published public private(set) var image: CGImage?
    public private(set) var source: Source?
    private var generation: UInt64 = 0
    private var request: Task<Void, Never>?

    public init() {}

    /// A foreground transition may follow a privacy clear. A failed attempt
    /// stays visible for manual retry and a ready image is never polled.
    public func shouldLoad(screen: Bool, foreground: Bool, console: Bool,
                           sharing: Bool, loading: Bool) -> Bool {
        screen && foreground && console && !sharing && !loading && phase == .empty
    }
    public func clear() {
        generation &+= 1
        request?.cancel()
        request = nil
        source = nil
        image = nil
        phase = .empty
    }

    public func refresh(
        _ selected: Source,
        while valid: @escaping @MainActor () -> Bool,
        capture: @escaping @MainActor () async throws -> CGImage
    ) {
        clear()
        guard valid() else { return }
        let revision = generation
        source = selected
        phase = .loading
        request = Task { [weak self] in
            guard !Task.isCancelled, self?.generation == revision else { return }
            guard valid() else { self?.clear(); return }
            let result = try? await capture()
            guard !Task.isCancelled, let self, revision == generation, selected == source else { return }
            guard valid() else { clear(); return }
            request = nil
            image = result
            phase = result == nil ? .unavailable : .ready
        }
    }

    public static func dimensions(_ size: CGSize) throws -> CGSize {
        guard (1...16_384).contains(size.width), (1...16_384).contains(size.height) else { throw Fault.bounds }
        let ratio = min(1, 680 / size.width, 460 / size.height)
        return CGSize(width: max(1, (size.width * ratio).rounded()), height: max(1, (size.height * ratio).rounded()))
    }

    /// Permission requests stay out of this path. Never substitute a different
    /// display or the full desktop if the chosen source has disappeared.
    public static func snapshot(_ selected: Source, in content: SCShareableContent) async throws -> CGImage {
        guard !Task.isCancelled, NSApp.isActive, SessionGuard.onConsole, CGPreflightScreenCaptureAccess()
        else { throw Fault.unauthorized }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let selection: CaptureSelection
        let filter: SCContentFilter
        switch selected {
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }),
                  CGDisplayIsActive(id) != 0 else { throw Fault.stale }
            selection = .display(display)
            let excluded = content.applications.filter { $0.processID == ownPID }
            filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }),
                  window.isOnScreen, window.windowLayer == 0, let process = window.owningApplication,
                  process.processID != ownPID else { throw Fault.stale }
            selection = .window(window)
            filter = selection.filter
        }
        let pixels = try selection.backingSize
        let size = try dimensions(CGSize(width: Int(pixels.width), height: Int(pixels.height)))
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.scalesToFit = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }
}
#endif

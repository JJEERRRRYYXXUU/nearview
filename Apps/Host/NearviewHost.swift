import AppKit
import ClientCore
import HostCore
import InputCore
import MediaCore
import ScreenCaptureKit
import SharedProtocol
import SwiftUI
import TransportCore

struct HostChoice: Identifiable {
    let id: UInt32
    let label: String
    let resolution: String
    var windowOwner: pid_t?
}

enum SourceMode: String, CaseIterable {
    case display = "Display"
    case window = "Window"
}
@MainActor final class HostModel: ObservableObject {
    let reports: SessionReports
    let tools = SessionTools { HostControl.localApproval }
    @Published private(set) var permissions: HostPermissions
    @Published var route: TransportRoute?
    @Published var audioStatus = "Off"
    private(set) var statusItem: HostStatusItem?
    private let interfaces: () -> [LAN]
    init(reports: SessionReports? = nil, permissions: HostPermissions? = nil,
         interfaces: @escaping () -> [LAN] = { LAN.interfaces() }) {
        self.interfaces = interfaces
        self.reports = reports ?? SessionReports(.host)
        self.permissions = permissions ?? .current()
    }
    @Published var presentation = HostPresentation()
    @Published var choices: [HostChoice] = []
    @Published var liveResolution: String?
    let preview = SourcePreview()
    private var catalogLoad: Task<Void, Never>?
    @Published private(set) var connectedViewer: HostViewer.ID?
    var liveEndpoint: QUICHost? { sharing?.endpoint(direct: pairingDirect) }
    private var pairingDirect = false
    private var sharingOwner: Pairing?

    func refreshPermissions() {
        let latest = HostPermissions.current()
        if latest != permissions {
            clearPreview()
            permissions = latest
            if !latest.screen {
                content = nil
                choices = []
                selected = 0
            } else { dashboardAppeared() }
        }
    }
    func openPermission(screen: Bool) {
        let section = screen ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + section),
              NSWorkspace.shared.open(url) else {
            error = "Open Privacy & Security in System Settings and allow access for Nearview Host."
            return
        }
    }
    func openPairing(_ pairing: Pairing) {
        let state = dashboard(pairing)
        guard state.canPair else { return }
        // Live invitations cannot be initiated through an injected click.
        guard !canRevoke || HostControl.localApproval else {
            error = "Use this Mac to pair a device."
            return
        }
        pairing.beginHostInvitation()
        pairingDirect = pairing.direct
        if !active { prepareLocalRoute() }
        presentation.openPairing(when: state)
    }
    func prepareLocalRoute() {
        refreshInterfaces()
        if lan.loopback, let local = LAN.pairingRoute(in: routes) { lan = local }
    }
    func confirm(_ action: HostConfirmation, pairing: Pairing) {
        guard presentation.confirmation == action else { return }
        guard !canRevoke || HostControl.localApproval else {
            error = "Use this Mac to change paired devices."
            return
        }
        presentation.cancelConfirmation()
        switch action {
        case .remove(let record):
            guard pairing.viewers.contains(where: { $0.id == record.id && $0.pairedAt == record.pairedAt })
            else { presentation.sheet = nil; return }
            // Cut input and close the active share before touching the Keychain.
            if active && (connectedViewer == record.id || pairing.viewers.count == 1
                || (sharing?.phase == .attached && sharing?.peer == record.pin && (sharing?.lan == nil) == record.direct)) {
                stop(.deviceRemoved)
            } else if sharing?.peer == record.pin && (sharing?.lan == nil) == record.direct {
                sharing?.forgetInteractive()
                remembered = false
            }
            presentation.sheet = nil
            if pairing.removeViewer(record) {
                updateViewers(pairing)
                if !active, pairing.availableViewers.isEmpty, let first = pairing.viewers.first {
                    pairing.selectDirect(first.direct)
                }
            } else {
                stop(.deviceRemoved)
                error = pairing.notice
            }
        case .resetIdentity(let direct):
            guard pairing.direct == direct, !active else { return }
            pairing.resetFailedIdentity()
        }
    }
    func updateViewers(_ pairing: Pairing) {
        guard let sharing else { return }
        do {
            try sharing.setViewers(pairing.confirmedViewers())
            if sharing.phase == .stopped { stop(.deviceRemoved) }
        } catch {
            stop(.deviceRemoved)
            self.error = "Sharing stopped. Check saved devices and unlock the Keychain."
        }
    }
    func clearPreview() {
        catalogLoad?.cancel()
        catalogLoad = nil
        loading = false
        preview.clear()
    }
    func installStatusItem(_ pairing: Pairing, open: @escaping () -> Void) {
        if statusItem == nil { statusItem = HostStatusItem(self, pairing: pairing, open: open) }
    }
    func dashboard(_ pairing: Pairing) -> HostDashboard {
        HostDashboard(active: active, viewing: viewing, interactive: interactive, returning: returning,
                      authorized: canRevoke,
                      canPair: !pairing.busy && presentation.confirmation == nil && presentation.sheet != .pair
                          && (!active || sharing != nil || opening == nil))
    }
    @Published var mode = SourceMode.display
    @Published var content: SCShareableContent?
    @Published var selected: UInt32 = 0
    @Published var allowDisplaySwitching = false
    @Published var activeDisplay: String?
    @Published var loading = false
    @Published var active = false
    @Published var viewing = false
    @Published var interactive = false
    @Published var viewerPaused = false
    @Published var canControl = false
    @Published var keepInteractive = true
    @Published var remembered = false
    @Published var supportsReturn = false
    var canRevoke: Bool { interactive || viewerPaused || remembered }
    var keepBinding: Binding<Bool> {
        Binding(get: { self.keepInteractive }, set: { value in
            guard self.active else { return }
            if !self.canRevoke {
                // This only changes the next local grant’s preference.
                self.keepInteractive = value
                return
            }
            do {
                if value {
                    guard let control = self.control, control.hostInteractiveAuthorized else { return }
                    try control.keepAcrossReconnects(true)
                } else {
                    try self.control?.keepAcrossReconnects(false)
                    self.sharing?.forgetInteractive()
                }
                self.keepInteractive = value
                self.remembered = self.sharing?.keepsInteractive == true
            } catch { self.error = "Use this Mac to change Control approval." }
        })
    }
    func viewOnly() {
        sharing?.forgetInteractive()
        control?.revoke(.local)
        clearPreview()
        remembered = false
        interactive = false
        viewerPaused = false
        if viewing { status = "View Only" }
    }
    private var control: HostControl?
    @Published var preset: MediaPreset?
    @Published var mbps = 20
    @Published var bgra = false
    @Published var full = false
    @Published var record = false
    @Published var audioEnabled = true
    @Published var error = ""
    @Published var status = "Sharing is off"
    @Published var details = ""
    @Published var routes = [LAN.loopbackOnly]
    @Published var advertise = false
    @Published var lan = LAN.loopbackOnly {
        didSet { if lan != oldValue { advertise = false } }
    }
    private var publisher: Publisher?, panel: NSPanel?, timer: Timer?
    private var trace: Trace?
    private var sharing: ArmedHost?
    private var safety: SessionGuard?
    @Published var returning = false
    func refreshInterfaces() {
        let available = [LAN.loopbackOnly] + interfaces()
        routes = available
        if !available.contains(lan) { lan = .loopbackOnly }
    }
    var target: CaptureSelection? {
        switch mode {
        case .display: return content?.displays.first { $0.displayID == selected }.map(CaptureSelection.display)
        case .window: return content?.windows.first { $0.windowID == selected }.map(CaptureSelection.window)
        }
    }
    var source: HostChoice? { choices.first { $0.id == selected } }
    var previewSource: SourcePreview.Source? {
        guard selected != 0 else { return nil }
        if mode == .window { return .window(selected) }
        if active, viewing, let publisher, publisher.negotiated.contains(.multiDisplay) {
            return publisher.previewDisplayID.map(SourcePreview.Source.display)
        }
        return .display(selected)
    }

    /// Schedule one bounded still. Never start sharing, request permission
    /// or switch to another window because a selected source disappeared.
    func dashboardAppeared() {
        guard preview.shouldLoad(screen: permissions.screen, foreground: NSApp.isActive,
                                console: SessionGuard.onConsole, sharing: active, loading: loading),
              CGPreflightScreenCaptureAccess() else { return }
        if mode == .display {
            readDisplays()
            if selected == 0 {
                selected = choices.first { $0.id == CGMainDisplayID() }?.id ?? choices.first?.id ?? 0
            }
        }
        guard selected != 0 || mode == .window else { return }
        loadSources(selectWindow: mode == .window && selected == 0 && choices.isEmpty)
    }

    func readDisplays() {
        guard mode == .display, !active, permissions.screen else { return }
        choices = NSScreen.screens.enumerated().compactMap { index, screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return nil }
            let id = number.uint32Value
            let label = "Display \(index + 1)" + (CGDisplayIsBuiltin(id) != 0 ? " (Built-in)" : "")
            let size = screen.convertRectToBacking(screen.frame).size
            return HostChoice(id: id, label: label, resolution: "\(Int(size.width)) × \(Int(size.height))")
        }
        if source == nil { selected = 0 }
    }
    func changeMode(_ value: SourceMode) {
        guard !active, mode != value else { return }
        clearPreview()
        selected = 0
        mode = value
        content = nil
        error = ""
        allowDisplaySwitching = false
        choices = []
        dashboardAppeared()
    }
    func chooseSource(_ value: UInt32) {
        guard !active, choices.contains(where: { $0.id == value }), NSApp.isActive, SessionGuard.onConsole,
              CGPreflightScreenCaptureAccess() else { return }
        clearPreview()
        selected = value
        allowDisplaySwitching = false
        loadSources()
    }
    func screensChanged() {
        clearPreview()
        if !active && mode == .display {
            selected = 0
            content = nil
            allowDisplaySwitching = false
            dashboardAppeared()
        }
    }
    func loadSources() { loadSources(selectWindow: false) }
    private func loadSources(selectWindow: Bool) {
        guard !loading, permissions.screen, NSApp.isActive, SessionGuard.onConsole,
            CGPreflightScreenCaptureAccess(), !active || viewing else { return }
        clearPreview()
        loading = true
        error = ""
        let request = previewSource
        let windowOwner = source?.windowOwner
        catalogLoad = Task { [weak self] in
            let available = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard !Task.isCancelled else { return }
            self?.applyCatalog(available, for: request, windowOwner: windowOwner, selectWindow: selectWindow)
        }
    }
    private func applyCatalog(_ available: SCShareableContent?, for requested: SourcePreview.Source?,
                              windowOwner: pid_t?, selectWindow: Bool) {
        catalogLoad = nil
        loading = false
        guard NSApp.isActive, SessionGuard.onConsole, CGPreflightScreenCaptureAccess() else {
            clearPreview()
            refreshPermissions()
            return
        }
        guard let available else {
            if !active && target == nil { selected = 0 }
            clearPreview()
            error = "Can’t refresh the source. Check Screen Recording permission and try again."
            return
        }
        if case .window(let id) = requested {
            // A closed window's numeric ID could be reassigned to a different app.
            guard let windowOwner, let chosen = available.windows.first(where: { $0.windowID == id }),
                  Self.windowChoice(chosen)?.windowOwner == windowOwner else {
                if !active {
                    selected = 0
                    choices = available.windows.compactMap(Self.windowChoice)
                    content = available
                }
                error = "Window unavailable. Choose a window again."
                return
            }
        }
        if !active {
            content = available
            if mode == .display { readDisplays() }
            else {
                choices = available.windows.compactMap(Self.windowChoice)
                if selectWindow && requested == nil { selected = choices.first?.id ?? 0 }
            }
            if source == nil { selected = 0 }
        }
        guard let requested = requested ?? (selectWindow ? previewSource : nil),
              requested == previewSource else { return }
        preview.refresh(requested, while: { [weak self] in
            guard let self else { return false }
            return self.previewSource == requested && self.permissions.screen && NSApp.isActive
                && SessionGuard.onConsole && CGPreflightScreenCaptureAccess()
        }, capture: { try await SourcePreview.snapshot(requested, in: available) })
    }
    private static func windowChoice(_ window: SCWindow) -> HostChoice? {
        guard window.isOnScreen, window.windowLayer == 0, let app = window.owningApplication,
              app.processID != ProcessInfo.processInfo.processIdentifier else { return nil }
        let label = window.title.flatMap { $0.isEmpty ? nil : $0 } ?? app.applicationName
        let size = try? CaptureSelection.window(window).backingSize
        let resolution = size.map { "\($0.width) × \($0.height)" } ?? ""
        return HostChoice(id: window.windowID, label: label, resolution: resolution, windowOwner: app.processID)
    }
    @Published private(set) var peerMode = false
    private var opening: Task<Void, Never>?

    func start(_ pairing: Pairing) {
        guard !active, !loading, permissions.screen, !pairing.busy, !pairing.removalFailed, pairing.validPolicy,
            let peer = pairing.saved,
            pairing.localPin != nil, let target
        else { return }
        // Never stream this app's own pairing sheet, including invitations
        // opened after capture starts and after switching to another display.
        let excluded = content?.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier
        } ?? []
        guard mode != .display || !excluded.isEmpty else {
            error = "Can’t hide the host controls from capture. Refresh the preview and try again."
            return
        }
        let multiple = allowDisplaySwitching && mode == .display
        let announce = advertise && !lan.loopback && !lan.overlay
        peerMode = pairing.direct
        sharingOwner = pairing
        error = ""
        details = ""
        active = true
        status = "Starting"
        showIndicator()
        guard panel?.isVisible == true else {
            stop()
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.stats() }
        }
        opening = Task { [weak self, weak pairing] in
            guard let self, let pairing, !Task.isCancelled else { return }
            do {
                let spec = try target.video(preset: preset ?? .h264Realtime, mbps: mbps, fullRange: full)
                let capture: CaptureKind =
                    mode == .display ? (bgra ? .displayBGRA : .display) : (bgra ? .windowBGRA : .window)
                let enrolled = try pairing.confirmedViewers()
                let local = enrolled.first { !$0.direct }
                let certificate = local == nil ? nil : try pairing.hostCertificate()
                let arm: ArmedHost
                if pairing.direct {
                    let listener = try await pairing.prepareHostPeer().listen()
                    arm = ArmedHost(direct: listener)
                    if let local, let certificate, !lan.loopback {
                        try arm.include(QUICHost(lan: lan, identity: certificate, peer: local.pin))
                    }
                } else {
                    guard let certificate else { throw Fault.unauthorized }
                    arm = try ArmedHost(lan: lan, identity: certificate, peer: peer, advertise: announce)
                    if lan.directPrefix != nil, enrolled.contains(where: { $0.direct }) {
                        let secondary = try await pairing.prepareHostPeer(on: lan).listen()
                        try arm.include(QUICHost(direct: secondary))
                    }
                }
                try arm.setViewers(pairing.confirmedViewers())
                guard !Task.isCancelled, active, pairing.saved == peer, panel?.isVisible == true,
                    SessionGuard.onConsole, CGPreflightScreenCaptureAccess()
                else {
                    arm.stop()
                    throw Fault.unauthorized
                }
                sharing = arm
                safety = SessionGuard(watchesDisplays: !multiple) { [weak self, weak arm] cutoff in
                    DispatchQueue.main.async {
                        guard let self, let arm, self.sharing === arm else { return }
                        self.stop(cutoff)
                    }
                }
                arm.onWaiting = { [weak self, weak arm] in
                    guard let self, let arm, self.sharing === arm else { return }
                    self.clearViewer()
                    self.status = self.returning ? "Waiting to reconnect" : "Waiting for viewer"
                }
                arm.onFailure = { [weak self, weak arm] _ in
                    guard let self, let arm, self.sharing === arm else { return }
                    self.stop()
                    self.error = "Sharing ended. Check the source, permissions and network."
                }
                arm.start { [weak self, weak pairing] listener in
                    guard let self, let pairing, self.sharing === listener, self.active,
                        self.panel?.isVisible == true, SessionGuard.onConsole, CGPreflightScreenCaptureAccess(),
                        let approved = try pairing.confirmedViewers().first(where: {
                            $0.pin == listener.peer && $0.direct == (listener.lan == nil)
                        })
                    else { throw Fault.unauthorized }
                    let route = listener.lan
                    self.peerMode = approved.direct
                    let trace = try self.reports.openTrace(record: self.record)
                    self.trace = trace
                    trace.metrics?.configure(spec, capture: capture)
                    let source = try ScreenCaptureKitSource(
                        selection: target, spec: spec, bgra: self.bgra, trace: trace, allowDisplaySwitching: multiple,
                        excluding: excluded)
                    let pub = try Publisher(
                        source: source, spec: spec, lan: route, identity: route == nil ? nil : certificate,
                        peer: approved.pin, trace: trace,
                        audioEnabled: self.audioEnabled, profile: .textPriority, preferHEVC: self.preset == nil,
                        sharing: listener)
                    self.attach(pub, display: target.displayID, trace: trace, viewer: approved)
                    return pub
                }
            } catch {
                guard !Task.isCancelled else { return }
                trace?.metrics?.issue(.fault(error as? Fault ?? .hardware))
                stop()
                self.error = "Couldn’t start sharing. Check the selected source, network and permissions."
            }
        }
    }
    private func attach(_ pub: Publisher, display: CGDirectDisplayID?, trace: Trace, viewer: HostViewer) {
        publisher = pub
        let bridge = HostControl(publisher: pub, display: !peerMode && lan.loopback ? nil : display, trace: trace)
        control = bridge
        bridge.onPermission = { [weak self, weak pub, weak bridge] _ in
            DispatchQueue.main.async {
                guard let self, let pub, self.publisher === pub, self.viewing else { return }
                if (self.interactive && bridge?.interactive != true)
                    || (self.canRevoke && bridge?.hostInteractiveAuthorized != true) {
                    self.clearPreview()
                }
                self.interactive = bridge?.interactive == true
                self.remembered = self.sharing?.keepsInteractive == true
                self.viewerPaused = self.control?.hostInteractiveAuthorized == true && !self.interactive
                self.status = self.interactive ? "Control" : (self.viewerPaused ? "Viewer paused" : "View Only")
            }
        }
        bridge.onCriticalCutoff = { [weak self, weak pub] reason in
            DispatchQueue.main.async {
                guard let self, let pub, self.publisher === pub else { return }
                self.stop(reason)
            }
        }
        pub.onActiveDisplay = { [weak self, weak pub] label in
            DispatchQueue.main.async {
                guard let self, let pub, self.publisher === pub else { return }
                if self.activeDisplay != label { self.clearPreview() }
                self.activeDisplay = label
            }
        }
        pub.onViewing = { [weak self, weak pub] _ in
            DispatchQueue.main.async {
                guard let self, let pub, self.publisher === pub else { return }
                self.tools.attach(pub.clipboard)
                self.connectedViewer = viewer.id
                self.sharingOwner?.connected(viewer)
                self.viewing = true
                self.returning = true
                self.interactive = self.control?.interactive == true
                self.viewerPaused = self.control?.hostInteractiveAuthorized == true && !self.interactive
                self.status = self.interactive ? "Control" : (self.viewerPaused ? "Viewer paused" : "View Only")
                self.supportsReturn = pub.negotiated.contains(.sessionStateV1)
                self.canControl = pub.acceptsInput && self.mode == .display && (self.peerMode || !self.lan.loopback)
            }
        }
        pub.onStop = { [weak self, weak pub, weak bridge] reason in
            // Release before dispatching any UI work, even if AppKit is busy.
            bridge?.shutdown(.disconnect)
            DispatchQueue.main.async {
                guard let self, let pub, self.publisher === pub else { return }
                if reason == .hardware {
                    self.stop()
                    self.error = "Sharing ended. Check the capture source and Screen Recording permission."
                } else {
                    self.clearViewer()
                    self.status = self.returning ? "Waiting to reconnect" : "Waiting for viewer"
                }
            }
        }
    }
    private func clearViewer() {
        connectedViewer = nil
        clearPreview()
        liveResolution = nil
        tools.detach()
        route = nil
        audioStatus = "Off"
        control = nil
        publisher = nil
        activeDisplay = nil
        interactive = false
        viewerPaused = false
        canControl = false
        supportsReturn = false
        remembered = sharing?.keepsInteractive == true
        viewing = false
        details = ""
        reports.finish(trace?.failed == true ? .trace : nil)
        trace = nil
    }
    private func stats() {
        guard active else { return }
        keepIndicatorOnScreen()
        guard panel?.isVisible == true, panel?.screen != nil, SessionGuard.onConsole,
            CGPreflightScreenCaptureAccess()
        else {
            stop(.permission)
            return
        }
        if sharing?.keepsInteractive == true && !HostControl.permitted { viewOnly() }
        remembered = sharing?.keepsInteractive == true
        guard let publisher, let trace else { return }
        route = trace.features.path.transport?.route ?? (!peerMode && !lan.overlay && !lan.loopback ? .lan : nil)
        if let audio = trace.features.audio.snapshot(for: .host), audio.connected {
            audioStatus = audio.viewer?.muted == true ? "Muted" : "Live"
        } else {
            audioStatus = publisher.negotiated.contains(.audioOpusV1) ? "Unavailable" : "Off"
        }
        let activeSpec = publisher.publishedSpec
        let resolution = "\(activeSpec.width) × \(activeSpec.height)"
        if resolution != liveResolution { liveResolution = resolution }
        let hw = publisher.hardware.map { $0 ? "Hardware" : "Software" } ?? "Encoder unconfirmed"
        details =
            "\(activeSpec.codecLabel) · \(hw) · \(activeSpec.width) × \(activeSpec.height) · \(trace.total(.encoded)) encoded · \(publisher.dropped) skipped"
        if viewing {
            details += "\n" + trace.features.readings(for: .host).lines.joined(separator: "\n")
            if let path = trace.features.path.snapshot {
                let route = trace.features.path.transport?.route.rawValue ?? path.linkReading
                details += "\n\(route) · RTT \(path.rttReading) · Target \(path.targetReading)"
                if path.highRTT && !peerMode { details += "\n" + PathStatistics.relayHint }
                details += "\n\(path.baselineReading)\n\(path.delayReading)\n\(path.dropReading)"
            }
            let f = trace.features.snapshot(for: .host)
            if let audio = trace.features.audio.snapshot(for: .host) {
                details += "\n" + audio.readings.joined(separator: "\n")
                details += "\n\(f.depthMS) ms buffer · \(f.audioDropReading)"
            } else if f.audioUnavailable {
                details += "\nSystem audio unavailable"
            } else if publisher.negotiated.contains(.audioOpusV1) {
                details += "\nOpus · \(f.captured) in · \(f.encoded) enc · \(f.audioDropReading)"
                details += "\nLast viewer report · \(f.decoded) dec · \(f.depthMS) ms buffer"
            } else {
                details += "\nSystem audio off"
            }
            if let active = f.activeKbps {
                details +=
                    "\n\(f.idle ? "Idle" : "Active") · \(f.refinements) refined · Active / idle \(active) / \(f.idleKbps.map(String.init) ?? "—") kb/s"
            }
        }
        trace.mark(.thermal, count: ProcessInfo.processInfo.thermalState.rawValue)
        if trace.failed { error = "The timing trace is incomplete. Check free space before your next run." }
    }
    func toggleControl() {
        guard active, viewing, canControl, let control else { return }
        error = ""
        if canRevoke { viewOnly(); return }
        if publisher?.waitingForPicture == true {
            error = "Wait for the viewer to receive the new display, then allow control."
            return
        }
        do { try control.enableFromLocalAction(remember: keepInteractive) } catch {
            trace?.metrics?.issue(.fault(error as? Fault ?? .unauthorized))
            self.error =
                "Control remains off. Allow Nearview Host in Privacy & Security → Accessibility, then use this Mac to try again."
        }
    }
    func stop(_ cutoff: Cutoff = .stop) {
        opening?.cancel()
        opening = nil
        sharingOwner?.cancelInvitation()
        sharingOwner = nil
        let old = sharing
        sharing = nil
        safety = nil
        control?.revoke(cutoff)
        old?.stop()
        clearViewer()
        presentation = HostPresentation()
        returning = false
        keepInteractive = true
        remembered = false
        timer?.invalidate()
        timer = nil
        active = false
        peerMode = false
        allowDisplaySwitching = false
        advertise = false
        viewing = false
        status = "Sharing is off"
        details = ""
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        trace = nil
    }
    func keepIndicatorOnScreen() {
        // macOS can move an unplugged panel partly off screen. Keep the
        // whole local Stop button reachable, including while waiting.
        guard let panel, panel.isVisible, !NSScreen.screens.contains(where: { $0.visibleFrame.contains(panel.frame) })
        else { return }
        positionIndicator(panel)
    }
    private func positionIndicator(_ badge: NSPanel) {
        guard let bounds = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        // Anchor the actual window's trailing edge so Stop is reachable on
        // the very first frame, even when the approval row changes size.
        let right = min(24, max(0, bounds.width - badge.frame.width))
        let top = min(12, max(0, bounds.height - badge.frame.height))
        badge.setFrameTopLeftPoint(NSPoint(x: bounds.maxX - badge.frame.width - right, y: bounds.maxY - top))
    }
    func showIndicator() {
        let badge = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 402, height: 78),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered, defer: false)
        badge.isReleasedWhenClosed = false
        badge.titleVisibility = .hidden
        badge.titlebarAppearsTransparent = true
        badge.level = .statusBar
        badge.hidesOnDeactivate = false
        badge.worksWhenModal = true
        badge.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        badge.isMovable = false
        badge.contentView = IndicatorView(rootView: StopBar(owner: self))
        positionIndicator(badge)
        badge.orderFrontRegardless()
        panel = badge
    }
}
/// The safety control must work without first activating a background host.
private final class IndicatorView: NSHostingView<StopBar> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct StopBar: View {
    @ObservedObject var owner: HostModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: owner.canRevoke ? "cursorarrow.rays" : "display")
                    .font(.title3).frame(width: 26, height: 26)
                    .foregroundStyle(owner.canRevoke ? NearviewStyle.canvas : NearviewStyle.studioLive)
                    .background(owner.canRevoke ? NearviewStyle.controlFill : .clear, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(owner.status).font(.headline).lineLimit(1).minimumScaleFactor(0.86)
                    if let display = owner.activeDisplay { Text(display).font(.callout).lineLimit(1) }
                }
                Spacer()
                if owner.canRevoke {
                    Button("View Only", action: owner.viewOnly).accessibilityLabel("Switch to View Only")
                }
                Button { owner.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(DesktopAction(.stop)).accessibilityHint("Ends viewing and control")
            }
            if owner.canRevoke && (owner.supportsReturn || owner.remembered) {
                Toggle("Keep Control on Reconnect", isOn: owner.keepBinding)
                    .toggleStyle(.checkbox)
            } else {
                Text("Starts in View Only").font(.callout).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 16).frame(width: 402, height: 78).background(Color(nsColor: .windowBackgroundColor))
    }
}
private struct SourceThumbnail: View {
    @ObservedObject var model: HostModel
    @ObservedObject var preview: SourcePreview

    private var title: String {
        if !model.permissions.screen { return "Screen access needed" }
        if model.loading || preview.phase == .loading { return "Refreshing…" }
        if preview.phase == .unavailable { return "Preview unavailable" }
        if model.source == nil { return model.mode == .display ? "Choose a display" : "Choose a window" }
        if model.active && !model.viewing { return "Waiting for viewer" }
        return "Refresh preview"
    }
    var body: some View {
        ZStack {
            NearviewStyle.canvas
            if let image = preview.image, preview.source == model.previewSource, model.permissions.screen {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    .accessibilityHidden(true)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: model.permissions.screen ? (model.mode == .window ? "macwindow" : "display") : "lock")
                        .font(.system(size: 35, weight: .light)).foregroundStyle(NearviewStyle.action)
                    Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let resolution = model.liveResolution ?? model.source?.resolution, !resolution.isEmpty {
                Text(resolution).font(.system(size: 11, weight: .medium).monospacedDigit())
                    .padding(.horizontal, 9).padding(.vertical, 5).foregroundStyle(.white)
                    .background(NearviewStyle.canvas.opacity(0.89), in: Capsule()).padding(9)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(preview.image == nil ? title : "Selected source preview")
        .accessibilityValue(model.liveResolution ?? model.source?.resolution ?? "")
    }
}

private struct HostSourceCard: View {
    @ObservedObject var model: HostModel
    private var chosen: String {
        model.activeDisplay ?? model.source?.label ?? (model.mode == .display ? "Choose a display" : "Choose a window")
    }
    var body: some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("What You’re Sharing").font(.system(size: 16, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    Button(action: model.loadSources) {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(DesktopAction(.link))
                    .disabled(!model.permissions.screen || model.loading || (model.active && !model.viewing))
                    .help("Refresh the selected preview and available sources")
                }
                SourceThumbnail(model: model, preview: model.preview)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                DesktopSegments("Source type", selection: Binding(get: { model.mode }, set: model.changeMode),
                                choices: [("Display", "display", .display), ("Window", "macwindow", .window)])
                    .disabled(model.active || !model.permissions.screen)
                sourcePicker
                if model.mode == .display {
                    feature("Allow display switching", enabled: $model.allowDisplaySwitching,
                            locked: model.active || model.source == nil)
                        .help("Includes all current and future displays on this Mac.")
                } else {
                    Label("Windows are view only", systemImage: "eye").foregroundStyle(NearviewStyle.studioDetail)
                }
                HStack(spacing: 8) {
                    feature("Share audio", enabled: $model.audioEnabled, locked: model.active)
                        .help("Includes other apps, never the microphone.")
                    Spacer()
                    if model.viewing && model.tools.canSync {
                        Button { model.presentation.sheet = .settings } label: { Label("Clipboard", systemImage: "doc.on.clipboard") }
                            .buttonStyle(DesktopAction(.link))
                    }
                }
                if !model.error.isEmpty {
                    Text(model.error).fixedSize(horizontal: false, vertical: true)
                        .font(.callout.weight(.medium)).foregroundStyle(NearviewStyle.studioDetail)
                } else {
                    Text(model.allowDisplaySwitching
                        ? "All displays, including newly attached ones, are shared. Control can affect any app."
                        : model.audioEnabled ? "Audio includes other apps. Your microphone stays off."
                        : "Only the selected source is shared.")
                        .font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
    @ViewBuilder private func feature(_ label: String, enabled: Binding<Bool>, locked: Bool) -> some View {
        if locked {
            Label(label, systemImage: enabled.wrappedValue ? "checkmark.square.fill" : "square")
                .foregroundStyle(NearviewStyle.studioDetail)
                .accessibilityValue(enabled.wrappedValue ? "On" : "Off")
        } else {
            Toggle(label, isOn: enabled)
        }
    }
    @ViewBuilder private var sourcePicker: some View {
        if model.active || !model.permissions.screen {
            sourceLabel(locked: true)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Share source").accessibilityValue(chosen).help(chosen)
        } else {
            Menu {
                if model.choices.isEmpty {
                    Button("Refresh Sources", action: model.loadSources)
                } else {
                    ForEach(model.choices) { item in
                        Button { model.chooseSource(item.id) } label: {
                            if model.selected == item.id { Label(item.label, systemImage: "checkmark") }
                            else { Text(item.label) }
                        }
                    }
                }
            } label: { sourceLabel(locked: false) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("Share source").accessibilityValue(chosen).help(chosen)
        }
    }
    private func sourceLabel(locked: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: model.mode == .display ? "display" : "macwindow")
            Text(chosen).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 2)
            Image(systemName: locked ? "lock.fill" : "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .medium))
        }
        .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 32)
        .background(NearviewStyle.studioCanvas, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(NearviewStyle.studioBorder) }
        .contentShape(Rectangle())
    }
}

private struct HostHero: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    let roomy: Bool
    private var approval: Binding<Bool> {
        Binding(get: { model.canRevoke }, set: { enabled in
            if !enabled { model.viewOnly() }
            else if !model.canRevoke { model.toggleControl() }
        })
    }
    private var startHint: String {
        if pairing.removalFailed { return "Retry removal before sharing." }
        if pairing.busy { return "Checking pairing…" }
        if pairing.saved == nil && !pairing.viewers.isEmpty {
            return pairing.direct ? "Choose Local Wi-Fi for this device." : "Choose Anywhere for this device."
        }
        if !model.permissions.screen { return "Allow Screen access to share." }
        if !pairing.validPolicy { return "Check Relay Settings." }
        if pairing.saved == nil { return "Pair a device to get started." }
        if model.source == nil { return "Choose what to share." }
        return "Starts in View Only."
    }
    var body: some View {
        let compactList = !roomy && pairing.viewers.count > 1
        DesktopCard(padding: roomy ? 18 : compactList ? 10 : model.active ? 12 : 14) {
            VStack(alignment: .leading, spacing: roomy ? 10 : compactList ? 4 : model.active ? 6 : 8) {
                if model.active {
                    HStack(spacing: 8) {
                        if model.interactive {
                            Image(systemName: "cursorarrow.rays").font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(NearviewStyle.canvas).frame(width: 26, height: 26)
                                .background(NearviewStyle.controlFill, in: Circle()).accessibilityHidden(true)
                        }
                        Text(model.dashboard(pairing).title).font(.system(size: 21, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.9).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 0)
                        if model.viewing {
                            DesktopBadge(model.viewerPaused ? "Paused" : "1 viewer", symbol: "person.fill", tone: .live)
                                .fixedSize()
                        }
                    }
                    if model.viewing || model.canRevoke {
                        DesktopSegments("Mac approval", selection: approval, control: true, choices: [
                            ("View Only", "eye", false), ("Control", "cursorarrow.rays", true)
                        ])
                        .disabled(!model.canControl && !model.canRevoke)
                        .help("Control can affect any app. View Only immediately revokes input.")
                        .accessibilityHint("Control gives the viewer keyboard and pointer access to any app.")
                        if model.supportsReturn || model.remembered {
                            Toggle("Keep Control on Reconnect", isOn: model.keepBinding)
                                .help("Only for the same paired device during this share.")
                        } else {
                            Label("Keep Control on Reconnect", systemImage: "lock")
                                .foregroundStyle(NearviewStyle.studioDetail)
                                .accessibilityValue("Unavailable with this viewer")
                        }
                    } else {
                        Text(model.returning ? "Capture is paused." : "Connect from your paired device.")
                            .foregroundStyle(NearviewStyle.studioDetail)
                    }
                    Spacer(minLength: 0)
                    Button { model.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                        .buttonStyle(DesktopAction(.stop, wide: true)).keyboardShortcut(.cancelAction)
                        .accessibilityHint("Ends viewing and control")
                } else {
                    Spacer(minLength: 0)
                    HStack(spacing: 12) {
                        Image(systemName: "display").font(.system(size: 24, weight: .medium))
                            .foregroundStyle(NearviewStyle.studioAction)
                            .frame(width: 48, height: 48)
                            .background(NearviewStyle.studioAction.opacity(0.08), in: Circle())
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.dashboard(pairing).title).font(.system(size: 22, weight: .semibold))
                                .accessibilityAddTraits(.isHeader)
                            Text(startHint).foregroundStyle(NearviewStyle.studioDetail)
                        }
                    }
                    Spacer(minLength: 0)
                    Button { model.start(pairing) } label: { Label("Start Sharing", systemImage: "play.fill") }
                        .buttonStyle(DesktopAction(.primary, wide: true)).keyboardShortcut(.defaultAction)
                        .disabled(!model.permissions.screen || model.source == nil || pairing.saved == nil
                                  || pairing.busy || pairing.removalFailed || !pairing.validPolicy || model.loading || model.presentation.sheet != nil)
                }
            }
        }
    }
}

private struct HostDevice: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    let roomy: Bool
    let rowLimit: Int
    private var sortedViewers: [HostViewer] {
        guard let current = model.connectedViewer,
              let connected = pairing.viewers.first(where: { $0.id == current }) else { return pairing.viewers }
        return [connected] + pairing.viewers.filter { $0.id != current }
    }
    private var heading: String {
        if pairing.loadFailed { return "Devices unavailable" }
        if pairing.viewers.isEmpty { return "No devices paired" }
        return "Paired Devices · \(pairing.viewers.count)"
    }

    var body: some View {
        let compactList = !roomy && pairing.viewers.count > 1
        DesktopCard(padding: roomy ? 14 : compactList ? 8 : 10) {
            VStack(spacing: roomy ? 8 : compactList ? 4 : 6) {
                HStack(spacing: 6) {
                    Text(heading).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    Button { model.openPairing(pairing) } label: { Label("Pair Device", systemImage: "plus") }
                        .buttonStyle(DesktopAction(.primary))
                        .disabled(!model.dashboard(pairing).canPair)
                }
                if !pairing.viewers.isEmpty {
                    if pairing.viewers.count > rowLimit {
                        ScrollView { rows }
                            .frame(height: CGFloat(rowLimit) * 38)
                            .scrollIndicatorsFlash(onAppear: true)
                    } else { rows }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(sortedViewers) { viewer in
                let connected = model.viewing && viewer.id == model.connectedViewer
                HStack(spacing: 8) {
                    Image(systemName: viewer.kind.symbol).font(.system(size: 15))
                        .foregroundStyle(NearviewStyle.studioAction).frame(width: 19).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(viewer.name).font(.system(size: 13, weight: .medium))
                            .lineLimit(1).truncationMode(.middle).help(viewer.name)
                        HStack(spacing: 4) {
                            if connected {
                                Circle().fill(NearviewStyle.studioLive).frame(width: 6, height: 6)
                            }
                            Text(connected ? "Connected" : viewer.direct ? "Anywhere" : "Local Wi-Fi")
                        }.font(.system(size: 11)).lineLimit(1)
                            .foregroundStyle(connected ? NearviewStyle.studioLive : NearviewStyle.studioDetail)
                    }
                    Spacer(minLength: 0)
                    Button { model.presentation.verify(viewer) } label: {
                        Label("Verify ID", systemImage: "checkmark.shield")
                    }.buttonStyle(DesktopAction(.link)).fixedSize().help("Verify " + viewer.name)
                    // This button opens the confirmation. A destructive role
                    // here can suppress the initial macOS click entirely.
                    Button { model.presentation.requestRemoval(viewer) } label: {
                        Label("Remove", systemImage: "trash").font(.system(size: 12, weight: .medium))
                            .frame(minHeight: 30).contentShape(Rectangle())
                    }.buttonStyle(.plain).fixedSize().help("Remove " + viewer.name)
                }.frame(height: 38)
            }
        }
    }
}

private struct HostNetwork: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("Connection", systemImage: "network").font(.headline)
                Spacer(minLength: 0)
                if model.active, let route = model.route {
                    DesktopBadge(route.desktopLabel, symbol: "circle.fill", tone: .live)
                } else if pairing.direct {
                    Button { model.presentation.sheet = .relay } label: {
                        HStack(spacing: 5) {
                            Text("Relay: " + pairing.relay.desktopLabel)
                            Image(systemName: "chevron.down").imageScale(.small)
                        }.fixedSize()
                    }.buttonStyle(DesktopAction(.secondary)).clipShape(Capsule())
                        .disabled(model.active || pairing.busy)
                } else {
                    Menu {
                        ForEach(model.routes, id: \.address) { route in
                            Button(route.loopback ? "This Mac Only" : route.label + " · " + route.address) {
                                model.lan = route
                            }
                        }
                        Divider()
                        Button("Refresh Networks", action: model.refreshInterfaces)
                    } label: {
                        Text(model.lan.loopback ? "This Mac" : model.lan.overlay ? "Private" : "Wi-Fi")
                    }.fixedSize().disabled(model.active || pairing.busy)
                }
            }.frame(height: 28)
            DesktopSegments("Network", selection: Binding(get: { pairing.direct }, set: { choice in
                pairing.selectDirect(choice)
                if pairing.direct { model.advertise = false }
            }), choices: pairing.supportsDirect
                ? [("Anywhere", "globe", true), ("Local Wi-Fi", "wifi", false)] : [("Local Wi-Fi", "wifi", false)])
                .disabled(model.active || pairing.busy || pairing.removalFailed)
                .help("Anywhere can use public discovery and encrypted relay. Local Wi-Fi uses the network you choose.")
        }
    }
}

private struct PermissionBar: View {
    @ObservedObject var model: HostModel
    @ViewBuilder private func permission(_ title: String, _ healthy: Bool, screen: Bool) -> some View {
        if healthy {
            HStack(spacing: 6) {
                Circle().fill(NearviewStyle.studioLive).frame(width: 7, height: 7)
                Text(title)
            }.accessibilityElement(children: .ignore).accessibilityLabel(title + " allowed")
        } else {
            Button { model.openPermission(screen: screen) } label: {
                Label("Fix " + title, systemImage: "exclamationmark.triangle.fill")
            }.buttonStyle(DesktopAction(.link))
                .help(screen ? "Allow Screen Recording, then reopen Nearview Host."
                             : "Allow Accessibility and event posting for Nearview Host.")
        }
    }
    var body: some View {
        HStack(spacing: 20) {
            permission("Screen", model.permissions.screen, screen: true)
            permission("Control", model.permissions.control, screen: false)
        }
        .font(.system(size: 12, weight: .medium)).foregroundStyle(NearviewStyle.studioDetail)
        .frame(maxWidth: .infinity).frame(height: 30)
        .background(model.permissions.screen && model.permissions.control ? Color.clear
                    : NearviewStyle.controlFill.opacity(0.17), in: RoundedRectangle(cornerRadius: 9))
    }
}

struct HostView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    var body: some View {
        GeometryReader { proxy in
            let layout = HostStudioLayout(size: proxy.size)
            let roomy = layout.status.height >= 506 && layout.status.width >= 356
            // Reserve the full Stop, network and permissions rows even in the smallest live window.
            let extraRows = Int((layout.status.height - 386) / 42)
            let limit = roomy ? (model.active && layout.status.height < 560 ? 2 : 3)
                : min(3, (model.active ? 1 : 2) + extraRows)
            HStack(alignment: .top, spacing: HostStudioLayout.gap) {
                HostSourceCard(model: model).frame(width: layout.source.width, height: layout.source.height)
                VStack(spacing: roomy ? 14 : 8) {
                    HostHero(model: model, pairing: pairing, roomy: roomy)
                        .frame(maxHeight: roomy ? 226 : 194)
                    HostDevice(model: model, pairing: pairing, roomy: roomy, rowLimit: limit)
                    DesktopCard(padding: roomy ? 16 : pairing.viewers.count > 1 ? 10 : 12) {
                        HostNetwork(model: model, pairing: pairing)
                    }
                    PermissionBar(model: model)
                }.frame(width: layout.status.width, height: layout.status.height, alignment: .top)
            }
            .padding(HostStudioLayout.inset)
        }
        .frame(minWidth: HostStudioLayout.minimum.width, minHeight: HostStudioLayout.minimum.height)
        .background(NearviewStyle.studioCanvas)
        .onAppear {
            let show = openWindow
            model.installStatusItem(pairing) { show(id: "host") }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { ReportButton(model.reports) }
            ToolbarItem(placement: .primaryAction) {
                Button { model.presentation.sheet = .settings } label: {
                    HStack(spacing: 6) { Image(systemName: "gearshape"); Text("Settings") }.fixedSize()
                }.keyboardShortcut(",", modifiers: .command).help("Settings")
            }
        }
        .onChange(of: model.presentation.sheet) { previous, current in
            if previous == .pair && current != .pair { pairing.cancelInvitation() }
        }
        .onChange(of: pairing.viewers) { _, _ in model.updateViewers(pairing) }
        .sheet(item: $model.presentation.sheet) { destination in
            HostSheetContent(model: model, pairing: pairing, destination: destination)
        }
    }
}

private struct HostSheetContent: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    let destination: ActiveHostSheet
    private var stopAction: (() -> Void)? { model.active ? { model.stop() } : nil }

    var body: some View {
        if let action = model.presentation.confirmation {
            confirmation(action)
        } else {
            switch destination {
            case .pair:
                DesktopSheet("Pair Device", symbol: "qrcode", stop: stopAction,
                             height: min(!pairing.awaitingApproval && pairing.justPaired == nil ? 588 : 400,
                                         (NSScreen.main?.visibleFrame.height ?? 700) - 90)) {
                    HostInvitation(pairing, route: model.lan, listener: model.liveEndpoint,
                                   active: model.active, local: { !model.active || HostControl.localApproval },
                                   reset: { model.presentation.requestReset(direct: pairing.direct) },
                                   done: { model.presentation.sheet = nil })
                }
            case .verify:
                DesktopSheet("Verify ID", symbol: "checkmark.shield", stop: stopAction) {
                    if let inspected = model.presentation.inspected,
                       let current = pairing.viewers.first(where: { $0.id == inspected.id && $0.pairedAt == inspected.pairedAt }) {
                        HostVerification(model: model, pairing: pairing, viewer: current)
                    } else { Text("This device is no longer paired.") }
                }
            case .relay:
                DesktopSheet("Relay Settings", symbol: "network") {
                    DesktopRelaySettings(pairing, heading: false, edit: { model.presentation.sheet = .editRelays })
                }
            case .editRelays: RelayEditor(pairing)
            case .settings:
                DesktopSheet("Settings", symbol: "gearshape", stop: stopAction) {
                    HostSettings(model: model, pairing: pairing)
                }
            case .confirm: EmptyView()
            }
        }
    }

    private func confirmation(_ action: HostConfirmation) -> some View {
        let title: String, message: String, confirm: String
        switch action {
        case .remove(let viewer):
            title = "Remove \(viewer.name)?"
            confirm = "Remove"
            message = "This device will lose access immediately. Other paired devices will stay saved."
        case .resetIdentity(let direct):
            title = "Replace this Mac’s identity?"
            confirm = "Reset ID"
            message = "All devices paired over \(direct ? "Anywhere" : "Local Wi-Fi") will need to pair again."
        }
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(title).font(.title2.bold()).lineLimit(2)
                Spacer(minLength: 0)
                if let stopAction { Button("Stop", action: stopAction).buttonStyle(DesktopAction(.stop)) }
            }
            Text(message).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { model.presentation.cancelConfirmation() }
                    .keyboardShortcut(.cancelAction).buttonStyle(DesktopAction(.secondary))
                Button(confirm) { model.confirm(action, pairing: pairing) }
                    .buttonStyle(DesktopAction(.stop))
            }
        }
        .padding(22).frame(width: 408).background(NearviewStyle.studioCanvas)
    }
}

private struct HostVerification: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    let viewer: HostViewer
    @State private var draft = ""
    @State private var own = ""
    @State private var failed = false

    var body: some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 12) {
                Text(viewer.name).font(.headline)
                Text(viewer.pin.display).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("This Mac").font(.headline)
                Text(own).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("Compare all eight groups on both devices.").foregroundStyle(NearviewStyle.studioDetail)
            }
        }
        .onAppear {
            draft = viewer.name
            own = (try? pairing.viewerIdentity(for: viewer).display) ?? "Unlock the Keychain and try again."
        }
        HStack {
            TextField("Device name", text: $draft).textFieldStyle(.roundedBorder).controlSize(.large)
            Button("Rename") {
                failed = !pairing.rename(viewer, to: draft)
            }.disabled(draft == viewer.name || draft.isEmpty || !SavedPeerCard.validName(draft))
        }
        if failed { Text("Unlock the Keychain and try again.") }
        HStack {
            Text("Paired " + viewer.pairedAt.formatted(date: .abbreviated, time: .omitted))
            if let last = viewer.lastConnected { Text("Last connected " + last.formatted(date: .abbreviated, time: .shortened)) }
            Spacer()
            Button { model.presentation.requestRemoval(viewer) } label: {
                Label("Remove", systemImage: "trash")
            }.buttonStyle(DesktopAction(.secondary))
        }.font(.callout)
    }
}

private struct HostSettings: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    @State private var section = 0
    var body: some View {
        DesktopSegments("Settings", selection: $section, choices: [
            ("Network", "network", 0), ("Sharing", "display", 1), ("Diagnostics", "waveform.path.ecg", 2)
        ])
        if section == 0 {
            if model.viewing && model.tools.canSync {
                DesktopCard { ClipboardOptions(model.tools) }
            }
            if pairing.direct {
                DesktopRelaySettings(pairing, edit: { model.presentation.sheet = .editRelays }).disabled(model.active || pairing.busy)
            } else {
                DesktopCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Local Wi-Fi", systemImage: "wifi").font(.headline)
                        Picker("Listen on", selection: Binding(get: { model.lan.address }, set: { address in
                            model.lan = model.routes.first { $0.address == address } ?? .loopbackOnly
                        })) {
                            ForEach(model.routes, id: \.address) { route in
                                Text(route.loopback ? "This Mac Only" : route.label + " · " + route.address).tag(route.address)
                            }
                        }
                        if !model.lan.loopback && !model.lan.overlay {
                            Toggle("Let nearby viewers find this Mac", isOn: $model.advertise)
                            Text("Shares this address on your local network until you stop. Pairing is still required.")
                                .font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                        }
                        Button("Refresh Networks", action: model.refreshInterfaces)
                    }
                }.disabled(model.active || pairing.busy)
            }
        } else if section == 1 {
            DesktopCard {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Encoder", selection: $model.preset) {
                        Text("Automatic").tag(nil as MediaPreset?)
                        Text("H.264 RealTime").tag(Optional(MediaPreset.h264Realtime))
                        Text("H.264 Low Latency").tag(Optional(MediaPreset.h264LowLatency))
                        Text("HEVC RealTime").tag(Optional(MediaPreset.hevcRealtime))
                        Text("HEVC Low Latency").tag(Optional(MediaPreset.hevcLowLatency))
                    }
                    Picker("Bitrate ceiling", selection: $model.mbps) {
                        ForEach(VideoSpec.ladder, id: \.self) { Text("\($0) Mb/s").tag($0) }
                    }
                    Toggle("Full range (420f)", isOn: $model.full).disabled(model.bgra)
                    Toggle("BGRA comparison", isOn: $model.bgra).disabled(model.full)
                    Toggle("Save timing trace locally", isOn: $model.record)
                    Text("Automatic prefers HEVC for supported long-distance sessions. Viewers can adjust quality within the limit.")
                        .font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                }
            }.disabled(model.active)
        } else {
            DesktopCard {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("Screen Recording", value: model.permissions.screen ? "Allowed" : "Required")
                    LabeledContent("Accessibility", value: model.permissions.accessibility ? "Allowed" : "Required")
                    LabeledContent("Event Posting", value: model.permissions.posting ? "Allowed" : "Required")
                    if model.active {
                        Divider()
                        LabeledContent("Connection", value: model.route?.desktopLabel ?? (model.peerMode ? "Anywhere" : model.lan.label))
                        Text(model.details).font(.callout).monospacedDigit().textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ReportButton(model.reports)
                }
            }
        }
        DesktopSupport()
    }
}

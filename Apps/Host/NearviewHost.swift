import AppKit
import ClientCore
import HostCore
import InputCore
import MediaCore
import ScreenCaptureKit
import SharedProtocol
import SwiftUI
import TransportCore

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
    init(reports: SessionReports? = nil, permissions: HostPermissions? = nil) {
        self.reports = reports ?? SessionReports(.host)
        self.permissions = permissions ?? .current()
    }
    func refreshPermissions() { permissions = .current() }
    func installStatusItem(_ pairing: Pairing, open: @escaping () -> Void) {
        if statusItem == nil { statusItem = HostStatusItem(self, pairing: pairing, open: open) }
    }
    func dashboard(_ pairing: Pairing) -> HostDashboard {
        HostDashboard(active: active, viewing: viewing, interactive: interactive, returning: returning,
                      authorized: canRevoke,
                      canPair: !pairing.busy && pairing.saved == nil && pairing.validPolicy && !pairing.removalFailed)
    }
    @Published var mode = SourceMode.window
    @Published var content: SCShareableContent?
    @Published var selected: UInt32 = 0
    @Published var allowDisplaySwitching = false
    @Published var catalog: DisplayInventory?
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
            } catch { self.error = "Use this Mac to change Interactive approval." }
        })
    }
    func viewOnly() {
        sharing?.forgetInteractive()
        control?.revoke(.local)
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
        let available = [LAN.loopbackOnly] + LAN.interfaces()
        routes = available
        if !available.contains(lan) { lan = .loopbackOnly }
    }
    var target: CaptureSelection? {
        switch mode {
        case .display: return content?.displays.first { $0.displayID == selected }.map(CaptureSelection.display)
        case .window: return content?.windows.first { $0.windowID == selected }.map(CaptureSelection.window)
        }
    }
    var selectedSource: Bool { target != nil }
    func loadSources() {
        guard !loading, !active else { return }
        loading = true
        error = ""
        allowDisplaySwitching = false
        catalog = nil
        selected = 0
        Task {
            defer { loading = false; refreshPermissions() }
            do {
                let available = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                content = available
                catalog = try? CaptureSelection.catalog(available.displays)
            } catch {
                reports.begin(SessionMetrics())
                reports.finish(.fault(.unauthorized))
                self.error = "Allow Screen Recording for Nearview Host in Privacy & Security, then reopen this app."
            }
        }
    }
    @Published private(set) var peerMode = false
    private var opening: Task<Void, Never>?

    func start(_ pairing: Pairing) {
        guard !active, !pairing.busy, pairing.validPolicy, let peer = pairing.saved,
            pairing.localPin != nil, let target
        else { return }
        let multiple = allowDisplaySwitching && mode == .display
        let identity = pairing.identity
        let route = pairing.direct ? nil : lan
        let announce = advertise && !lan.loopback && !lan.overlay
        peerMode = pairing.direct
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
                let arm: ArmedHost
                if let route, let identity {
                    arm = try ArmedHost(lan: route, identity: identity, peer: peer, advertise: announce)
                } else {
                    let request = try pairing.preparePeer()
                    let listener = try await request.listen()
                    arm = ArmedHost(direct: listener)
                }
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
                    guard let self, self.sharing === listener, self.active, pairing?.saved == peer,
                        self.panel?.isVisible == true, SessionGuard.onConsole, CGPreflightScreenCaptureAccess()
                    else { throw Fault.unauthorized }
                    let trace = try self.reports.openTrace(record: self.record)
                    self.trace = trace
                    trace.metrics?.configure(spec, capture: capture)
                    let source = try ScreenCaptureKitSource(
                        selection: target, spec: spec, bgra: self.bgra, trace: trace, allowDisplaySwitching: multiple)
                    let pub = try Publisher(
                        source: source, spec: spec, lan: route, identity: identity, peer: peer, trace: trace,
                        audioEnabled: self.audioEnabled, profile: .textPriority, preferHEVC: self.preset == nil,
                        sharing: listener)
                    self.attach(pub, display: target.displayID, trace: trace)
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
    private func attach(_ pub: Publisher, display: CGDirectDisplayID?, trace: Trace) {
        publisher = pub
        let bridge = HostControl(publisher: pub, display: !peerMode && lan.loopback ? nil : display, trace: trace)
        control = bridge
        bridge.onPermission = { [weak self, weak pub, weak bridge] _ in
            DispatchQueue.main.async {
                guard let self, let pub, self.publisher === pub, self.viewing else { return }
                self.interactive = bridge?.interactive == true
                self.remembered = self.sharing?.keepsInteractive == true
                self.viewerPaused = self.control?.hostInteractiveAuthorized == true && !self.interactive
                self.status = self.interactive ? "Interactive" : (self.viewerPaused ? "Viewer paused" : "View Only")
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
                self.activeDisplay = label
            }
        }
        pub.onViewing = { [weak self, weak pub] _ in
            DispatchQueue.main.async {
                guard let self, let pub, self.publisher === pub else { return }
                self.tools.attach(pub.clipboard)
                self.viewing = true
                self.returning = true
                self.interactive = self.control?.interactive == true
                self.viewerPaused = self.control?.hostInteractiveAuthorized == true && !self.interactive
                self.status = self.interactive ? "Interactive" : (self.viewerPaused ? "Viewer paused" : "View Only")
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
        let old = sharing
        sharing = nil
        safety = nil
        control?.revoke(cutoff)
        old?.stop()
        clearViewer()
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
        badge.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        badge.isMovable = false
        badge.contentView = IndicatorView(rootView: StopBar(owner: self))
        positionIndicator(badge)
        badge.orderFrontRegardless()
        panel = badge
    }
}
private struct StopStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Color.white)
            .padding(.horizontal, 15).frame(minHeight: 32)
            .background(
                Color(red: 0.78, green: 0.1, blue: 0.11).opacity(configuration.isPressed ? 0.78 : 1), in: Capsule()
            )
            .contentShape(Capsule())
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
                Image(systemName: owner.interactive ? "cursorarrow.rays" : "display")
                    .foregroundStyle(owner.canRevoke ? Color.orange : Color.accentColor)
                    .font(.title3).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(owner.status).font(.headline).lineLimit(1).minimumScaleFactor(0.86)
                    if let display = owner.activeDisplay { Text(display).font(.callout).lineLimit(1) }
                }
                Spacer()
                if owner.canRevoke {
                    Button("View Only", action: owner.viewOnly).accessibilityLabel("Switch to View Only")
                }
                Button("Stop") { owner.stop() }.buttonStyle(StopStyle()).accessibilityHint("Ends viewing and control")
            }
            if owner.canRevoke && (owner.supportsReturn || owner.remembered) {
                Toggle("Keep Interactive across reconnects", isOn: owner.keepBinding)
                    .toggleStyle(.checkbox)
            } else {
                Text("New connections start in View Only").font(.callout).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 16).frame(width: 402, height: 78).background(Color(nsColor: .windowBackgroundColor))
    }
}
private struct HostSession: View {
    @ObservedObject var model: HostModel
    private var scope: String {
        if model.viewerPaused { return "The viewer paused control. Choose View Only to revoke the grant." }
        if model.remembered { return "This viewer can control any app until you choose View Only or Stop." }
        if model.supportsReturn && model.keepInteractive {
            return "Interactive allows keyboard and pointer access to all apps, including after reconnecting."
        }
        return "Control ends on disconnect, display change or after five minutes."
    }
    private var approval: Binding<Bool> {
        Binding(get: { model.canRevoke }, set: { enabled in
            if !enabled { model.viewOnly() }
            else if !model.canRevoke { model.toggleControl() }
        })
    }
    var body: some View {
        DesktopCard {
            HStack(spacing: 8) {
                Label(model.activeDisplay ?? model.mode.rawValue, systemImage: "display")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let route = model.route {
                    DesktopBadge(route.rawValue, symbol: "network").fixedSize()
                }
                if model.viewing {
                    DesktopBadge(model.audioStatus,
                                 symbol: model.audioStatus == "Live" ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .fixedSize().accessibilityLabel("Audio \(model.audioStatus)")
                }
            }
            if model.canControl || model.canRevoke {
                Picker("Mac approval", selection: approval) {
                    Text("View Only").tag(false)
                    Text("Interactive").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityHint("Switch to View Only to immediately revoke keyboard and pointer access.")
                if model.supportsReturn || model.remembered {
                    Toggle("Keep Interactive across reconnects", isOn: model.keepBinding)
                }
                Text(scope).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.primary.opacity(0.78))
            } else if model.viewing {
                Label("View Only", systemImage: "eye").font(.headline)
                Text("Interactive requires a compatible viewer and a remote display share.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if model.viewing, model.tools.canSync {
                Divider()
                ClipboardOptions(model.tools)
            }
        }
    }
}

private struct DashboardPermissions: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    private func permission(_ name: String, allowed: Bool) -> some View {
        DesktopBadge(name, symbol: allowed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                     tone: allowed ? .live : .attention)
            .fixedSize()
            .help(allowed ? "Allowed" : "Review in Privacy & Security")
            .accessibilityLabel(name + (allowed ? ", allowed" : ", needs permission"))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Permissions & Devices", systemImage: "checkmark.shield").font(.headline)
                Spacer()
                Button(action: model.refreshPermissions) {
                    Label("Refresh permissions", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }.buttonStyle(.borderless).help("Refresh permissions")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { permissions }
                VStack(alignment: .leading, spacing: 6) { permissions }
            }
            if pairing.saved != nil {
                DesktopDevice(pairing) {
                    model.stop(.deviceRemoved)
                    pairing.revoke()
                }
            } else if !model.active {
                Text("Pairing never starts a share. Each new session begins in View Only.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.78))
            }
        }
    }
    @ViewBuilder private var permissions: some View {
        permission("Screen Recording", allowed: model.permissions.screen)
        permission("Accessibility", allowed: model.permissions.accessibility)
        permission("Event Posting", allowed: model.permissions.posting)
    }
}

struct HostView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    @State private var diagnosticsOpen = false

    private var subheading: String {
        if model.viewing { return model.viewerPaused ? "The viewer has paused control." : "Stop ends viewing and releases held input." }
        if model.active {
            if model.returning {
                return model.remembered ? "Capture paused. This viewer can return with approval."
                    : "Capture paused. Your paired viewer can return in View Only."
            }
            return "Connect from the paired viewer. Capture begins when the viewer joins."
        }
        return pairing.saved == nil ? "Pair a viewer, then choose what to share."
            : "Choose a source to share with your paired viewer."
    }
    var body: some View {
        DesktopShell(model.dashboard(pairing).title, subtitle: subheading, icon: "display.2", error: model.error,
                     liveViewer: model.viewing) {
            if model.active {
                HostSession(model: model)
            } else {
                DesktopCard {
                    transport
                    if pairing.saved == nil {
                        Divider()
                        DevicePairing(pairing, active: false, route: model.lan, offersRelaySettings: false) {
                            pairing.revoke()
                        }
                    }
                }
                source
            }
            Divider()
            DashboardPermissions(model: model, pairing: pairing)
            Divider()
            diagnostics
        } actions: {
            if model.active {
                DesktopBadge(model.status, symbol: model.interactive ? "cursorarrow.rays" : "circle.fill",
                             tone: model.interactive ? .control : .live)
                Spacer(minLength: 0)
                if model.canRevoke {
                    Button("View Only", action: model.viewOnly).accessibilityLabel("Switch to View Only")
                }
                Button("Stop") { model.stop() }.keyboardShortcut(.cancelAction).buttonStyle(StopStyle())
            } else {
                Label("Sharing is off", systemImage: "circle").foregroundStyle(Color.primary.opacity(0.78))
                Spacer()
                Button("Start sharing") { model.start(pairing) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.selectedSource || pairing.saved == nil || pairing.busy || !pairing.validPolicy
                              || model.loading)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .onAppear {
            let show = openWindow
            model.installStatusItem(pairing) { show(id: "host") }
        }
        .onChange(of: model.active) { _, _ in diagnosticsOpen = false }
        .toolbar { ToolbarItem(placement: .primaryAction) { ReportButton(model.reports) } }
    }
    private var transport: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker(
                    "Transport",
                    selection: Binding(
                        get: { pairing.direct ? "p2p" : model.lan.address },
                        set: { address in
                            pairing.selectDirect(address == "p2p")
                            if pairing.direct {
                                model.advertise = false
                            } else {
                                model.lan = model.routes.first { $0.address == address } ?? .loopbackOnly
                            }
                        })
                ) {
                    if pairing.supportsDirect {
                        Text("Direct P2P (No VPN)").tag("p2p")
                    }
                    ForEach(model.routes, id: \.address) { route in
                        Text(route.loopback ? "This Mac Only" : route.label + " · " + route.address).tag(
                            route.address)
                    }
                }
                if !pairing.direct {
                    Button(action: model.refreshInterfaces) {
                        Image(systemName: "arrow.clockwise")
                    }.accessibilityLabel("Refresh addresses").help("Refresh addresses")
                }
            }
            if pairing.direct {
                RelayPicker(model: pairing)
            } else if model.lan.loopback {
                Text(pairing.saved == nil && pairing.supportsDirect
                     ? "For a pairing code, choose Direct P2P or a private network address."
                     : "Choose a private network address to share with another device.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.78)).fixedSize(horizontal: false, vertical: true)
            }
            if !pairing.direct && !model.lan.loopback && !model.lan.overlay {
                Toggle("Let iPhone viewers find this address", isOn: $model.advertise)
                if model.advertise {
                    Text(
                        "Bonjour shares this address on the local network until you stop. Pairing is still required."
                    )
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.78)).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.disabled(model.active || pairing.busy)
    }
    private var source: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Share a source", systemImage: "macwindow").font(.headline)
            Picker("Source", selection: $model.mode) {
                ForEach(SourceMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
                .onChange(of: model.mode) { _, _ in
                    model.allowDisplaySwitching = false
                    model.selected = 0
                    model.error = ""
                }
            HStack {
                Picker("Share", selection: $model.selected) {
                    Text("Choose a source").tag(UInt32(0))
                    if model.mode == .display {
                        if let list = model.catalog {
                            ForEach(list.displays) { d in
                                Text("\(list.label(for: d)) · \(d.pixelWidth) × \(d.pixelHeight)").tag(d.id)
                            }
                        } else {
                            ForEach(Array((model.content?.displays ?? []).enumerated()), id: \.element.displayID) { i, d in
                                Text("Display \(i + 1) · \(d.width) × \(d.height)").tag(d.displayID)
                            }
                        }
                    } else {
                        ForEach(
                            model.content?.windows.filter { $0.isOnScreen && $0.windowLayer == 0 } ?? [],
                            id: \.windowID
                        ) { w in
                            Text(w.title ?? w.owningApplication?.applicationName ?? "Window \(w.windowID)")
                                .tag(w.windowID)
                        }
                    }
                }
                Button(model.loading ? "Loading…" : "Load sources", action: model.loadSources).disabled(
                    model.loading)
            }
            if model.mode == .display {
                Toggle("Allow switching between all displays", isOn: $model.allowDisplaySwitching)
                Text(model.allowDisplaySwitching
                    ? "Includes displays you connect later. Switching releases held keys and buttons."
                    : "Only this display is shared.").foregroundStyle(Color.primary.opacity(0.78))
            } else {
                Text("Windows are always view only.").foregroundStyle(Color.primary.opacity(0.78))
            }
            Toggle("Share system audio", isOn: $model.audioEnabled)
            Text("System audio can include other windows. The microphone stays off.")
                .font(.callout).foregroundStyle(Color.primary.opacity(0.78)).fixedSize(horizontal: false, vertical: true)
        }.disabled(model.active || pairing.busy)
    }
    private var diagnostics: some View {
        DisclosureGroup(isExpanded: $diagnosticsOpen) {
            VStack(alignment: .leading, spacing: 12) {
                if model.active {
                    LabeledContent("Source", value: model.activeDisplay ?? model.mode.rawValue)
                    LabeledContent("Connection", value: model.route?.rawValue ??
                                   (model.peerMode ? "Direct P2P policy" : model.lan.label))
                    if !model.peerMode { LabeledContent("Address", value: model.lan.address).monospacedDigit() }
                    if !model.details.isEmpty {
                        Text(model.details).monospacedDigit().textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("Viewers can change video quality within your bitrate ceiling.")
                        .font(.callout)
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Encoder", selection: $model.preset) {
                            Text("Automatic").tag(nil as MediaPreset?)
                            Text("H.264 RealTime").tag(Optional(MediaPreset.h264Realtime))
                            Text("H.264 Low Latency").tag(Optional(MediaPreset.h264LowLatency))
                            Text("HEVC RealTime").tag(Optional(MediaPreset.hevcRealtime))
                            Text("HEVC Low Latency").tag(Optional(MediaPreset.hevcLowLatency))
                        }
                        if model.preset == nil {
                            Text("Automatic uses H.264 on LAN and prefers HEVC on supported overlay connections.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else if model.preset?.lowLatency == true {
                            Text("WAN connections use RealTime to limit bursts.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Picker("Bitrate ceiling", selection: $model.mbps) {
                            ForEach(VideoSpec.ladder, id: \.self) { Text("\($0) Mb/s").tag($0) }
                        }
                        Toggle("Full range (420f)", isOn: $model.full).disabled(model.bgra)
                        Toggle("BGRA live comparison", isOn: $model.bgra).disabled(
                            model.full)
                        Toggle("Save timing trace locally", isOn: $model.record)
                    }.padding(.top, 12).disabled(model.active)
                }
                Button("Export Session Report", action: model.reports.export)
                    .help(model.reports.hint)
            }.padding(.top, 12)
        } label: {
            Label("Diagnostics & Session Report", systemImage: "waveform.path.ecg").font(.headline)
        }
    }
}

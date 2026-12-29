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
    init(reports: SessionReports? = nil) { self.reports = reports ?? SessionReports(.host) }
    @Published var mode = SourceMode.window
    @Published var content: SCShareableContent?
    @Published var selected: UInt32 = 0
    @Published var loading = false
    @Published var active = false
    @Published var viewing = false
    @Published var interactive = false
    @Published var canControl = false
    private var control: HostControl?
    @Published var preset: MediaPreset?
    @Published var mbps = 15
    @Published var depth = 3
    @Published var bgra = false
    @Published var full = false
    @Published var record = false
    @Published var audioEnabled = true
    @Published var profile = QualityProfile.balanced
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
        selected = 0
        Task {
            defer { loading = false }
            do { content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) } catch
            {
                reports.begin(SessionMetrics())
                reports.finish(.fault(.unauthorized))
                self.error = "Allow Screen Recording for Nearview Host in Privacy & Security, then reopen this app."
            }
        }
    }
    func start(_ pairing: Pairing) {
        guard !active, !pairing.busy, let identity = pairing.identity, let peer = pairing.saved, let target
        else { return }
        error = ""
        details = ""
        do {
            let trace = try reports.openTrace(record: record)
            self.trace = trace
            let spec = try target.video(preset: preset ?? .h264Realtime, mbps: mbps, fullRange: full)
            let capture: CaptureKind =
                mode == .display ? (bgra ? .displayBGRA : .display) : (bgra ? .windowBGRA : .window)
            trace.metrics?.configure(spec, capture: capture)
            let source = try ScreenCaptureKitSource(
                selection: target, spec: spec, depth: depth, bgra: bgra, trace: trace)
            let pub = try Publisher(
                source: source, spec: spec, lan: lan, identity: identity, peer: peer, trace: trace,
                advertise: advertise && !lan.loopback && !lan.overlay, audioEnabled: audioEnabled, profile: profile,
                preferHEVC: preset == nil)
            publisher = pub
            active = true
            status = "Starting"
            let bridge = HostControl(
                publisher: pub, display: lan.loopback ? nil : target.displayID, trace: trace)
            control = bridge
            bridge.onPermission = { [weak self, weak pub] interactive in
                DispatchQueue.main.async {
                    guard let self, let pub, self.publisher === pub else { return }
                    self.interactive = interactive
                    self.status = interactive ? "Control enabled" : "View only"
                }
            }
            pub.onListening = { [weak self, weak pub] _ in
                DispatchQueue.main.async {
                    guard let self, let pub, self.publisher === pub else { return }
                    self.status = "Waiting for viewer"
                }
            }
            pub.onViewing = { [weak self, weak pub] _ in
                DispatchQueue.main.async {
                    guard let self, let pub, self.publisher === pub else { return }
                    self.tools.attach(pub.clipboard)
                    self.viewing = true
                    self.status = "View only"
                    self.canControl = pub.acceptsInput && self.mode == .display && !self.lan.loopback
                }
            }
            pub.onStop = { [weak self, weak pub, weak bridge] reason in
                bridge?.shutdown(.disconnect)
                DispatchQueue.main.async {
                    guard let self, let pub, self.publisher === pub else { return }
                    self.stop()
                    if reason != .closed {
                        self.error = "Sharing ended. Check the source, pairing and private network, then start again."
                    }
                }
            }
            showIndicator()
            guard panel?.isVisible == true else { throw Fault.state }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.stats() }
            }
            pub.start()
        } catch {
            trace?.metrics?.issue(.fault(error as? Fault ?? .hardware))
            stop()
            self.error =
                reports.snapshot().issues.contains(.trace)
                ? "Couldn’t save the timing trace. Check free space or turn off local tracing and retry."
                : "Couldn’t start this capture or encoder. Select H.264 RealTime, video range and a current source."
        }
    }
    private func stats() {
        guard let publisher, let trace else { return }
        let hw = publisher.hardware.map { $0 ? "Hardware" : "Software" } ?? "Encoder unconfirmed"
        details =
            "\(publisher.spec.codecLabel) · \(hw) · \(publisher.spec.width) × \(publisher.spec.height) · \(trace.total(.encoded)) encoded · \(publisher.dropped) skipped"
        if viewing {
            if let path = trace.features.path.snapshot {
                details += "\n\(path.linkReading) · RTT \(path.rttReading) · Target \(path.targetReading)"
                if path.highRTT { details += "\n" + PathStatistics.relayHint }
                details += "\n\(path.baselineReading)\n\(path.delayReading)\n\(path.dropReading)"
            }
            let f = trace.features.snapshot(for: .host)
            if f.audioUnavailable {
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
        if panel?.isVisible != true || panel?.screen == nil { stop() }
    }
    func toggleControl() {
        guard active, viewing, canControl, let control else { return }
        error = ""
        if interactive {
            control.revoke(.local)
            return
        }
        do { try control.enableFromLocalAction() } catch {
            trace?.metrics?.issue(.fault(error as? Fault ?? .unauthorized))
            self.error =
                "Control remains off. Allow Nearview Host in Privacy & Security → Accessibility, then use this Mac to try again."
        }
    }
    func stop(_ cutoff: Cutoff = .stop) {
        let old = publisher
        publisher = nil
        control?.shutdown(cutoff)
        tools.detach()
        control = nil
        interactive = false
        canControl = false
        old?.stop()
        reports.finish(trace?.failed == true ? .trace : nil)
        timer?.invalidate()
        timer = nil
        active = false
        advertise = false
        viewing = false
        status = "Sharing is off"
        details = ""
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        trace = nil
    }
    func showIndicator() {
        let badge = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 310, height: 54),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered, defer: false)
        badge.isReleasedWhenClosed = false
        badge.titleVisibility = .hidden
        badge.titlebarAppearsTransparent = true
        badge.level = .statusBar
        badge.hidesOnDeactivate = false
        badge.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        badge.isMovable = false
        badge.contentView = IndicatorView(rootView: StopBar(owner: self))
        if let screen = NSScreen.main?.visibleFrame {
            badge.setFrameTopLeftPoint(NSPoint(x: screen.maxX - 336, y: screen.maxY - 12))
        }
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
        HStack {
            Image(systemName: owner.interactive ? "cursorarrow.rays" : "display")
                .foregroundStyle(owner.interactive ? Color.orange : Color.accentColor)
                .font(.title3).accessibilityHidden(true)
            Text(owner.status).font(.headline).lineLimit(1)
            Spacer()
            Button("Stop") { owner.stop() }.buttonStyle(StopStyle()).accessibilityHint("Ends viewing and control")
        }.padding(.horizontal, 16).frame(width: 310, height: 54).background(Color(nsColor: .windowBackgroundColor))
    }
}
private struct HostSession: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    var body: some View {
        if model.canControl {
            VStack(alignment: .leading, spacing: 12) {
                Label(
                    model.interactive ? "Control is active" : "Allow control from this viewer?",
                    systemImage: "cursorarrow.rays"
                ).font(.headline)
                Text(
                    "Keyboard and pointer input can affect any app on this Mac. Approval lasts up to five minutes and ends on disconnect or lock."
                ).fixedSize(horizontal: false, vertical: true)
                Button(model.interactive ? "Return to view only" : "Allow control", action: model.toggleControl)
                    .buttonStyle(.borderedProminent).controlSize(.large).tint(model.interactive ? .orange : .blue)
            }
            Divider()
        }
        if model.viewing {
            ClipboardOptions(model.tools)
            Divider()
        }
        DevicePairing(pairing, active: true) {
            model.stop(.deviceRemoved)
            pairing.revoke()
        }
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            Label("Session details", systemImage: "network").font(.headline)
            LabeledContent("Source", value: model.mode.rawValue)
            LabeledContent("Host address", value: model.lan.address).monospacedDigit()
            if !model.details.isEmpty {
                Text(model.details).monospacedDigit().foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true)
            }
        }
    }
}
struct HostView: View {
    @ObservedObject var model: HostModel
    @ObservedObject var pairing: Pairing
    @State private var tuning = false
    var body: some View {
        let heading = model.active ? (model.viewing ? "Sharing with one viewer" : "Ready to share") : "Share this Mac"
        let sub =
            model.active
            ? (model.viewing
                ? "Stop ends the session and releases held input."
                : "Connect from your paired viewer using the host address.")
            : "One source, one paired viewer. Sessions start view only."
        DesktopShell(heading, subtitle: sub, icon: "display.2", error: model.error) {
            if model.active {
                HostSession(model: model, pairing: pairing)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Picker(
                            "Listen on",
                            selection: Binding(
                                get: { model.lan.address },
                                set: { address in
                                    model.lan = model.routes.first { $0.address == address } ?? .loopbackOnly
                                })
                        ) {
                            ForEach(model.routes, id: \.address) { route in
                                Text(route.label + " · " + route.address).tag(
                                    route.address)
                            }
                        }
                        Button(action: model.refreshInterfaces) {
                            Image(systemName: "arrow.clockwise")
                        }.accessibilityLabel("Refresh addresses").help("Refresh addresses")
                    }
                    if model.lan.loopback {
                        Text("To pair by QR code, select a LAN or overlay address.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if !model.lan.loopback && !model.lan.overlay {
                        Toggle("Let iPhone viewers find this address", isOn: $model.advertise)
                        if model.advertise {
                            Text(
                                "Bonjour shares this address on the local network until you stop. Pairing is still required."
                            )
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }.disabled(model.active || pairing.busy)
                Divider()
                DevicePairing(pairing, active: model.active, route: model.lan) {
                    model.stop(.deviceRemoved)
                    pairing.revoke()
                }
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text("Source").font(.headline)
                    Picker("Source", selection: $model.mode) {
                        ForEach(SourceMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                        .onChange(of: model.mode) { _, _ in
                            model.selected = 0
                            model.error = ""
                        }
                    HStack {
                        Picker("Share", selection: $model.selected) {
                            Text("Choose a source").tag(UInt32(0))
                            if model.mode == .display {
                                ForEach(model.content?.displays ?? [], id: \.displayID) { d in
                                    Text("Display \(d.displayID) · \(d.width) × \(d.height)").tag(d.displayID)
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
                    Text(
                        model.mode == .window
                            ? "Windows are always view only." : "The viewer can see everything on this display."
                    ).foregroundStyle(.secondary)
                    Picker("Quality", selection: $model.profile) {
                        Text("Balanced").tag(QualityProfile.balanced)
                        Text("Text Priority").tag(QualityProfile.textPriority)
                    }.pickerStyle(.segmented)
                    if model.profile == .textPriority {
                        Text("Sharpen small text when scrolling stops. Requires a v0.2 viewer.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Toggle("Share system audio", isOn: $model.audioEnabled)
                    Text("System audio can include other windows. The microphone stays off.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.disabled(model.active || pairing.busy)
                Divider()
                DisclosureGroup("Video and measurements", isExpanded: $tuning) {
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
                        Stepper("Capture depth · \(model.depth)", value: $model.depth, in: 3...5)
                        Toggle("Full range (420f)", isOn: $model.full).disabled(model.bgra)
                        Toggle("BGRA live comparison", isOn: $model.bgra).disabled(
                            model.full)
                        Toggle("Save timing trace locally", isOn: $model.record)
                    }.padding(.top, 12).disabled(model.active)
                }
            }
        } actions: {
            Label(model.status, systemImage: model.active ? "circle.fill" : "circle").foregroundStyle(
                model.interactive ? Color.orange : (model.active ? Color.green : Color.secondary))
            Spacer()
            if model.active {
                Button("Stop") { model.stop() }.keyboardShortcut(.cancelAction).buttonStyle(StopStyle())
            } else {
                Button("Start sharing") { model.start(pairing) }.buttonStyle(.borderedProminent)
                    .disabled(!model.selectedSource || pairing.saved == nil || pairing.busy || model.loading)
                    .keyboardShortcut(
                        .defaultAction)
            }
        }.toolbar {
            ToolbarItem(placement: .primaryAction) { ReportButton(model.reports) }
        }
    }
}

import AppKit
import ClientCore
import InputCore
import SharedProtocol
import SwiftUI
import TransportCore

@MainActor final class MacModel: ObservableObject {
    @Published var host = "" {
        didSet {
            if oldValue != host {
                pairedPort = QUICLink.port
                retry = false
            }
        }
    }
    @Published private(set) var resolving = false
    @Published private(set) var retry = false
    private var lookup: Task<Void, Never>?
    private var pairedPort = QUICLink.port
    func setEndpoint(_ name: String, _ port: UInt16) {
        host = name
        pairedPort = port
        error = ""
    }
    @Published var sendClicks = false
    @Published private(set) var interactive = false
    @Published private(set) var canToggleInput = false
    var inputLabel: String { interactive ? "Interactive" : canToggleInput ? "View Only" : "View Only (Approve on Mac)" }
    func toggleInput() {
        guard canToggleInput, NSApp.isActive, !minimized, let actions else { return }
        _ = actions.setInputEnabled(!interactive)
        interactive = actions.viewerInputEnabled
        canToggleInput = actions.canToggle
        status = access
    }
    private var actions: RemoteController?
    var canOfferClicks: Bool { LAN.validCandidate(host) }
    private var access: String { interactive ? "Interactive" : "View Only" }
    private var returning = ViewerReturn()
    private var retryTask: Task<Void, Never>?
    private weak var activePairing: Pairing?
    private var activePort = QUICLink.port
    private var minimized = false
    @Published private(set) var reconnecting = false
    var busy: Bool { receiver != nil || resolving || reconnecting }
    private func endpoint(_ pairing: Pairing) -> ViewerReturn.Endpoint? {
        guard !pairing.direct, !pairing.busy, let local = pairing.localPin, let peer = pairing.saved else { return nil }
        return .init(address: host, port: activePort, viewer: local, host: peer)
    }
    func leaveForeground(minimizing: Bool = false) {
        if minimizing { minimized = true }
        guard actions != nil || reconnecting || (sendClicks && resolving) else { return }
        returning.suspend()
        closeStream()
        if returning.paused {
            reconnecting = true
            status = "Paused"
        } else {
            disconnect()
        }
    }
    func foreground(restoring: Bool = false) {
        if restoring { minimized = false }
        guard !minimized, NSApp.isActive, returning.resume() != nil else { return }
        scheduleReturn(after: 0)
    }
    private func scheduleReturn(after delay: Int) {
        guard let pairing = activePairing, let destination = returning.endpoint, destination == endpoint(pairing)
        else { disconnect(); return }
        reconnecting = true
        status = "Reconnecting…"
        error = ""
        if minimized || !NSApp.isActive { returning.suspend(); return }
        retryTask?.cancel()
        retryTask = Task { [weak self, weak pairing] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard !Task.isCancelled, let self, self.reconnecting, self.returning.endpoint == destination else { return }
            guard let pairing, self.endpoint(pairing) == destination else { self.disconnect(); return }
            self.attempt(pairing, port: destination.port)
        }
    }
    private func failed(_ why: Fault) {
        closeStream()
        if let delay = returning.retryDelayMS(for: why) {
            scheduleReturn(after: delay)
            return
        }
        disconnect()
        error = (why == .hostStopped || why == .closed)
            ? "The host ended this session."
            : "Connection ended. Check the device codes and start sharing on the host."
    }
    func click(at point: CGPoint, size: CGSize, geometry: Geometry) {
        guard NSApp.isActive, interactive, let actions, self.geometry == geometry,
            let target = try? Viewport(size: size, geometry: geometry).content(at: point)
        else { return }
        if !actions.primaryClick(at: target) { disconnect() }
    }
    @Published var path = RenderPath.metal
    private let preference: DisplaySyncPreference
    let reports: SessionReports
    let tools = SessionTools()
    @Published var syncToDisplay: Bool {
        didSet { if oldValue != syncToDisplay { preference.enabled = syncToDisplay } }
    }
    @Published var showHUD = false
    init(defaults: UserDefaults = .standard, reports: SessionReports? = nil) {
        let preference = DisplaySyncPreference(defaults: defaults)
        self.preference = preference
        syncToDisplay = preference.enabled
        self.reports = reports ?? SessionReports(.viewer)
    }
    var syncLabel: String { syncToDisplay ? "On (Tear-Free)" : "Off (Lowest Latency)" }
    var presentation: PresentationSettings {
        PresentationSettings(drawables: .two, synchronized: syncToDisplay)
    }
    @Published var status = "Disconnected"
    var compactStatus: String {
        status.components(separatedBy: " · ").prefix(3).joined(separator: " · ")
    }
    @Published var error = ""
    @Published var record = false
    @Published var receiver: Receiver?
    @Published var displays: DisplayInventory?
    @Published var quality: QualityStatus?
    private var preferredQuality = ViewingQuality.sharpText
    @Published var geometry: Geometry?
    private var timer: Timer?
    func connect(_ pairing: Pairing, port: UInt16? = nil) {
        guard !busy, pairing.saved != nil else { return }
        returning.cancel()
        activePairing = pairing
        activePort = port ?? pairedPort
        attempt(pairing, port: activePort)
    }
    private func attempt(_ pairing: Pairing, port: UInt16) {
        retry = true
        error = ""
        guard LAN.isPrivateName(host) else {
            open(pairing, address: host, port: port)
            return
        }
        resolving = true
        status = "Resolving…"
        let name = host
        lookup = Task { [weak self] in
            let resolved = try? await LAN.resolve([name])
            guard let self, !Task.isCancelled else { return }
            self.resolving = false
            self.status = "Disconnected"
            guard let resolved, self.host == name else {
                if self.reconnecting { self.failed(.transport); return }
                self.error = "No private route. Check your VPN or enter a LAN address."
                return
            }
            self.open(pairing, address: resolved, port: port)
        }
    }
    private func open(_ pairing: Pairing, address: String, port: UInt16) {
        guard receiver == nil, let identity = pairing.identity, let peer = pairing.saved,
            let endpoint = endpoint(pairing), !reconnecting || endpoint == returning.endpoint
        else { disconnect(); return }
        do {
            let allow = sendClicks && canOfferClicks && LAN.route(to: address)?.loopback == false
            let trace = try reports.openTrace(record: record)
            let stream = try Receiver(
                host: address, port: port, identity: identity, peer: peer, trace: trace,
                offersInput: allow, viaOverlay: LAN.overlayDestination(host),
                preferredQuality: preferredQuality, resuming: returning.generation)
            if address == LAN.loopbackOnly.address { tools.muted = true }
            stream.audio?.set(muted: tools.muted, volume: tools.volume)
            receiver = stream
            status = "Connecting…"
            if allow {
                let source = RemoteController(session: stream.session, trace: stream.trace) { [weak stream] p in
                    stream?.send(p.kind, id: p.id, body: p.body) ?? false
                }
                actions = source
                stream.onControl = { [weak self, weak source, weak stream] packet in
                    guard let source else { throw Fault.closed }
                    try source.receive(packet)
                    guard packet.kind != .challenge, packet.kind != .cursor else { return }
                    DispatchQueue.main.async {
                        guard let self, let stream, self.receiver === stream else { return }
                        guard NSApp.isActive, !self.minimized else {
                            self.leaveForeground()
                            return
                        }
                        self.canToggleInput = source.canToggle
                        self.interactive = source.interactive
                        self.status = self.access
                    }
                }
            }
            stream.onQuality = { [weak self, weak stream] value in
                DispatchQueue.main.async {
                    guard let self, let stream, self.receiver === stream else { return }
                    self.quality = value
                    self.preferredQuality = value.preset
                }
            }
            stream.onDisplays = { [weak self, weak stream] list in
                DispatchQueue.main.async {
                    guard let self, let stream, self.receiver === stream else { return }
                    self.displays = list
                }
            }
            stream.onView = { [weak self, weak stream, weak actions] view in
                actions?.setGeometry(view.generation)
                DispatchQueue.main.async {
                    guard let self, let stream, self.receiver === stream else { return }
                    self.returning.connected(endpoint, generation: stream.sharingGeneration)
                    self.reconnecting = false
                    self.canToggleInput = false
                    self.interactive = false
                    self.tools.attach(stream)
                    self.geometry = view
                    self.status = "View only"
                }
            }
            stream.onStop = { [weak self, weak stream] why in
                DispatchQueue.main.async {
                    guard let self, let stream, self.receiver === stream else { return }
                    self.failed(why)
                }
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.stats() }
            }
            stream.start()
        } catch {
            reports.finish(.fault(error as? Fault ?? .transport))
            if reconnecting { failed(error as? Fault ?? .transport); return }
            self.error =
                reports.snapshot().issues.contains(.trace)
                ? "Couldn’t save the timing trace. Check free space or turn off local tracing and retry."
                : "Use This Mac or enter a reachable LAN or overlay address. Check your VPN and try again."
        }
    }
    private func stats() {
        guard let receiver, geometry != nil else { return }
        tools.refreshAudioStatus()
        let hardware = receiver.hardware.map { $0 ? "HW" : "SW" } ?? "…"
        let latency = receiver.trace.features.path.snapshot.map { $0.rttReading + " RTT" } ?? "…"
        let frames =
            path == .metal ? "\(receiver.trace.total(.presented)) presented" : "\(receiver.trace.total(.f10)) submitted"
        status =
            receiver.trace.failed
            ? "\(access) · Timing trace incomplete" : "\(access) · \(hardware) · \(latency) · \(frames)"
    }
    func disconnect() {
        returning.cancel()
        activePairing = nil
        reconnecting = false
        sendClicks = false
        closeStream()
    }
    private func closeStream() {
        retryTask?.cancel()
        retryTask = nil
        lookup?.cancel()
        lookup = nil
        resolving = false
        tools.detach()
        actions?.invalidate()
        actions = nil
        canToggleInput = false
        interactive = false
        timer?.invalidate()
        timer = nil
        let old = receiver
        receiver = nil
        displays = nil
        quality = nil
        geometry = nil
        status = "Disconnected"
        old?.stop()
        reports.finish(old?.trace.failed == true ? .trace : nil)
    }
}
struct MacViewer: View {
    @ObservedObject var model: MacModel
    @ObservedObject var pairing: Pairing
    var body: some View {
        if let receiver = model.receiver, let dimensions = model.geometry {
            MacSession(model: model, mailbox: receiver.mailbox, trace: receiver.trace, dimensions: dimensions)
        } else {
            DesktopShell(
                "Connect to a Mac", subtitle: "Connect over a LAN or private VPN. Sessions start view only.",
                icon: "rectangle.on.rectangle", error: model.error
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Host address").font(.headline)
                    TextField("Private IP or MagicDNS name", text: $model.host)
                        .font(.system(.body, design: .monospaced)).textFieldStyle(.roundedBorder).controlSize(.large)
                        .disabled(model.busy)
                        .onChange(of: model.host) { _, _ in model.sendClicks = false }
                    HStack {
                        Button("This Mac") { model.host = LAN.loopbackOnly.address }
                            .disabled(model.busy)
                        Text("For local viewing without control.").foregroundStyle(.secondary)
                    }
                    if model.canOfferClicks {
                        Toggle("Send clicks after host approval", isOn: $model.sendClicks)
                            .disabled(model.busy)
                        if model.sendClicks {
                            Text("Only clicks inside the video are sent. Switching apps pauses control until the Mac confirms access.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Divider()
                DevicePairing(pairing, active: model.busy, setEndpoint: model.setEndpoint)
                {
                    model.disconnect()
                    pairing.revoke()
                }
                Divider()
                Picker("Renderer", selection: $model.path) {
                    ForEach(RenderPath.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).disabled(model.busy)
                if model.path == .metal {
                    Toggle("VSync · \(model.syncLabel)", isOn: $model.syncToDisplay)
                    Text("Switch while viewing to compare scrolling text and input delay.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Save timing trace locally", isOn: $model.record).disabled(
                    model.busy)
            } actions: {
                Label(model.status, systemImage: model.receiver == nil ? "circle" : "network").foregroundStyle(
                    .secondary)
                Spacer()
                if model.busy {
                    Button("Cancel", action: model.disconnect).keyboardShortcut(.cancelAction)
                } else {
                    Button(model.retry ? "Reconnect" : "Connect") { model.connect(pairing) }.keyboardShortcut(
                        .defaultAction
                    )
                    .buttonStyle(.borderedProminent).disabled(pairing.saved == nil || model.host.isEmpty)
                }
            }.toolbar {
                ToolbarItem(placement: .primaryAction) { ReportButton(model.reports) }
            }
        }
    }
}

struct MacSession: View {
    @ObservedObject var model: MacModel
    let mailbox: FrameMailbox, trace: Trace, dimensions: Geometry
    var body: some View {
        VStack(spacing: 0) {
            VideoSurface(mailbox: mailbox, path: model.path, trace: trace, settings: model.presentation) {
                guard model.receiver?.mailbox === mailbox, model.geometry == dimensions else { return }
                model.disconnect()
                model.error = "Rendering failed. Choose AVFoundation and reconnect."
            }
            .id(dimensions.generation)
            .aspectRatio(CGFloat(dimensions.width) / CGFloat(dimensions.height), contentMode: .fit)
            .overlay {
                if model.interactive {
                    GeometryReader { proxy in
                        Color.clear.contentShape(Rectangle())
                            .gesture(
                                SpatialTapGesture().onEnded { tap in
                                    model.click(at: tap.location, size: proxy.size, geometry: dimensions)
                                }
                            )
                            .accessibilityLabel("Host display")
                            .accessibilityHint("Click to send a primary click to the host")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
            .overlay(alignment: .topLeading) {
                if model.showHUD {
                    GeometryReader { space in
                        TelemetryHUD(model: model, trace: trace, compact: space.size.height < 510).padding(12)
                    }
                }
            }
            HStack(spacing: 6) {
                Button(action: model.toggleInput) {
                    if !model.canToggleInput && !model.interactive {
                        Text(model.inputLabel).font(.subheadline.weight(.semibold))
                    } else {
                        Label(model.inputLabel, systemImage: model.interactive ? "cursorarrow.rays" : "eye")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
                .tint(model.interactive ? .orange : .accentColor)
                .fixedSize().layoutPriority(1)
                .disabled(!model.canToggleInput)
                .accessibilityLabel(model.inputLabel)
                .help(model.canToggleInput ? (model.interactive ? "Pause control" : "Resume control") : model.inputLabel)
                ViewThatFits(in: .horizontal) {
                    Text(model.status.components(separatedBy: " · ").dropFirst().joined(separator: " · ")).fixedSize()
                    // EmptyView is omitted from the candidates by ViewBuilder.
                    Color.clear.frame(width: 0, height: 1).accessibilityHidden(true)
                }.monospacedDigit().help(model.status).layoutPriority(-1)
                Spacer(minLength: 0)
                if let list = model.displays {
                    DisplaySwitcher(list) { id in model.receiver?.selectDisplay(id) }
                }
                if let quality = model.quality {
                    QualitySwitcher(quality) { model.receiver?.selectQuality($0) }
                }
                SessionOptions(model.tools)
                Button("Disconnect", action: model.disconnect).keyboardShortcut(.cancelAction).fixedSize()
            }.padding(.horizontal, 10).padding(.vertical, 14).background(.bar)
        }.frame(minWidth: 480, minHeight: 320)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(model.path == .metal ? "VSync \(model.syncToDisplay ? "On" : "Off")" : "VSync —") {
                        model.syncToDisplay.toggle()
                    }
                    .disabled(model.path != .metal)
                    .accessibilityLabel("VSync")
                    .accessibilityValue(model.path == .metal ? model.syncLabel : "Unavailable with AVFoundation")
                    .help(model.path == .metal ? "VSync · \(model.syncLabel) (⌥⌘V)" : "VSync requires Metal")
                    Toggle(isOn: $model.showHUD) {
                        Label("Show Telemetry HUD", systemImage: "gauge.with.dots.needle.50percent")
                    }.toggleStyle(.button).help("Show Telemetry HUD (⌥⌘I)")
                    ReportButton(model.reports)
                }
            }
    }
}

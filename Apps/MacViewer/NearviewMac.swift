import AppKit
import ClientCore
import InputCore
import Network
import SharedProtocol
import SwiftUI
import TransportCore

@MainActor final class MacModel: ObservableObject {
    @Published var host = "" {
        didSet {
            if oldValue != host {
                pairedPort = QUICLink.port
                offerInput = false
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
    func restoreAddress(_ pairing: Pairing) {
        guard !busy else { return }
        offerInput = false
        if pairing.direct { setEndpoint("", QUICLink.port) }
        else if !pairing.savedAddress.isEmpty { setEndpoint(pairing.savedAddress, pairing.savedPort) }
    }
    @Published var offerInput = false
    @Published var chrome = DesktopChrome()
    @Published var showOptions = false
    @Published private(set) var route: TransportRoute?
    @Published private(set) var input: MacRemoteInput?
    private var watcher: NWPathMonitor?
    func releaseInput() {
        if input?.release() == false { disconnect() }
    }
    private func reflect(_ source: RemoteController) {
        if input?.lease != source.lease {
            _ = input?.release()
            input = MacRemoteInput(source)
        }
        interactive = source.viewerInputEnabled
        canToggleInput = source.canToggle
        status = access
    }
    func selectDisplay(_ id: UInt32) {
        releaseInput()
        receiver?.selectDisplay(id)
    }
    @Published private(set) var interactive = false
    @Published private(set) var canToggleInput = false
    var needsApproval: Bool { offerInput && !canToggleInput && !interactive }
    var inputLabel: String {
        interactive ? "Interactive" : needsApproval ? "View Only (Approve on Mac)" : "View Only"
    }
    func toggleInput() {
        guard canToggleInput, NSApp.isActive, !minimized, let actions else { return }
        if input?.release() == false { disconnect(); return }
        _ = actions.setInputEnabled(!interactive)
        reflect(actions)
        chrome.reveal()
    }
    private var actions: RemoteController?
    func canOfferInput(_ pairing: Pairing) -> Bool { pairing.direct || LAN.validCandidate(host) }
    func canConnect(_ pairing: Pairing) -> Bool {
        !busy && !pairing.busy && pairing.validPolicy && !pairing.removalFailed && pairing.saved != nil
            && (pairing.direct || LAN.validCandidate(host) || host == LAN.loopbackOnly.address)
    }
    private var access: String { interactive ? "Interactive" : "View Only" }
    private var returning = ViewerReturn()
    private var retryTask: Task<Void, Never>?
    private weak var activePairing: Pairing?
    private var activePort = QUICLink.port
    private var minimized = false
    @Published private(set) var reconnecting = false
    var busy: Bool { receiver != nil || resolving || reconnecting }
    private func endpoint(_ pairing: Pairing) -> ViewerReturn.Endpoint? {
        guard !pairing.busy, let local = pairing.localPin, let peer = pairing.saved else { return nil }
        if pairing.direct {
            guard let target = pairing.destination else { return nil }
            return .init(address: target, port: 49515, viewer: local, host: peer)
        }
        return .init(address: host, port: activePort, viewer: local, host: peer)
    }
    func leaveForeground(minimizing: Bool = false) {
        if minimizing { minimized = true }
        guard actions != nil || reconnecting || (offerInput && resolving) else { return }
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
        guard canConnect(pairing) else { return }
        returning.cancel()
        activePairing = pairing
        activePort = port ?? pairedPort
        attempt(pairing, port: activePort)
    }
    private func attempt(_ pairing: Pairing, port: UInt16) {
        retry = true
        error = ""
        guard let destination = endpoint(pairing), !reconnecting || destination == returning.endpoint else {
            disconnect()
            return
        }
        if pairing.direct {
            resolving = true
            status = "Connecting…"
            lookup = Task { [weak self, weak pairing] in
                guard let self, let pairing, !Task.isCancelled else { return }
                do {
                    let request = try pairing.preparePeer()
                    let channel = try await request.dial()
                    var attached = false
                    defer { if !attached { channel.disconnect() } }
                    guard !Task.isCancelled, receiver == nil, endpoint(pairing) == destination,
                        !offerInput || (NSApp.isActive && !minimized)
                    else {
                        if !Task.isCancelled { disconnect() }
                        return
                    }
                    resolving = false
                    let stream = try Receiver(peer: request.target.pin, trace: reports.openTrace(record: record),
                                              direct: channel, offersInput: offerInput, preferredQuality: preferredQuality,
                                              resuming: returning.generation)
                    let monitor = NWPathMonitor()
                    monitor.pathUpdateHandler = { [weak stream] _ in stream?.notifyNetworkChange() }
                    watcher = monitor
                    monitor.start(queue: DispatchQueue(label: "nearview.mac-path"))
                    attached = true
                    attach(stream, endpoint: destination, allow: offerInput)
                } catch {
                    guard !Task.isCancelled else { return }
                    reports.finish(.fault(error as? Fault ?? .transport))
                    failed(error as? Fault ?? .transport)
                }
            }
            return
        }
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
            guard let resolved, self.host == name, self.endpoint(pairing) == destination else {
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
            let allow = offerInput && canOfferInput(pairing) && LAN.route(to: address)?.loopback == false
            let trace = try reports.openTrace(record: record)
            let stream = try Receiver(
                host: address, port: port, identity: identity, peer: peer, trace: trace,
                offersInput: allow, viaOverlay: LAN.overlayDestination(host),
                preferredQuality: preferredQuality, resuming: returning.generation)
            if address == LAN.loopbackOnly.address { tools.muted = true }
            attach(stream, endpoint: endpoint, allow: allow)
        } catch {
            reports.finish(.fault(error as? Fault ?? .transport))
            if reconnecting { failed(error as? Fault ?? .transport); return }
            self.error =
                reports.snapshot().issues.contains(.trace)
                ? "Couldn’t save the timing trace. Check free space or turn off local tracing and retry."
                : "Use This Mac or enter a reachable LAN or overlay address. Check your VPN and try again."
        }
    }
    private func attach(_ stream: Receiver, endpoint: ViewerReturn.Endpoint, allow: Bool) {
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
                    self.reflect(source)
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
        stream.onSwitched = { [weak self, weak stream] _ in
            DispatchQueue.main.async {
                guard let self, let stream, self.receiver === stream else { return }
                self.releaseInput()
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
                self.input = nil
                self.tools.attach(stream)
                self.updateRoute(stream)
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
    }
    private func updateRoute(_ stream: Receiver) {
        let observed = tools.route ?? (!stream.isDirect && tools.path?.link == .lan
            && host != LAN.loopbackOnly.address ? TransportRoute.lan : nil)
        if route != observed { route = observed }
        if let pairing = activePairing, pairing.direct == stream.isDirect {
            pairing.rememberConnection(route: observed, address: host, port: activePort)
        }
    }
    private func stats() {
        guard let receiver, geometry != nil else { return }
        tools.refreshAudioStatus()
        updateRoute(receiver)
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
        offerInput = false
        closeStream()
    }
    private func closeStream() {
        retryTask?.cancel()
        retryTask = nil
        lookup?.cancel()
        lookup = nil
        resolving = false
        watcher?.cancel()
        watcher = nil
        _ = input?.release()
        input = nil
        route = nil
        showOptions = false
        showHUD = false
        chrome = DesktopChrome()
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
    @State private var pairingSheet = false
    @State private var settingsSheet = false
    @State private var other: Pairing.SavedMac?
    @FocusState private var addressFocused: Bool

    private var hasSaved: Bool { pairing.saved != nil || other != nil }
    private var busy: Bool { model.busy || pairing.busy }
    var body: some View {
        if let receiver = model.receiver, let dimensions = model.geometry {
            MacSession(model: model, mailbox: receiver.mailbox, trace: receiver.trace, dimensions: dimensions)
        } else {
            DesktopShell(
                hasSaved ? "Saved Macs" : "Connect to a Mac",
                subtitle: hasSaved ? "Start sharing on the host, then connect here."
                    : "Pair once with a Mac you trust. Sharing starts in View Only.",
                icon: "rectangle.on.rectangle", error: model.error
            ) {
                if pairing.saved != nil { savedCard.disabled(busy) }
                if let other { alternateCard(other).disabled(busy) }
                if pairing.saved == nil { firstRun }
                if pairing.supportsDirect {
                    Picker("Connection", selection: Binding(get: { pairing.direct }, set: chooseRoute)) {
                        Text("Direct P2P (No VPN)").tag(true)
                        Text("LAN or overlay").tag(false)
                    }
                    .pickerStyle(.segmented).disabled(busy || pairing.removalFailed)
                }
                if !pairing.notice.isEmpty && pairing.saved == nil {
                    Text(pairing.notice).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            } actions: {
                Button { settingsSheet = true } label: {
                    Label("Settings & Relays", systemImage: "slider.horizontal.3")
                }
                .disabled(busy)
                Spacer()
                if model.busy {
                    ProgressView().controlSize(.small)
                    Text(model.status).lineLimit(1)
                    Button("Cancel", action: model.disconnect).keyboardShortcut(.cancelAction)
                } else {
                    DesktopBadge(model.status, symbol: "circle")
                }
            }
            .toolbar { ToolbarItem(placement: .primaryAction) { ReportButton(model.reports) } }
            .onAppear { other = pairing.otherMac() }
            .onChange(of: pairing.saved) { _, pin in
                other = pairing.otherMac()
                if pin != nil && pairingSheet { pairingSheet = false }
            }
            .onChange(of: pairing.direct) { _, _ in
                other = pairing.otherMac()
                model.restoreAddress(pairing)
            }
            .sheet(isPresented: $pairingSheet, onDismiss: { pairing.cancelInvitation() }) {
                localSheet("Pair a Mac", dismiss: { pairingSheet = false }) {
                    DevicePairing(pairing, active: false, setEndpoint: model.setEndpoint) { pairing.revoke() }
                }
            }
            .sheet(isPresented: $settingsSheet) {
                localSheet("Settings & Relays", dismiss: { settingsSheet = false }) { viewerSettings }
            }
        }
    }
    private func chooseRoute(_ direct: Bool) {
        guard !busy else { return }
        pairing.selectDirect(direct)
        model.restoreAddress(pairing)
    }
    private func localSheet<Content: View>(_ title: String, dismiss: @escaping () -> Void,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button("Done", action: dismiss).keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
        }.frame(width: 460, height: 420)
    }
    private var firstRun: some View {
        DesktopCard {
            Label("Create a code in Nearview Host.", systemImage: "1.circle")
            Label("Open the QR image or paste the pairing URI.", systemImage: "2.circle")
            Label("Compare both fingerprints and approve on the Mac.", systemImage: "3.circle")
            if pairing.removalFailed {
                Button("Retry removing device", role: .destructive) { pairing.revoke() }
            } else {
                Button { pairingSheet = true } label: {
                    Label("Scan QR or Paste URI…", systemImage: "qrcode.viewfinder")
                }
                .controlSize(.large).buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }
    private func cardHeading(name: String, direct: Bool, route: TransportRoute?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 25, weight: .medium)).foregroundStyle(.tint)
                .frame(width: 44, height: 44).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name.isEmpty ? "Paired Mac" : name).font(.headline).lineLimit(1)
                    .truncationMode(.middle).help(name)
                if let route {
                    DesktopBadge(route.rawValue, symbol: "network")
                        .accessibilityLabel("Last connection, \(route.rawValue)")
                        .help("Last connection")
                } else {
                    Text(direct ? "Direct P2P" : "LAN or overlay").font(.callout)
                }
            }
        }
    }
    private var savedCard: some View {
        DesktopCard {
            HStack {
                cardHeading(name: pairing.savedName, direct: pairing.direct, route: pairing.lastRoute)
                Spacer(minLength: 4)
                Button(model.retry ? "Reconnect" : "Connect") { model.connect(pairing) }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                    .disabled(!model.canConnect(pairing))
            }
            if !pairing.direct {
                HStack {
                    TextField("Private IP or MagicDNS name", text: $model.host)
                        .font(.system(.body, design: .monospaced)).textFieldStyle(.roundedBorder).controlSize(.large)
                        .focused($addressFocused)
                        .onSubmit { model.connect(pairing) }
                    Button("This Mac") { model.host = LAN.loopbackOnly.address }
                }
                if model.host == LAN.loopbackOnly.address {
                    Text("Same-Mac viewing keeps input off.").font(.callout)
                } else if !model.host.isEmpty, !LAN.validCandidate(model.host) {
                    Text("Enter a private IP address or local network name.").font(.callout)
                }
            }
            if model.canOfferInput(pairing) {
                Toggle("Use keyboard and trackpad after host approval", isOn: $model.offerInput)
                if model.offerInput {
                    Text("Click the desktop to focus. Escape disconnects. Switching apps releases all held input.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
            DisclosureGroup("Manage this Mac") {
                DesktopDevice(pairing) {
                    model.disconnect()
                    model.setEndpoint("", QUICLink.port)
                    pairing.revoke()
                }.padding(.top, 12)
            }
        }
    }
    private func alternateCard(_ saved: Pairing.SavedMac) -> some View {
        DesktopCard {
            HStack {
                cardHeading(name: saved.card.name, direct: saved.direct, route: saved.card.route)
                Spacer(minLength: 4)
                Button("Select") { chooseRoute(saved.direct) }
                if saved.direct || !saved.card.address.isEmpty {
                    Button("Connect") {
                        chooseRoute(saved.direct)
                        guard pairing.direct == saved.direct, pairing.saved == saved.pin else {
                            model.error = "Saved pairing changed. Check the fingerprints before connecting."
                            return
                        }
                        model.connect(pairing)
                    }
                    .controlSize(.large)
                }
            }
        }
    }
    private var viewerSettings: some View {
        Group {
            if pairing.supportsDirect {
                Picker("Connection", selection: Binding(get: { pairing.direct }, set: chooseRoute)) {
                    Text("Direct P2P (No VPN)").tag(true)
                    Text("LAN or overlay").tag(false)
                }
                .disabled(pairing.removalFailed)
                if pairing.direct { RelayPicker(model: pairing) }
                Divider()
            }
            Picker("Renderer", selection: $model.path) {
                ForEach(RenderPath.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if model.path == .metal {
                Toggle("VSync · \(model.syncLabel)", isOn: $model.syncToDisplay)
            }
            Toggle("Save timing trace locally", isOn: $model.record)
        }
    }
}

private struct LocalRegions: PreferenceKey {
    static var defaultValue: [CGRect] { [] }
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

private extension View {
    func localRegion() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: LocalRegions.self, value: [proxy.frame(in: .named("mac-session"))])
            }
        }
    }
}

struct MacSession: View {
    @ObservedObject var model: MacModel
    let mailbox: FrameMailbox, trace: Trace, dimensions: Geometry
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.accessibilityReduceTransparency) private var opaqueControls
    @State private var localControls = [CGRect]()
    @FocusState private var toolbarFocused: Bool

    var body: some View {
        VideoSurface(mailbox: mailbox, path: model.path, trace: trace, settings: model.presentation,
                     coded: dimensions) {
            guard model.receiver?.mailbox === mailbox, model.geometry == dimensions else { return }
            model.disconnect()
            model.error = "Rendering failed. Choose AVFoundation and reconnect."
        }
        .id(dimensions.generation)
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(NearviewStyle.canvas)
        .overlay {
            if model.interactive, let input = model.input, !model.showOptions {
                MacInputSurface(input: input, dimensions: dimensions, localControls: localControls,
                                fps: { model.receiver?.pointerFPS ?? 60 }) {
                    guard model.input === input, model.geometry == dimensions else { return }
                    model.disconnect()
                }
            }
        }
        .overlay(alignment: .top) {
            GeometryReader { space in
                VStack(alignment: .center, spacing: 8) {
                    if model.chrome.visible {
                        strip(compact: space.size.width < 650, showRoute: space.size.width >= 810)
                            .localRegion()
                            .focused($toolbarFocused)
                            .onHover { model.chrome.hold(.hover, $0) }
                            .transition(.asymmetric(insertion: .identity, removal: .opacity))
                    } else {
                        Button { model.chrome.reveal() } label: {
                            Image(systemName: "chevron.compact.down")
                                .font(.headline).frame(width: 52, height: 20)
                                .background(NearviewStyle.panel, in: Capsule())
                                .foregroundStyle(.white).contentShape(Capsule())
                        }
                        .accessibilityLabel("Show session controls")
                        .help("Show session controls (⌥⌘T)").buttonStyle(.plain)
                        .onHover { if $0 { model.chrome.reveal() } }.localRegion()
                    }
                    if model.showHUD {
                        TelemetryHUD(model: model, trace: trace, compact: space.size.height < 545)
                            .localRegion()
                    }
                }
                .padding(.horizontal, 8).padding(.top, 8)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .coordinateSpace(name: "mac-session")
        .onPreferenceChange(LocalRegions.self) { localControls = $0 }
        .onContinuousHover { phase in
            if case .active(let point) = phase, point.y <= 14, !model.chrome.visible { model.chrome.reveal() }
        }
        .frame(minWidth: 480, minHeight: 320)
        .onChange(of: toolbarFocused) { _, focused in
            if focused { model.releaseInput() }
            model.chrome.hold(.focus, focused)
        }
        .onChange(of: model.showHUD, initial: true) { _, show in model.chrome.hold(.hud, show) }
        .onChange(of: model.showOptions, initial: true) { _, show in
            if show { model.releaseInput() }
            model.chrome.hold(.clipboard, show)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            model.releaseInput()
            model.chrome.hold(.menu, true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            model.chrome.hold(.menu, false)
        }
        .onChange(of: voiceOver || switchControl, initial: true) { _, enabled in
            model.chrome.hold(.accessibility, enabled)
        }
        .task(id: model.chrome.revision) {
            let version = model.chrome.revision
            guard model.chrome.mayHide else { return }
            do { try await Task.sleep(for: .milliseconds(DesktopChrome.idleMS)) } catch { return }
            guard !Task.isCancelled else { return }
            if let duration = DesktopChrome.fadeDuration(reduceMotion: reduceMotion) {
                withAnimation(.easeOut(duration: duration)) { model.chrome.expire(version) }
            } else {
                model.chrome.expire(version)
            }
        }
        .onExitCommand(perform: model.disconnect)
    }

    private func strip(compact: Bool, showRoute: Bool) -> some View {
        HStack(spacing: compact ? 3 : 8) {
            role
            if showRoute, let route = model.route {
                DesktopBadge(route.rawValue, symbol: "network")
            }
            if let list = model.displays { DisplaySwitcher(list, choose: model.selectDisplay) }
            if let quality = model.quality {
                QualitySwitcher(quality) { model.receiver?.selectQuality($0) }
            }
            SoundAndClipboard(model: model, tools: model.tools, compact: compact)
            Button { model.showHUD.toggle() } label: {
                Image(systemName: "gauge.with.dots.needle.50percent").foregroundStyle(
                    model.showHUD ? NearviewStyle.action : .white)
            }
            .sessionAction("Show Telemetry HUD", help: "Show Telemetry HUD (⌥⌘I)")
            .accessibilityValue(model.showHUD ? "Shown" : "Hidden")
            Button { NSApp.mainWindow?.toggleFullScreen(nil) } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .sessionAction("Toggle full screen", help: "Toggle full screen (⌃⌘F)")
            Button(role: .destructive, action: model.disconnect) {
                if compact { Image(systemName: "xmark.circle.fill") }
                else { Text("Disconnect").fontWeight(.medium) }
            }
            .keyboardShortcut(.cancelAction)
            .sessionAction("Disconnect", help: "Disconnect (Esc)")
            .foregroundStyle(NearviewStyle.exit)
        }
        .fixedSize().padding(.horizontal, 10).frame(height: 48)
        .foregroundStyle(.white).buttonStyle(.plain)
        .background(opaqueControls ? NearviewStyle.canvas : NearviewStyle.panel,
                    in: RoundedRectangle(cornerRadius: 21))
        .overlay {
            RoundedRectangle(cornerRadius: 21).strokeBorder(.white.opacity(0.2)).allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
    }
    @ViewBuilder private var role: some View {
        if model.canToggleInput {
            Button(action: model.toggleInput) { roleLabel }
                .accessibilityLabel(model.inputLabel)
                .help(model.interactive ? "Pause control" : "Resume control")
        } else {
            roleLabel
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.inputLabel)
                .help(model.inputLabel)
        }
    }
    private var roleLabel: some View {
        HStack(spacing: 5) {
            Image(systemName: model.interactive ? "cursorarrow.rays" : model.needsApproval ? "lock.fill" : "eye")
                .foregroundStyle(model.needsApproval ? NearviewStyle.warning : .white)
            VStack(alignment: .leading, spacing: 0) {
                Text(model.interactive ? "Interactive" : "View Only").font(.subheadline.weight(.semibold))
                if model.needsApproval {
                    Text("Approve on Mac").font(.caption).foregroundStyle(NearviewStyle.warning)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10).frame(height: 34)
        .background(model.interactive ? NearviewStyle.interactive : .white.opacity(0.10), in: Capsule())
        .contentShape(Capsule())
    }
}

private struct SessionActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: 32, minHeight: 34).contentShape(.rect)
            .background(.white.opacity(configuration.isPressed ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 8))
    }
}

private extension View {
    func sessionAction(_ name: String, help: String) -> some View {
        buttonStyle(SessionActionStyle()).accessibilityLabel(name).help(help)
    }
}

private struct SoundAndClipboard: View {
    @ObservedObject var model: MacModel
    @ObservedObject var tools: SessionTools
    let compact: Bool
    var body: some View {
        Button { tools.muted.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: !tools.hasAudio || tools.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                if !compact { Text(tools.hasAudio ? tools.muted ? "Muted" : "Live" : "Off").font(.callout) }
            }
        }
        .disabled(!tools.hasAudio)
        .sessionAction(tools.muted ? "Unmute audio" : "Mute audio", help: tools.hasAudio ? "Mute or unmute" : "Audio off")
        .accessibilityValue(tools.hasAudio ? tools.muted ? "Muted" : "Live" : "Unavailable")
        Button { model.showOptions.toggle() } label: {
            Image(systemName: tools.syncing ? "doc.on.clipboard.fill" : "doc.on.clipboard")
                .foregroundStyle(tools.optedIn ? NearviewStyle.action : .white)
        }
        .sessionAction("Clipboard Sync", help: "Clipboard, volume and session settings")
        .accessibilityValue(tools.textStatus)
        .popover(isPresented: $model.showOptions, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Session settings").font(.headline)
                    Spacer()
                    Button("Done") { model.showOptions = false }.keyboardShortcut(.cancelAction)
                }
                ClipboardOptions(tools)
                if tools.hasAudio {
                    Divider()
                    HStack {
                        Text("Volume")
                        Slider(value: $tools.volume, in: 0...1).accessibilityLabel("Volume")
                            .accessibilityValue(Text(Double(tools.volume), format: .percent.precision(.fractionLength(0))))
                    }
                }
                Divider()
                Toggle("VSync · \(model.syncLabel)", isOn: $model.syncToDisplay).disabled(model.path != .metal)
                HStack {
                    Text("Export Session Report")
                    ReportButton(model.reports)
                }
            }
            .padding(16).frame(width: 328).buttonStyle(.automatic)
        }
    }
}

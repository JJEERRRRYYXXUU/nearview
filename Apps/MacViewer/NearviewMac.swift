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
    @Published var showGestures = false
    var gesturePlatform: HostPlatform {
        actions?.trackpadPlatform.flatMap(HostPlatform.init(rawValue:)) ?? activePairing?.savedPlatform ?? .unknown
    }
    var supportsGestures: Bool { actions?.trackpadPlatform != nil }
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
        interactive ? "Control" : needsApproval ? "View Only (Approve on Host)" : "View"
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
    private var access: String { interactive ? "Control" : "View" }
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

private enum ViewerSheet: String, Identifiable {
    case pair, settings, verify, address, nearby
    var id: String { rawValue }
}

struct MacViewer: View {
    @ObservedObject var model: MacModel
    @ObservedObject var pairing: Pairing
    @State private var sheet: ViewerSheet?
    @State private var pairingOrigin: (direct: Bool, enrollments: Int)?
    @State private var other: Pairing.SavedMac?
    @State private var settingsSection = 0
    @State private var pendingControl = false
    @FocusState private var addressFocused: Bool
    @StateObject private var nearby = ComputerSearch()

    private var busy: Bool { model.busy || pairing.busy }
    private var cards: [SavedDesktop] {
        var result: [SavedDesktop] = []
        if let pin = pairing.saved {
            result.append(SavedDesktop(pin: pin, direct: pairing.direct, name: pairing.savedName,
                                       platform: pairing.savedPlatform, route: pairing.lastRoute, address: model.host))
        }
        if let other {
            result.append(SavedDesktop(pin: other.pin, direct: other.direct, name: other.card.name,
                                       platform: other.card.platform, route: other.card.route, address: other.card.address))
        }
        return result.sorted { $0.direct && !$1.direct }
    }
    var body: some View {
        if let receiver = model.receiver, let dimensions = model.geometry {
            MacSession(model: model, mailbox: receiver.mailbox, trace: receiver.trace, dimensions: dimensions)
        } else {
            home
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: openPairing) {
                            HStack(spacing: 6) { Image(systemName: "plus"); Text("Pair Computer") }.fixedSize()
                        }
                        .disabled(busy).help("Pair Computer").keyboardShortcut("n", modifiers: [.shift, .command])
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { settingsSection = 0; sheet = .settings } label: {
                            HStack(spacing: 6) { Image(systemName: "gearshape"); Text("Settings") }.fixedSize()
                        }
                        .disabled(busy).keyboardShortcut(",", modifiers: .command).help("Settings")
                    }
                }
                .onAppear { other = pairing.otherMac() }
                .onChange(of: pairing.saved) { _, _ in other = pairing.otherMac() }
                .onChange(of: pairing.direct) { _, _ in
                    other = pairing.otherMac()
                    // A just-selected suggestion takes precedence over a
                    // previous address while switching back to Local Wi-Fi.
                    if pairing.direct || model.host.isEmpty { model.restoreAddress(pairing) }
                }
                .onChange(of: pairing.enrollments) { _, _ in
                    if sheet == .pair { sheet = nil }
                }
                .onChange(of: sheet) { previous, current in
                    guard previous == .pair, current != .pair else { return }
                    pairing.cancelInvitation()
                    if let origin = pairingOrigin, pairing.enrollments == origin.enrollments {
                        chooseRoute(origin.direct)
                    }
                    pairingOrigin = nil
                }
                .sheet(item: $sheet, onDismiss: { other = pairing.otherMac() }) { destination in
                    sheetContents(destination)
                }
        }
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(cards.isEmpty ? "Connect to a computer" : "Saved Computers")
                    .font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if model.busy {
                    Text(model.status).foregroundStyle(NearviewStyle.studioDetail)
                    Button("Cancel", action: model.disconnect).keyboardShortcut(.cancelAction)
                } else {
                    Button {
                        nearby.findHosts()
                        sheet = .nearby
                    } label: { Label("Nearby Computers", systemImage: "wifi") }
                        .buttonStyle(DesktopAction(.secondary))
                        .disabled(busy || pairing.removalFailed)
                        .help("Look for computers on this local network for eight seconds")
                }
            }
            if cards.isEmpty {
                firstRun.disabled(busy)
            } else {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(cards) { item in
                        SavedDesktopCard(desktop: item, connect: { connect(item, control: $0) }, manage: {
                            if select(item) { sheet = .verify }
                        }, editAddress: {
                            if select(item) { pendingControl = false; sheet = .address }
                        }, defaultAction: sheet == nil && (cards.count == 1 || item.direct == pairing.direct))
                        .disabled(busy || pairing.removalFailed)
                    }
                    if cards.count == 1 { additionalComputer.disabled(busy) }
                }.frame(maxHeight: 374)
            }
            if !model.error.isEmpty {
                Label(model.error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(NearviewStyle.studioDetail).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !pairing.notice.isEmpty && pairing.saved == nil {
                Text(pairing.notice).font(.callout).foregroundStyle(NearviewStyle.studioDetail)
            }
        }
        .padding(20).frame(maxWidth: 920, maxHeight: 520, alignment: .topLeading)
        .frame(minWidth: 612, maxWidth: .infinity, minHeight: 394, maxHeight: .infinity, alignment: .top)
        .background(NearviewStyle.studioCanvas)
    }
    private var firstRun: some View {
        DesktopCard(padding: 24) {
            HStack(spacing: 24) {
                MacEmblem(direct: true).frame(minWidth: 170, maxWidth: 256, maxHeight: 230)
                VStack(alignment: .leading, spacing: 16) {
                    Text("Pair your first computer").font(.system(size: 18, weight: .semibold))
                    Label("Open Nearview Host on your Mac or PC.", systemImage: "1.circle")
                    Label("Choose Pair Device.", systemImage: "2.circle")
                    Label("Scan or paste the code here.", systemImage: "3.circle")
                    Button(action: openPairing) { Label("Pair Computer", systemImage: "qrcode.viewfinder") }
                        .buttonStyle(DesktopAction(.primary, wide: true))
                        .keyboardShortcut(sheet == nil ? .defaultAction : nil)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    private var additionalComputer: some View {
        Button(action: openPairing) {
            VStack(spacing: 12) {
                Image(systemName: "plus.circle").font(.system(size: 28, weight: .medium))
                    .foregroundStyle(NearviewStyle.studioAction)
                Text("Pair Computer").font(.headline)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(NearviewStyle.studioBorder, style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
            }
        }.buttonStyle(.plain)
    }
    private func openPairing() {
        guard !busy else { return }
        // Suggest the empty transport without losing the active saved card
        // if the user closes the sheet before enrollment completes.
        if pairing.saved != nil {
            pairingOrigin = (pairing.direct, pairing.enrollments)
            if other == nil, pairing.supportsDirect { chooseRoute(!pairing.direct) }
        }
        sheet = .pair
    }
    private func chooseRoute(_ direct: Bool) {
        guard !busy, !pairing.removalFailed, direct != pairing.direct else { return }
        pairing.selectDirect(direct)
        model.restoreAddress(pairing)
        other = pairing.otherMac()
    }
    private func select(_ item: SavedDesktop) -> Bool {
        guard !busy, !pairing.removalFailed else { return false }
        chooseRoute(item.direct)
        guard pairing.direct == item.direct, pairing.saved == item.pin else {
            model.error = "Pairing changed. Verify this computer before connecting."
            return false
        }
        return true
    }
    private func connect(_ item: SavedDesktop, control: Bool) {
        guard select(item) else { return }
        if !pairing.validPolicy {
            settingsSection = 0
            sheet = .settings
        } else if model.canConnect(pairing) {
            model.offerInput = control && model.canOfferInput(pairing)
            model.connect(pairing)
        } else if !pairing.direct {
            pendingControl = control
            sheet = .address
        }
    }
    private func remove() {
        model.disconnect()
        model.setEndpoint("", QUICLink.port)
        pairing.revoke()
        sheet = nil
    }

    @ViewBuilder private func sheetContents(_ page: ViewerSheet) -> some View {
        switch page {
        case .pair:
            DesktopSheet("Pair Computer", symbol: "qrcode.viewfinder") {
                if !pairing.busy { network }
                DesktopPairing(pairing, setEndpoint: model.setEndpoint)
            }
        case .verify:
            DesktopSheet("Verify ID", symbol: "checkmark.shield") {
                DesktopDevice(pairing, revoke: remove)
            }
        case .nearby:
            DesktopSheet("Nearby Computers", symbol: "wifi") {
                Text("Choose an address on your network. Check the computer’s ID before connecting.")
                    .foregroundStyle(NearviewStyle.studioDetail)
                NearbyComputers(nearby, title: "Search Again") { address in
                    guard !busy, !pairing.removalFailed else { return }
                    chooseRoute(false)
                    guard !pairing.direct else { return }
                    model.setEndpoint(address, QUICLink.port)
                    pendingControl = false
                    sheet = pairing.saved == nil ? .pair : .address
                }
            }
        case .address:
            DesktopSheet("Computer Address", symbol: "network") { addressEditor }
        case .settings:
            DesktopSheet("Settings", symbol: "gearshape") {
                DesktopSegments("Settings", selection: $settingsSection, choices: [
                    ("Connection", "network", 0), ("Video", "display", 1), ("Gestures", "hand.draw", 2)
                ])
                if settingsSection == 0 {
                    network
                    if pairing.direct { DesktopRelaySettings(pairing) }
                    else { addressEditor }
                } else if settingsSection == 2 {
                    DesktopCard {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Trackpad Gestures").font(.headline)
                            TrackpadSettings(platform: pairing.savedPlatform)
                        }
                    }
                } else {
                    DesktopCard {
                        VStack(alignment: .leading, spacing: 14) {
                            Picker("Renderer", selection: $model.path) {
                                ForEach(RenderPath.allCases) { Text($0.rawValue).tag($0) }
                            }.pickerStyle(.segmented)
                            if model.path == .metal {
                                Toggle("VSync · \(model.syncLabel)", isOn: $model.syncToDisplay)
                            }
                            Toggle("Save timing trace locally", isOn: $model.record)
                            ReportButton(model.reports)
                        }
                    }
                }
                DesktopSupport()
            }
        }
    }
    @ViewBuilder private var network: some View {
        if pairing.supportsDirect {
            DesktopSegments("Network", selection: Binding(get: { pairing.direct }, set: chooseRoute),
                            choices: [("Anywhere", "globe", true), ("Local Wi-Fi", "wifi", false)])
                .disabled(pairing.removalFailed)
        }
    }
    private var addressEditor: some View {
        DesktopCard {
            VStack(alignment: .leading, spacing: 12) {
                Label("Local Wi-Fi", systemImage: "wifi").font(.headline)
                HStack {
                    TextField("Private address or network name", text: $model.host).controlSize(.large)
                        .textFieldStyle(.roundedBorder).focused($addressFocused)
                    Button("This Mac") { model.host = LAN.loopbackOnly.address }
                }
                NearbyComputers(nearby) { model.host = $0; addressFocused = false }
                if model.host == LAN.loopbackOnly.address {
                    Text("Same-Mac viewing keeps control off.").font(.callout)
                } else if !model.host.isEmpty && !LAN.validCandidate(model.host) {
                    Text("Use a private address or local network name.").font(.callout)
                }
                if sheet == .address {
                    Toggle("Request control", isOn: $pendingControl).disabled(!model.canOfferInput(pairing))
                    Button {
                        model.offerInput = pendingControl && model.canOfferInput(pairing)
                        sheet = nil
                        model.connect(pairing)
                    } label: { Label("Connect", systemImage: "arrow.right.circle.fill") }
                        .buttonStyle(DesktopAction(.primary, wide: true))
                        .keyboardShortcut(.defaultAction).disabled(!model.canConnect(pairing))
                }
            }
        }
        .onAppear { if sheet == .address { addressFocused = true } }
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
    @State private var localViewport: Viewport?

    var body: some View {
        GeometryReader { area in
            let crop = localViewport.flatMap { view in
                view.geometry == dimensions && view.size == area.size && model.interactive ? view.frame : nil
            }
            VideoSurface(mailbox: mailbox, path: model.path, trace: trace, settings: model.presentation,
                         coded: dimensions, contentFrame: crop) {
                guard model.receiver?.mailbox === mailbox, model.geometry == dimensions else { return }
                model.disconnect()
                model.error = "Rendering failed. Choose AVFoundation and reconnect."
            }
            .id(dimensions.generation)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(NearviewStyle.canvas)
            .overlay {
                if model.interactive, let input = model.input, !model.showOptions, !model.showGestures {
                    MacInputSurface(input: input, dimensions: dimensions, localControls: localControls,
                                    localViewport: $localViewport, fps: { model.receiver?.pointerFPS ?? 60 }) {
                        guard model.input === input, model.geometry == dimensions else { return }
                        model.disconnect()
                    }
                }
            }
            .onChange(of: area.size) { _, _ in localViewport = nil }
            .onChange(of: dimensions) { _, _ in localViewport = nil }
            .onChange(of: model.interactive) { _, live in if !live { localViewport = nil } }
        }
        .overlay(alignment: .top) {
            GeometryReader { space in
                VStack(alignment: .center, spacing: 8) {
                    if model.chrome.visible {
                        strip(compact: space.size.width < 580, showRoute: space.size.width >= 740)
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
            if case .active(let point) = phase, model.chrome.shouldReveal(atTopDistance: point.y) {
                model.chrome.reveal()
            }
        }
        .frame(minWidth: 480, minHeight: 320)
        .sheet(isPresented: $model.showGestures, onDismiss: {
            if !TrackpadPreferences.read().localPinch { localViewport = nil }
        }) {
            DesktopSheet("Trackpad Gestures", symbol: "hand.draw", height: 510) {
                DesktopCard {
                    VStack(alignment: .leading, spacing: 14) {
                        if !model.offerInput {
                            Label("View Only. Choose Control when connecting to use remote gestures.", systemImage: "eye")
                                .foregroundStyle(NearviewStyle.studioDetail).fixedSize(horizontal: false, vertical: true)
                        }
                        TrackpadSettings(platform: model.gesturePlatform, guideFirst: true,
                                         legacy: model.offerInput && !model.supportsGestures)
                    }
                }
            }
        }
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
        HStack(spacing: compact ? 4 : 8) {
            role
            if showRoute, let route = model.route {
                DesktopBadge(route.desktopLabel, symbol: "network", tone: route == .direct ? .live : .standard)
            }
            if let list = model.displays, list.displays.count > 1 {
                DisplaySwitcher(list, choose: model.selectDisplay)
            } else {
                DesktopToolLabel("Display", symbol: "display")
                    .foregroundStyle(NearviewStyle.action)
                    .accessibilityValue("One shared display").help("One shared display")
            }
            if let quality = model.quality {
                QualitySwitcher(quality) { model.receiver?.selectQuality($0) }
            } else {
                DesktopToolLabel("Quality", symbol: "slider.horizontal.3")
                    .foregroundStyle(NearviewStyle.action)
                    .accessibilityValue("Set by host").help("Quality is set by the host")
            }
            SessionAudio(tools: model.tools)
            Button { model.showHUD.toggle() } label: {
                DesktopToolLabel("Stats", symbol: "gauge.with.dots.needle.50percent")
                    .foregroundStyle(model.showHUD ? NearviewStyle.action : .white)
            }
            .sessionAction("Stats", help: "Show statistics (⌥⌘I)")
            .accessibilityValue(model.showHUD ? "Shown" : "Hidden")
            if !compact {
                Button { NSApp.mainWindow?.toggleFullScreen(nil) } label: {
                    DesktopToolLabel("Full Screen", symbol: "arrow.up.left.and.arrow.down.right", width: 68)
                }
                .sessionAction("Full Screen", help: "Toggle full screen (⌃⌘F)")
            }
            SessionOptionsButton(model: model, tools: model.tools, compact: compact)
            Rectangle().fill(.white.opacity(0.24)).frame(width: 1, height: 28)
            Button(role: .destructive, action: model.disconnect) {
                DesktopToolLabel("Disconnect", symbol: "xmark.circle.fill", width: 70)
                    .foregroundStyle(NearviewStyle.exit)
            }
            .keyboardShortcut(.cancelAction)
            .sessionAction("Disconnect", help: "Disconnect (Esc)")
        }
        .fixedSize().padding(.leading, 7).padding(.trailing, 14).frame(height: 58)
        .foregroundStyle(.white).buttonStyle(.plain)
        .background {
            if opaqueControls {
                Capsule().fill(NearviewStyle.canvas)
            } else {
                Capsule().fill(.ultraThinMaterial).overlay { Capsule().fill(NearviewStyle.panel) }
            }
        }
        .overlay { Capsule().strokeBorder(.white.opacity(0.2)).allowsHitTesting(false) }
        .clipShape(Capsule())
        .environment(\.colorScheme, .dark)
    }
    @ViewBuilder private var role: some View {
        if model.canToggleInput {
            Button(action: model.toggleInput) { roleLabel }
                .sessionAction(model.inputLabel, help: model.interactive ? "Pause control" : "Resume control")
        } else {
            roleLabel
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.inputLabel)
                .help(model.needsApproval ? "Approve control on the host" : "View only")
        }
    }
    private var roleLabel: some View {
        DesktopToolLabel(model.interactive ? "Control" : "View",
                         symbol: model.interactive ? "cursorarrow.rays" : model.needsApproval ? "lock.fill" : "eye",
                         width: 68)
            .foregroundStyle(model.interactive ? NearviewStyle.canvas : model.needsApproval ? NearviewStyle.warning : .white)
            .background(model.interactive ? NearviewStyle.controlFill : .white.opacity(0.10), in: Capsule())
    }
}

private struct SessionActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.white.opacity(configuration.isPressed ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 8))
    }
}

private extension View {
    func sessionAction(_ name: String, help: String) -> some View {
        buttonStyle(SessionActionStyle()).accessibilityLabel(name).help(help)
    }
}

private struct SessionAudio: View {
    @ObservedObject var tools: SessionTools
    var body: some View {
        if tools.hasAudio {
            Button { tools.muted.toggle() } label: {
                DesktopToolLabel("Audio", symbol: tools.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
            .sessionAction("Audio", help: tools.muted ? "Unmute audio" : "Mute audio")
            .accessibilityValue(tools.muted ? "Muted" : "Live")
        } else {
            DesktopToolLabel("Audio", symbol: "speaker.slash")
                .foregroundStyle(NearviewStyle.action)
                .accessibilityValue("Unavailable").help("Audio is off at the host")
        }
    }
}

private struct SessionOptionsButton: View {
    @ObservedObject var model: MacModel
    @ObservedObject var tools: SessionTools
    let compact: Bool
    var body: some View {
        Button { model.showOptions.toggle() } label: {
            DesktopToolLabel("More", symbol: "ellipsis.circle")
                .foregroundStyle(tools.optedIn ? NearviewStyle.action : .white)
        }
        .sessionAction("More", help: "Clipboard, volume and session settings")
        .accessibilityValue(tools.textStatus)
        .popover(isPresented: $model.showOptions, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Session settings").font(.headline)
                    Spacer()
                    Button("Done") { model.showOptions = false }.keyboardShortcut(.cancelAction)
                }
                Button {
                    model.releaseInput()
                    model.showOptions = false
                    model.showGestures = true
                } label: { Label("Gestures", systemImage: "hand.draw") }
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
                if compact {
                    Button {
                        model.showOptions = false
                        NSApp.mainWindow?.toggleFullScreen(nil)
                    } label: { Label("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") }
                }
                Toggle("VSync · \(model.syncLabel)", isOn: $model.syncToDisplay).disabled(model.path != .metal)
                ReportButton(model.reports)
            }
            .padding(16).frame(width: 328).buttonStyle(.automatic)
        }
    }
}

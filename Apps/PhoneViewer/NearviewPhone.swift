import ClientCore
import Foundation
import InputCore
import MediaCore
import Network
import SharedProtocol
import SwiftUI
import TransportCore
import UIKit

struct PhoneScene: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject var model: PhoneModel
    @ObservedObject var pairing: Pairing
    var body: some View {
        ZStack {
            if let stream = model.receiver, let geometry = model.geometry, model.rendererReady {
                RemoteScreen(
                    model: model, input: model.input, mailbox: stream.mailbox, trace: stream.trace,
                    geometry: geometry, selectDisplay: { stream.selectDisplay($0) },
                    selectQuality: { stream.selectQuality($0) })
            } else if model.reconnecting {
                ReconnectingPhone(model: model)
            } else {
                ConnectPhone(model: model, pairing: pairing)
            }
            if model.veiled {
                Color(uiColor: .systemBackground).ignoresSafeArea()
                    .overlay(Label("Nearview locked", systemImage: "lock.fill"))
            }
        }
        .modifier(PrivacyEvents(model: model))
        .task(id: model.path) { await model.prepareRenderer() }
        .onChange(of: phase, initial: true) { _, new in
            if new == .active {
                model.foreground()
            } else {
                pairing.cancelInvitation()
                model.suspend()
            }
        }
    }
}

@MainActor final class PhoneModel: ObservableObject {
    @Published var address = "" {
        didSet {
            if oldValue != address {
                port = QUICLink.port
                retry = false
            }
        }
    }
    @Published private(set) var resolving = false
    @Published private(set) var retry = false
    private var lookup: Task<Void, Never>?
    private var port = QUICLink.port
    func setEndpoint(_ name: String, _ port: UInt16) {
        address = name
        self.port = port
        message = ""
        endSearch()
    }
    @Published var receiver: Receiver?
    @Published var displays: DisplayInventory?
    @Published var quality: QualityStatus?
    private var preferredQuality = ViewingQuality.sharpText
    @Published var geometry: Geometry?
    @Published var veiled = true
    @Published var message = ""
    @Published var info = "View only"
    @Published var shortInfo = ""
    @Published var highRTT = false
    @Published var path = RenderPath.metal
    enum MetalState { case pending, preparing, ready, failed }
    @Published private(set) var metalState = MetalState.pending
    var rendererReady: Bool { path != .metal || metalState == .ready }
    @Published var record = false
    @Published var interactive = false
    @Published private(set) var canToggleInput = false
    var inputLabel: String { interactive ? "Interactive" : canToggleInput ? "View Only" : "View Only (Approve on Mac)" }
    func reflect(_ remote: RemoteController) {
        controller = remote
        canToggleInput = remote.canToggle
        interactive = remote.viewerInputEnabled
        policy.apply(interactive ? .localGrant : .revoke)
        input.use(interactive ? remote : nil)
        if interactive, let cursor = remote.cursor { input.reconcile(cursor) }
    }
    func toggleInput() {
        guard canToggleInput, let controller else { return }
        guard controller.setInputEnabled(!interactive) else {
            if !controller.hostInteractiveAuthorized { reflect(controller) }
            return
        }
        reflect(controller)
    }
    let input = PhoneInput()
    let tools = SessionTools()
    @Published var viewport = ViewportState()
    private var controller: RemoteController?
    private var pathState = MobilePathState(tunnel: false)
    private var monitors = [NWPathMonitor]()
    private var timer: Timer?
    private var batteryWasEnabled = false
    private var shield = [UIView]()
    private var policy = MobilePolicy()
    @Published private(set) var searching = false
    @Published private(set) var suggestions = [String]()
    @Published private(set) var searchNote = ""
    private var browser: NWBrowser?
    func prepareRenderer() async {
        guard !rendererReady, metalState != .preparing else { return }
        metalState = .preparing
        do {
            try await VideoCanvas.preparePhoneMetal()
            metalState = .ready
        } catch {
            metalState = .failed
        }
    }
    func findHosts() {
        guard receiver == nil, !veiled, browser == nil else { return }
        searchNote = ""
        suggestions.removeAll()
        let parameters = NWParameters.udp
        parameters.includePeerToPeer = false
        parameters.requiredInterfaceType = .wifi
        parameters.prohibitedInterfaceTypes = [.cellular, .other]
        let search = NWBrowser(
            for: .bonjourWithTXTRecord(type: Discovery.type, domain: Discovery.domain), using: parameters)
        search.browseResultsChangedHandler = { [weak self, weak search] results, _ in
            DispatchQueue.main.async {
                guard let self, let search, self.browser === search, !self.veiled, self.receiver == nil else { return }
                let addresses: [String] = results.compactMap { result in
                    guard case .bonjour(let record) = result.metadata, let ip = Discovery.address(in: record),
                        LAN.route(to: ip)?.loopback == false
                    else { return nil }
                    return ip
                }
                self.suggestions = Array(Set(addresses).sorted().prefix(8))
            }
        }
        search.stateUpdateHandler = { [weak self, weak search] state in
            switch state {
            case .failed, .waiting:
                DispatchQueue.main.async {
                    guard let self, let search, self.browser === search else { return }
                    self.endSearch()
                    self.searchNote = "Check Wi-Fi and Local Network access, or enter the Mac’s address."
                }
            default: break
            }
        }
        browser = search
        searching = true
        search.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak search] in
            guard let self, let search, self.browser === search else { return }
            self.endSearch(keepResults: true)
            if self.suggestions.isEmpty { self.searchNote = "No hosts found. Check sharing or enter the address." }
        }
    }
    func endSearch(keepResults: Bool = false) {
        let old = browser
        browser = nil
        old?.cancel()
        searching = false
        searchNote = ""
        if !keepResults { suggestions.removeAll() }
    }
    private var returning = ViewerReturn()
    private weak var activePairing: Pairing?
    private var retryTask: Task<Void, Never>?
    @Published private(set) var reconnecting = false
    private func endpoint(_ pairing: Pairing) -> ViewerReturn.Endpoint? {
        guard let local = pairing.localPin, let peer = pairing.saved else { return nil }
        if pairing.direct {
            guard let saved = pairing.destination else { return nil }
            return .init(address: saved, port: 49515, viewer: local, host: peer)
        }
        return .init(address: address, port: port, viewer: local, host: peer)
    }
    func connect(_ pairing: Pairing) {
        guard receiver == nil, !resolving, !reconnecting, !veiled, rendererReady,
            endpoint(pairing) != nil
        else { return }
        endSearch()
        guard pairing.direct || LAN.validCandidate(address) else {
            message = "Enter a private IP or MagicDNS name. This phone cannot use loopback."
            return
        }
        returning.cancel()
        activePairing = pairing
        retry = true
        attempt(pairing)
    }
    private func attempt(_ pairing: Pairing) {
        guard receiver == nil, !resolving, !veiled, rendererReady else { return }
        guard let destination = endpoint(pairing), !pairing.busy,
            !reconnecting || destination == returning.endpoint
        else {
            disconnect()
            return
        }
        message = ""
        if pairing.direct {
            resolving = true
            lookup = Task { [weak self, weak pairing] in
                guard let self, let pairing, !Task.isCancelled else { return }
                do {
                    let request = try pairing.preparePeer()
                    let channel = try await request.dial()
                    guard !Task.isCancelled, !self.veiled, self.endpoint(pairing) == destination,
                        self.receiver == nil, self.rendererReady
                    else {
                        channel.disconnect()
                        if !Task.isCancelled { self.disconnect() }
                        return
                    }
                    self.resolving = false
                    let stream = try Receiver(
                        peer: request.target.pin, trace: Trace.session(record: self.record, role: "phone"),
                        direct: channel, offersInput: true, preferredQuality: self.preferredQuality,
                        resuming: self.returning.generation)
                    try self.prepare(stream)
                    self.watchPaths(for: stream, tunnel: false)
                    stream.start()
                } catch {
                    guard !Task.isCancelled else { return }
                    self.failed(error as? Fault ?? .transport)
                }
            }
            return
        }
        if !LAN.isPrivateName(destination.address) {
            open(pairing, host: destination.address)
            return
        }
        resolving = true
        lookup = Task { [weak self] in
            let resolved = try? await LAN.resolve([destination.address])
            guard let self, !self.veiled, !Task.isCancelled else { return }
            self.resolving = false
            guard destination == self.endpoint(pairing) else {
                self.disconnect()
                return
            }
            guard let resolved else {
                self.failed(.transport)
                return
            }
            self.open(pairing, host: resolved)
        }
    }
    private func open(_ pairing: Pairing, host: String) {
        guard receiver == nil, !veiled, rendererReady, let local = pairing.identity, let remote = pairing.saved else {
            disconnect()
            return
        }
        guard let route = LAN.route(to: host), !route.loopback else {
            failed(.transport)
            return
        }
        do {
            let stream = try Receiver(
                host: host, port: port, identity: local, peer: remote,
                trace: Trace.session(record: record, role: "phone"),
                offersInput: true, viaOverlay: LAN.overlayDestination(address),
                preferredQuality: preferredQuality, resuming: returning.generation)
            try prepare(stream)
            watchPaths(for: stream, tunnel: route.tunnel)
            stream.start()
        } catch { failed(error as? Fault ?? .hardware) }
    }
    private func failed(_ why: Fault) {
        closeStream()
        if let delay = returning.retryDelayMS(for: why), !veiled {
            scheduleReturn(after: delay)
            return
        }
        let direct = activePairing?.direct == true
        disconnect()
        switch why {
        case .localNetworkDenied:
            message = "Allow Local Network for Nearview in Settings, then connect again."
        case .hostStopped:
            message = "Sharing ended on the Mac."
        case .closed: message = "The host ended the session."
        case .hardware: message = "Video decoding is unavailable. Try H.264 RealTime on the host."
        default:
            message =
                direct
                ? "Check sharing on the Mac and the relay policy, then reconnect."
                : "Check the host, Wi-Fi or VPN, then reconnect."
        }
    }
    private func scheduleReturn(after delay: Int) {
        guard let pairing = activePairing, let destination = returning.endpoint,
            destination == endpoint(pairing), !veiled
        else {
            disconnect()
            return
        }
        reconnecting = true
        message = ""
        retryTask?.cancel()
        retryTask = Task { [weak self, weak pairing] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard !Task.isCancelled, let self, let pairing, !self.veiled, self.reconnecting,
                self.returning.endpoint == destination
            else { return }
            self.attempt(pairing)
        }
    }
    private func watchPaths(for stream: Receiver, tunnel: Bool) {
        pathState = MobilePathState(tunnel: tunnel)
        let watcher = NWPathMonitor()
        watcher.pathUpdateHandler = { [weak self, weak stream] path in
            if let stream, stream.isDirect {
                stream.notifyNetworkChange()
                return
            }
            let change = MobilePathState.Observation.path(
                wifi: path.usesInterfaceType(.wifi), cellular: path.usesInterfaceType(.cellular),
                other: path.usesInterfaceType(.other), expensive: path.isExpensive, available: path.status == .satisfied
            )
            DispatchQueue.main.async { self?.checkPath(change, stream: stream) }
        }
        monitors = [watcher]
        if tunnel {
            // The default interface can remain utun across a carrier change.
            let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
            wifi.pathUpdateHandler = { [weak self, weak stream] path in
                let connected = path.status == .satisfied
                DispatchQueue.main.async { self?.checkPath(.wifiAvailable(connected), stream: stream) }
            }
            monitors.append(wifi)
        }
        let queue = DispatchQueue(label: "nearview.mobile-path")
        for monitor in monitors { monitor.start(queue: queue) }
    }
    private func checkPath(_ change: MobilePathState.Observation, stream: Receiver?) {
        guard let stream, receiver === stream, pathState.needsReconnect(after: change) else { return }
        if UIApplication.shared.applicationState == .active {
            failed(.transport)
        } else {
            suspend()
        }
    }
    /// Bind the viewer before starting transport. The app validates the host and
    /// installs its Wi-Fi monitor in connect(_:) for every production session.
    func prepare(_ stream: Receiver) throws {
        guard receiver == nil, !veiled, rendererReady else { throw Fault.state }
        stream.audio?.set(muted: tools.muted, volume: tools.volume)
        receiver = stream
        let remote = RemoteController(session: stream.session, trace: stream.trace) { [weak stream] p in
            stream?.send(p.kind, id: p.id, body: p.body) ?? false
        }
        controller = remote
        input.pointerFPS = { [weak stream] in stream?.pointerFPS ?? 60 }
        stream.onControl = { [weak self, weak stream, weak remote] packet in
            guard let remote else { throw Fault.closed }
            try remote.receive(packet)
            guard packet.kind != .challenge else { return }
            DispatchQueue.main.async {
                guard let self, let stream, self.receiver === stream, !self.veiled else { return }
                if packet.kind == .cursor {
                    if self.interactive, let sample = remote.cursor { self.input.reconcile(sample) }
                } else if packet.kind != .pipeline || remote.hostInteractiveAuthorized {
                    self.reflect(remote)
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
                self.viewport = ViewportState()
                self.input.releaseLocal()
            }
        }
        stream.onView = { [weak self, weak stream, weak remote] geometry in
            remote?.setGeometry(geometry.generation)
            DispatchQueue.main.async {
                guard let self, let stream, self.receiver === stream, !self.veiled else {
                    stream?.stop()
                    return
                }
                if let pairing = self.activePairing, let destination = self.endpoint(pairing) {
                    self.returning.connected(destination, generation: stream.sharingGeneration)
                }
                self.reconnecting = false
                self.policy.apply(.connected)
                self.interactive = false
                self.canToggleInput = false
                self.input.use(nil)
                self.viewport = ViewportState()
                self.tools.attach(stream)
                self.geometry = geometry
                self.info = "View only"
            }
        }
        stream.onStop = { [weak self, weak stream] why in
            DispatchQueue.main.async {
                guard let self, let stream, self.receiver === stream else { return }
                self.failed(why)
            }
        }
        batteryWasEnabled = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.stats() }
        }
    }
    private func stats() {
        guard let receiver else { return }
        tools.refreshAudioStatus()
        let hw = receiver.hardware.map { $0 ? "HW" : "SW" } ?? (receiver.trace.total(.decoded) > 0 ? "HW unknown" : "…")
        let path = receiver.trace.features.path.snapshot
        let rtt = path?.rttReading ?? "—"
        let active = receiver.trace.features.path.transport
        let link = active?.route.rawValue ?? (path?.link == .wan ? "WAN" : "LAN")
        highRTT = active == nil && path?.highRTT == true
        let thermal = ProcessInfo.processInfo.thermalState
        receiver.trace.mark(.thermal, count: thermal.rawValue)
        let charge = UIDevice.current.batteryLevel
        let power = charge >= 0 ? " · \(Int(charge*100))%" : ""
        let heat = thermal.rawValue >= 2 ? " · Hot" : ""
        shortInfo = receiver.trace.failed ? "Trace incomplete" : "\(link) · \(rtt)\(heat)"
        info = receiver.trace.failed ? "Timing trace incomplete" : "\(hw) · \(link) · \(rtt) RTT\(power)\(heat)"
    }
    func disconnect() {
        returning.cancel()
        activePairing = nil
        reconnecting = false
        message = ""
        closeStream()
        input.forgetLayout()
    }
    private func closeStream() {
        retryTask?.cancel()
        retryTask = nil
        lookup?.cancel()
        lookup = nil
        resolving = false
        endSearch()
        let current = receiver
        tools.detach()
        input.use(nil)
        controller?.invalidate()
        controller = nil
        input.setOptionsVisible(false)
        interactive = false
        canToggleInput = false
        policy.apply(.disconnected)
        timer?.invalidate()
        timer = nil
        for monitor in monitors { monitor.cancel() }
        monitors.removeAll()
        if current != nil { UIDevice.current.isBatteryMonitoringEnabled = batteryWasEnabled }
        receiver = nil
        displays = nil
        quality = nil
        geometry = nil
        viewport = ViewportState()
        info = "View only"
        shortInfo = ""
        highRTT = false
        current?.stop()
    }
    func suspend(background: Bool = false) {
        veiled = true
        // SwiftUI updates may be deferred until after the app-switcher snapshot.
        // Cover the app's content windows synchronously, including a window that
        // lost key status to a system prompt. Never alter system overlay windows.
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows
            where window.windowLevel == .normal && !window.isHidden
                && window.rootViewController != nil
            {
                if let mask = shield.first(where: { $0.superview === window }) {
                    window.bringSubviewToFront(mask)
                    continue
                }
                let mask = UIView(frame: window.bounds)
                mask.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                mask.backgroundColor = .systemBackground
                mask.isOpaque = true
                mask.accessibilityViewIsModal = true
                mask.isAccessibilityElement = true
                mask.accessibilityLabel = "Nearview locked"
                window.addSubview(mask)
                shield.append(mask)
            }
        }
        policy.apply(background ? .background : .inactive)
        returning.suspend()
        reconnecting = false
        closeStream()
    }
    func foreground() {
        policy.apply(.foreground)
        for mask in shield { mask.removeFromSuperview() }
        shield = []
        veiled = false
        if returning.resume() != nil { scheduleReturn(after: 0) }
    }
}

/// UIKit posts these on the main thread. Stay synchronous so an inactive
/// scene cannot send another tap while SwiftUI schedules its next render.
struct PrivacyEvents: ViewModifier {
    let model: PhoneModel
    var center = NotificationCenter.default
    func body(content: Content) -> some View {
        content
            .onReceive(center.publisher(for: UIApplication.willResignActiveNotification)) { _ in model.suspend() }
            .onReceive(center.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                model.suspend(background: true)
            }
            .onReceive(center.publisher(for: UIScene.willDeactivateNotification)) { _ in model.suspend() }
            .onReceive(center.publisher(for: UIScene.didEnterBackgroundNotification)) { _ in
                model.suspend(background: true)
            }
    }
}

private struct ReconnectingPhone: View {
    @ObservedObject var model: PhoneModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                if reduceMotion {
                    Image(systemName: "network").accessibilityHidden(true)
                } else {
                    ProgressView().accessibilityHidden(true)
                }
                Text("Reconnecting…").font(.headline)
            }
            Text("The Mac will confirm your access.").font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Disconnect", action: model.disconnect)
                .controlSize(.large).buttonStyle(.bordered)
                .frame(minHeight: 44).keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}

struct ConnectPhone: View {
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var model: PhoneModel
    @ObservedObject var pairing: Pairing
    @FocusState private var editing: Bool
    @ScaledMetric(relativeTo: .body) private var addressSize: CGFloat = 17
    @ViewBuilder private var rendererActions: some View {
        Button("Retry Metal") { Task { await model.prepareRenderer() } }.frame(minHeight: 44)
        Button("Use AVFoundation") { model.path = .sampleBuffer }.frame(minHeight: 44)
    }
    var body: some View {
        NavigationStack {
            Form {
                if pairing.supportsDirect {
                    Section {
                        SetupMenu(
                            "Connection",
                            selection: Binding(
                                get: { pairing.direct },
                                set: {
                                    editing = false
                                    model.endSearch()
                                    model.message = ""
                                    pairing.selectDirect($0)
                                }),
                            title: pairing.direct ? "Direct P2P (No VPN)" : "LAN or overlay"
                        ) {
                            Text("Direct P2P (No VPN)").tag(true)
                            Text("LAN or overlay").tag(false)
                        }.disabled(model.receiver != nil || model.resolving || pairing.busy)
                    }
                }
                if !pairing.direct {
                    Section {
                        TextField("Private IP or MagicDNS name", text: $model.address, axis: .vertical)
                            .lineLimit(1...5).submitLabel(.done)
                            // The vertical editor can inherit the form's much larger font
                            // and visually hyphenate a hostname during comparison.
                            .font(.system(size: min(addressSize, 27), design: .monospaced))
                            .accessibilityLabel("Private IP or MagicDNS name")
                            .accessibilityShowsLargeContentViewer()
                            .keyboardType(.asciiCapable).textInputAutocapitalization(.never).textContentType(nil)
                            .autocorrectionDisabled()
                            .focused($editing).disabled(model.receiver != nil || model.resolving)
                        if model.receiver == nil && !model.resolving {
                            if model.searching {
                                HStack {
                                    ProgressView()
                                    Text("Looking on Wi-Fi…")
                                    Spacer()
                                    Button("Cancel") { model.endSearch() }
                                }
                            } else {
                                Button("Find nearby hosts") {
                                    editing = false
                                    model.findHosts()
                                }
                            }
                            ForEach(model.suggestions, id: \.self) { address in
                                Button {
                                    model.address = address
                                    model.endSearch()
                                } label: {
                                    Label(address, systemImage: "desktopcomputer").fontDesign(.monospaced)
                                }.accessibilityHint(
                                    "Fills in the address. Check it against the host before connecting.")
                            }
                            if !model.searchNote.isEmpty {
                                Text(model.searchNote).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("LAN or overlay")
                    } footer: {
                        Text(
                            "Enter a private address, scan a code or find a nearby Mac on Wi-Fi."
                        )
                    }
                }
                Section {
                    DevicePairing(
                        pairing, active: model.receiver != nil || model.resolving, setEndpoint: model.setEndpoint
                    ) {
                        model.disconnect()
                        pairing.revoke()
                    }
                    .padding(.vertical, 8)
                }
                Section {
                    SetupMenu("Renderer", selection: $model.path, title: model.path.rawValue) {
                        ForEach(RenderPath.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Toggle(isOn: $model.record) {
                        Text("Save local trace").fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityHint("Saves timing measurements only on this iPhone")
                }.disabled(model.receiver != nil || model.resolving)

            }
            .navigationTitle("Nearview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(verticalSize == .compact || typeSize.isAccessibilitySize ? .hidden : .visible, for: .navigationBar)
            .toolbarBackground(Color(uiColor: .systemGroupedBackground), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        editing = false
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if pairing.saved != nil || model.metalState == .failed || !model.message.isEmpty || model.resolving {
                    VStack(spacing: 8) {
                        if model.rendererReady, !model.message.isEmpty {
                            Label(model.message, systemImage: "exclamationmark.triangle").font(.footnote).fixedSize(
                                horizontal: false, vertical: true)
                        }
                        if !model.rendererReady, model.metalState == .failed {
                            Label("Metal is unavailable.", systemImage: "exclamationmark.triangle").font(.subheadline)
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 24) { rendererActions }.fixedSize(horizontal: true, vertical: false)
                                VStack(spacing: 4) { rendererActions }
                            }.frame(maxWidth: .infinity)
                        } else if !model.rendererReady && pairing.saved != nil {
                            ProgressView("Preparing Metal…").frame(maxWidth: .infinity, minHeight: 44)
                        } else if model.receiver == nil && !model.resolving && pairing.saved != nil {
                            Button {
                                editing = false
                                model.connect(pairing)
                            } label: {
                                Label(model.retry ? "Reconnect" : "Connect to Mac", systemImage: "lock.fill").frame(
                                    maxWidth: .infinity, minHeight: 28)
                            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(
                                pairing.saved == nil || (!pairing.direct && model.address.isEmpty)
                                    || !pairing.validPolicy
                                    || !model.rendererReady)
                        } else if model.receiver != nil || model.resolving {
                            HStack {
                                ProgressView()
                                Text("Connecting…")
                                Spacer()
                                Button("Cancel", action: model.disconnect).controlSize(.large)
                            }
                        }
                    }.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .padding(.horizontal, 20).padding(.vertical, 12).background(.bar)
                }
            }
        }
    }
}
/// Input, HUD and keyboard publications must not reconfigure the Metal
/// surface. Only a new session, rendering path or actual viewport change
/// reaches the representable. Cursor drawing lives in the sibling UIKit pad.
private struct DesktopVideo: View, Equatable {
    let model: PhoneModel
    let mailbox: FrameMailbox, trace: Trace, geometry: Geometry
    let path: RenderPath, frame: CGRect
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.mailbox === rhs.mailbox && lhs.trace === rhs.trace
            && lhs.geometry == rhs.geometry && lhs.path == rhs.path && lhs.frame == rhs.frame
    }
    var body: some View {
        VideoSurface(mailbox: mailbox, path: path, trace: trace, coded: geometry, contentFrame: frame) {
            guard model.receiver?.mailbox === mailbox, model.geometry == geometry else { return }
            model.disconnect()
            model.message = "Choose AVFoundation and reconnect."
        }
    }
}

struct RemoteScreen: View {
    @Environment(\.verticalSizeClass) private var vertical
    private var compact: Bool { vertical == .compact }
    @Environment(\.dynamicTypeSize) private var textSize
    @ObservedObject var model: PhoneModel
    @ObservedObject var input: PhoneInput
    let mailbox: FrameMailbox, trace: Trace, geometry: Geometry
    var selectDisplay: (UInt32) -> Void = { _ in }
    var selectQuality: (ViewingQuality) -> Void = { _ in }
    @State private var showVideoHUD = false
    @ViewBuilder private var developerToggle: some View {
        if model.interactive {
            Button(action: input.toggleDev) {
                Label("Dev", systemImage: input.showDev ? "chevron.down" : "chevron.up")
                    .font(.subheadline.weight(.semibold)).frame(minWidth: 58, minHeight: 44).contentShape(.rect)
            }.accessibilityLabel("Dev bar").accessibilityShowsLargeContentViewer()
                .accessibilityValue(input.showDev ? "Expanded" : "Collapsed")
                .accessibilityHint("Switches between pointer tools and developer keys. Releases held input.")
        }
    }
    private var readings: some View {
        Button { showVideoHUD.toggle() } label: {
            HStack(spacing: 4) {
                if model.highRTT {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.nearviewControl)
                        .accessibilityLabel(PathStatistics.relayHint)
                }
                if compact && model.interactive {
                    if !model.highRTT { Image(systemName: "waveform.path.ecg").accessibilityHidden(true) }
                } else if input.hint.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        Text(model.info).fixedSize()
                        Text(model.shortInfo.isEmpty ? model.info : model.shortInfo)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                } else {
                    Text(input.hint).lineLimit(1).minimumScaleFactor(0.8)
                }
            }.font(.footnote).monospacedDigit()
                .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showVideoHUD ? "Hide Telemetry HUD" : "Show Telemetry HUD")
        .accessibilityValue(input.hint.isEmpty ? model.info : input.hint)
        .accessibilityHint(model.highRTT ? PathStatistics.relayHint : "")
    }
    @ViewBuilder private var viewActions: some View {
        if let quality = model.quality {
            QualitySwitcher(quality) { choice in
                input.releaseLocal()
                selectQuality(choice)
            }
        }
        Button {
            model.viewport = ViewportState()
        } label: {
            Text(model.viewport.zoom > 1 ? "1×" : "Fit").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.accessibilityShowsLargeContentViewer()
            .accessibilityHint("Centers the desktop and resets zoom.")
        Button {
            model.viewport.zoomIn()
        } label: {
            Image(systemName: "plus.magnifyingglass").frame(width: 46, height: 44).contentShape(.rect)
        }
        .accessibilityLabel("Zoom in")
        .accessibilityHint("Enlarges the center of the desktop.")
        .accessibilityValue(Text(model.viewport.zoom, format: .percent.precision(.fractionLength(0))))
        .disabled(model.viewport.zoom >= 4)
        .accessibilityShowsLargeContentViewer()
    }
    private var statusBar: some View {
        HStack(spacing: 4) {
            developerToggle
            readings
            Spacer(minLength: 0)
            viewActions
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge).padding(.horizontal, 16)
        .background(Color(uiColor: .systemBackground))
    }

    @ViewBuilder private func inputBar(singleRow: Bool) -> some View {
        if input.showDev {
            DevBar(input: input, library: input.library, disconnect: model.disconnect, compact: singleRow)
        } else {
            InputTools(input: input, singleRow: singleRow).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
    }
    private func desktop(_ viewport: Viewport) -> some View {
        let size = viewport.size
        return ZStack {
            DesktopVideo(model: model, mailbox: mailbox, trace: trace, geometry: geometry,
                         path: model.path, frame: viewport.frame)
            .equatable()
            .id(geometry.generation)
            .frame(width: size.width, height: size.height)
            if compact && model.interactive && !input.hint.isEmpty {
                Text(input.hint).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(8).background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                    .padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
            }
            if showVideoHUD {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.tools.videoReadings, id: \.self) { Text($0) }
                        if let path = model.tools.path { Text("Target \(path.targetReading)") }
                    }
                    .font(.caption.weight(.medium)).monospacedDigit()
                    .foregroundStyle(.white).padding(10)
                    .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 10))
                    .padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
                }
            }
        }.frame(width: size.width, height: size.height)
            .contentShape(Rectangle()).clipped()
            .overlay {
                ControlPad(input: input, viewport: viewport, interactive: model.interactive,
                           logicalWidth: model.displays?.active.logicalWidth ?? geometry.width) { next in
                    model.viewport.commit(next)
                }
                .id(geometry.generation)
            }
            .onChange(of: size) { _, _ in model.viewport.recenter() }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button(action: model.toggleInput) {
                    let badge = compact ? AnyLayout(HStackLayout(spacing: 6))
                        : AnyLayout(VStackLayout(alignment: .leading, spacing: 1))
                    badge {
                        HStack(spacing: 5) {
                            if !textSize.isAccessibilitySize || model.displays == nil {
                                Image(systemName: model.interactive ? "cursorarrow.rays" : "eye")
                                    .foregroundStyle(model.interactive ? Color.nearviewControl : Color.primary)
                            }
                            Text(model.interactive ? "Interactive" : "View Only")
                                .font(.subheadline.bold()).fixedSize(horizontal: false, vertical: true)
                        }
                        if !model.canToggleInput && !model.interactive {
                            Text("Approve on Mac").font(.caption.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, compact ? 2 : 5)
                    .foregroundStyle(Color.primary)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 13))
                    .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain).disabled(!model.canToggleInput)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge).accessibilityShowsLargeContentViewer()
                .accessibilityLabel(model.inputLabel)
                .accessibilityHint(model.canToggleInput
                    ? (model.interactive ? "Pause control and release held keys and buttons" : "Resume control")
                    : "Control requires permission on the Mac")
                Spacer(minLength: 0)
                if compact && model.interactive {
                    Group {
                        developerToggle
                        readings
                        viewActions
                    }.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    Spacer(minLength: 0)
                }
                if let list = model.displays {
                    DisplaySwitcher(list) { id in
                        input.releaseLocal()
                        selectDisplay(id)
                    }
                }
                SessionOptions(model.tools, onPresentation: input.setOptionsVisible, disconnect: model.disconnect)
                EndSessionButton(action: model.disconnect)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .layoutPriority(1).keyboardShortcut(model.interactive ? nil : .cancelAction)
            }.padding(.horizontal, 16)
                .frame(height: compact ? 44 : (textSize.isAccessibilitySize ? 76 : 54))
                .background(Color(uiColor: .systemBackground))
            GeometryReader { proxy in
                // Reserve just one key row in every mode. The taller toolbar
                // may borrow unused letterbox space, never projected pixels.
                let size = CGSize(width: proxy.size.width, height: max(0, proxy.size.height - 44))
                let viewport = try? model.viewport.resolve(size: size, geometry: geometry)
                Color.black.overlay(alignment: .top) {
                    if let viewport { desktop(viewport) }
                }.overlay(alignment: .bottom) {
                    // The video area can briefly be empty as the keyboard
                    // rotates. Never unmount the toolbar and its editor sheet.
                    if model.interactive {
                        let margin = proxy.size.height - (viewport?.frame.maxY ?? proxy.size.height)
                        let singleRow = compact || margin < 157
                        inputBar(singleRow: singleRow).padding(.horizontal, singleRow ? 16 : 0)
                            .background(Color(uiColor: .systemBackground))
                    } else if compact { statusBar }
                }
            }
            if !compact { statusBar }
        }
        // Only Client text needs keyboard avoidance here. Keep the
        // desktop stable behind local sheets, which own their insets.
        .ignoresSafeArea(.keyboard, edges: input.textMode == .host ? .bottom : [])
        .tint(.nearviewAction)
    }
}

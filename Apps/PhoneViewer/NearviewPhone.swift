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
    var inputLabel: String { interactive ? "Control" : canToggleInput ? "View Only" : "View Only (Approve on Host)" }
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
        if interactive { input.releaseLocal() }
        guard controller.setInputEnabled(!interactive) else {
            if !controller.hostInteractiveAuthorized { reflect(controller) }
            return
        }
        reflect(controller)
    }
    let input = PhoneInput()
    let tools = SessionTools()
    @Published var viewport = ViewportState()
    var gesturePlatform: HostPlatform {
        controller?.trackpadPlatform.flatMap(HostPlatform.init(rawValue:)) ?? activePairing?.savedPlatform ?? .unknown
    }
    var supportsGestures: Bool { controller?.trackpadPlatform != nil }
    private var controller: RemoteController?
    private var pathState = MobilePathState(tunnel: false)
    private var monitors = [NWPathMonitor]()
    private var timer: Timer?
    private var batteryWasEnabled = false
    private var shield = [UIView]()
    private var policy = MobilePolicy()
    let nearby = ComputerSearch()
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
    func endSearch() { nearby.endSearch() }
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
            message = "Enter a private IP or MagicDNS name. This device cannot use loopback."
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
            message = "Sharing ended on the host."
        case .closed: message = "The host ended the session."
        case .hardware: message = "Video decoding is unavailable. Try H.264 RealTime on the host."
        default:
            message =
                direct
                ? "Check sharing on the host and the relay policy, then reconnect."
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
                // The geometry packet already chose the orientation default.
                // A later display acknowledgment must not undo Readable.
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
                    pairing.rememberConnection(route: stream.trace.features.path.transport?.route,
                                               address: self.address, port: self.port)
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
        if geometry != nil, let pairing = activePairing {
            pairing.rememberConnection(route: active?.route ?? (!pairing.direct && path?.link == .lan ? .lan : nil),
                                       address: address, port: port)
        }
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
            Text("The host will confirm your access.").font(.subheadline).foregroundStyle(.secondary)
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
    @ObservedObject var model: PhoneModel
    @ObservedObject var pairing: Pairing
    @State private var settings = false
    @State private var removing = false
    @State private var verifying = false
    @Environment(\.displayScale) private var density
    @State private var other: Pairing.SavedMac?
    @FocusState private var editing: Bool
    @FocusState private var manualFocus: Bool
    @ScaledMetric(relativeTo: .body) private var addressSize: CGFloat = 17
    private var connecting: Bool { model.receiver != nil || model.resolving }
    private var firstRun: Bool { pairing.saved == nil && other == nil }
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize

    private func refreshCards() {
        if !pairing.direct, pairing.saved != nil, model.address.isEmpty, !pairing.savedAddress.isEmpty {
            model.setEndpoint(pairing.savedAddress, pairing.savedPort)
        }
        other = pairing.otherMac()
    }
    private func choose(_ direct: Bool) {
        guard !connecting, !pairing.busy, !pairing.removalFailed, pairing.direct != direct else { return }
        editing = false
        model.endSearch()
        model.message = ""
        pairing.selectDirect(direct)
        refreshCards()
    }
    private func select(_ pin: Fingerprint, direct: Bool) -> Bool {
        choose(direct)
        guard !connecting, !pairing.busy, pairing.direct == direct, pairing.saved == pin else {
            model.message = "Open Settings to check this computer’s pairing."
            return false
        }
        return true
    }
    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 18) { content() }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(NearviewStyle.studioCard, in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(NearviewStyle.studioBorder, lineWidth: 1 / density))
    }
    private var heading: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "display.2").font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white).frame(width: 40, height: 40)
                .background(NearviewStyle.accentFill, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            Text("Nearview").font(.title2.bold()).dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button { settings = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gearshape").accessibilityHidden(true)
                    Text("Settings")
                }.font(.subheadline.weight(.semibold)).dynamicTypeSize(...DynamicTypeSize.xLarge)
                    .lineLimit(1).fixedSize()
                    .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
            }
            .accessibilityHint("Relay settings, Wi-Fi and diagnostics.")
            .accessibilityShowsLargeContentViewer()
            .disabled(connecting || pairing.busy)
        }
    }
    private func emblem(_ symbol: String, size: CGFloat) -> some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(NearviewStyle.studioAction)
            .frame(width: size, height: size)
            .background(NearviewStyle.studioAction.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
    private func savedComputer(_ pin: Fingerprint, _ name: String, _ route: TransportRoute?,
                               platform: HostPlatform, direct: Bool, columnWidth: CGFloat) -> some View {
        let label = name.isEmpty ? platform.title : name
        let network = route ?? (direct ? .direct : .lan)
        let routeName = network == .lan ? "Wi-Fi" : network == .relay ? "Relay" : network.rawValue
        let color = network == .direct ? NearviewStyle.studioLive : NearviewStyle.studioDetail
        let compact = typeSize.isAccessibilitySize || columnWidth < 340 || (columnWidth < 400 && typeSize >= .xLarge)
        let summary = HStack(spacing: 14) {
            if !typeSize.isAccessibilitySize { emblem(platform.symbol, size: 56) }
            VStack(alignment: .leading, spacing: 7) {
                Text(label).font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Label(label == platform.title ? routeName : platform.title + " · " + routeName,
                      systemImage: network == .lan ? "wifi" :
                        network == .direct ? "point.3.connected.trianglepath.dotted" : "network")
                    .font(.footnote.weight(.semibold)).foregroundStyle(color)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(color.opacity(0.09), in: Capsule())
                    .accessibilityHint(route == nil ? "Paired connection type" : "Last connection")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        let verify = Button {
            guard select(pin, direct: direct) else { return }
            verifying = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.shield").accessibilityHidden(true)
                Text("Verify ID")
            }
            .fixedSize(horizontal: true, vertical: false)
            .font(.subheadline.weight(.semibold)).dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
        }
        .accessibilityHint("Compare codes, rename or remove " + label)
        let row = compact && columnWidth >= (model.retry ? 400 : 340)
        let connect = Button {
            guard select(pin, direct: direct) else { return }
            if (!direct && !LAN.validCandidate(model.address)) || !pairing.validPolicy {
                settings = true
            } else {
                model.connect(pairing)
            }
        } label: {
            let title = model.retry && pairing.saved == pin ? "Reconnect" : "Connect"
            Group {
                if row && typeSize.isAccessibilitySize { Text(title) }
                else { Label(title, systemImage: "arrow.right.circle") }
            }
                .font(.headline).dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .padding(.horizontal, 8)
                .lineLimit(1).minimumScaleFactor(0.8).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 52).foregroundStyle(.white)
                .background(NearviewStyle.accentFill, in: RoundedRectangle(cornerRadius: 15))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Connect to " + label)
        .disabled(!model.rendererReady)
        return card {
            if compact {
                summary
                // Give the name its own line and keep related actions together
                // when both labels and their touch targets have room.
                let actions = row ? AnyLayout(HStackLayout(spacing: 12))
                    : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                actions { verify; connect }
            } else {
                HStack(spacing: 12) { summary; verify }
                connect
            }
        }
        // Keep VoiceOver navigation within this computer before moving
        // to the next card with identically named actions.
        .accessibilityElement(children: .contain)
        .disabled(connecting || pairing.busy || pairing.removalFailed)
    }

    private var invitation: some View {
        card {
            if firstRun {
                if !typeSize.isAccessibilitySize && verticalSize != .compact {
                    emblem(UIDevice.current.userInterfaceIdiom == .pad ? "ipad.and.iphone" : "macbook.and.iphone", size: 76)
                }
                if verticalSize != .compact || !typeSize.isAccessibilitySize {
                    Text("Pair your computer").font(.title.bold()).accessibilityAddTraits(.isHeader)
                }
                Text("Choose Pair Device on your Mac or PC.")
                    .font(.body).foregroundStyle(NearviewStyle.studioDetail)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Pair Computer").font(.headline).dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .accessibilityAddTraits(.isHeader)
            }
            PhoneInvitation(pairing, setEndpoint: model.setEndpoint)
                .padding(.top, typeSize.isAccessibilitySize && !firstRun ? 18 : 0)
        }
    }

    private func removeDevice() {
        model.disconnect()
        pairing.revoke()
        if !pairing.direct { model.setEndpoint("", QUICLink.port) }
        verifying = false
        refreshCards()
    }
    @ViewBuilder private var feedback: some View {
        if !model.message.isEmpty {
            Label(model.message, systemImage: "exclamationmark.triangle").foregroundStyle(Color.nearviewControl)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !pairing.notice.isEmpty && !pairing.invitationError {
            Text(pairing.notice).foregroundStyle(Color.nearviewDetail).fixedSize(horizontal: false, vertical: true)
        }
        if !model.rendererReady && model.metalState == .failed {
            card {
                Label("Metal is unavailable.", systemImage: "exclamationmark.triangle")
                Button("Retry Metal") { Task { await model.prepareRenderer() } }.frame(minHeight: 44)
                Button("Use AVFoundation") { model.path = .sampleBuffer }.frame(minHeight: 44)
            }
        } else if !model.rendererReady && !firstRun {
            ProgressView("Preparing Metal…").frame(maxWidth: .infinity, minHeight: 44)
        }
        if connecting {
            card {
                ProgressView("Connecting…")
                Button("Cancel", action: model.disconnect).frame(minHeight: 44)
            }
        }
    }
    private var relaySettings: some View {
        VStack(spacing: 0) {
            SetupSheetHeader("Settings", symbol: "gearshape", closeLabel: "Close settings") {
                endEditing()
                settings = false
            }
            Form {
                if pairing.supportsDirect {
                    Section {
                        SetupMenu(
                            "Connection", selection: Binding(get: { pairing.direct }, set: choose),
                            title: pairing.direct ? "Anywhere" : "Local Wi-Fi"
                        ) {
                            Text("Anywhere").tag(true)
                            Text("Local Wi-Fi").tag(false)
                        }.disabled(connecting || pairing.busy || pairing.removalFailed)
                        if pairing.direct {
                            RelayPicker(model: pairing, showsExplanation: false).buttonStyle(.borderless)
                        }
                    } footer: {
                        // Keep the explanation accessible independently when
                        // its menu has scrolled behind the pinned form header.
                        if pairing.direct {
                            Text(pairing.relay.explanation).font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                                .fixedSize(horizontal: false, vertical: true)
                        }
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
                            NearbyComputers(model.nearby, title: "Find computers on Wi-Fi") { address in
                                editing = false
                                model.address = address
                            }
                        }
                    } header: {
                        Text("Nearby Computers")
                    } footer: {
                        Text(
                            "Enter a private address, scan a code or find a computer on Wi-Fi."
                        )
                    }
                }
                if !pairing.direct || pairing.saved != nil || pairing.loadFailed || pairing.removalFailed {
                    Section {
                        DevicePairing(pairing, active: connecting, setEndpoint: model.setEndpoint,
                                      offersRelaySettings: false, offersInvitation: false, manualFocus: $manualFocus) {
                            removing = true
                        }.padding(.vertical, 8).buttonStyle(.borderless)
                    }
                }
                Section {
                    SetupMenu("Renderer", selection: $model.path, title: model.path.rawValue) {
                        ForEach(RenderPath.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Toggle(isOn: $model.record) {
                        Text("Save local trace").fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityHint("Saves timing measurements only on this device")
                }.disabled(connecting)
                Section {
                    TrackpadSettings(platform: pairing.savedPlatform)
                } header: {
                    Text("Trackpad Gestures").foregroundStyle(NearviewStyle.studioDetail)
                }
            }
            .pairingScrollEdges()
            .scrollContentBackground(.hidden).background(NearviewStyle.studioCanvas)
            .pairingKeyboardDone(when: editing || manualFocus, action: endEditing)
            .alert("Remove this computer?", isPresented: $removing) {
                Button("Cancel", role: .cancel) {}
                Button("Remove device", role: .destructive, action: removeDevice)
            } message: { Text("This clears the selected pairing on this device. You can pair again with a new code.") }
            .scrollDismissesKeyboard(.interactively)
        }
        .pairingKeyboardInset(when: editing || manualFocus)
    }
    private func endEditing() {
        editing = false
        manualFocus = false
    }
    @ViewBuilder private func savedColumn(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if !firstRun {
                Text("Saved Computers").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                if let saved = pairing.saved {
                    savedComputer(saved, pairing.savedName, pairing.lastRoute, platform: pairing.savedPlatform,
                                  direct: pairing.direct, columnWidth: width)
                }
                if let other {
                    savedComputer(other.pin, other.card.name, other.card.route, platform: other.card.platform,
                                  direct: other.direct, columnWidth: width)
                }
            }
            if !connecting && !pairing.removalFailed { invitation }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func discovery(expanded: Bool) -> some View {
        NearbyComputers(model.nearby, title: expanded ? "Search Wi-Fi" : "Nearby Computers", wideAction: expanded) { address in
            choose(false)
            model.setEndpoint(address, QUICLink.port)
            settings = true
        }
        .disabled(pairing.busy)
    }

    var body: some View {
        GeometryReader { bounds in
            let expanded = horizontalSize == .regular && bounds.size.width >= 600 && !typeSize.isAccessibilitySize
            let inset: CGFloat = expanded ? (bounds.size.width >= 760 ? 32 : 20) : 16
            let contentWidth = min(expanded ? 1064 : 540, max(0, bounds.size.width - inset * 2))
            let width = expanded ? (contentWidth - 24) / 2 : contentWidth
            let columns = expanded ? AnyLayout(HStackLayout(alignment: .top, spacing: 24))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 18))
            VStack(spacing: 0) {
                heading.avoidingWindowControls().frame(maxWidth: contentWidth)
                    .padding(.top, expanded ? 24 : verticalSize == .compact ? 6 : 14)
                    .padding(.bottom, expanded ? 16 : 6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        feedback
                        // AnyLayout keeps the pairing sheet and its draft alive across a split.
                        columns {
                            savedColumn(width: width)
                            if !connecting && !pairing.removalFailed && !settings && !verifying {
                                if expanded {
                                    VStack(alignment: .leading, spacing: 18) {
                                        if !firstRun {
                                            Text("Nearby Computers").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                                        }
                                        card {
                                            if firstRun {
                                                emblem("wifi", size: 76)
                                                Text("Nearby Computers").font(.title.bold()).accessibilityAddTraits(.isHeader)
                                            }
                                            Text("Find computers on this network.")
                                                .foregroundStyle(NearviewStyle.studioDetail)
                                                .fixedSize(horizontal: false, vertical: true)
                                            discovery(expanded: true)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else if !firstRun {
                                    discovery(expanded: false)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: contentWidth, alignment: .leading)
                    .padding(.top, 12).padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                }
                .pairingScrollEdges()
            }
            // The canvas can fill the device, but the setup controls must
            // never scroll underneath the system home indicator.
            .frame(maxWidth: .infinity)
        }
        .background(NearviewStyle.studioCanvas)
        .tint(NearviewStyle.studioAction)
        .sheet(isPresented: $settings, onDismiss: { model.endSearch(); refreshCards() }) { relaySettings.computerForm() }
        .sheet(isPresented: $verifying, onDismiss: refreshCards) {
            PhoneIdentitySheet(pairing: pairing, removeDevice: removeDevice).computerForm()
        }
        .task {
            await pairing.restoreIfPaired()
            refreshCards()
        }
        .onChange(of: pairing.saved) { _, _ in refreshCards() }
        .onChange(of: pairing.direct) { _, _ in refreshCards() }
    }
}

/// Resolve the selected peer at presentation. Keep the draft and its focus
/// inside the sheet so cancelling cannot carry a name into another card.
private struct PhoneIdentitySheet: View {
    @ObservedObject var pairing: Pairing
    let removeDevice: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var nickname: String
    @State private var nameError = false
    @State private var removing = false

    init(pairing: Pairing, removeDevice: @escaping () -> Void) {
        self.pairing = pairing
        self.removeDevice = removeDevice
        _nickname = State(initialValue: pairing.savedName)
    }

    @State private var renaming = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var density

    var body: some View {
        VStack(spacing: 0) {
            SetupSheetHeader(renaming ? "Rename Computer" : "Verify ID",
                             symbol: renaming ? "pencil" : "checkmark.shield", closeLabel: "Close verification") {
                dismiss()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if renaming {
                        renameEditor
                    } else {
                        if let saved = pairing.saved {
                            let computer = pairing.savedName.isEmpty ? pairing.savedPlatform.title : pairing.savedName
                            if typeSize.isAccessibilitySize {
                                // Show complete groups side by side. On the SE two stacked
                                // AX5 cards would leave a partial row under the fixed header.
                                HStack(alignment: .top, spacing: 12) {
                                    identity(pairing.savedPlatform.title, saved.display, id: "mac", columns: 1)
                                    identity(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone", pairing.code, id: "phone", columns: 1)
                                }
                            } else {
                                identity(computer, saved.display, id: "mac", columns: 4)
                                identity(UIDevice.current.userInterfaceIdiom == .pad ? "This iPad" : "This iPhone", pairing.code, id: "phone", columns: 4)
                            }
                        }
                        let target = pairing.savedName.isEmpty ? "your computer" : pairing.savedName
                        Text("Check both IDs on \(target).")
                            .font(.footnote).dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .foregroundStyle(NearviewStyle.studioDetail).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("verification-hint")
                    }
                }
                .frame(maxWidth: 540, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 10).frame(maxWidth: .infinity)
            }
            .pairingScrollEdges()
            .pairingKeyboardDone(when: editing) { editing = false }
            if !renaming {
                Divider()
                HStack(spacing: 12) {
                    Button { renaming = true } label: {
                        Label("Rename", systemImage: "pencil").foregroundStyle(NearviewStyle.studioAction)
                            .frame(maxWidth: .infinity, minHeight: 48).contentShape(.rect)
                    }
                    Button(role: .destructive) { removing = true } label: {
                        Label("Remove", systemImage: "trash").foregroundStyle(Color.nearviewDisconnect)
                            .frame(maxWidth: .infinity, minHeight: 48).contentShape(.rect)
                    }.accessibilityLabel("Remove device")
                }
                .buttonStyle(.plain).font(.headline).dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .frame(maxWidth: 540).padding(.horizontal, 16).padding(.vertical, 6)
            }
        }
        .background(NearviewStyle.studioCanvas)
        .pairingKeyboardInset(when: editing)
        .alert("Remove this computer?", isPresented: $removing) {
            Button("Cancel", role: .cancel) {}
            Button("Remove device", role: .destructive, action: removeDevice)
        } message: { Text("This clears the pairing on this device. You can pair again with a new code.") }
    }

    @ViewBuilder private var renameEditor: some View {
        Text("Computer name").font(.headline).accessibilityAddTraits(.isHeader)
        TextField("Name", text: $nickname, prompt: Text("Name").foregroundColor(NearviewStyle.studioDetail))
            .focused($editing).submitLabel(.done).autocorrectionDisabled().textFieldStyle(.plain)
            .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 48)
            .background(NearviewStyle.studioCard, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(NearviewStyle.studioBorder, lineWidth: 1 / density))
            .contentShape(.rect).onTapGesture { editing = true }
            .accessibilityIdentifier("mac-name")
            .onChange(of: nickname) { _, _ in nameError = false }
        if nameError {
            Text("Choose a name up to 48 characters or try again.")
                .foregroundStyle(Color.nearviewDisconnect).fixedSize(horizontal: false, vertical: true)
        }
        if nickname.trimmingCharacters(in: .whitespacesAndNewlines) != pairing.savedName {
            Button {
                editing = false
                nameError = !pairing.rename(nickname)
                if !nameError { dismiss() }
            } label: {
                Label("Save name", systemImage: "checkmark").font(.headline)
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(NearviewStyle.studioAction)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    private func identity(_ label: String, _ value: String, id: String, columns: Int) -> some View {
        let groups = value.split(separator: " ")
        let rows = stride(from: 0, to: groups.count, by: columns).map {
            groups[$0...].prefix(columns).joined(separator: " ")
        }
        let paired = columns == 1
        return VStack(alignment: paired ? .center : .leading, spacing: 6) {
            if paired {
                Text(label).font(.headline).dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .accessibilityAddTraits(.isHeader)
            } else {
                Text(label).font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            // Give each row its own reading bounds in device order.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows.indices, id: \.self) { row in
                    Text(verbatim: rows[row])
                        .font(paired ? .caption.monospaced() : .body.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("verify-\(id)-\(row)")
                }
            }
        }
        .padding(.horizontal, paired ? 8 : 16).padding(.vertical, paired ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: paired ? .center : .leading)
        .background(NearviewStyle.studioCard, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(NearviewStyle.studioBorder, lineWidth: 1 / density))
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

/// The mask is scoped to the foreground viewer. A failed scene request leaves
/// auto-rotation enabled. Neither path rebuilds the receiver or transport.
@MainActor final class PhoneOrientation: NSObject, UIApplicationDelegate {
    static var automatic: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }
    static var mask = automatic
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?)
        -> UIInterfaceOrientationMask { Self.mask }

    static func set(_ next: UIInterfaceOrientationMask, window: UIWindow?, failed: @escaping () -> Void = {}) {
        #if !targetEnvironment(macCatalyst)
        // A multitasking iPad must keep every orientation enabled. Request a
        // change from this scene only and let the window manager decide.
        mask = automatic == .all ? .all : next
        guard let scene = window?.windowScene else { mask = automatic; failed(); return }
        window?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        guard next != automatic else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: next)) { [weak window] _ in
            DispatchQueue.main.async {
                guard mask == next || mask == .all else { return }
                mask = automatic
                window?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                failed()
            }
        }
        #else
        failed()
        #endif
    }
}

private struct SessionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.82 : 1)
    }
}

private extension View {
    // A large title sliding under the system clock can remain partly
    // readable behind the automatic scroll-edge blur. Keep both legible.
    @ViewBuilder func pairingScrollEdges() -> some View {
        if #available(iOS 26, *) {
            self.scrollEdgeEffectHidden().clipped()
        } else {
            self.clipped()
        }
    }

    func sessionPill() -> some View {
        self.padding(4)
            .background(NearviewStyle.panel, in: Capsule())
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.5).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }
}

/// Only this overlay observes cursor crossings. Moving a pointer never
/// measures the desktop again or changes the identity of its Metal layer.
private struct FloatingDock<Buttons: View>: View {
    @ObservedObject var dock: PhoneDock
    let enabled: Bool
    let typing: Bool
    let fold: () -> Void
    @ViewBuilder let buttons: () -> Buttons
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.displayScale) private var scale
    @State private var frame = CGRect.zero
    private var canDim: Bool { enabled && !voiceOver && !switchControl }
    private var dim: Bool { canDim && dock.dimmed }

    var body: some View {
        VStack(spacing: 0) {
            if !typing {
                Button(action: dim ? dock.restore : fold) {
                    Image(systemName: dim ? "chevron.compact.up" : "chevron.compact.down")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 20)
                        .background(NearviewStyle.panel, in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.28), lineWidth: 1 / scale))
                        .frame(width: 72, height: 44, alignment: .center)
                        .contentShape(.rect)
                }
                .accessibilityLabel(dim ? "Restore toolbar" : "Collapse toolbar")
                .accessibilityHint(dim ? "Keep the controls visible while the pointer is underneath." :
                                     "Use the edge handle to show controls again.")
            }
            let shape = RoundedRectangle(cornerRadius: 29, style: .continuous)
            buttons()
                .padding(5)
                .background(reduceTransparency ? NearviewStyle.canvas : NearviewStyle.panel, in: shape)
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.28), lineWidth: 1 / scale))
                .shadow(color: .black.opacity(0.25), radius: 10, y: 3)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
                .allowsHitTesting(!dim)
                .opacity(dim ? 0.2 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: dim ? 0.14 : 0.1), value: dim)
        }
        .onChange(of: frame, initial: true) { _, value in dock.configure(frame: value, enabled: canDim) }
        .onChange(of: canDim) { _, value in dock.configure(frame: frame, enabled: value) }
        .onDisappear { dock.configure(frame: .zero, enabled: false) }
    }
}

private struct AudioPill: View {
    @ObservedObject var tools: SessionTools
    var body: some View {
        if tools.hasAudio {
            Button { tools.muted.toggle() } label: {
                Label(tools.muted ? "Muted" : "Live", systemImage: tools.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.subheadline.bold()).foregroundStyle(.white).padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
            }
            .accessibilityLabel(tools.muted ? "Unmute audio" : "Mute audio")
            .accessibilityValue(tools.muted ? "Muted" : "Live")
        }
    }
}

struct RemoteScreen: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var input: PhoneInput
    let mailbox: FrameMailbox, trace: Trace, geometry: Geometry
    var selectDisplay: (UInt32) -> Void = { _ in }
    var selectQuality: (ViewingQuality) -> Void = { _ in }
    @State private var showVideoHUD = false
    @State private var more = false
    @State private var showingGestures = false
    private var collapsed: Bool { input.collapsed }
    @Environment(\.horizontalSizeClass) private var horizontalSize
    private var tablet: Bool { UIDevice.current.userInterfaceIdiom == .pad || horizontalSize == .regular }
    @State private var manualViewport = false
    @State private var orientationError = false
    @Environment(\.displayScale) private var density

    private func icon(_ title: String, _ symbol: String, tint: Color = NearviewStyle.action,
                      perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44).contentShape(.rect)
        }.accessibilityLabel(title).accessibilityShowsLargeContentViewer()
    }
    private func fold() {
        input.releaseLocal()
        if input.showDev { input.toggleDev() }
        showVideoHUD = false
        more = false
        input.collapsed.toggle()
    }
    private var status: some View {
        Button {
            input.pad?.cancelTrackpad()
            if input.keyboardOpen { input.releaseLocal() }
            if input.showDev { input.toggleDev() }
            more = false
            showVideoHUD.toggle()
        } label: {
            HStack(spacing: 7) {
                Circle().fill(NearviewStyle.live).frame(width: 9, height: 9)
                Text(model.interactive ? "Control" : "View")
                    .foregroundStyle(model.interactive ? NearviewStyle.controlFill : .white)
                    .font(.subheadline.bold()).lineLimit(1)
            }
            .padding(.horizontal, 11).frame(minWidth: 44, minHeight: 44).contentShape(.rect)
        }
        .accessibilityLabel(showVideoHUD ? "Hide Telemetry HUD" : "Show Telemetry HUD")
        .accessibilityValue(model.inputLabel + ". " + model.info)
        .accessibilityHint(model.highRTT ? PathStatistics.relayHint : "Show connection, sound and video statistics")
        .sessionPill()
    }
    private var top: some View {
        HStack(spacing: 4) {
            status
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                if input.keyboardOpen {
                    icon("Pause control", "pause.fill", tint: NearviewStyle.controlFill, perform: model.toggleInput)
                }
                icon("Disconnect", "xmark", tint: .white, perform: model.disconnect)
                    .accessibilityIdentifier("end-connection")
                    .keyboardShortcut(model.interactive ? nil : .cancelAction)
            }.sessionPill()
        }.dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
    private var hudContents: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 5) {
                let header = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 8))
                header {
                    Text(model.info).font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    AudioPill(tools: model.tools)
                }
                ForEach(model.tools.videoReadings(includingPath: false), id: \.self) { Text($0) }
                if let path = model.tools.path { Text("Target \(path.targetReading)") }
            }
            .font(.caption.weight(.medium)).monospacedDigit()
            .foregroundStyle(.white).frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }
    private var hud: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .vertical) {
                hudContents.fixedSize(horizontal: false, vertical: true)
                ScrollView { hudContents }
                    .scrollIndicatorsFlash(onAppear: true)
            }
            .accessibilityHidden(input.editingLocally)
            Rectangle().fill(.white.opacity(0.18)).frame(height: 1 / density)
            SessionOptions(model.tools, pane: .report, onPresentation: input.setOptionsVisible,
                           disconnect: model.disconnect)
                .layoutPriority(1)
        }
        .background(NearviewStyle.panel, in: RoundedRectangle(cornerRadius: 18))
        .frame(maxWidth: 360)
    }

    private func rotate(_ wide: Bool) {
        input.pad?.cancel()
        PhoneOrientation.set(wide ? .portrait : .landscapeRight, window: input.pad?.window) { orientationError = true }
    }
    private func cycle(_ viewport: Viewport) {
        input.pad?.cancel()
        manualViewport = true
        input.pad?.resetTravel()
        model.viewport.select(model.viewport.mode?.next ?? .fit, in: viewport, density: density)
    }
    @Environment(\.dynamicTypeSize) private var typeSize

    private var pointerControls: some View {
        let allowed = model.canToggleInput
        return HStack(spacing: 1) {
            Button(action: model.toggleInput) {
                MobileToolLabel(model.interactive ? "Control" : "View",
                    model.interactive ? "cursorarrow.click" : allowed ? "eye" : "lock.fill",
                    active: model.interactive)
            }
            .accessibilityLabel(input.keyboardOpen ? "Switch to View" : model.inputLabel)
            .accessibilityHint(allowed
                ? (model.interactive ? "Pause control and release held input" : "Resume control")
                : "Approve control on the host first.")
            .disabled(!allowed)
            Button {
                input.releaseLocal()
                input.mode = input.mode == .trackpad ? .direct : .trackpad
            } label: {
                MobileToolLabel(input.mode.rawValue, input.mode == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.tap",
                    tint: model.interactive ? .white : NearviewStyle.action)
            }
            .accessibilityLabel("Pointer mode")
            .accessibilityValue(input.mode.rawValue)
            .accessibilityHint(input.mode == .trackpad ? "Switch to Touch" : "Switch to Trackpad")
            .disabled(!model.interactive)
            Button(action: input.toggleKeyboard) {
                MobileToolLabel("Keyboard", input.keyboardOpen ? "keyboard.chevron.compact.down" : "keyboard",
                    tint: model.interactive && !input.keyboardOpen ? .white : NearviewStyle.action)
            }
            .accessibilityHint("In Touch mode, tap with three fingers to open or close the keyboard.")
            .disabled(!model.interactive)
        }
    }

    private func viewingControls(_ view: Viewport) -> some View {
        let wide = view.size.width > view.size.height
        let mode = model.viewport.mode
        return HStack(spacing: 1) {
            Button { cycle(view) } label: {
                MobileToolLabel(mode?.label ?? String(format: "%.1f×", view.zoom),
                    mode == .fit ? "arrow.down.right.and.arrow.up.left" :
                    mode == .actual ? "square.dotted" : "textformat.size")
            }
            .accessibilityLabel("Viewport mode")
            .accessibilityValue(mode == .actual ? "Actual, one to one" :
                                  mode?.label ?? String(format: "%.1f times Fit", view.zoom))
            .accessibilityHint("Switch to \((mode?.next ?? .fit).label)")
            Button { rotate(wide) } label: {
                MobileToolLabel("Rotate", wide ? "rotate.left" : "rotate.right")
            }
            .accessibilityHint(wide ? "Request portrait" : "Request landscape")
            .contextMenu {
                Button("Follow device orientation") {
                    PhoneOrientation.set(PhoneOrientation.automatic, window: input.pad?.window)
                }
            }
            Button {
                if input.showDev { input.toggleDev() }
                input.pad?.cancelTrackpad()
                if input.keyboardOpen { input.releaseLocal() }
                showVideoHUD = false
                more.toggle()
            } label: {
                MobileToolLabel("More", more ? "ellipsis.circle.fill" : "ellipsis.circle",
                    tint: more ? NearviewStyle.action : .white)
            }
            .accessibilityLabel(more ? "Fewer controls" : "More controls")
            .accessibilityValue(more ? "Expanded" : "Collapsed")
        }
    }

    private func mainTools(_ view: Viewport, width: CGFloat) -> some View {
        let stack = PhoneDockLayout(width: width, large: typeSize >= .xxLarge).stacked
        let layout = stack ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 1))
        return FloatingDock(dock: input.dock,
                            enabled: input.mode == .trackpad && model.interactive && !input.editingLocally &&
                                !more && !showVideoHUD && !input.showDev && !input.keyboardOpen,
                            typing: input.keyboardOpen, fold: fold) {
            layout {
                pointerControls
                viewingControls(view)
            }
            .dynamicTypeSize(...(stack ? DynamicTypeSize.accessibility1 :
                                    width >= 550 ? .xxxLarge : .xLarge))
            .accessibilityShowsLargeContentViewer()
        }
        .frame(maxWidth: tablet ? 560 : 610)
    }
    private var imageSettings: some View {
        HStack(spacing: 2) {
            if let list = model.displays, list.displays.count > 1 {
                DisplaySwitcher(list) { input.releaseLocal(); selectDisplay($0) }
            } else {
                Menu { Text("The host is sharing one source.") } label: {
                    MobileToolLabel("Display", "display.2")
                }
                .accessibilityLabel("Switch display")
                .accessibilityValue(model.displays.map { $0.label(for: $0.active) } ?? "Single source")
            }
            if let status = model.quality {
                QualitySwitcher(status) { input.releaseLocal(); selectQuality($0) }
            } else {
                Menu { Text("The host manages quality.") } label: {
                    MobileToolLabel("Quality", "slider.horizontal.3")
                }
                .accessibilityLabel("Video quality")
                .accessibilityValue("Automatic")
            }
            SessionOptions(model.tools, pane: .audio, onPresentation: input.setOptionsVisible,
                           disconnect: model.disconnect)
            Button {
                input.setOptionsVisible(true)
                showingGestures = true
            } label: { MobileToolLabel("Gestures", "hand.draw") }
            .accessibilityLabel("Gestures")
        }
    }

    private var sessionSettings: some View {
        HStack(spacing: 2) {
            SessionOptions(model.tools, pane: .clipboard, onPresentation: input.setOptionsVisible,
                           disconnect: model.disconnect)
            Button { more = false; showVideoHUD = true } label: { MobileToolLabel("Stats", "chart.bar") }
            Button(action: model.disconnect) {
                MobileToolLabel("Disconnect", "xmark.circle", tint: NearviewStyle.exit)
            }
            .accessibilityLabel("Disconnect from computer")
            .accessibilityIdentifier("end-from-more")
        }
    }

    private var extraKeys: some View {
        HStack(spacing: 2) {
            Button {
                input.pad?.resetTravel()
                model.viewport.zoomIn()
            } label: { MobileToolLabel("Zoom in", "plus.magnifyingglass", tint: NearviewStyle.action) }
            .accessibilityValue(Text(model.viewport.zoom, format: .percent.precision(.fractionLength(0))))
            .disabled(model.viewport.zoom >= 4)
            if model.interactive {
                Button(action: input.toggleDrag) {
                    MobileToolLabel(input.dragging ? "Drop" : "Drag", input.dragging ? "hand.raised.fill" : "hand.draw",
                        tint: input.dragging ? NearviewStyle.controlFill : NearviewStyle.action)
                }
                Button { input.click(secondary: true) } label: {
                    MobileToolLabel("Right click", "computermouse", tint: NearviewStyle.action)
                }
                Button(action: input.toggleDev) {
                    MobileToolLabel("Dev bar", "chevron.left.forwardslash.chevron.right",
                        tint: input.showDev ? .white : NearviewStyle.action)
                }
                .accessibilityValue(input.showDev ? "Expanded" : "Collapsed")
            }
        }
    }
    private func additionalTools(wide: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 1)) : AnyLayout(VStackLayout(spacing: 4))
        return VStack(spacing: 4) {
            if input.showDev && model.interactive {
                DevBar(input: input, library: input.library, disconnect: model.disconnect, compact: wide)
            } else {
                layout {
                    imageSettings
                    sessionSettings
                }
            }
            Rectangle().fill(.white.opacity(0.18)).frame(height: 1 / density)
            extraKeys.dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
        // Scope the light ink and compact type to the launchers. Audio,
        // Clipboard and the editor inherit the device appearance and AX size.
        .padding(8)
        .background(NearviewStyle.panel, in: RoundedRectangle(cornerRadius: 24))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.26), lineWidth: 1 / density))
        .frame(maxWidth: wide ? 680 : 440)
    }
    private func chrome(_ viewport: Viewport, width: CGFloat, safeBottom: CGFloat) -> some View {
        let wide = viewport.size.width > viewport.size.height
        let dockHeight = PhoneDockLayout(width: width - 16, large: typeSize >= .xxLarge).height
        return VStack(alignment: .leading, spacing: 4) {
            if !collapsed || input.keyboardOpen {
                top.avoidingWindowControls()
                if showVideoHUD { hud.frame(maxHeight: max(88, viewport.size.height * 0.42), alignment: .top) }
            }
            Spacer(minLength: 0)
            if collapsed {
                if !input.keyboardOpen {
                    HStack {
                        Spacer()
                        icon("Show toolbar", "chevron.compact.up", tint: .white, perform: fold).sessionPill()
                    }
                }
            } else {
                if !input.keyboardOpen {
                    if !input.hint.isEmpty {
                        Text(input.hint).font(.footnote.bold()).foregroundStyle(.white)
                            .padding(8).background(NearviewStyle.panel, in: Capsule())
                    }
                    if more { additionalTools(wide: wide).frame(maxWidth: .infinity) }
                }
                // Keep one material and focus hierarchy through a keyboard reversal.
                // Only the chrome moves. The video stays in the full window.
                let top = input.keyboardOpen && !wide ? input.typingControlsTop : nil
                let visible = !input.keyboardOpen || top != nil
                let bottom = viewport.size.height - safeBottom - 6
                mainTools(viewport, width: width - 16)
                    .frame(maxWidth: .infinity)
                    .offset(y: top.map { $0 + dockHeight - bottom } ?? 0)
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .buttonStyle(SessionButtonStyle()).tint(NearviewStyle.action)
        .alert("Rotation unavailable", isPresented: $orientationError) {
            Button("OK", role: .cancel) {}
        } message: { Text("Use device rotation or try again in full screen. Your session is still connected.") }
    }

    var body: some View {
        GeometryReader { safe in
            let insets = safe.safeAreaInsets
            let size = CGSize(width: safe.size.width + insets.leading + insets.trailing,
                              height: safe.size.height + insets.top + insets.bottom)
            if let view = try? model.viewport.resolve(size: size, geometry: geometry) {
                ZStack {
                    NearviewStyle.canvas
                    DesktopVideo(model: model, mailbox: mailbox, trace: trace, geometry: geometry,
                                 path: model.path, frame: view.frame)
                        .equatable().id(geometry.generation)
                    ControlPad(input: input, viewport: view, interactive: model.interactive,
                               logicalWidth: model.displays?.active.logicalWidth ?? geometry.width,
                               toggleChrome: fold) { next in
                        if next.zoom != model.viewport.zoom { manualViewport = true }
                        model.viewport.commit(next)
                    }.id(geometry.generation)
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .offset(x: -insets.leading, y: -insets.top)
                .onChange(of: size, initial: true) { _, new in
                    guard new.width > 1, new.height > 1 else { return }
                    if !tablet { manualViewport = false }
                    model.viewport.resize(in: view, density: density, tablet: tablet, manual: manualViewport)
                }
                .onChange(of: density) { _, scale in
                    model.viewport.resize(in: view, density: scale, tablet: tablet, manual: manualViewport)
                }
                .onChange(of: geometry.generation) { _, _ in
                    manualViewport = false
                    model.viewport.resize(in: view, density: density, tablet: tablet, manual: false)
                }
                chrome(view, width: safe.size.width, safeBottom: insets.bottom)
                    .frame(width: safe.size.width, height: safe.size.height)
            }
        }
        .ignoresSafeArea(.keyboard)
        .statusBarHidden()
        // Keep the iPad window resize handle available. The full-window
        // canvas is independent of the safe area used by the floating dock.
        .persistentSystemOverlays(UIDevice.current.userInterfaceIdiom == .pad ? .automatic : .hidden)
        .defersSystemGestures(on: .all)
        .sheet(isPresented: $showingGestures, onDismiss: { input.setOptionsVisible(false) }) {
            VStack(spacing: 0) {
                SetupSheetHeader("Trackpad Gestures", symbol: "hand.draw", closeLabel: "Close gestures") {
                    showingGestures = false
                }
                ScrollView {
                    TrackpadSettings(platform: model.gesturePlatform, guideFirst: true, legacy: !model.supportsGestures)
                        .frame(maxWidth: 540, alignment: .leading)
                        .padding(20)
                }
            }
            .background(NearviewStyle.studioCanvas).computerForm()
        }
        .onChange(of: input.showDev, initial: true) { _, showing in
            if showing { more = true; input.collapsed = false }
        }
        .onChange(of: input.keyboardOpen) { _, open in
            if open { more = false; showVideoHUD = false }
        }
        .onDisappear {
            input.releaseLocal()
            PhoneOrientation.set(PhoneOrientation.automatic, window: input.pad?.window)
        }
    }
}

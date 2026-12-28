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
                    geometry: geometry)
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
            if new == .active { model.foreground() } else { model.suspend() }
        }
    }
}

@MainActor final class PhoneModel: ObservableObject {
    @Published var address = ""
    @Published var receiver: Receiver?
    @Published var geometry: Geometry?
    @Published var veiled = true
    @Published var message = ""
    @Published var info = "View only"
    @Published var path = RenderPath.metal
    enum MetalState { case pending, preparing, ready, failed }
    @Published private(set) var metalState = MetalState.pending
    var rendererReady: Bool { path != .metal || metalState == .ready }
    @Published var record = false
    @Published var interactive = false
    let input = PhoneInput()
    @Published var viewport = ViewportState()
    private var controller: RemoteController?
    private var monitor: NWPathMonitor?, timer: Timer?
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
    func connect(_ pairing: Pairing) {
        guard receiver == nil, !veiled, let local = pairing.identity, let remote = pairing.saved else { return }
        endSearch()
        guard let route = LAN.route(to: address), !route.loopback else {
            message = "Enter the host’s private IPv4 address and join the same Wi-Fi network."
            return
        }
        guard rendererReady else { return }
        do {
            message = ""
            let stream = try Receiver(
                host: address, identity: local, peer: remote, trace: Trace.session(record: record, role: "phone"),
                offersInput: true)
            try prepare(stream)
            let watcher = NWPathMonitor()
            watcher.pathUpdateHandler = { [weak self, weak stream] path in
                let wifi = path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.other)
                let cellular = path.usesInterfaceType(.cellular)
                let up = path.status == .satisfied
                DispatchQueue.main.async {
                    guard let self, let stream, self.receiver === stream else { return }
                    let actions = self.policy.apply(.network(wifi: wifi, cellular: cellular, available: up))
                    if actions.contains(.disconnect) {
                        self.suspend()
                        self.message = "Wi-Fi connection lost. Reconnect when you’re on the host’s local network."
                        if UIApplication.shared.applicationState == .active { self.foreground() }
                    }
                }
            }
            monitor = watcher
            watcher.start(queue: DispatchQueue(label: "nearview.mobile-path"))
            stream.start()
        } catch {
            disconnect()
            message = "Couldn’t open a secure connection. Check your Wi-Fi and host address."
        }
    }
    /// Bind the viewer before starting transport. The app validates the host and
    /// installs its Wi-Fi monitor in connect(_:) for every production session.
    func prepare(_ stream: Receiver) throws {
        guard receiver == nil, !veiled, rendererReady else { throw Fault.state }
        receiver = stream
        let remote = RemoteController(session: stream.session, trace: stream.trace) { [weak stream] p in
            stream?.send(p.kind, id: p.id, body: p.body) ?? false
        }
        controller = remote
        stream.onControl = { [weak self, weak stream, weak remote] packet in
            guard let remote else { throw Fault.closed }
            try remote.receive(packet)
            guard packet.kind != .challenge else { return }
            DispatchQueue.main.async {
                guard let self, let stream, self.receiver === stream, !self.veiled else { return }
                self.interactive = remote.interactive
                self.policy.apply(self.interactive ? .localGrant : .revoke)
                self.input.use(self.interactive ? remote : nil)
            }
        }
        stream.onView = { [weak self, weak stream, weak remote] geometry in
            remote?.setGeometry(geometry.generation)
            DispatchQueue.main.async {
                guard let self, let stream, self.receiver === stream, !self.veiled else {
                    stream?.stop()
                    return
                }
                self.policy.apply(.connected)
                self.interactive = false
                self.input.use(nil)
                self.viewport = ViewportState()
                self.geometry = geometry
                self.info = "View only"
            }
        }
        stream.onStop = { [weak self, weak stream] why in
            DispatchQueue.main.async {
                guard let self, let stream, self.receiver === stream else { return }
                self.disconnect()
                switch why {
                case .localNetworkDenied:
                    self.message = "Allow Local Network for Nearview in Settings, then connect again."
                case .closed: self.message = "The host ended the session."
                case .hardware: self.message = "Video decoding is unavailable. Try H.264 RealTime on the host."
                default: self.message = "Check the pairing codes, Wi-Fi and host sharing status."
                }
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
        let hw = receiver.hardware.map { $0 ? "HW" : "SW" } ?? (receiver.trace.total(.decoded) > 0 ? "HW unknown" : "…")
        let rtt = receiver.clock.map { String(format: "%.1f ms RTT", $0.rttNS / 1e6) } ?? "…"
        let thermal = ProcessInfo.processInfo.thermalState
        receiver.trace.mark(.thermal, count: thermal.rawValue)
        let charge = UIDevice.current.batteryLevel
        let power = charge >= 0 ? " · \(Int(charge*100))%" : ""
        info =
            receiver.trace.failed
            ? "Timing trace incomplete" : "\(hw) · \(rtt)\(power)" + (thermal.rawValue >= 2 ? " · Hot" : "")
    }
    func disconnect() {
        endSearch()
        let current = receiver
        controller?.invalidate()
        controller = nil
        input.use(nil)
        interactive = false
        policy.apply(.disconnected)
        timer?.invalidate()
        timer = nil
        monitor?.cancel()
        monitor = nil
        if current != nil { UIDevice.current.isBatteryMonitoringEnabled = batteryWasEnabled }
        receiver = nil
        geometry = nil
        viewport = ViewportState()
        info = "View only"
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
        disconnect()
    }
    func foreground() {
        policy.apply(.foreground)
        for mask in shield { mask.removeFromSuperview() }
        shield = []
        veiled = false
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

struct ConnectPhone: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var pairing: Pairing
    @FocusState private var editing: Bool
    @ViewBuilder private var rendererActions: some View {
        Button("Retry Metal") { Task { await model.prepareRenderer() } }.frame(minHeight: 44)
        Button("Use AVFoundation") { model.path = .sampleBuffer }.frame(minHeight: 44)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Host IPv4 address", text: $model.address)
                        .keyboardType(.numbersAndPunctuation).textContentType(nil).autocorrectionDisabled()
                        .focused($editing).fontDesign(.monospaced).disabled(model.receiver != nil)
                    if model.receiver == nil {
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
                            }.accessibilityHint("Fills in the address. Check it against the host before connecting.")
                        }
                        if !model.searchNote.isEmpty {
                            Text(model.searchNote).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Host on Wi-Fi")
                } footer: {
                    Text(
                        "Enter the Mac’s address or find it if the host enabled discovery. Verify the address before connecting."
                    )
                }
                Section {
                    DevicePairing(pairing, active: model.receiver != nil) {
                        model.disconnect()
                        pairing.revoke()
                    }
                    .padding(.vertical, 8)
                }
                Section {
                    Picker("Renderer", selection: $model.path) {
                        ForEach(RenderPath.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Save timing trace locally", isOn: $model.record)
                }.disabled(model.receiver != nil)

            }
            .navigationTitle("Nearview")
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
                    } else if model.receiver == nil && pairing.saved == nil {
                        Label("Pair with the Mac to connect", systemImage: "lock")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    } else if model.receiver == nil {
                        Button {
                            editing = false
                            model.connect(pairing)
                        } label: {
                            Label("Connect to Mac", systemImage: "lock.fill").frame(maxWidth: .infinity, minHeight: 28)
                        }.buttonStyle(.borderedProminent).controlSize(.large).disabled(
                            pairing.saved == nil || model.address.isEmpty || !model.rendererReady)
                    } else {
                        HStack {
                            ProgressView()
                            Text("Connecting…")
                            Spacer()
                            Button("Cancel", action: model.disconnect).controlSize(.large)
                        }
                    }
                }.padding(.horizontal, 20).padding(.vertical, 12).background(.bar)
            }
        }
    }
}
struct RemoteScreen: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var input: PhoneInput
    let mailbox: FrameMailbox, trace: Trace, geometry: Geometry
    private var navigating: Bool { !model.interactive || input.mode == .inspect }
    private typealias Navigation = SimultaneousGesture<MagnifyGesture, DragGesture>
    @GestureState private var navigation: Navigation.Value? = nil
    private func adjusted(_ base: Viewport, by value: Navigation.Value?) -> Viewport {
        guard let value else { return base }
        return
            (try? base.adjusted(
                factor: value.first?.magnification ?? 1,
                focus: value.first?.startLocation ?? .zero,
                translation: value.second?.translation ?? .zero)) ?? base
    }
    private func navigate(_ base: Viewport) -> some Gesture {
        MagnifyGesture().simultaneously(with: DragGesture())
            .updating($navigation) { value, state, _ in state = value }
            .onEnded { value in
                let next = adjusted(base, by: value)
                model.viewport.commit(next)
            }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(
                    model.interactive ? "Control" : "View only", systemImage: model.interactive ? "cursorarrow" : "eye"
                ).font(.headline)
                    .foregroundStyle(model.interactive ? Color.orange : Color.primary)
                Spacer()
                Button("Disconnect", action: model.disconnect).frame(minHeight: 44).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).background(.bar)
            GeometryReader { proxy in
                if let base = try? model.viewport.resolve(size: proxy.size, geometry: geometry) {
                    let viewport = adjusted(base, by: navigation)
                    ZStack {
                        Color.black
                        VideoSurface(mailbox: mailbox, path: model.path, trace: trace, coded: geometry) {
                            guard model.receiver?.mailbox === mailbox, model.geometry == geometry else { return }
                            model.disconnect()
                            model.message = "Choose AVFoundation and reconnect."
                        }
                        .id(geometry.generation)
                        .frame(width: viewport.fit.width, height: viewport.fit.height)
                        .scaleEffect(viewport.zoom).offset(viewport.pan)
                    }.contentShape(Rectangle()).clipped()
                        .gesture(navigate(base), including: navigating ? .all : .none)
                        .overlay { if !navigating { ControlPad(input: input, viewport: viewport) } }
                        .onChange(of: proxy.size) { _, _ in model.viewport.recenter() }
                }
            }.background(Color.black)
            if model.interactive { InputTools(input: input) }
            HStack {
                Text(model.info).font(.footnote).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                Spacer()
                Button("Fit") {
                    model.viewport = ViewportState()
                }.frame(minWidth: 44, minHeight: 44)
                Button {
                    model.viewport.zoomIn()
                } label: {
                    Image(systemName: "plus.magnifyingglass").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Zoom in")
                .accessibilityValue(Text(model.viewport.zoom, format: .percent.precision(.fractionLength(0))))
                .disabled(model.viewport.zoom >= 6)
            }.padding(.horizontal, 16).background(.bar)
        }
    }
}

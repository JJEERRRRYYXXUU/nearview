import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI
import TransportCore

#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

public enum PairingQR {
    public static func image(for invitation: Invitation) -> CGImage? {
        image(forCode: invitation.compact)
    }
    public static func image(forCode code: String) -> CGImage? {
        guard !code.isEmpty, code.utf8.count <= 1024 else { return nil }
        let qr = CIFilter.qrCodeGenerator()
        qr.message = Data(code.utf8)
        qr.correctionLevel = "M"
        guard let output = qr.outputImage else { return nil }
        let extent = output.extent.integral
        let context = CIContext(options: [.cacheIntermediates: false])
        guard let grid = context.createCGImage(output, from: extent), grid.width == grid.height else { return nil }
        // Never scale the CI filter with a reconstruction kernel. Paint the
        // modules into a single-channel opaque bitmap, then duplicate pixels.
        let white = 6
        let size = grid.width + 2 * white
        let gray = CGColorSpaceCreateDeviceGray()
        guard let matrix = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: size, space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bits = matrix.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        matrix.setFillColor(gray: 1, alpha: 1)
        matrix.fill(CGRect(x: 0, y: 0, width: size, height: size))
        matrix.interpolationQuality = .none
        matrix.draw(grid, in: CGRect(x: white, y: white, width: grid.width, height: grid.height))
        let side = size * 6
        guard let raster = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side, space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = raster.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        for y in 0..<side {
            for x in 0..<size {
                let value: UInt8 = bits[(y / 6) * size + x] < 128 ? 0 : 255
                (pixels + y * side + x * 6).update(repeating: value, count: 6)
            }
        }
        return raster.makeImage()
    }
    public static func read(_ image: CIImage) -> String? {
        guard image.extent.width > 0, image.extent.height > 0, image.extent.width <= 8192,
            image.extent.height <= 8192,
            let reader = CIDetector(
                ofType: CIDetectorTypeQRCode, context: nil,
                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        else { return nil }
        let matches = reader.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        return matches.count == 1 ? matches.first : nil
    }
}

#if os(macOS)
/// Keep the opaque white quiet zone in dark appearance too. The tests scan
/// the rasterized SwiftUI symbol at both Mac display scales.
struct DirectInvitationSymbol: View {
    let code: String
    var body: some View {
        if let image = PairingQR.image(forCode: code) {
            let modules = image.width / 6
            let side = CGFloat(modules * max(3, (220 + modules - 1) / modules))
            Image(decorative: image, scale: 1).interpolation(.none).resizable()
                .frame(width: side, height: side)
                .padding(6)
                .background(Color(.sRGB, white: 1, opacity: 1))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityElement().accessibilityLabel("Single-use pairing QR code")
        } else {
            Label("QR unavailable. Use Copy Code.", systemImage: "exclamationmark.triangle")
        }
    }
}

struct InvitationSymbol: View {
    let offer: Invitation
    var body: some View { DirectInvitationSymbol(code: offer.compact) }
}

extension Pairing {
    @discardableResult func copyInvitation(to board: NSPasteboard = .general) -> Bool {
        let raw = directOffer.flatMap { $0.valid ? $0.code : nil } ?? invite.flatMap { $0.valid ? $0.compact : nil }
        guard let raw else { return false }
        let item = NSPasteboardItem()
        item.setString(raw, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.prepareForNewContents(with: .currentHostOnly)
        let copied = board.writeObjects([item])
        notice = copied ? "Copied locally. Keep this code private." : "Copy failed. Scan the code."
        return copied
    }
    func chooseQRImage() {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = [.png, .jpeg, .heic, .tiff]
        dialog.allowsMultipleSelection = false
        dialog.message = "Choose the host’s Nearview QR code"
        guard dialog.runModal() == .OK, let url = dialog.url else { return }
        guard let image = CIImage(contentsOf: url), let raw = PairingQR.read(image) else {
            notice = "Choose an image with one QR code, or paste the pairing string."
            return
        }
        review(raw)
    }
}
#endif

#if os(iOS)
import UIKit

public extension View {
    /// A dismissed keyboard can leave its former height on the next
    /// iPad form after rotation. Only reserve it for a focused field.
    func pairingKeyboardInset(when editing: Bool) -> some View {
        ignoresSafeArea(!editing && UIDevice.current.userInterfaceIdiom == .pad ? .keyboard : [], edges: .bottom)
    }

    @ViewBuilder func computerForm() -> some View {
        if #available(iOS 18.0, *), UIDevice.current.userInterfaceIdiom == .pad {
            presentationSizing(.form)
        } else {
            self
        }
    }
}

/// Review is separate from connection. A scanned relay policy stays visible
/// until the owner accepts or cancels, including on a first launch.
public struct PhoneInvitation: View {
    @ObservedObject private var model: Pairing
    private let setEndpoint: (String, UInt16) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var showing = false
    @State private var scanning = false
    @State private var cameraUnavailable = false

    public init(_ model: Pairing, setEndpoint: @escaping (String, UInt16) -> Void) {
        self.model = model
        self.setEndpoint = setEndpoint
    }

    private func open(scan: Bool) {
        model.notice = ""
        model.invitationText = ""
        #if !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
        scanning = scan
        #else
        scanning = false
        #endif
        cameraUnavailable = scan && !scanning
        showing = true
    }
    private func label(_ title: String, _ symbol: String, primary: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
        }
        .font(.headline).dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(maxWidth: .infinity, minHeight: 50)
        .padding(.vertical, 2)
        .foregroundStyle(primary ? .white : NearviewStyle.studioAction)
        .background(primary ? NearviewStyle.accentFill : NearviewStyle.studioAction.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .contentShape(.rect)
    }

    public var body: some View {
        let vertical = verticalSize != .compact && typeSize >= .xxLarge
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Button { open(scan: true) } label: { label("Scan QR", "qrcode.viewfinder", primary: true) }
            Button { open(scan: false) } label: { label("Paste Code", "doc.on.clipboard", primary: false) }
        }
        .buttonStyle(.plain)
        .disabled(model.busy && !showing)
        .sheet(isPresented: $showing, onDismiss: {
            scanning = false
            model.invitationText = ""
            if model.invitationError { model.notice = "" }
        }) {
            PhoneInvitationSheet(model: model, setEndpoint: setEndpoint, showing: $showing,
                                 scanning: $scanning, cameraUnavailable: $cameraUnavailable)
                .computerForm()
        }
    }
}

/// Keep a full-size Close target above the scrolling setup content.
public struct SetupSheetHeader: View {
    private let title: String, symbol: String, closeLabel: String
    private let close: () -> Void

    public init(_ title: String, symbol: String, closeLabel: String, close: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.closeLabel = closeLabel
        self.close = close
    }

    public var body: some View {
        SessionSheetHeader(title) {
            Image(systemName: symbol).foregroundStyle(NearviewStyle.studioAction)
                .frame(width: 48).accessibilityHidden(true)
        } trailing: {
            Button(action: close) {
                Text("Close").foregroundStyle(NearviewStyle.studioAction)
                    .frame(minWidth: 48, minHeight: 48).contentShape(.rect)
            }
            .accessibilityLabel(closeLabel)
            .keyboardShortcut(.cancelAction)
        }
    }
}

// Own the field focus and its Done inset in the same presentation.
private struct PhoneInvitationSheet: View {
    @ObservedObject var model: Pairing
    let setEndpoint: (String, UInt16) -> Void
    @Binding var showing: Bool
    @Binding var scanning: Bool
    @Binding var cameraUnavailable: Bool
    @State private var denied = false
    @Environment(\.scenePhase) private var scene
    @Environment(\.displayScale) private var density
    @FocusState private var entry: Bool

    var body: some View {
        VStack(spacing: 0) {
            SetupSheetHeader(scanning ? "Scan QR" : model.busy ? "Verify ID" : "Paste Code",
                             symbol: scanning ? "qrcode.viewfinder" : model.busy ? "checkmark.shield" : "doc.on.clipboard",
                             closeLabel: "Close pairing") {
                if model.busy { model.cancelInvitation() }
                showing = false
            }
            Group {
                #if !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
                if scanning {
                    VStack(spacing: 12) {
                        if scene == .active {
                            PairScanner { result in
                                guard showing, scanning else { return }
                                scanning = false
                                switch result {
                                case .code(let raw):
                                    cameraUnavailable = false
                                    model.review(raw)
                                    if model.invite != nil || model.directOffer != nil {
                                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                                    }
                                case .denied: denied = true
                                case .unavailable: cameraUnavailable = true
                                }
                            }.clipShape(RoundedRectangle(cornerRadius: 20))
                        } else { ProgressView().frame(maxHeight: .infinity) }
                        Text("Point the camera at the pairing code on your computer.").font(.subheadline)
                        Button("Paste Code") { scanning = false }.frame(minHeight: 48)
                    }.padding(.horizontal, 16).padding(.bottom, 10)
                } else { review }
                #else
                review
                #endif
            }
            .pairingKeyboardDone(when: entry) { entry = false }
            .interactiveDismissDisabled(model.busy)
            .onChange(of: model.busy) { _, _ in entry = false }
            .onChange(of: model.enrollments) { _, _ in
                guard model.saved != nil else { return }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showing = false
            }
            #if !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
            .onChange(of: scene) { _, phase in
                if phase == .active, showing, denied, AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                    denied = false
                    scanning = true
                }
            }
            #endif
        }
        .pairingKeyboardInset(when: entry)
        .tint(NearviewStyle.studioAction)
    }
    private var review: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !model.busy {
                        if denied {
                            Text("Camera access is off. Allow Camera in Settings or paste the code below.")
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            } label: { Label("Open Settings", systemImage: "gearshape") }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                        } else if !model.invitationError {
                            Text(cameraUnavailable
                                 ? "Camera unavailable. Paste the code instead."
                                 : "On your computer, choose Pair Device, then Copy Code.")
                                .font(.body).fixedSize(horizontal: false, vertical: true)
                        }
                    } else if model.directOffer != nil && !model.waiting {
                        RelayPicker(model: model)
                    }
                    InvitationPanel(model: model, route: nil, setEndpoint: setEndpoint, entry: $entry)
                    #if !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
                    if !denied && (model.invitationError || cameraUnavailable) && !model.busy {
                        Button("Scan Again") {
                            model.notice = ""
                            cameraUnavailable = false
                            scanning = true
                        }.frame(minHeight: 44)
                    }
                    #endif
                    if !model.notice.isEmpty {
                        Text(model.notice)
                            .foregroundStyle(model.invitationError ? Color.nearviewDisconnect : NearviewStyle.studioDetail)
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                            // Scroll the whole message into view with room below its last line.
                            .padding(.bottom, 16).id("pairing-note")
                    }
                    if model.busy && !model.code.isEmpty {
                        Divider()
                        Text(UIDevice.current.userInterfaceIdiom == .pad ? "This iPad" : "This iPhone").font(.headline)
                        Text(model.code).font(.body.monospaced()).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(18)
                .frame(maxWidth: 540, alignment: .leading)
                .background(NearviewStyle.studioCard, in: RoundedRectangle(cornerRadius: 23))
                .overlay(RoundedRectangle(cornerRadius: 23).strokeBorder(NearviewStyle.studioBorder, lineWidth: 1 / density))
                .padding(16).frame(maxWidth: .infinity)
            }
            .onChange(of: model.notice) { _, note in
                if !note.isEmpty { entry = false; scroll.scrollTo("pairing-note", anchor: .bottom) }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(NearviewStyle.studioCanvas)
        }
    }
}
#endif

struct InvitationPanel: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var model: Pairing
    let route: LAN?
    let setEndpoint: ((String, UInt16) -> Void)?
    #if os(iOS)
    var entry: FocusState<Bool>.Binding? = nil
    @FocusState private var localEntry: Bool
    #endif

    var body: some View {
        if let offer = model.directOffer {
            if let candidate = model.candidate {
                Text("Compare every group with the viewer before approving.").font(.callout)
                Text(candidate.display).font(.system(.body, design: .monospaced))
                Button("Approve viewer", action: model.approveCandidate).buttonStyle(.borderedProminent)
            } else if model.waiting {
                Label(model.role == .host ? "Finishing pairing…" : "Waiting for host approval", systemImage: "clock")
            } else if model.role == .host {
                #if os(macOS)
                VStack(alignment: .leading, spacing: 12) {
                    DirectInvitationSymbol(code: offer.code)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Scan on the viewer").font(.headline)
                        Text("Single use. Expires in two minutes.").foregroundStyle(.secondary)
                        Text(offer.pin.display).font(.system(.body, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                        Button { _ = model.copyInvitation() } label: { Label("Copy pairing URI", systemImage: "doc.on.doc") }
                    }
                }
                #endif
            } else {
                Text("Compare this code with the host.").font(.callout)
                Text(offer.pin.display).font(.system(.body, design: .monospaced)).fixedSize(
                    horizontal: false, vertical: true)
                Button("Request pairing", action: model.joinDirect)
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.validPolicy)
            }
            Button("Cancel pairing", role: .cancel, action: model.cancelInvitation).controlSize(.large)
        } else if let offer = model.invite {
            if let candidate = model.candidate {
                Text("Compare every group with the viewer before approving.").font(.callout)
                Text(candidate.display).font(.system(.body, design: .monospaced))
                Button("Approve viewer", action: model.approveCandidate).buttonStyle(.borderedProminent)
            } else if model.role == .host {
                #if os(macOS)
                VStack(alignment: .leading, spacing: 12) {
                    InvitationSymbol(offer: offer)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Scan on the viewer").font(.headline)
                        Text("Single use. Expires in two minutes.").foregroundStyle(.secondary)
                        Text(offer.addresses.joined(separator: ", ")).fontDesign(.monospaced).textSelection(.enabled)
                        Button { _ = model.copyInvitation() } label: { Label("Copy pairing URI", systemImage: "doc.on.doc") }
                    }
                }
                Text(offer.host.display).font(.system(.body, design: .monospaced))
                #endif
            } else if let setEndpoint {
                Text("Compare the host code before pairing.").font(.callout)
                Text(offer.addresses.joined(separator: ", ")).fontDesign(.monospaced)
                Text(offer.host.display).font(.system(.body, design: .monospaced)).fixedSize(
                    horizontal: false, vertical: true)
                if model.waiting {
                    Label("Waiting for approval on the host", systemImage: "clock")
                } else {
                    Button("Request pairing") { model.requestPairing(setEndpoint: setEndpoint) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
            Button("Cancel pairing", role: .cancel, action: model.cancelInvitation).controlSize(.large)
        } else if model.waiting {
            Button("Cancel pairing", role: .cancel, action: model.cancelInvitation)
        } else if model.direct && model.role == .host {
            Button { model.startDirectPairing() } label: {
                Label("Create pairing code", systemImage: "qrcode")
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.validPolicy || model.loadFailed)
        } else if let route, !route.loopback {
            Button {
                model.createInvitation(on: route)
            } label: {
                Label("Create pairing code", systemImage: "qrcode")
            }.controlSize(.large)
        } else if setEndpoint != nil {
            #if os(macOS)
            Button(action: model.chooseQRImage) { Label("Scan QR image…", systemImage: "qrcode.viewfinder") }
                .buttonStyle(.borderedProminent).controlSize(.large)
            #endif
            let layout =
                typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            layout {
                SecureField(
                    "Paste pairing code", text: $model.invitationText,
                    prompt: Text("Pairing code").foregroundColor(.nearviewDetail)
                )
                .pairingField().autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never).keyboardType(.asciiCapable).frame(minHeight: 44)
                .focused(entry ?? $localEntry)
                #endif
                .accessibilityLabel("Pairing code")
                .onSubmit {
                    #if os(iOS)
                    entry?.wrappedValue = false
                    #endif
                    model.review(model.invitationText)
                }
                Button {
                    #if os(iOS)
                    entry?.wrappedValue = false
                    #endif
                    if model.invitationText.isEmpty {
                        model.notice = Pairing.emptyCode
                    } else {
                        model.review(model.invitationText)
                    }
                } label: {
                    Text("Review")
                        #if os(iOS)
                        .font(.body.weight(.semibold)).foregroundStyle(Color.nearviewAction)
                        .padding(.horizontal, 16).padding(.vertical, 6)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(Color.nearviewAction.opacity(0.09), in: Capsule())
                        .contentShape(.rect)
                        #endif
                }
                #if os(iOS)
                .buttonStyle(.plain)
                #else
                .buttonStyle(.bordered).controlSize(.large)
                #endif
            }
        }
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
@preconcurrency import AVFoundation

/// Preview installation and delivery are main-thread work. A single serial
/// queue owns configuration, blocking start/stop and the metadata output.
/// Each presentation gets a new reader, so late callbacks cannot take over
/// the next sheet after dismissal or a move to the background.
private struct PairScanner: UIViewRepresentable {
    enum Outcome { case code(String), denied, unavailable }
    let result: (Outcome) -> Void

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var camera: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var observation: NSKeyValueObservation?
        var rotation: AVCaptureDevice.RotationCoordinator? {
            didSet {
                // A form sheet can rotate without changing its bounds.
                observation = rotation?.observe(\.videoRotationAngleForHorizonLevelPreview,
                                                 options: [.initial, .new]) { [weak self] _, _ in
                    DispatchQueue.main.async { [weak self] in self?.setNeedsLayout() }
                }
            }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            if let degrees = rotation?.videoRotationAngleForHorizonLevelPreview,
               let connection = camera.connection, connection.isVideoRotationAngleSupported(degrees) {
                connection.videoRotationAngle = degrees
            }
        }
    }

    func makeCoordinator() -> Reader { Reader(result) }
    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.camera.videoGravity = .resizeAspectFill
        view.camera.session = context.coordinator.session
        context.coordinator.start(view)
        return view
    }
    func updateUIView(_ view: Preview, context: Context) {}
    static func dismantleUIView(_ view: Preview, coordinator: Reader) {
        coordinator.stop()
        view.rotation = nil
        view.camera.session = nil
    }

    final class Reader: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "nearview.scan", qos: .userInitiated)
        private let output = AVCaptureMetadataOutput()
        private var result: ((Outcome) -> Void)?
        private var failure: NSObjectProtocol?
        private var interruption: NSObjectProtocol?

        init(_ result: @escaping (Outcome) -> Void) { self.result = result }

        @MainActor func start(_ view: Preview) {
            Task { @MainActor [weak self, weak view] in
                let granted: Bool
                switch AVCaptureDevice.authorizationStatus(for: .video) {
                case .authorized: granted = true
                case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
                default: granted = false
                }
                guard let self, let view, self.result != nil else { return }
                guard granted else { self.finish(.denied); return }
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                        ?? AVCaptureDevice.default(for: .video)
                else { self.finish(.unavailable); return }
                view.rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: view.camera)
                let center = NotificationCenter.default
                failure = center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session,
                                               queue: .main) { [weak self] _ in self?.finish(.unavailable) }
                interruption = center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session,
                                                    queue: .main) { [weak self] _ in self?.finish(.unavailable) }
                queue.async { [weak self, weak view] in
                    guard let self else { return }
                    guard self.configure(device) else { self.finish(.unavailable); return }
                    self.session.startRunning()
                    if !self.session.isRunning { self.finish(.unavailable) }
                    DispatchQueue.main.async { [weak view] in view?.setNeedsLayout() }
                }
            }
        }

        private func configure(_ device: AVCaptureDevice) -> Bool {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return false }
            session.addInput(input)
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
            guard output.availableMetadataObjectTypes.contains(.qr) else { return false }
            output.setMetadataObjectsDelegate(self, queue: queue)
            output.metadataObjectTypes = [.qr]
            return true
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            let codes = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
            guard codes.count == 1, let value = codes.first else { return }
            finish(.code(value))
        }

        private func finish(_ outcome: Outcome) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let complete = self.result else { return }
                self.stop()
                complete(outcome)
            }
        }

        @MainActor func stop() {
            guard result != nil else { return }
            result = nil
            if let failure { NotificationCenter.default.removeObserver(failure) }
            if let interruption { NotificationCenter.default.removeObserver(interruption) }
            queue.async { [self] in
                output.setMetadataObjectsDelegate(nil, queue: nil)
                if session.isRunning { session.stopRunning() }
            }
        }
    }
}
#endif

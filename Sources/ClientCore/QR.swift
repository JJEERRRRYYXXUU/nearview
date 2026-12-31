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
        let padded = output.extent.insetBy(dx: -4, dy: -4)
        let image = output.composited(over: CIImage(color: .white).cropped(to: padded))
            .transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        return CIContext(options: [.cacheIntermediates: false]).createCGImage(image, from: image.extent)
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
            // Keep dense multi-origin codes on whole module boundaries,
            // including when the Mac is on a non-Retina external display.
            let modules = image.width / 6
            let side = CGFloat(modules * max(3, (216 + modules - 1) / modules))
            Image(decorative: image, scale: 1).interpolation(.none).resizable()
                .frame(width: side, height: side).accessibilityHidden(true)
        } else {
            Label("QR unavailable. Copy the pairing URI below.", systemImage: "exclamationmark.triangle")
        }
    }
}

struct InvitationSymbol: View {
    let offer: Invitation
    var body: some View {
        if let image = PairingQR.image(for: offer) {
            Image(decorative: image, scale: 1).interpolation(.none).resizable()
                .frame(width: 164, height: 164).accessibilityHidden(true)
        } else {
            Label("QR unavailable. Copy the pairing URI below.", systemImage: "exclamationmark.triangle")
        }
    }
}

extension Pairing {
    func copyInvitation() {
        let raw = directOffer.flatMap { $0.valid ? $0.code : nil } ?? invite.flatMap { $0.valid ? $0.compact : nil }
        guard let raw else { return }
        let board = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString(raw, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.prepareForNewContents(with: .currentHostOnly)
        notice = board.writeObjects([item]) ? "Copied locally. Keep this code private." : "Copy failed. Scan the code."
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
/// Review is separate from connection. A scanned relay policy stays visible
/// until the owner accepts or cancels, including on a first launch.
public struct PhoneInvitation: View {
    @ObservedObject private var model: Pairing
    private let setEndpoint: (String, UInt16) -> Void
    private let entry: FocusState<Bool>.Binding
    public init(_ model: Pairing, setEndpoint: @escaping (String, UInt16) -> Void, entry: FocusState<Bool>.Binding) {
        self.entry = entry
        self.model = model
        self.setEndpoint = setEndpoint
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.directOffer != nil && !model.waiting { RelayPicker(model: model) }
            InvitationPanel(model: model, route: nil, setEndpoint: setEndpoint, entry: entry)
            if model.busy && !model.code.isEmpty {
                Text("This iPhone").font(.headline)
                Text(model.code).font(.body.monospaced()).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif

struct InvitationPanel: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var model: Pairing
    let route: LAN?
    let setEndpoint: ((String, UInt16) -> Void)?
    @State private var scan = false
    #if os(iOS)
    var entry: FocusState<Bool>.Binding? = nil
    @FocusState private var localEntry: Bool
    private var cameraFallback: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: "qrcode.viewfinder").accessibilityHidden(true)
            }
            Text(typeSize.isAccessibilitySize ? "No camera. Paste a URI." : "No camera. Paste the URI from your Mac.")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("No camera. Paste the URI from your Mac.")
        }.font(.callout).foregroundStyle(Color.nearviewDetail)
    }
    #endif

    var body: some View {
        if let offer = model.directOffer {
            if let candidate = model.candidate {
                Text("Compare every group with the viewer before approving.").font(.callout)
                Text(candidate.display).font(.system(.body, design: .monospaced))
                Button("Approve viewer", action: model.approveCandidate).buttonStyle(.borderedProminent)
            } else if model.waiting {
                Label(model.role == .host ? "Finishing pairing…" : "Waiting for Mac approval", systemImage: "clock")
            } else if model.role == .host {
                #if os(macOS)
                VStack(alignment: .leading, spacing: 12) {
                    DirectInvitationSymbol(code: offer.code)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Scan on the viewer").font(.headline)
                        Text("Single use. Expires in two minutes.").foregroundStyle(.secondary)
                        Text(offer.pin.display).font(.system(.body, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                        Button(action: model.copyInvitation) { Label("Copy pairing URI", systemImage: "doc.on.doc") }
                    }
                }
                #endif
            } else {
                Text("Compare this code with the Mac.").font(.callout)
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
                        Button(action: model.copyInvitation) { Label("Copy pairing URI", systemImage: "doc.on.doc") }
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
                    Label("Waiting for approval on the Mac", systemImage: "clock")
                } else {
                    Button("Request pairing") { model.requestPairing(setEndpoint: setEndpoint) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
            Button("Cancel pairing", role: .cancel, action: model.cancelInvitation).controlSize(.large)
        } else if model.waiting {
            Button("Cancel pairing", role: .cancel, action: model.cancelInvitation)
        } else if model.direct && model.role == .host {
            Button(action: model.startDirectPairing) {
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
            #elseif !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
            if PairScanner.supported {
                Button {
                    scan = true
                } label: {
                    HStack(spacing: 6) {
                        if !typeSize.isAccessibilitySize { Image(systemName: "qrcode.viewfinder").accessibilityHidden(true) }
                        Text("Scan QR to Pair").lineLimit(2).minimumScaleFactor(0.8)
                    }.font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent).controlSize(.large).tint(NearviewStyle.interactive)
                .sheet(isPresented: $scan) {
                    NavigationStack {
                        PairScanner { result in
                            scan = false
                            if let result {
                                model.review(result)
                            } else {
                                model.notice = "Camera unavailable. Paste the pairing code instead."
                            }
                        }
                        .navigationTitle("Scan host code").navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Cancel") { scan = false } }
                    }
                }
            } else if !model.invitationError {
                cameraFallback
            }
            #else
            if !model.invitationError { cameraFallback }
            #endif
            let layout =
                typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            layout {
                SecureField(
                    "Paste pairing code", text: $model.invitationText,
                    prompt: Text(typeSize.isAccessibilitySize ? "Paste URI" : "Paste pairing URI").foregroundColor(.nearviewDetail)
                )
                .pairingField().autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never).keyboardType(.asciiCapable).frame(minHeight: 44)
                .focused(entry ?? $localEntry)
                #endif
                .accessibilityLabel("Pairing code")
                .onSubmit { model.review(model.invitationText) }
                Button {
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

#if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
import AVFoundation
import VisionKit

private struct PairScanner: UIViewControllerRepresentable {
    static var supported: Bool { DataScannerViewController.isSupported }
    let result: (String?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(result) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced, recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true, isGuidanceEnabled: true, isHighlightingEnabled: true)
        controller.delegate = context.coordinator
        Task { @MainActor [weak controller, weak coordinator = context.coordinator] in
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard let controller, let coordinator else { return }
            guard allowed, DataScannerViewController.isAvailable else {
                coordinator.complete(nil)
                return
            }
            do { try controller.startScanning() } catch { coordinator.complete(nil) }
        }
        return controller
    }
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        coordinator.result = nil
        controller.stopScanning()
    }
    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var result: ((String?) -> Void)?
        init(_ result: @escaping (String?) -> Void) { self.result = result }
        func complete(_ text: String?) {
            let callback = result
            result = nil
            callback?(text)
        }
        func dataScanner(
            _ scanner: DataScannerViewController, didAdd items: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            for case .barcode(let code) in items {
                if let value = code.payloadStringValue {
                    scanner.stopScanning()
                    complete(value)
                    return
                }
            }
        }
        func dataScanner(
            _ scanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            complete(nil)
        }
    }
}
#endif

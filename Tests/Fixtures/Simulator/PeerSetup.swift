#if os(iOS) && targetEnvironment(simulator)
import ClientCore
import NativePeer
import SwiftUI
import TransportCore

/// Exercise the actual setup form and the linked parser without creating a
/// network endpoint, reading Keychain data or using a system clipboard.
@main struct PeerSetupFixture: App {
    @StateObject private var model = PhoneModel()
    @State private var pairing: Pairing?
    var body: some Scene {
        WindowGroup {
            if let pairing {
                PhoneScene(model: model, pairing: pairing)
            } else {
                ProgressView().task {
                    let checks = CommandLine.arguments
                    if checks.contains(where: { $0.hasPrefix("mock-ax5") }) {
                        precondition(
                            UIApplication.shared.preferredContentSizeCategory == .accessibilityExtraExtraExtraLarge)
                    }
                    if checks.contains(where: { $0.hasSuffix("-reduce") }) {
                        precondition(UIAccessibility.isReduceMotionEnabled)
                    }
                    // Populate a prior launch off the main actor. Exercise the
                    // same restoration as the shipping phone on first appearance.
                    let multiple = checks.contains("--computers")
                    let saved = checks.contains("--saved-mac") || multiple
                    let store = try! await Task.detached {
                        let store = Enrollment.inMemory()
                        if saved {
                            _ = try store.identity()
                            let pin = try DeviceIdentity.ephemeral().pin
                            try store.pair(pin)
                            var card = SavedPeerCard(pin)
                            card.name = multiple ? "Linux PC" : "Study Mac"
                            if multiple { card.platform = .linux }
                            card.route = .lan
                            try store.saveCard(card, for: pin, direct: false)
                            if multiple {
                                // The address-free public test key in CoreParity.json. No network or Keychain.
                                let engine = NativePeers.engine!
                                _ = try store.peerKey(using: engine)
                                let pc = try engine.target("nv3.11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURoAAA")
                                try store.pair(pc, using: engine)
                                var other = SavedPeerCard(pc.pin)
                                other.platform = .windows
                                try store.saveCard(other, for: pc.pin, direct: true, using: engine)
                            }
                        }
                        return store
                    }.value
                    let loaded = Pairing(.phone, vault: store, engine: NativePeers.engine,
                                         tablet: UIDevice.current.userInterfaceIdiom == .pad)
                    precondition(loaded.supportsDirect)
                    if !saved { loaded.selectDirect(true) }
                    pairing = loaded
                }
            }
        }
    }
}
#endif

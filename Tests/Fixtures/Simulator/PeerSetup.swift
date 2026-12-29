#if os(iOS) && targetEnvironment(simulator)
import ClientCore
import NativePeer
import SwiftUI
import TransportCore

/// Exercise the actual setup form and the linked parser without creating a
/// network endpoint, reading Keychain data or using a system clipboard.
@main struct PeerSetupFixture: App {
    @StateObject private var model = PhoneModel()
    @StateObject private var pairing = Pairing(.phone, vault: .inMemory(), engine: NativePeers.engine)
    var body: some Scene {
        WindowGroup {
            PhoneScene(model: model, pairing: pairing)
                .onAppear {
                    let checks = CommandLine.arguments
                    precondition(pairing.supportsDirect)
                    if checks.contains(where: { $0.hasPrefix("mock-ax5") }) {
                        precondition(
                            UIApplication.shared.preferredContentSizeCategory == .accessibilityExtraExtraExtraLarge)
                    }
                    if checks.contains(where: { $0.hasSuffix("-reduce") }) {
                        precondition(UIAccessibility.isReduceMotionEnabled)
                    }
                    pairing.selectDirect(true)
                }
        }
    }
}
#endif

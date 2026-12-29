import ClientCore
import NativePeer
import SwiftUI

@main struct NearviewPhoneApp: App {
    @StateObject private var model = PhoneModel()
    @StateObject private var pairing = Pairing(.phone, engine: NativePeers.engine, preferences: .standard)
    var body: some Scene {
        WindowGroup {
            PhoneScene(model: model, pairing: pairing)
        }
    }
}

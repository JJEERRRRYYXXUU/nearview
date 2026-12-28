import ClientCore
import SwiftUI

@main struct NearviewPhoneApp: App {
    @StateObject private var model = PhoneModel()
    @StateObject private var pairing = Pairing(.phone)
    var body: some Scene {
        WindowGroup {
            PhoneScene(model: model, pairing: pairing)
        }
    }
}

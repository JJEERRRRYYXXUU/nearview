import AppKit
import ClientCore
import InputCore
import NativePeer
import SharedProtocol
import SwiftUI
import TransportCore

@main struct NearviewMacApp: App {
    @StateObject private var viewer = MacModel()
    @StateObject private var pairing = Pairing(.mac, engine: NativePeers.engine, preferences: .standard)
    var body: some Scene {
        Window("Nearview Viewer", id: "viewer") {
            MacViewer(model: viewer, pairing: pairing)
                .task {
                    await pairing.restoreIfPaired()
                    viewer.restoreAddress(pairing)
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) {
                    _ in viewer.leaveForeground()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) {
                    _ in viewer.leaveForeground()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                    viewer.leaveForeground()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    viewer.foreground()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { event in
                    if (event.object as? NSWindow)?.canBecomeMain == true { viewer.leaveForeground(minimizing: true) }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { event in
                    if (event.object as? NSWindow)?.canBecomeMain == true { viewer.foreground(restoring: true) }
                }
                .onDisappear {
                    pairing.cancelInvitation()
                    viewer.disconnect()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    viewer.disconnect()
                }
        }.defaultSize(width: 700, height: 470)
            .commands {
                CommandGroup(replacing: .newItem) {}
                ViewerCommands(model: viewer)
            }
    }
}

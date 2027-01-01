import AppKit
import ClientCore
import NativePeer
import HostCore
import InputCore
import MediaCore
import ScreenCaptureKit
import SharedProtocol
import SwiftUI
import TransportCore

@main struct NearviewHostApp: App {
    /// Read-only check under the actual app's privacy identity. Exit before
    /// loading any enrollment, enumerating windows or starting a listener.
    init() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--permission-audit"]) {
            let status = [
                "screen": CGPreflightScreenCaptureAccess(), "accessibility": AXIsProcessTrusted(),
                "post": CGPreflightPostEventAccess(),
            ]
            guard let data = try? JSONEncoder().encode(status) else { exit(1) }
            FileHandle.standardOutput.write(data)
            exit(0)
        }
    }
    @StateObject private var owner = HostModel()
    @StateObject private var pairing = Pairing(.host, engine: NativePeers.engine, preferences: .standard)
    var body: some Scene {
        Window("Nearview Host", id: "host") {
            HostView(model: owner, pairing: pairing)
                .task {
                    owner.dashboardAppeared()
                    await pairing.restoreIfPaired()
                    if pairing.viewers.contains(where: { !$0.direct }) { owner.prepareLocalRoute() }
                    else { owner.refreshInterfaces() }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
                    _ in
                    owner.refreshPermissions()
                    owner.dashboardAppeared()
                    if !owner.active && owner.presentation.sheet == nil { pairing.refreshViewers() }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in
                    owner.dashboardAppeared()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                    owner.clearPreview()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in
                    owner.clearPreview()
                }
                .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
                    if NSApp.isActive { owner.refreshPermissions() }
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) {
                    _ in owner.clearPreview()
                }
                .onDisappear {
                    pairing.cancelInvitation()
                    owner.stop()
                }
                .onReceive(
                    NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)
                ) { _ in
                    pairing.cancelInvitation()
                    owner.stop(.userSwitch)
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) {
                    _ in
                    pairing.cancelInvitation()
                    owner.stop(.sleep)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) {
                    _ in
                    owner.keepIndicatorOnScreen()
                    owner.screensChanged()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willHideNotification)) { _ in
                    pairing.cancelInvitation()
                    owner.stop()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    pairing.cancelInvitation()
                    owner.stop()
                    owner.statusItem?.remove()
                }
        }.defaultSize(width: 806, height: 632)
            .commands {
                CommandGroup(replacing: .newItem) {}
                CommandMenu("Session") { HostSessionMenu(owner: owner, pairing: pairing) }
            }
    }
}

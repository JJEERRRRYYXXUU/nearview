import AppKit
import ClientCore
import HostCore
import NativePeer
import TransportCore
import SharedProtocol
import SwiftUI

@MainActor private func previewPairing() throws -> Pairing {
    if Preview.enabled && CommandLine.arguments.contains("--peer-setup") {
        let pairing = Pairing(.host, vault: .inMemory(), engine: NativePeers.engine)
        pairing.selectDirect(true)
        guard pairing.direct && !pairing.code.isEmpty else { throw Fault.validation }
        if CommandLine.arguments.contains("--relays") {
            pairing.relay = .custom
            pairing.customRelay = "https://north.example.com\nhttps://south.example.com"
            guard pairing.validPolicy else { throw Fault.validation }
        }
        return pairing
    }
    return try fixturePairing(.host, paired: Preview.session || Preview.retry)
}

@main struct FixtureHost: App {
    @StateObject private var owner = HostModel(
        reports: Preview.reports(.host), permissions: HostPermissions(screen: true, accessibility: true, posting: Preview.session))
    @StateObject private var pairing = try! previewPairing()
    var body: some Scene {
        Window("Host – Synthetic fixture", id: "host") {
            ThemePreview {
                if CommandLine.arguments.contains("--relay-editor") {
                    RelayEditor(pairing)
                } else {
                    HostView(model: owner, pairing: pairing)
                }
            }
                .onAppear {
                    if Preview.session {
                        owner.active = true
                        owner.viewing = true
                        owner.interactive = true
                        owner.canControl = true
                        owner.mode = .display
                        owner.status = "Interactive"
                        owner.route = .lan
                        owner.audioStatus = "Live"
                        owner.supportsReturn = true
                        owner.remembered = true
                        owner.activeDisplay = "Display 1 (Built-in)"
                        owner.allowDisplaySwitching = true
                        let path = try! PathStatistics(
                            link: .wan, targetKbps: 2800, latestUS: 98_000, minimumUS: 81_000,
                            smoothedUS: 95_000, jitterUS: 8400, freshnessDrops: 52)
                        owner.details = "HEVC · Hardware · 1920 × 1080 · 3,244 encoded · 52 skipped"
                        owner.details += "\n\(path.linkReading) · RTT \(path.rttReading) · Target \(path.targetReading)"
                        owner.details +=
                            "\n\(PathStatistics.relayHint)\n\(path.baselineReading)\n\(path.delayReading)\n\(path.dropReading)"
                        let m = SessionMetrics()
                        m.features.path.update(path)
                        m.begin()
                        m.configure(try! VideoSpec(), capture: .display)
                        m.setEncoder(true)
                        let output = AudioMeter()
                        output.connected(true)
                        output.received()
                        output.decoded()
                        output.output(running: true, route: .speaker, sampleRate: 48_000, rendered: 480, audible: 437)
                        m.features.audio.connected(true)
                        m.features.audio.capture(nonSilent: 454)
                        m.features.audio.sent()
                        m.features.audio.receive(output.local!)
                        owner.details += "\n" + m.features.audio.snapshot(for: .host)!.readings.joined(separator: "\n")
                        if CommandLine.arguments.contains("--armed") {
                            owner.interactive = false
                            owner.canControl = false
                            owner.viewing = false
                            owner.remembered = false
                            owner.status = "Waiting for viewer"
                            owner.details = ""
                            owner.route = nil
                        } else if CommandLine.arguments.contains("--viewing") {
                            owner.interactive = false
                            owner.remembered = false
                            owner.status = "View Only"
                        } else if CommandLine.arguments.contains("--waiting") {
                            owner.viewing = false
                            owner.returning = true
                            owner.interactive = false
                            owner.canControl = false
                            owner.details = ""
                            owner.status = "Waiting to reconnect"
                            owner.activeDisplay = nil
                            owner.route = nil
                        }
                        owner.reports.begin(m)
                        owner.showIndicator()
                        guard let badge = NSApp.windows.first(where: { $0.level == .statusBar && $0.isVisible }),
                            NSScreen.screens.contains(where: { $0.visibleFrame.contains(badge.frame) })
                        else { exit(23) }
                        print("Stop panel fully on screen at first presentation")
                    } else if Preview.retry {
                        owner.error = "Sharing ended. Check the source, pairing and local network, then start again."
                    }
                    Preview.snapshot(
                        CommandLine.arguments.contains("--relay-editor") ? "relays" : "host",
                        inspect: { window, theme in
                            if !CommandLine.arguments.contains("--relay-editor") {
                                guard let status = owner.statusItem, status.visible else { exit(31) }
                                status.refresh()
                                let state = owner.dashboard(pairing)
                                guard status.accessibilityLabel == "Nearview Host · " + state.title,
                                      status.menu.item(at: 0)?.title.contains(state.title) == true,
                                      status.menu.item(withTitle: "Open Nearview Host")?.isEnabled == true,
                                      status.menu.item(withTitle: "Switch to View Only")?.isEnabled == state.canRevoke,
                                      status.menu.item(withTitle: "Create Pairing Code")?.isEnabled == state.canPair,
                                      status.menu.item(withTitle: "Stop Sharing")?.isEnabled == state.canStop
                                else { exit(32) }
                                print("Verified native status item", state.menuTitle, theme)
                                if state.canStop && CommandLine.arguments.contains("--local-clicks") {
                                    _ = Preview.localControl("Stop", in: window)
                                    if state.canRevoke { _ = Preview.localControl("Switch to View Only", in: window) }
                                    guard let indicator = NSApp.windows.first(where: { $0.level == .statusBar && $0.isVisible })
                                    else { exit(42) }
                                    _ = Preview.localControl("Stop", in: indicator)
                                    if theme == "compact" {
                                        print("Dashboard and panel both remained visible", theme)
                                    }
                                }
                            }
                            if Preview.session && theme == "dark" {
                                await Preview.shortcut("e", in: window)
                                guard owner.reports.phase == .saved && owner.active else { exit(12) }
                                print("Host export shortcut passed with Stop available")
                            } else if Preview.session && theme == "compact" {
                                await Preview.pressToolbar("Export Session Report", in: window)
                                guard owner.reports.phase == .saved && owner.active else { exit(22) }
                            }
                        }, afterSnapshots: {
                            if Preview.session, let bar = owner.statusItem {
                                if owner.canRevoke {
                                    bar.menu.performActionForItem(at: bar.menu.indexOfItem(withTitle: "Switch to View Only"))
                                    print("Revocation from the native status menu passed")
                                } else if owner.viewing {
                                    owner.keepBinding.wrappedValue = false
                                    guard !owner.canRevoke && !owner.keepInteractive else { exit(43) }
                                    owner.keepBinding.wrappedValue = true
                                    owner.toggleControl()  // No live authority in the synthetic dashboard.
                                    guard !owner.canRevoke && owner.keepInteractive else { exit(44) }
                                    print("Changing the reconnect preference could not grant control")
                                }
                                bar.refresh()
                                guard owner.active && !owner.interactive && !owner.canRevoke,
                                      bar.menu.item(withTitle: "Switch to View Only")?.isEnabled == false,
                                      bar.menu.item(withTitle: "Stop Sharing")?.isEnabled == true
                                else { exit(33) }
                                if CommandLine.arguments.contains("--panel-stop"),
                                   let panel = NSApp.windows.first(where: { $0.level == .statusBar && $0.isVisible }) {
                                    await Preview.pressLocal("Stop", in: panel)
                                    bar.refresh()
                                    guard !owner.active && !panel.isVisible && !owner.canRevoke else { exit(45) }
                                    print("Floating panel ended the fixture")
                                    exit(0)
                                }
                                if CommandLine.arguments.contains("--dashboard-stop"),
                                   let window = NSApp.windows.first(where: { $0.level == .normal && $0.isVisible }) {
                                    await Preview.pressLocal("Stop", in: window)
                                    bar.refresh()
                                    guard !owner.active && !owner.canRevoke else { exit(45) }
                                    print("Dashboard ended the fixture")
                                    exit(0)
                                }
                                if CommandLine.arguments.contains("--menu-stop") {
                                    bar.menu.performActionForItem(at: bar.menu.indexOfItem(withTitle: "Stop Sharing"))
                                    bar.refresh()
                                    guard !owner.active && bar.menu.item(withTitle: "Stop Sharing")?.isEnabled == false
                                    else { exit(34) }
                                    print("Stop from the native status menu passed")
                                    exit(0)
                                }
                            }
                        }, afterEscape: { !owner.active && !owner.interactive && !owner.remembered && !owner.allowDisplaySwitching && owner.activeDisplay == nil })
                }
        }.commands { CommandMenu("Session") { ReportMenuItem(owner.reports) } }
    }
}

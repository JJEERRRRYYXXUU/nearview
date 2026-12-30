import AppKit
import ClientCore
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
    @StateObject private var owner = HostModel(reports: Preview.reports(.host))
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
                        if CommandLine.arguments.contains("--waiting") {
                            owner.viewing = false
                            owner.returning = true
                            owner.interactive = false
                            owner.canControl = false
                            owner.details = ""
                            owner.status = "Waiting to reconnect"
                            owner.activeDisplay = nil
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
                            if Preview.session && theme == "dark" {
                                await Preview.shortcut("e", in: window)
                                guard owner.reports.phase == .saved && owner.active else { exit(12) }
                                print("Host export shortcut passed with Stop available")
                            } else if Preview.session && theme == "compact" {
                                await Preview.pressToolbar("Export Session Report", in: window)
                                guard owner.reports.phase == .saved && owner.active else { exit(22) }
                            }
                        }, afterEscape: { !owner.active && !owner.interactive && !owner.remembered && !owner.allowDisplaySwitching && owner.activeDisplay == nil })
                }
        }.commands { CommandMenu("Session") { ReportMenuItem(owner.reports) } }
    }
}

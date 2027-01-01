import AppKit
import CoreImage
import ClientCore
import HostCore
import NativePeer
import TransportCore
import SharedProtocol
import SwiftUI

private let sampleRelays = "https://north.example.com\nhttps://south.example.com"

@MainActor private func previewPairing() throws -> Pairing {
    if Preview.studio {
        return try Preview.studioPairing(.host, paired: Preview.ready || Preview.session || Preview.retry)
    }
    if Preview.enabled && CommandLine.arguments.contains("--peer-setup") {
        let pairing = Pairing(.host, vault: .inMemory(), engine: NativePeers.engine)
        pairing.selectDirect(true)
        guard pairing.direct && !pairing.code.isEmpty else { throw Fault.validation }
        if CommandLine.arguments.contains("--relays") {
            pairing.relay = .custom
            pairing.customRelay = sampleRelays
            guard pairing.validPolicy else { throw Fault.validation }
        }
        return pairing
    }
    return try fixturePairing(.host, paired: Preview.session || Preview.retry)
}

@MainActor private func sessionActions(_ bar: HostStatusItem) -> NSMenu {
    guard CommandLine.arguments.contains("--session-menu") else { return bar.menu }
    guard let menu = NSApp.mainMenu?.item(withTitle: "Session")?.submenu else { exit(88) }
    menu.delegate?.menuNeedsUpdate?(menu)
    menu.update()
    return menu
}

@main struct FixtureHost: App {
    @StateObject private var owner = HostModel(
        reports: Preview.reports(.host), permissions: HostPermissions(screen: !Preview.missing, accessibility: !Preview.missing,
                                                                            posting: Preview.studio && !Preview.missing || Preview.session),
        interfaces: { [] })
    @StateObject private var pairing = try! previewPairing()
    /// Drive real AppKit mouse events on this process's compact dark window.
    /// No system-wide input, external stores, production listeners or live display.
    @MainActor private func checkDeviceActions() async {
        guard Preview.ready, !Preview.session, pairing.viewers.count == 1,
              let window = NSApp.windows.first(where: { $0.contentView != nil && !$0.isSheet && $0.isVisible
                  && $0.frame.width == 700 }), let viewer = pairing.viewers.first else { exit(75) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .milliseconds(400))
        func click(_ x: CGFloat, _ y: CGFloat) async {
            await Preview.click(NSPoint(x: x, y: y), in: window)
            try? await Task.sleep(for: .milliseconds(180))
        }
        func panel(_ sheet: ActiveHostSheet) -> NSWindow {
            guard owner.presentation.sheet == sheet, let dialog = window.attachedSheet, dialog.isVisible else {
                print("Expected native sheet", sheet.rawValue, "but saw", owner.presentation.sheet?.rawValue ?? "none")
                exit(76)
            }
            return dialog
        }
        func dismiss() async {
            owner.presentation.sheet = nil
            try? await Task.sleep(for: .milliseconds(450))
            guard window.attachedSheet == nil, !pairing.busy else { exit(77) }
        }
        await click(621, 220)
        _ = panel(.pair)
        guard pairing.busy else { exit(78) }
        await dismiss()
        await click(563, 181)
        _ = panel(.verify)
        guard owner.presentation.inspected == viewer else { exit(79) }
        await dismiss()
        await Preview.pressToolbar("Settings", in: window)
        _ = panel(.settings)
        await dismiss()
        await click(612, 181)
        let remove = panel(.confirm)
        guard owner.presentation.confirmation == .remove(viewer), let view = remove.contentView else { exit(80) }
        Preview.write(view, name: "remove-device")
        await Preview.click(NSPoint(x: view.bounds.maxX - 145, y: 36), in: remove)
        try? await Task.sleep(for: .milliseconds(180))
        guard owner.presentation.sheet == nil, pairing.viewers == [viewer] else { exit(81) }
        await click(651, 181)
        let confirmed = panel(.confirm)
        await Preview.click(NSPoint(x: confirmed.contentLayoutRect.maxX - 56, y: 36), in: confirmed)
        try? await Task.sleep(for: .milliseconds(220))
        guard pairing.viewers.isEmpty, pairing.saved == nil, owner.presentation.sheet == nil else { exit(82) }
        pairing.refreshViewers()
        guard pairing.viewers.isEmpty, !pairing.loadFailed, owner.preview.image != nil else { exit(83) }
        if let view = window.contentView { Preview.write(view, name: "removed-device") }
        print("Native click check passed for Pair Device, Verify ID, Settings, trash, Cancel and persistent Remove")
    }

    var body: some Scene {
        Window("Nearview Host", id: "host") {
            ThemePreview {
                if CommandLine.arguments.contains("--relay-editor") {
                    RelayEditor(pairing)
                } else {
                    HostView(model: owner, pairing: pairing)
                }
            }
                .onAppear {
                    if Preview.studio && !Preview.missing && !CommandLine.arguments.contains("--empty") {
                        let window = !Preview.session && CommandLine.arguments.contains("--window")
                        owner.mode = window ? .window : .display
                        let row = HostChoice(id: 42, label: window ? "Design draft" : "Display 1 (Built-in)",
                                             resolution: "2476 × 1600")
                        owner.choices = [row]
                        owner.selected = row.id
                        let art = ImageRenderer(content: PreviewArt().frame(width: 650, height: 420)).cgImage!
                        owner.preview.refresh(window ? .window(row.id) : .display(row.id),
                                              while: { owner.selected == row.id }) {
                            if CommandLine.arguments.contains("--preview-failed") { throw Fault.stale }
                            return art
                        }
                    }
                    if Preview.session {
                        owner.active = true
                        owner.viewing = true
                        owner.interactive = true
                        owner.canControl = true
                        owner.mode = .display
                        owner.status = "Control"
                        owner.route = Preview.studio ? .direct : .lan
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
                                if Preview.studio && owner.selected > 0 {
                                    guard owner.preview.source == owner.previewSource else { exit(53) }
                                    if CommandLine.arguments.contains("--preview-failed") {
                                        guard owner.preview.phase == .unavailable, owner.preview.image == nil else { exit(53) }
                                    } else {
                                        guard owner.preview.phase == .ready, owner.preview.image?.width == 650,
                                              owner.preview.image?.height == 420 else { exit(53) }
                                    }
                                }
                                guard status.accessibilityLabel == "Nearview Host · " + state.title,
                                      status.menu.item(at: 0)?.title.contains(state.title) == true,
                                      status.menu.item(withTitle: "Open Host")?.isEnabled == true,
                                      status.menu.item(withTitle: "View Only")?.isEnabled == state.canRevoke,
                                      status.menu.item(withTitle: "Pair Device")?.isEnabled == state.canPair,
                                      status.menu.item(withTitle: "Stop Sharing")?.isEnabled == state.canStop
                                else { exit(32) }
                                guard let session = NSApp.mainMenu?.item(withTitle: "Session")?.submenu else { exit(88) }
                                session.delegate?.menuNeedsUpdate?(session)
                                session.update()
                                guard session.item(withTitle: "Open Host")?.isEnabled == true,
                                      session.item(withTitle: "View Only")?.isEnabled == state.canRevoke,
                                      session.item(withTitle: "Pair Device")?.isEnabled == state.canPair,
                                      session.item(withTitle: "Stop Sharing")?.isEnabled == state.canStop
                                else { exit(89) }
                                print("Verified native status item", state.menuTitle, theme)
                                if state.canStop && CommandLine.arguments.contains("--local-clicks") {
                                    _ = Preview.localControl("Stop", in: window)
                                    if state.canRevoke { _ = Preview.localControl("View Only", in: window) }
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
                            if Preview.studio && CommandLine.arguments.contains("--device-actions") {
                                await checkDeviceActions()
                            }
                            if Preview.studio && CommandLine.arguments.contains("--pair"), let bar = owner.statusItem {
                                let saved = pairing.saved
                                if CommandLine.arguments.contains("--session-menu") {
                                    guard let window = NSApp.windows.first(where: { $0.level == .normal && $0.isVisible })
                                    else { exit(88) }
                                    await Preview.shortcut("n", in: window)
                                } else {
                                    bar.menu.performActionForItem(at: bar.menu.indexOfItem(withTitle: "Pair Device"))
                                }
                                try? await Task.sleep(for: .milliseconds(640))
                                guard owner.presentation.sheet == .pair, saved == pairing.saved,
                                    let panel = NSApp.windows.first(where: { $0.isSheet && $0.isVisible }),
                                    let view = panel.contentView else { exit(54) }
                                if CommandLine.arguments.contains("--first-launch") {
                                    guard !pairing.busy, !pairing.direct, saved == nil else { exit(62) }
                                    Preview.write(view, name: "pair-network")
                                    pairing.selectDirect(true)
                                    pairing.createPairingCode(on: .loopbackOnly)
                                    try? await Task.sleep(for: .milliseconds(550))
                                }
                                if saved == nil && !pairing.busy { exit(55) }
                                let confirming = CommandLine.arguments.contains("--approval")
                                if confirming {
                                    for _ in 0..<40 {
                                        if pairing.awaitingApproval { break }
                                        try? await Task.sleep(for: .milliseconds(40))
                                    }
                                    try? await Task.sleep(for: .milliseconds(100))
                                }
                                let picture = Preview.write(view, name: confirming ? "approve-device" : "pair-device")
                                if confirming {
                                    guard pairing.awaitingApproval, pairing.viewerKind == .androidTablet else { exit(86) }
                                } else {
                                    // Verify the full presented sheet, including AppKit sizing,
                                    // scrolling, current appearance and the native backing scale.
                                    guard let picture,
                                          PairingQR.read(CIImage(cgImage: picture)) == Preview.invitation else { exit(87) }
                                    print("Decoded the complete native pairing sheet with the exact fixture code")
                                }
                                owner.presentation.sheet = nil
                                try? await Task.sleep(for: .milliseconds(440))
                                guard !pairing.busy, pairing.saved == saved else { exit(56) }
                                print("Pair Device opened and cancelled without changing trust")
                            }
                            if Preview.studio && CommandLine.arguments.contains("--sheets") {
                                for destination: ActiveHostSheet in [.verify, .settings, .relay] {
                                    if destination == .relay {
                                        pairing.relay = .custom
                                        pairing.customRelay = sampleRelays
                                    }
                                    if destination == .verify { owner.presentation.verify(pairing.viewers.first) }
                                    else { owner.presentation.sheet = destination }
                                    try? await Task.sleep(for: .milliseconds(520))
                                    guard let panel = NSApp.windows.first(where: { $0.isSheet && $0.isVisible }),
                                          let view = panel.contentView, owner.presentation.sheet == destination else { exit(64) }
                                    if destination == .relay && CommandLine.arguments.contains("--probe") {
                                        guard Preview.relayProbes.snapshot == 0 else { exit(70) }
                                        await Preview.pressLocal("Test Relays", in: panel)
                                        guard Preview.relayProbes.snapshot == 1 else { exit(71) }
                                        print("One explicit mock relay test, none on opening")
                                    }
                                    Preview.write(view, name: destination.rawValue)
                                    owner.presentation.sheet = nil
                                    try? await Task.sleep(for: .milliseconds(420))
                                }
                                guard !pairing.busy, pairing.saved != nil else { exit(65) }
                            }
                            if Preview.session, let bar = owner.statusItem {
                                if owner.canRevoke {
                                    let menu = sessionActions(bar)
                                    menu.performActionForItem(at: menu.indexOfItem(withTitle: "View Only"))
                                    try? await Task.sleep(for: .milliseconds(120))
                                    guard owner.preview.image == nil else { exit(57) }
                                    print("Menu revocation cleared the thumbnail")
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
                                      bar.menu.item(withTitle: "View Only")?.isEnabled == false,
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
                                    let menu = sessionActions(bar)
                                    menu.performActionForItem(at: menu.indexOfItem(withTitle: "Stop Sharing"))
                                    try? await Task.sleep(for: .milliseconds(120))
                                    bar.refresh()
                                    guard !owner.active && bar.menu.item(withTitle: "Stop Sharing")?.isEnabled == false
                                    else { exit(34) }
                                    print("Stop from the native menu passed", menu === bar.menu ? "status" : "Session")
                                    exit(0)
                                }
                            }
                        }, afterEscape: { !owner.active && !owner.interactive && !owner.remembered && !owner.allowDisplaySwitching && owner.activeDisplay == nil })
                }
        }.commands { CommandMenu("Session") { HostSessionMenu(owner: owner, pairing: pairing) } }
    }
}

/// A generated desktop-shaped scene with a window and chart. No OS capture.
private struct PreviewArt: View {
    var body: some View {
        Canvas { context, size in
            let frame = CGRect(origin: .zero, size: size)
            let background = Gradient(colors: [Color(red: 0.12, green: 0.23, blue: 0.58),
                                                 Color(red: 0.29, green: 0.66, blue: 0.99)])
            context.fill(Path(frame), with: .linearGradient(background, startPoint: .zero,
                                                           endPoint: CGPoint(x: 650, y: 420)))
            var wave = Path()
            wave.move(to: CGPoint(x: 0, y: 235))
            wave.addCurve(to: CGPoint(x: 660, y: 53), control1: CGPoint(x: 278, y: 570),
                          control2: CGPoint(x: 448, y: 45))
            wave.addLine(to: CGPoint(x: 660, y: 430))
            wave.addLine(to: CGPoint(x: 0, y: 430))
            wave.closeSubpath()
            context.fill(wave, with: .color(Color(red: 0.11, green: 0.2, blue: 0.44)))
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ color: Color) {
                context.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r),
                             with: .color(color))
            }
            rect(0, 0, 650, 16, 0, .black.opacity(0.4))
            rect(71, 56, 508, 295, 15, .white.opacity(0.97))
            rect(71, 56, 508, 38, 12, .gray.opacity(0.11))
            for (i, color) in [Color.red, .orange, .green].enumerated() {
                rect(88 + CGFloat(i) * 16, 71, 10, 10, 5, color)
            }
            for i in 0..<6 {
                rect(92, 118 + CGFloat(i) * 31, 75, 9, 4, i == 0 ? .blue : .gray.opacity(0.28))
            }
            rect(198, 128, 345, 174, 10, .blue.opacity(0.08))
            var curve = Path()
            for (i, y) in [258, 222, 240, 207, 190, 213, 165, 176, 141].enumerated() {
                let p = CGPoint(x: 214 + i * 39, y: y)
                if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
            }
            context.stroke(curve, with: .color(.blue), lineWidth: 5)
            rect(205, 373, 240, 38, 10, .white.opacity(0.25))
            for (i, color) in [Color.blue, .green, .white, .orange, .blue, .mint, .red, .white].enumerated() {
                rect(214 + CGFloat(i) * 28, 380, 24, 24, 6, color)
            }
        }
    }
}

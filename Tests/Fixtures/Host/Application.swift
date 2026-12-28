import AppKit
import ClientCore
import SharedProtocol
import SwiftUI

@main struct FixtureHost: App {
    @StateObject private var owner = HostModel(reports: Preview.reports(.host))
    @StateObject private var pairing = try! fixturePairing(.host, paired: Preview.session || Preview.retry)
    var body: some Scene {
        Window("Host – Synthetic fixture", id: "host") {
            ThemePreview { HostView(model: owner, pairing: pairing) }
                .onAppear {
                    if Preview.session {
                        owner.active = true
                        owner.viewing = true
                        owner.interactive = true
                        owner.canControl = true
                        owner.mode = .display
                        owner.status = "Control enabled"
                        owner.details = "Hardware · 1920 × 1080 · 15 Mb/s · 3,244 encoded · 0 skipped"
                        let m = SessionMetrics()
                        m.begin()
                        m.configure(try! VideoSpec(), capture: .display)
                        m.setEncoder(true)
                        owner.reports.begin(m)
                        owner.showIndicator()
                    } else if Preview.retry {
                        owner.error = "Sharing ended. Check the source, pairing and local network, then start again."
                    }
                    Preview.snapshot(
                        "host",
                        inspect: { window, theme in
                            if Preview.session && theme == "dark" {
                                await Preview.shortcut("e", in: window)
                                guard owner.reports.phase == .saved && owner.active else { exit(12) }
                                print("Host export shortcut passed with Stop available")
                            } else if Preview.session && theme == "compact" {
                                await Preview.pressToolbar("Export Session Report", in: window)
                                guard owner.reports.phase == .saved && owner.active else { exit(22) }
                            }
                        }, afterEscape: { !owner.active && !owner.interactive })
                }
        }.commands { CommandMenu("Session") { ReportMenuItem(owner.reports) } }
    }
}

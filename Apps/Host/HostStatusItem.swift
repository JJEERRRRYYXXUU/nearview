import AppKit
import ClientCore
import Combine
import HostCore
import SwiftUI

/// The menu is a second path to the live host, never a second owner of a
/// session. Only revocation is possible here. Approval stays in the window.
@MainActor final class HostStatusItem: NSObject, NSMenuDelegate {
    private weak var owner: HostModel?
    private weak var pairing: Pairing?
    private let open: () -> Void
    private var observation: AnyCancellable?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu(title: "Nearview Host")
    private var lastPhase: HostDashboard.Phase?

    init(_ owner: HostModel, pairing: Pairing, open: @escaping () -> Void) {
        self.owner = owner
        self.pairing = pairing
        self.open = open
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(withTitle: "Nearview Host", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        add("Open Host", #selector(openHost), "macwindow")
        add("View Only", #selector(revoke), "eye")
        add("Pair Device", #selector(createCode), "qrcode")
        menu.addItem(.separator())
        add("Stop Sharing", #selector(stop), "stop.fill")
        item.menu = menu
        item.button?.setAccessibilityIdentifier("nearview-host-status")
        item.button?.imagePosition = .imageLeading
        observation = owner.objectWillChange.merge(with: pairing.objectWillChange)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() }
        refresh()
    }
    private func add(_ name: String, _ action: Selector, _ symbol: String) {
        let command = menu.addItem(withTitle: name, action: action, keyEquivalent: "")
        command.target = self
        command.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }
    var accessibilityLabel: String? { item.button?.accessibilityLabel() }
    var visible: Bool { item.isVisible && item.button?.window != nil && item.menu === menu }
    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }
    func refresh() {
        guard let owner, let pairing else { return }
        let state = owner.dashboard(pairing)
        if lastPhase != state.phase {
            lastPhase = state.phase
            let label = "Nearview Host · " + state.title
            let icon = NSImage(systemSymbolName: state.symbol, accessibilityDescription: nil)
            item.button?.image = icon
            item.button?.title = state.phase == .ready && icon != nil ? "" : " " + state.menuTitle
            item.button?.contentTintColor = state.phase == .interactive ? .systemOrange
                : state.phase == .viewing ? .systemGreen : .labelColor
            item.button?.toolTip = label
            item.button?.setAccessibilityLabel(label)
            menu.item(at: 0)?.title = label
        }
        menu.item(withTitle: "View Only")?.isEnabled = state.canRevoke
        menu.item(withTitle: "Pair Device")?.isEnabled = state.canPair
        menu.item(withTitle: "Stop Sharing")?.isEnabled = state.canStop
    }
    func remove() {
        observation?.cancel()
        NSStatusBar.system.removeStatusItem(item)
    }
    @objc private func openHost() {
        NSApp.activate(ignoringOtherApps: true)
        open()
    }
    @objc private func revoke() { owner?.viewOnly() }
    @objc private func createCode() {
        guard let owner, let pairing, owner.dashboard(pairing).canPair else { return }
        openHost()
        owner.openPairing(pairing)
    }
    @objc private func stop() { owner?.stop() }
}

/// Keep the same attended controls in the keyboard-accessible app menu
/// when the status item is hidden or there is no room for it.
struct HostSessionMenu: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var owner: HostModel
    @ObservedObject var pairing: Pairing

    var body: some View {
        let state = owner.dashboard(pairing)
        Button("Open Host") { openWindow(id: "host") }
        Button("Pair Device") {
            openWindow(id: "host")
            owner.openPairing(pairing)
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
        .disabled(!state.canPair)
        Divider()
        Button("View Only") { owner.viewOnly() }.disabled(!state.canRevoke)
        Button("Stop Sharing") { owner.stop() }.disabled(!state.canStop)
        Divider()
        ReportMenuItem(owner.reports)
    }
}

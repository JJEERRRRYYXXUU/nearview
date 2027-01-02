import Network
import SwiftUI
import TransportCore

/// Browse only after a deliberate tap. A suggestion can fill in an address,
/// never select a trusted identity, initiate enrollment, or start a session.
@MainActor public final class ComputerSearch: ObservableObject {
    @Published private(set) var searching = false
    @Published private(set) var suggestions = [String: HostPlatform]()
    @Published private(set) var searchNote = ""
    private var browser: NWBrowser?

    public init() {}
    public func findHosts() {
        guard browser == nil else { return }
        searchNote = ""
        suggestions.removeAll()
        let parameters = NWParameters.udp
        parameters.includePeerToPeer = false
        #if os(iOS)
        parameters.requiredInterfaceType = .wifi
        #endif
        parameters.prohibitedInterfaceTypes = [.cellular, .other]
        let search = NWBrowser(
            for: .bonjourWithTXTRecord(type: Discovery.type, domain: Discovery.domain), using: parameters)
        search.browseResultsChangedHandler = { [weak self, weak search] results, _ in
            DispatchQueue.main.async {
                guard let self, let search, self.browser === search else { return }
                let addresses: [(String, HostPlatform)] = results.compactMap { result in
                    guard case .bonjour(let record) = result.metadata, let ip = Discovery.address(in: record),
                        LAN.route(to: ip)?.loopback == false
                    else { return nil }
                    return (ip, Discovery.platform(in: record))
                }
                self.suggestions = Discovery.nearby(addresses)
            }
        }
        search.stateUpdateHandler = { [weak self, weak search] state in
            switch state {
            case .failed, .waiting:
                DispatchQueue.main.async {
                    guard let self, let search, self.browser === search else { return }
                    self.endSearch()
                    self.searchNote = "Check Wi-Fi and Local Network access, or enter the computer’s address."
                }
            default: break
            }
        }
        browser = search
        searching = true
        search.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak search] in
            guard let self, let search, self.browser === search else { return }
            self.endSearch(keepResults: true)
            if self.suggestions.isEmpty { self.searchNote = "No computers found. Check sharing or enter the address." }
        }
    }
    public func endSearch(keepResults: Bool = false) {
        let old = browser
        browser = nil
        old?.cancel()
        searching = false
        searchNote = ""
        if !keepResults { suggestions.removeAll() }
    }
}

public struct NearbyComputers: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var search: ComputerSearch
    private let title: String
    private let select: (String) -> Void
    private let wideAction: Bool
    public init(_ search: ComputerSearch, title: String = "Nearby Computers", wideAction: Bool = false,
                select: @escaping (String) -> Void) {
        self.wideAction = wideAction
        self.search = search
        self.title = title
        self.select = select
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if search.searching {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Looking on Wi-Fi…")
                    Spacer()
                    Button("Cancel") { search.endSearch() }.frame(minHeight: 44)
                }
            } else {
                Button { search.findHosts() } label: {
                    if wideAction {
                        Label(title, systemImage: "magnifyingglass").font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 15))
                            .contentShape(.rect)
                    } else {
                        Label(title, systemImage: "wifi")
                            #if os(iOS)
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            #endif
                            .frame(minHeight: 44)
                    }
                }.accessibilityHint("Search the local network for eight seconds.")
                #if os(iOS)
                .accessibilityShowsLargeContentViewer()
                #endif
            }
            ForEach(search.suggestions.keys.sorted(), id: \.self) { address in
                let platform = search.suggestions[address] ?? .unknown
                let label = Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(platform.title)
                        Text(address).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                    }
                } icon: { Image(systemName: platform.symbol) }
                if platform == .windows {
                    // This host speaks the authenticated peer protocol, not
                    // the older manual LAN port. A TXT record cannot pin it.
                    VStack(alignment: .leading, spacing: 6) {
                        label
                        Text("Choose Pair Device on the PC, then scan its QR code or paste the code here.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                } else {
                    Button {
                        search.endSearch()
                        select(address)
                    } label: { label.frame(minHeight: 44) }
                        .accessibilityHint("Fills in an address. Check it against the host before connecting.")
                }
            }
            if !search.searchNote.isEmpty {
                Text(search.searchNote).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .onDisappear { search.endSearch() }
        .onChange(of: phase) { _, new in if new == .background { search.endSearch() } }
    }
}

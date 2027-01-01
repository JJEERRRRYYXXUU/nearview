import Foundation
import SharedProtocol
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
extension Color {
    static let nearviewDetail = Color.primary.opacity(0.78)
    static let nearviewDisconnect = Color.red
}
#else
import UIKit

// System blue and red can lose contrast over translucent toolbars. Use the
// same adaptive tints on the desktop controls and their sheets.
extension Color {
    public static let nearviewDetail = Color(
        uiColor: UIColor { traits in
            UIColor(white: traits.userInterfaceStyle == .dark ? 0.80 : 0.32, alpha: 1)
        })
    public static let nearviewAction = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.44, green: 0.74, blue: 1, alpha: 1)
                : UIColor(red: 0, green: 0.29, blue: 0.66, alpha: 1)
        })
    // Selected keys and the filled Save control use white glyphs in both
    // appearances. The light blue used for dark-mode text is too pale here.
    public static let nearviewSelected = Color(red: 0, green: 0.36, blue: 0.75)
    public static let nearviewControl = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 1, green: 0.65, blue: 0.28, alpha: 1)
                : UIColor(red: 0.65, green: 0.28, blue: 0, alpha: 1)
        })
    public static let nearviewDisconnect = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 1, green: 0.61, blue: 0.58, alpha: 1)
                : UIColor(red: 0.64, green: 0.06, blue: 0.08, alpha: 1)
        })
}
#endif

/// All strings in the status surfaces and the report are derived from a
/// closed class and bounded numbers. Only a selected iroh path confirms relay use.
extension PathStatistics {
    public var linkReading: String { link == .wan ? "WAN / Overlay" : "LAN" }
    public var targetReading: String { targetKbps == 0 ? "—" : "\(targetKbps) kb/s" }
    public static var relayHint: String { "High RTT / Possible Relay" }
    private func time(_ us: UInt32) -> String {
        measured ? String(format: "%.1f ms", locale: Locale(identifier: "en_US_POSIX"), Double(us) / 1000) : "—"
    }
    public var rttReading: String { time(latestUS) }
    public var baselineReading: String { "Min \(time(minimumUS)) · Smoothed \(time(smoothedUS))" }
    public var delayReading: String { "Queue \(time(queueUS)) · Jitter \(time(jitterUS))" }
    public var dropReading: String { "Dropped for freshness \(freshnessDrops)" }
}

extension AudioSnapshot {
    private func count(_ value: UInt64?) -> String { value.map(String.init) ?? "—" }
    fileprivate var route: String {
        switch viewer?.route {
        case .speaker: return "Speaker"
        case .headphones: return "Headphones"
        case .bluetooth: return "Bluetooth"
        case .external: return "External"
        case .system: return "System"
        default: return "Route —"
        }
    }
    public var connectionReading: String {
        if connected { return "Audio QUIC connected" }
        if host?.connected == false || viewer?.connected == false { return "Audio QUIC offline" }
        return "Audio QUIC · Peer unconfirmed"
    }
    public var engineReading: String {
        guard let viewer else { return "Engine — · Route — · Mute —" }
        let state = viewer.running ? "running" : "stopped"
        let rate = viewer.sampleRate == 0 ? "" : " \(viewer.sampleRate) Hz"
        return "Engine \(state) · \(route)\(rate) · \(viewer.muted ? "Muted" : "Unmuted")"
    }
    public var readings: [String] {
        [
            connectionReading,
            "Non-silent capture \(count(host?.nonSilent)) frames",
            "Opus \(count(host?.sent)) sent · \(count(viewer?.received)) received",
            "PCM \(count(viewer?.decoded)) decoded · \(count(viewer?.rendered)) rendered",
            "Non-silent output \(count(viewer?.audible)) frames",
            engineReading,
        ]
    }
}

/// The host snapshot can trail the local decoder by one probe period.
/// Keep the two readings distinct even on fast loopback connections.
extension FeatureStatistics {
    public var audioHostReading: String { "Opus · Last host report · \(captured) in · \(encoded) enc" }
    public var audioViewerReading: String { "Here · \(decoded) dec · \(depthMS) ms buffer" }
    public var audioDropReading: String {
        "Drop observations \(audioDrops)" + (audioUnavailable ? " · Unavailable" : "")
    }
}

/// Only the foreground adapter touches the system clipboard. The protocol
/// handles session epochs, clean shutdown and consent independently of the UI.
@MainActor public final class SessionTools: ObservableObject {
    @Published public private(set) var canSync = false
    @Published public private(set) var optedIn = false
    @Published public private(set) var syncing = false
    @Published public private(set) var textStatus = ""
    @Published public private(set) var hasAudio = false
    @Published public var muted = false { didSet { applyAudio() } }
    @Published public var volume: Float = 1 { didSet { applyAudio() } }
    private var channel: ClipboardChannel?
    private var playback: AudioPlayback?
    private var meter: FeatureMeter?
    private weak var stream: Receiver?

    /// Only closed labels and numeric measurements reach the HUD and report.
    public var videoReadings: [String] { videoReadings(includingPath: true) }

    /// The compact phone heading already includes the path and round trip time.
    public func videoReadings(includingPath: Bool) -> [String] {
        var lines = [String]()
        let status = meter?.quality.snapshot
        if let spec = stream?.videoSpec {
            let codec = spec.preset.hevc ? "HEVC" : "H.264"
            lines.append("\(codec) · Decode \(spec.width)×\(spec.height)")
        }
        if let status {
            if stream?.videoSpec == nil { lines.append(status.resolutionReading) }
            lines.append(status.detailReading)
        }
        if includingPath, let path {
            lines.append("\(route?.rawValue ?? path.linkReading) · RTT \(path.rttReading)")
        }
        if let meter { lines += meter.readings(for: .viewer).lines }
        return lines
    }
    public var videoReport: String {
        var lines = videoReadings
        if let quality = meter?.quality.snapshot { lines.append("Ceiling \(quality.ceilingMbps) Mb/s") }
        if let path {
            lines.append("Target \(path.targetReading)")
            lines.append(path.delayReading)
        }
        if let f = statistics(), let rate = f.activeKbps {
            lines.append("Active \(rate) kb/s · \(f.refinements) refined")
        }
        return lines.joined(separator: "\n")
    }
    private var timer: Timer?
    private var changes = ClipboardChanges()
    private var activeConsent: ClipboardChannel.Consent?
    private let localApproval: @MainActor () -> Bool
    #if os(macOS)
    private let pasteboard: NSPasteboard?
    private var board: NSPasteboard { pasteboard ?? .general }
    public init(pasteboard: NSPasteboard? = nil, localApproval: @escaping @MainActor () -> Bool = { true }) {
        self.pasteboard = pasteboard
        self.localApproval = localApproval
    }
    #else
    public init(localApproval: @escaping @MainActor () -> Bool = { true }) { self.localApproval = localApproval }
    #endif
    public func attach(_ stream: Receiver) {
        attach(
            stream.clipboard, audio: stream.negotiated.contains(.audioOpusV1) ? stream.audio : nil,
            statistics: stream.trace.features)
        self.stream = stream
    }
    public func refreshAudioStatus() {
        let available = playback?.available == true && statistics()?.audioUnavailable != true
        if hasAudio != available { hasAudio = available }
    }
    public func attach(_ clipboard: ClipboardChannel, audio: AudioPlayback? = nil, statistics: FeatureMeter? = nil) {
        if channel === clipboard { return }
        detach()
        channel = clipboard
        meter = statistics
        playback = audio
        refreshAudioStatus()
        applyAudio()
        canSync = clipboard.supported
        clipboard.observe(
            change: { [weak self, weak clipboard] consent in
                DispatchQueue.main.async {
                    guard let self, let clipboard, self.channel === clipboard, clipboard.consent == consent else {
                        return
                    }
                    self.update(consent)
                }
            },
            delivery: { [weak self, weak clipboard] string, consent in
                DispatchQueue.main.async {
                    guard let self, let clipboard, self.channel === clipboard,
                        consent.active, consent == clipboard.consent, consent == self.activeConsent, self.foreground
                    else { return }
                    self.replace(with: string)
                }
            })
        update(clipboard.consent)
    }
    public func detach() {
        timer?.invalidate()
        timer = nil
        channel?.setEnabled(false)
        channel = nil
        activeConsent = nil
        playback = nil
        meter = nil
        stream = nil
        canSync = false
        optedIn = false
        syncing = false
        hasAudio = false
        textStatus = ""
        changes = ClipboardChanges()
    }
    public func setEnabled(_ enabled: Bool) {
        guard let channel, !enabled || foreground else { return }
        if enabled && !localApproval() {
            textStatus = "Enable clipboard sharing on this device."
            return
        }
        channel.setEnabled(enabled)
        update(channel.consent)
    }
    private func applyAudio() { playback?.set(muted: muted, volume: volume) }
    public var audioStatus: AudioSnapshot? { meter?.audio.snapshot(for: .viewer) }
    public var route: TransportRoute? { meter?.path.transport?.route }
    public var path: PathStatistics? { meter?.path.snapshot }
    public func statistics() -> FeatureStatistics? { meter?.snapshot(for: .viewer) }
    private var foreground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }
    private var changeCount: Int {
        #if os(macOS)
        board.changeCount
        #else
        UIPasteboard.general.changeCount
        #endif
    }
    private func update(_ consent: ClipboardChannel.Consent) {
        optedIn = consent.enabled
        syncing = consent.active
        textStatus =
            syncing ? "Syncing new plain text" : (optedIn ? "Waiting for the other device" : "Off for this session")
        guard syncing, foreground else {
            activeConsent = nil
            timer?.invalidate()
            timer = nil
            return
        }
        if activeConsent != consent {
            activeConsent = consent
            changes.baseline(changeCount)
        }
        guard timer == nil else { return }
        let poll = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer = poll
        RunLoop.main.add(poll, forMode: .common)
    }
    private func poll() {
        guard foreground, activeConsent != nil, channel?.consent == activeConsent,
            changes.ready(changeCount, now: Mono.ns)
        else { return }
        read(manual: false)
    }
    public func sendClipboard() {
        guard localApproval() else { return }
        read(manual: true)
    }
    private func read(manual: Bool) {
        guard let channel, let activeConsent, activeConsent == channel.consent, foreground else { return }
        let generation = changeCount
        let text: String?
        let types: [String]
        #if os(macOS)
        guard let items = board.pasteboardItems, items.count == 1, let item = items.first else { return }
        types = (board.types ?? []).map(\.rawValue) + item.types.map(\.rawValue)
        // Check every type before requesting any representation from its owner.
        guard TextPolicy.permits(types: types), item.types.contains(.string) else {
            textStatus = "Skipped a private or non-text item"
            return
        }
        text = item.string(forType: .string)
        #else
        let board = UIPasteboard.general
        guard board.hasStrings else { return }
        types = board.types
        guard TextPolicy.permits(types: types) else { return }
        // The OS may ask for permission. Never dismiss, retry or bypass that prompt.
        text = board.string
        #endif
        guard let text, changeCount == generation, foreground, activeConsent == channel.consent else { return }
        send(text, types: types, manual: manual)
    }
    /// A system paste can finish after a permission prompt. Bind its callback
    /// to the same two consent epochs that were active when Paste was offered.
    var pasteAction: ([String]) -> Void {
        let expected = activeConsent
        return { [weak self, weak channel] strings in
            guard let self, let channel, self.channel === channel,
                let expected, expected.active, expected == self.activeConsent, expected == channel.consent,
                strings.count == 1, let text = strings.first, self.foreground, self.localApproval()
            else { return }
            self.send(text, types: [UTType.utf8PlainText.identifier], manual: true)
        }
    }
    private func send(_ text: String, types: [String], manual: Bool) {
        guard let channel, let activeConsent, activeConsent == channel.consent, foreground else { return }
        guard text.utf8.count <= TextPolicy.maximum else {
            textStatus = "Skipped text larger than 256 KiB"
            return
        }
        if channel.send(text, types: types, manual: manual, under: activeConsent) {
            changes.baseline(changeCount)
            textStatus = "Plain text sent"
        }
    }
    private func replace(with text: String) {
        #if os(macOS)
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.setString(text, forType: .string) else {
            textStatus = "Couldn’t update the clipboard"
            return
        }
        #else
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
        #endif
        changes.baseline(changeCount)
        textStatus = "Plain text received"
    }
    deinit { timer?.invalidate() }
}

public struct ClipboardOptions: View {
    @ObservedObject var tools: SessionTools
    public init(_ tools: SessionTools) { self.tools = tools }
    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Sync clipboard text", isOn: Binding(get: { tools.optedIn }, set: tools.setEnabled))
                .disabled(!tools.canSync)
            Text(tools.canSync ? tools.textStatus : "The other device doesn’t support text sync.")
                .foregroundStyle(Color.nearviewDetail).font(.callout).fixedSize(horizontal: false, vertical: true)
            if tools.syncing {
                #if os(iOS)
                LabeledContent("Send Clipboard") {
                    PasteButton(payloadType: String.self, onPaste: tools.pasteAction)
                        .accessibilityLabel("Send Clipboard")
                }
                #else
                Button("Send Clipboard", action: tools.sendClipboard)
                #endif
            } else if !tools.optedIn && tools.canSync {
                Text("Both devices must opt in. New plain text replaces the other clipboard, up to 256 KiB.")
                    .foregroundStyle(Color.nearviewDetail).font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#if os(iOS)
/// Custom top rows share the iPad window with system window controls.
/// Measure only the row. Insetting the root would change the drawable and
/// the coordinate system used for pointer input.
@available(iOS 26, *)
private struct WindowCorner: UIViewRepresentable {
    @Binding var inset: CGFloat

    final class Probe: UIView {
        private lazy var guide = layoutGuide(for: .safeArea(cornerAdaptation: .horizontal))
        var update: ((CGFloat) -> Void)?
        private var last: CGFloat?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            _ = guide
            setNeedsLayout()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil, guide.layoutFrame.width > 0 else { return }
            let gap = guide.layoutFrame.minX - bounds.minX
            let next = gap > 0 ? ceil(gap) + 6 : 0
            guard last != next else { return }
            last = next
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.last == next else { return }
                self.update?(next)
            }
        }
    }
    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        return probe
    }
    func updateUIView(_ view: Probe, context: Context) {
        view.update = { inset = $0 }
    }
}

private struct WindowHeader: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    @State private var inset: CGFloat = 0
    func body(content: Content) -> some View {
        if #available(iOS 26, *), UIDevice.current.userInterfaceIdiom == .pad {
            content.padding(direction == .leftToRight ? .leading : .trailing, inset)
                .background { WindowCorner(inset: $inset) }
        } else { content }
    }
}

extension View {
    public func avoidingWindowControls() -> some View { modifier(WindowHeader()) }
}

/// A material navigation bar can reduce buttons to 36 points and borrow
/// changing colors from the screen below it. Reserve a solid, fixed action row.
public struct SessionSheetHeader<Leading: View, Trailing: View>: View {
    let title: String
    let leading: Leading
    let trailing: Trailing
    public init(_ title: String, @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.leading = leading()
        self.trailing = trailing()
    }
    public var body: some View {
        HStack(spacing: 8) {
            leading
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                Text(title).font(.headline).fixedSize().accessibilityAddTraits(.isHeader)
                Color.clear.frame(width: 0, height: 0)
            }.layoutPriority(-1)
            Spacer(minLength: 0)
            trailing
        }
        .font(.body.weight(.medium))
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .buttonStyle(.plain)
        .avoidingWindowControls()
        .padding(.horizontal, 16).padding(.vertical, 4)
        .background(Color(uiColor: .systemBackground))
        .overlay(alignment: .bottom) { Divider() }
    }
}

public struct EndSessionButton: View {
    private let action: () -> Void
    public init(action: @escaping () -> Void) { self.action = action }
    public var body: some View {
        Button(role: .destructive, action: action) {
            Text("Disconnect").foregroundStyle(Color.nearviewDisconnect)
                .fixedSize().frame(minHeight: 48).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Ends this connection and releases held keys and buttons.")
        .accessibilityShowsLargeContentViewer()
    }
}
#endif

public struct SessionOptions: View {
    public enum Pane {
        case session, audio, clipboard, report

        fileprivate var title: String {
            switch self {
            case .session: "Session"
            case .audio: "Audio"
            case .clipboard: "Clipboard"
            case .report: "Report"
            }
        }
    }
    private let pane: Pane
    @ObservedObject var tools: SessionTools
    @State private var open = false
    @AccessibilityFocusState private var launcherFocused: Bool
    private let onPresentation: (Bool) -> Void
    private let disconnect: (() -> Void)?
    public init(
        _ tools: SessionTools, pane: Pane = .session,
        onPresentation: @escaping (Bool) -> Void = { _ in }, disconnect: (() -> Void)? = nil
    ) {
        self.pane = pane
        self.tools = tools
        self.onPresentation = onPresentation
        self.disconnect = disconnect
    }
    private func dismissed() {
        onPresentation(false)
        launcherFocused = true
    }
    public var body: some View {
        Button {
            onPresentation(!open)
            open.toggle()
        } label: {
            #if os(iOS)
            if pane == .report {
                Label(pane.title, systemImage: "doc.text")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(NearviewStyle.action)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44).contentShape(.rect)
            } else if pane == .session {
                Image(systemName: tools.hasAudio && tools.muted ? "speaker.slash.fill" : "slider.horizontal.3")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(NearviewStyle.action)
                    .frame(width: 44, height: 44).contentShape(.rect)
            } else {
                MobileToolLabel(pane.title,
                                pane == .clipboard ? "doc.on.clipboard" :
                                    tools.muted ? "speaker.slash" : "speaker.wave.2")
            }
            #else
            Image(systemName: tools.hasAudio && tools.muted ? "speaker.slash.fill" : "slider.horizontal.3")
            #endif
        }
        .accessibilityLabel(pane == .session ? "Audio and clipboard" : pane.title)
        .help(pane == .session ? "Audio and clipboard" : pane.title)
        #if os(iOS)
        .accessibilityFocused($launcherFocused)
        .accessibilityHint("Releases held input before opening the sheet.")
        .sheet(isPresented: $open, onDismiss: dismissed) {
            VStack(spacing: 0) {
                SessionSheetHeader(pane.title) {
                    if let disconnect {
                        EndSessionButton {
                            open = false
                            disconnect()
                        }.accessibilityIdentifier("session-end")
                    }
                } trailing: {
                    Button {
                        open = false
                    } label: {
                        Text("Done").foregroundStyle(Color.nearviewAction)
                            .frame(minWidth: 48, minHeight: 48).contentShape(.rect)
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Returns to the desktop.")
                }
                Form {
                    if pane == .audio || pane == .session {
                        Section {
                            audioControls
                            if pane == .audio, tools.hasAudio {
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    if let status = tools.audioStatus, let viewer = status.viewer, viewer.route != .unknown {
                                        LabeledContent("Output") {
                                            Text(status.route).foregroundStyle(NearviewStyle.studioDetail)
                                        }
                                        .accessibilityElement(children: .ignore)
                                        .accessibilityLabel("Output")
                                        .accessibilityValue(status.route)
                                        .accessibilityIdentifier("audio-output")
                                    }
                                }
                            }
                        } header: {
                            if pane == .session { Text("Audio").foregroundStyle(NearviewStyle.studioDetail) }
                        } footer: {
                            if pane == .audio, tools.hasAudio {
                                Text("Volume changes apply only to Nearview on this device.")
                                    .foregroundStyle(NearviewStyle.studioDetail)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if pane == .clipboard || pane == .session { clipboardSection }
                    if pane == .report && tools.statistics() == nil {
                        Text("Stats will appear when the stream starts.").foregroundStyle(NearviewStyle.studioDetail)
                    } else if (pane == .session || pane == .report) && tools.statistics() != nil {
                        Section {
                            activity
                            DisclosureGroup("Session Report") {
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    Text(verbatim: tools.videoReport)
                                        .font(.footnote).monospacedDigit().textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        } header: {
                            Text("Session activity").foregroundStyle(Color.nearviewDetail)
                        }
                    }
                }
                .scrollContentBackground(.hidden).background(NearviewStyle.studioCanvas)
            }
            .foregroundStyle(Color(uiColor: .label)).tint(NearviewStyle.studioAction)
            // A floating medium sheet scales the entire form on narrow
            // iPhones, including the glyphs and accessibility hit regions.
            .presentationDetents([.large])
        }
        #else
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Session").font(.headline)
                    Spacer()
                    Button("Done") { open = false }
                }
                audioControls
                Divider()
                ClipboardOptions(tools)
            }
            .padding(16).frame(idealWidth: 300, maxWidth: 360, alignment: .leading)
            .onDisappear(perform: dismissed)
        }
        #endif
    }

    @ViewBuilder private var audioControls: some View {
        if tools.hasAudio {
            Toggle("Mute audio", isOn: $tools.muted)
                #if os(iOS)
                .frame(minHeight: 44)
                #endif
            HStack {
                Image(systemName: "speaker.wave.1").accessibilityHidden(true)
                Slider(value: $tools.volume, in: 0...1)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
                    .accessibilityLabel("Volume")
                    .accessibilityValue(Text(Double(tools.volume), format: .percent.precision(.fractionLength(0))))
                Image(systemName: "speaker.wave.3").accessibilityHidden(true)
            }
        } else {
            Label("Host audio is off or unavailable", systemImage: "speaker.slash")
                .foregroundStyle(Color.nearviewDetail).font(.callout)
        }
    }

    #if os(iOS)
    private var clipboardSection: some View {
        Section {
            ClipboardOptions(tools)
        } header: {
            if pane == .session { Text("Clipboard").foregroundStyle(NearviewStyle.studioDetail) }
        }
    }
    private var activity: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let f = tools.statistics() {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(tools.videoReadings, id: \.self) { Text($0) }
                    if let path = tools.path {
                        if tools.route == nil && path.highRTT {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                                Text(PathStatistics.relayHint)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.vertical, 2)
                            }
                            .font(.footnote.weight(.semibold)).foregroundStyle(Color.nearviewControl)
                        }
                        Text(path.baselineReading)
                        Text(path.delayReading)
                        Text("Target \(path.targetReading)")
                        Text(path.dropReading)
                        if tools.audioStatus != nil || f.hasAudio || f.activeKbps != nil {
                            Divider().padding(.vertical, 4)
                        }
                    } else if tools.audioStatus == nil && !f.hasAudio && f.activeKbps == nil {
                        Text("No audio or video activity reported.")
                    }
                    if let audio = tools.audioStatus {
                        ForEach(audio.readings, id: \.self) { Text($0) }
                        Text("\(f.depthMS) ms buffer · \(f.audioDropReading)")
                    } else if f.hasAudio {
                        Text(f.audioHostReading)
                        Text(f.audioViewerReading)
                        Text(f.audioDropReading)
                    }
                    if let rate = f.activeKbps {
                        Text("\(f.idle ? "Idle" : "Active") · \(f.refinements) refined · \(f.idleEntries) idle")
                        Text("Active / idle \(rate) / \(f.idleKbps.map(String.init) ?? "—") kb/s")
                    }
                }.monospacedDigit().font(.caption).foregroundStyle(Color.nearviewDetail)
            }
        }
    }
    #endif
}

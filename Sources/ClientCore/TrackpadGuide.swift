import InputCore
import SwiftUI
import TransportCore

/// The saved OS is a presentation hint. Wire capabilities, never this
/// description, decide whether a remote gesture can be sent.
public struct TrackpadGuide {
    public let platform: HostPlatform
    public let settings: TrackpadPreferences
    public init(platform: HostPlatform, settings: TrackpadPreferences) {
        self.platform = platform
        self.settings = settings
    }
    public var horizontal: String {
        if settings.switchWindows(platform.rawValue) { return "Switch Windows" }
        return platform == .macos ? "Switch Spaces" : "Switch Desktops"
    }
    public var up: String {
        switch platform {
        case .macos: "Mission Control"
        case .windows: "Task View"
        default: "all windows"
        }
    }
    public var down: String { platform == .macos ? "App Exposé" : "Show Desktop" }
    public var rows: [String] {
        let desktops = platform == .macos ? "Spaces" : "virtual desktops"
        let zoom = settings.localPinch ? "this screen" : "the remote app"
        let windows = settings.switchWindows(platform.rawValue)
        let step = windows ? "Swipe sideways to switch windows. Lift to select."
                           : "Swipe sideways to switch \(desktops)."
        let tap: String = switch settings.threeTap {
        case .middle: "Tap to middle-click."
        case .keyboard: "Tap to toggle the keyboard."
        case .search: "Tap to open search."
        }
        #if os(macOS)
        let pointer = "Point, click, double-click and drag as usual. Release to drop."
        let pair = "Use your secondary click. Slide to scroll. Pinch to zoom \(zoom)."
        #else
        let pointer = "Slide to move. Tap once or twice to click or double-click. To drag, tap and quickly press again. Lift to drop."
        let pair = "Tap to right-click. Slide in any direction to scroll. Pinch to zoom \(zoom)."
        #endif
        return [
            pointer, pair,
            "\(tap) \(step) Swipe up for \(up) or down for \(down).",
            "Swipe sideways to switch \(desktops), up for \(up) or down for \(down). Tap for notifications. Spread or pinch to show the desktop.",
        ]
    }
}

/// Shared settings and guide. Full-width rows let instructions reflow at
/// large text sizes. No change takes effect halfway through a contact group.
public struct TrackpadSettings: View {
    @State private var preferences = TrackpadPreferences.read()
    @Environment(\.dynamicTypeSize) private var typeSize
    private let platform: HostPlatform
    private let guideFirst: Bool
    private let legacy: Bool
    public init(platform: HostPlatform, guideFirst: Bool = false, legacy: Bool = false) {
        self.platform = platform
        self.guideFirst = guideFirst
        self.legacy = legacy
    }
    private var taps: [TrackpadPreferences.Tap] {
        #if os(macOS)
        [.middle, .search]
        #else
        TrackpadPreferences.Tap.allCases
        #endif
    }
    private var guide: TrackpadGuide { .init(platform: platform, settings: preferences) }

    @ViewBuilder private var reference: some View {
        if legacy {
            #if os(macOS)
            Label("Use the mouse and keyboard as usual. Pinch to zoom this window. Update the host for remote gestures.", systemImage: "info.circle")
                .foregroundStyle(NearviewStyle.studioDetail).fixedSize(horizontal: false, vertical: true)
            #else
            Label("This host uses basic controls. Slide to move, tap to click, tap with two fingers to right-click and pinch to zoom this screen. Update the host for more gestures.", systemImage: "info.circle")
                .foregroundStyle(NearviewStyle.studioDetail).fixedSize(horizontal: false, vertical: true)
            #endif
        } else {
            Label(platform.title, systemImage: platform.symbol)
                .font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(Array(guide.rows.enumerated()), id: \.offset) { number, instructions in
                VStack(alignment: .leading, spacing: 4) {
                    Text(number == 0 ? "1 finger" : "\(number + 1) fingers")
                        .font(.headline).foregroundStyle(NearviewStyle.studioAction)
                    Text(instructions).foregroundStyle(NearviewStyle.studioDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            Text("If the system uses four fingers, try three. Hold for half a second, then swipe sideways for desktops or lift for notifications. Spread three fingers to show the desktop.")
                .font(.callout).foregroundStyle(NearviewStyle.studioDetail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    private var localZoomTitle: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "Zoom iPad Screen" : "Zoom Phone Screen"
        #else
        "Zoom Local Screen"
        #endif
    }
    private func swipeTitle(_ option: TrackpadPreferences.Swipe) -> String {
        switch option {
        case .automatic: "Automatic · \(TrackpadGuide(platform: platform, settings: .init()).horizontal)"
        case .spaces: platform == .macos ? option.rawValue : "Switch Desktops"
        case .windows: option.rawValue
        }
    }
    private func choice<Content: View, Value: Hashable>(_ label: String, selection: Binding<Value>, title: String,
                                                         @ViewBuilder options: () -> Content) -> some View {
        #if os(iOS)
        SetupMenu(label, selection: selection, title: title, options: options)
        #else
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.body)
            Picker(label, selection: selection, content: options)
                .labelsHidden().pickerStyle(.menu).accessibilityLabel(label)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #endif
    }
    private var selection: Binding<TrackpadPreferences> {
        Binding(get: { preferences }, set: { value in
            preferences = value
            value.save()
        })
    }
    private var natural: some View {
        Toggle("Natural Scrolling", isOn: selection.natural)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
    }
    @ViewBuilder private var mappings: some View {
        choice("2-Finger Pinch", selection: selection.localPinch,
               title: preferences.localPinch ? localZoomTitle : "Zoom Remote App") {
            Text("Zoom Remote App").tag(false)
            Text(localZoomTitle).tag(true)
        }
        choice("3-Finger Tap", selection: selection.threeTap, title: preferences.threeTap.rawValue) {
            ForEach(taps, id: \.self) { Text($0.rawValue).tag($0) }
        }
        choice("3-Finger Swipe Left/Right", selection: selection.swipe, title: swipeTitle(preferences.swipe)) {
            ForEach(TrackpadPreferences.Swipe.allCases, id: \.self) { option in
                Text(swipeTitle(option)).tag(option)
            }
        }
    }
    private var percent: some View {
        Text(preferences.speed, format: .percent.precision(.fractionLength(0)))
            .monospacedDigit().foregroundStyle(NearviewStyle.studioDetail)
            .fixedSize().accessibilityHidden(true)
    }
    private var speed: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Trackpad Speed").fixedSize()
                    Spacer()
                    percent
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Trackpad Speed").fixedSize(horizontal: false, vertical: true)
                    percent
                }
            }
            #if os(macOS)
            Text("Adjusts scrolling here. Pointer speed and reserved gestures follow macOS settings.")
                .font(.callout).foregroundStyle(NearviewStyle.studioDetail).fixedSize(horizontal: false, vertical: true)
            #endif
            Slider(value: selection.speed, in: 0.5...2, step: 0.1)
                .tint(NearviewStyle.studioAction)
                .accessibilityLabel("Trackpad Speed")
                .accessibilityValue(Text(preferences.speed, format: .percent.precision(.fractionLength(0))))
            HStack { Text("Slow").fixedSize(); Spacer(); Text("Fast").fixedSize() }
                .font(.caption).foregroundStyle(NearviewStyle.studioDetail)
        }
    }
    private var help: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 16) { reference }.padding(.top, 12)
        } label: {
            Text("Gesture guide").fixedSize(horizontal: false, vertical: true)
                #if os(iOS)
                .frame(minHeight: 44)
                #endif
        }
    }
    private var panel: some View {
        VStack(alignment: .leading, spacing: 16) {
            if guideFirst { reference; Divider() }
            VStack(alignment: .leading, spacing: 12) {
                natural
                Divider()
                mappings
                Divider()
                speed
            }
            if !guideFirst { help }
        }
    }
    public var body: some View {
        #if os(iOS)
        if guideFirst {
            panel
        } else if typeSize >= .xLarge {
            // Give wrapping controls independent native form rows. A single
            // cell can otherwise span several screens at accessibility sizes.
            natural
            mappings
            speed.padding(.vertical, 8)
            help
        } else {
            // Keep the shorter labels, slider and disclosure together on
            // compact phones. The native controls retain individual AX nodes.
            panel.padding(.vertical, 8)
        }
        #else
        panel
        #endif
    }
}

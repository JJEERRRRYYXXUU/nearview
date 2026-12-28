# Nearview

## Identity and task

Nearview is an attended desktop link. The Mac owner chooses one source and a paired viewer. The viewer enters the host's local address, compares device codes and opens a view-only session. A persistent Stop action is the most important host control. The running desktop gets the entire remaining client area.

The connection symbol pairs a display outline with a smaller screen in a blue tile. Matching grouped hexadecimal codes are laid out identically on both platforms. An icon, text and color always convey connection state together. The reference for source selection is macOS sharing settings. The viewer borrows the focus and direct manipulation of a native photo viewer.

## Typography, color and layout

Use the system San Francisco font, its CJK fallback and default platform line heights. The desktop title is 22 pt semibold. Body is system 13 pt, section headings are headline, annotations are 12 pt, and device codes are 14 pt medium monospaced. iOS uses scalable large title, body, headline and footnote roles. Use system symbols at standard optical size, never character stand-ins. All icon-only controls require names.

Spacing steps are 4, 8, 12, 16, 20, 24 and 32 pt. Setup is a single scrollable column with a 590 pt reading width on Mac and a pinned action edge. It adapts down to a 480 pt Mac window. Keep device settings adjacent to pairing, isolate less-used lab parameters in a disclosure and preserve the stop action while scrolling. The iPhone setup uses the available safe area and at least 44 pt touch targets. Session video is aspect fitted on black. Scale and pan the image inside a clipped viewport and apply the exact inverse to pointer coordinates.

Use platform background, control background, primary and secondary foregrounds, separator, focus ring, selection and destructive red in both appearances. The accent is blue. Mint or green with a filled symbol indicates active viewing. Orange with text indicates input control. Never tint captured video or use it as a background for the connection form. The app-switcher mask is opaque in both appearances.

## Interaction and verification

Use native press, menu, disclosure, focus and keyboard behavior. Return activates the available connection action. Escape or Stop exits the session. Failed connections preserve pairing fields and show an inline recovery instruction. Revoke removes trust locally and shuts down the current session. Control starts off. No decorative motion or animation library is used. Pinch and pan directly track fingers. Safety changes, veils, interruption and input release are immediate with or without Reduce Motion. The paced renderer pauses on an empty mailbox. On a ProMotion phone, the immediate Metal renderer keeps a refresh request alive through short gaps and pauses it after 250 ms without a submission. It never waits for a tick.

Implementation lives in [shared controls](Sources/ClientCore/Controls.swift), [video surface](Sources/ClientCore/Surface.swift) and [app entry points](Apps). Preview the same native application views with synthetic local fixtures. Check the smaller and default desktop sizes, light and dark, connected and retry states, and keyboard access. Physical iPhone and human consent tests are tracked in [the checkpoint list](HUMAN_CHECKPOINTS.md).

### Preview evidence · 27 December 2026

Real Mac host and viewer fixture windows were drawn at 620 × 660 and 500 × 590 in light and dark appearances. The pairing action gains emphasis while the connection button is disabled. A separate Catalyst verification build of the phone app rendered the actual UIKit hosting view in 393 × 852 light, 852 × 393 dark and 375 × 812 enlarged dark layouts. The initial single-line peer field clipped the fingerprint. Multiline entry and two aligned rows for the local code now show the entire code. The address and device codes were fictitious. These previews do not establish Simulator or physical iPhone behavior.

The Mac Metal path wakes once per new waiting frame, avoiding a redundant cadence wait on a fresh surface. In the first 480 × 270 Mac window comparison with a 1080p synthetic stream, median F9–F10 was 0.090 ms immediately and 6.409 ms with the display link. The repeat with the revised display-link idle logic measured 0.077 and 3.971 ms respectively. The [report](BENCHMARKS.md#input-and-presentation) includes interrupted trials and unmatched markers. No transition animation gates frame availability. This was a Mac-only test. The iPhone path needs hardware confirmation.

### Session controls and failure recovery

The active Mac host replaces setup controls with the access decision, paired viewer and session details. A 310 × 54 pt non-movable status panel stays at the top of the screen. The same red Stop action appears in the pinned footer and the panel. A dark red fill with white foreground keeps the action legible when the host is inactive. On failure the explanation sits above the pinned retry action. A failed device removal exposes a retry. An unusable identity exposes a separate, confirmed local reset.

The phone uses a 44 pt minimum control height. Trackpad and keyboard-mode menus have visible disclosure chevrons. The modifier buttons sit in a second row on narrow screens and share one row in landscape when space allows. Client text enables explicit Send only for a valid, bounded string. The session toolbar and its controls use system type sizes and materials.

The original 500 × 590 pt Mac session put Return to view only below the fold. The revised layout shows it above pairing. Escape was dispatched directly to the fixture window and checked against the resulting disconnected state. The native viewer now leaves the newest frame pending while AppKit reports the window is covered. Presentation was checked with Metal callbacks independently of the AppKit bitmap snapshot. Repeated fixture changes can legitimately produce a submission without a valid presentation time.

The Catalyst session fixture rendered the actual phone view with a generated pattern. Checks covered Trackpad in portrait, Direct touch in landscape, enlarged client text, a connection error, modifier overlap, drag release, paired Unicode text, and the actual UIKit overlay’s installation, duplicate suspension and removal. The initial test mistook the original model’s preexisting overlay for the test model’s overlay. It now checks the exact view installed by one model. Dark fixtures disable animation transactions. No system appearance or accessibility preference was changed. Full VoiceOver navigation, system Reduce Motion, real physical keyboard delivery, gesture feel, physical app-switcher snapshots and a phone display’s frame pacing remain device checks.

### Zoom and static content

The phone keeps the Metal drawable at the original coded pixel size so a pinch can reveal detail even on a motionless desktop. Pinch uses its starting location and combines with a simultaneous drag. Zoom spans 1× to 6×. The plus control scales the offset to keep the central source point in place after a pan. Rotation recenters at the current zoom. Fit resets pan and scale. VoiceOver can read the current zoom percentage. The Catalyst fixture verified 1920 × 1080 drawable size and one F10 per static view in portrait Trackpad, landscape Direct touch, enlarged client text and 4× view-only scenes. The 4× preview showed readable generated English and Chinese text around the central test patch. The Catalyst runtime warned that its macOS font panel would substitute Helvetica for a system font. The capture retained both scripts. The coordinate suite checked 48 pinch-and-drag cases including all four rotations, scale clipping and return to fit. This checks the math and preview state. A physical pinch, touch accuracy and display power use remain owner checks.

### Wiring and interaction audit

The setup column remains the focus path. The Mac viewer starts with an empty address and an explicit This Mac shortcut. A separate opt-in for host-approved clicks appears for private LAN addresses only. Same-Mac connections stay view only. The display owner uses the existing control action and Stop panel. The viewer exposes enabled clicks with an orange pointer and text, keeps Escape and Disconnect local, and releases the session on loss of foreground focus during control. The host and iPhone keep numeric entry for direct connections. Any service discovery remains an explicit local action with a manual fallback. No decorative transitions delay input, the shield or cutoff.

**VSync** is a Mac Metal choice available before and during viewing. The initial Metal option uses two drawables and submits the latest frame immediately. Turning sync on favors a tear-free image. The phone keeps system synchronization. Switching apps or locking the phone installs a solid privacy cover before input and video shut down. Resuming shows the connection screen and requires an explicit reconnect.

The final fixtures exercised host setup, session, control and the floating Stop panel, Mac viewer setup, connection failure and Escape, plus the phone layouts in both appearances. The AppKit bitmap cannot capture a separate Metal layer. Per-drawable presentation callbacks verified that surface. Synthetic key delivery and Catalyst previews leave actual focus behavior, phone snapshots, VoiceOver, system Reduce Motion, physical keyboard input and phone frame pacing for the [owner checklist](HUMAN_CHECKPOINTS.md).

### Live Mac controls and owner reports

Keep the title-bar toolbar local to the Mac. Give VSync an always-readable On or Off state and place the HUD and report actions next to it. Mirror the actions in the Session menu with keyboard shortcuts. The host keeps its Stop panel and pinned safety footer unchanged. Report success and retry feedback stay inside the window without opening a dialog or switching apps.

The optional HUD sits 12 pt inside the upper leading edge on a dark, high-contrast rounded backing. Use 12 pt system text, tabular digits and 4 pt row spacing for scanability over a moving desktop. Put source and Metal rates first, then RTT and software latency, the stream format, sync and access state. Distinguish missing samples from zero. The video and hit geometry must remain stable. Suppress clicks on the overlay itself. No animation accompanies the toggle, the one-second sample refresh or export feedback.

### Native preview review · 28 December 2026

The viewer preview now connects the production Mac viewer to a generated localhost stream. It waits for hardware decode, source rate and valid render progress before exercising the Session menu. The native window snapshot includes the toolbar. Its black video area is an AppKit capture limitation. Positive Metal callbacks and the layer's identity are checked separately while switching Off → On → Off. The comparison preview verifies HEVC and AVFoundation with the Metal-only controls disabled.

The first preview showed two usability issues. **Median** did not specify the measured quantity, and a rolling sample could continue showing the previous setting after a switch. **Latency p50** now has a plain-language help and accessibility description, and a fresh presentation timing window starts at each applied mode change. The export icon changes to a checkmark and **Saved** for five seconds. The narrower window still shows the connection role and Disconnect. The host keeps both Stop controls accessible throughout export.

Checks cover the 620 × 660 pt light and 500 × 590 pt dark layouts, plus compact 480 pt windows. The dark fixture disables animation transactions. Menu key equivalents, local toolbar mouse events and Escape are delivered only inside the fixture. A manual VoiceOver pass, system Reduce Motion, real click delivery to another Mac, moving text clarity and physical tearing remain owner checks.

### iOS 27.3 Simulator review · 28 December 2026

On iPhone, prepare Metal in the background while the setup form remains usable. The pinned action area shows **Preparing Metal…** for a paired device while the selected renderer is starting. A failed setup offers **Retry Metal** and **Use AVFoundation**. These are 44 pt actions with a vertical layout when they cannot fit side by side. The first failure preview put the retry button below the visible area when the pairing form was open. The revised controls stay pinned. A temporary Catalyst preview with an injected initialization failure verified the two layouts at 393 and 375 pt in light and dark, plus renderer selection and retry. The injection was confined to the preview copy.

Native Simulator screenshots on iPhone 18 Pro and 17e covered the production setup form and the test stream in portrait, both landscape orientations, 2× pan, 3× zoom and return to setup. Both appearances kept the session role, Disconnect, Fit and Zoom In visible. Once decoding starts, missing hardware readback displays **HW unknown** beside the measured RTT. The privacy cover appears synchronously without a transition. Returning to the foreground shows setup without reconnecting. The navigation checks drive the view model and inspect rendered output. Simulator evidence cannot verify hardware keyboard input, system accessibility settings, the saved switcher image or panel scanout.

### Physical iPhone review · 28 December 2026

On the iPhone 18 Pro Max, both codecs kept presenting as UIKit rotated from portrait through both landscape directions and back. A separate XCUITest used native pinch, drag and Fit gestures. The test checked the resulting canvas transform and reset. App backgrounding placed an opaque, full-window accessibility-modal shield above the canvas and disconnected. On resume the canvas was gone and the setup state was clear. The [display-link measurements](BENCHMARKS.md#physical-stages) cover software cadence. They leave panel scanout and a person’s impression of text clarity open.

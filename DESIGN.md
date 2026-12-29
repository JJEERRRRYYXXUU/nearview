# Nearview

## Identity and task

Nearview is an attended desktop link. The Mac owner chooses one source and a paired viewer. The viewer enters the host's local address, compares device codes and opens a view-only session. A persistent Stop action is the most important host control. The running desktop gets the entire remaining client area.

The connection symbol pairs a display outline with a smaller screen in a blue tile. Matching grouped hexadecimal codes are laid out identically on both platforms. An icon, text and color always convey connection state together. The reference for source selection is macOS sharing settings. The viewer borrows the focus and direct manipulation of a native photo viewer.

## Daily use in v0.2

Start with the private address and the pairing action. Keep manual device codes as a fallback and keep the listener off while selecting a source. The owner chooses one labeled LAN or Tailscale / Overlay endpoint. Use a black-on-white 164 pt QR symbol with its own quiet zone in either appearance. Show the host code before a viewer can request pairing and the viewer code before the owner can approve. The compact string stays masked during entry. The iPhone camera sheet and Mac image picker are optional. Closing a pairing request, losing the route, and leaving the phone foreground must interrupt pending work. Reconnect is an explicit pinned action.

Keep the existing safety controls anchored. Session settings go beside the status line on Mac and behind a named control in the phone toolbar. Put repeated development keys at the thumb edge below the clipped desktop. Taps, sticky state, collapse, focus loss and safety cutoffs take effect immediately. Use system sheet and menu transitions with no additional animation or motion runtime.

The Dev bar uses subheadline system text and three portrait rows or two landscape rows. Give each key its measured label width and a 44 × 44 pt minimum hit region. Divide remaining width among keys. Scroll a row horizontally when the user’s list is longer than the safe area. Use the standard keyboard symbols for compact preset labels at large text sizes and preserve full accessibility names. Put 4 pt between key backgrounds, 6 pt between rows and 8 pt at the sides. Held modifiers use a dark blue fill, a white underline and a selected accessibility trait. The editor’s white Save checkmark uses the same dark blue fill in both appearances. The edit icon opens the local list. The main screen, list, editor and session options each provide Disconnect. Keep the editor’s safety action in the leading navigation position with Cancel and Save at the trailing edge. Typing must never cover Disconnect. Release held keys and suspend remote input for the lifetime of each local sheet.

Session options use a compact Mac popover or an iPhone form with the title and dismissal actions in the navigation bar. Group sound, clipboard and activity separately. Volume has a spoken percentage. Use a dark blue action tint and deep red Disconnect label on light backgrounds with brighter blue and coral on dark ones. The Control pointer uses dark amber on light and warm orange on dark, paired with the access label. Plain text sync shows the consent state and size limit. Keep the Mac host’s system audio warning next to its default-on toggle. The selected quality profile affects only settled content. Keep telemetry numeric and use monospaced digits.

### Returning to a share

Keep the Mac’s 310 × 54 pt floating panel and pinned red **Stop** action in place while the paired viewer is away. The short panel label is **Waiting to reconnect**. In the main window, use a wrapping title, **Waiting for paired viewer to reconnect**, and explain that capture has paused. Remove the old grant, clipboard controls and counters. The 480 × 520 pt dark preview keeps both Stop actions visible, and Escape ends sharing.

The phone covers its windows with the opaque system background during app switching. On return, center a system headline, **Reconnecting…**, with a 10 pt gap to the progress indicator. Use a static network symbol under Reduce Motion. Stack the View Only reminder and a bordered **Disconnect** action with 16 pt spacing and 20 pt outer padding. Keep the 44 pt target, Dynamic Type, Escape and standard light and dark semantic colors. Show fresh video only after authentication.

Use monospaced digits and grouped text for audio. The host details and iPhone Session activity follow the path from QUIC to source, Opus, PCM and output. Use the same wording in the Mac report and expanded HUD. In the compact HUD, show connection and engine state with route and mute. Expose all counters through help and accessibility. Unknown peer readings use a dash. An advancing output count measures sample delivery to the mixer, independently of physical speaker volume.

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

### Physical iPhone review · v0.1 · 28 December 2026

On the iPhone 18 Pro Max, both codecs kept presenting as UIKit rotated from portrait through both landscape directions and back. A separate XCUITest used native pinch, drag and Fit gestures. The test checked the resulting canvas transform and reset. App backgrounding placed an opaque, full-window accessibility-modal shield above the canvas and disconnected. On resume the canvas was gone and the setup state was clear. The [display-link measurements](BENCHMARKS.md#physical-stages) cover software cadence. They leave panel scanout and a person’s impression of text clarity open.

### v0.2 interaction and accessibility review · 28 December 2026

Native Mac fixtures exercised the pinned Stop panel, control revocation, Escape, retry, report export and the compact HUD in both appearances. The Mac viewer presented generated H.264 with Metal and submitted generated HEVC to AVFoundation. Its HUD exposed a comparison problem. The latest received host counter can trail the current local decoder. Show the last host reading separately from the viewer reading and describe drop observations as events. The [wire notes](PROTOCOL.md#negotiation-and-geometry) explain which counters come from each endpoint.

On iOS 27.3 the initial fixed-width rows let long macro names run into adjoining keys. Measuring each key before dividing the remaining space fixed the overlap. At accessibility sizes, the address uses a monospaced face up to 27 pt and wraps as needed. Compact buttons retain their full spoken labels and the main safety controls stop scaling at the largest standard size. The bar scrolls horizontally as needed. The macro list and form support larger text. The 17e interaction test checks 44 pt hit regions, modifier selection, the text editor and an empty ledger on Disconnect. A bottom toolbar could disappear behind the keyboard. The editor now keeps Disconnect, Cancel and Save above the form during rotation. The single-line snippet field scrolls horizontally for long commands and keeps a stable accessible name. When the keyboard resizes, scroll the active row into view with room for its hint.

An additional test enabled Reduce Motion inside disposable Simulators. It checked touch regions, accessible descriptions, clipping and contrast in light and dark. The original light blue Save button gave its checkmark about 1.97:1 contrast in dark appearance. The darker fill measured 6.12:1 in the revised capture. The automated audit still flagged some Disconnect, Done, Fit and Dev labels on system bars. Sampled solid text and its predominant backing measured above 5:1 on the revised controls. Sampling individual screenshots cannot establish contrast over every backdrop. The audit also warned that the single-line input could clip at large sizes. At maximum Dynamic Type on the 17e, the accessory strip briefly obscured the command as the software keyboard returned after an emulated hardware shortcut. The input fields now scale up to 32 pt in a compact-height layout. Once the keyboard settled, the whole sample command, Save and Disconnect were visible and stayed in place during ordinary typing. The hint can require scrolling or dismissing the keyboard. Keep the physical VoiceOver, keyboard, contrast, motion and display checks in the [device pass](HUMAN_CHECKPOINTS.md#v02-device-pass).

### Additional iPhone 17e checks under load

The [standard runs](BENCHMARKS.md#ios-273-simulator-checks) retain their original startup timings. For the additional checks, both codecs ran at each text size. Large and maximum sizes used Increase Contrast. The gap measures the longest interval between 8 ms main-actor checks from connection through the first GPU completion.

| Simulator conditions | Matched / sent Opus markers | Reported drops | Longest startup gap |
| --- | ---: | ---: | ---: |
| Largest standard and maximum accessibility text, another Simulator active | 6,716 / 6,720 | 1 | 447.30 ms |
| Normal, largest standard and maximum accessibility text, run in isolation | 8,959 / 8,959 | 0 | 91.23 ms |

Three additional markers were unmatched at teardown without a corresponding drop count. These runs cannot isolate the cause. On the isolated normal-size repeat the H.264 startup gap measured 77.50 ms, compared with 257.03 ms in the original run. Check startup and sustained playback separately on a physical phone.

### WAN status and safety controls

Use the existing one-second sampling cadence and monospaced digits. In the Mac HUD the path group follows source and presentation timings. Keep the link and target on one line, then show minimum and smoothed RTT, queue inflation, jitter and freshness drops. Pair the yellow warning triangle with **High RTT / Possible Relay**. Its threshold is an observation, so the report explicitly leaves the route unconfirmed. Below 330 pt of video height, collapse the audio and activity rows so VSync and View-Only remain visible above the pinned footer.

On iPhone the status line uses the full decoder, link, RTT and power text when it fits. A shorter line keeps the link and RTT between the 44 pt controls. A contrast-aware amber warning symbol carries a spoken label. The existing Session activity section spells out the warning and measurements. Keep access mode and Disconnect outside the scrolling area. The Mac host keeps Automatic as the first encoder choice and labels the preset rate as a ceiling. No transitions or animated graphs accompany a sample or a class change.

The compact 480 × 320 Mac preview exposed a clipped access row. The shortened layout passed a second native inspection with synthetic elevated RTT and the original keyboard shortcuts. Local host previews retained the pinned footer, floating Stop and Escape cleanup. The iPhone 17e Simulator exercised the new readings in the settings sheet and the mock Dev bar in both orientations. These checks use generated screens and simulated interaction.

# Nearview wire protocol v2 and v1 compatibility

One attended viewer connects to the host’s selected private address, normally UDP 49514. An isolated Mac preview can bind loopback. Session peers require TLS 1.3, a certificate in each direction, the locally enrolled leaf pin and a negotiated ALPN. Disable tickets, resumption and 0-RTT application data. The viewer opens reliable bidirectional QUIC stream 0 for primary session traffic. Optional feedback and audio each use stream 0 on an independent authenticated connection. A foreground return creates an entirely new authenticated connection. There is no plaintext fallback or network request for input authority. See [security](SECURITY.md) for the trust ceremony.

## Private endpoints and invitations

An endpoint is a port in 1–65,535 and a numeric address. Accept canonical RFC 1918 IPv4, RFC 6598 shared space (CGNAT), or unscoped ULA IPv6 `fc00::/7`. Resolve explicit ASCII names ending in `.ts.net`, `.local`, `.lan`, `.internal`, `.home.arpa` or `.private` before dialing. Require DNS labels of 1–63 letters, digits or interior hyphens and at most 253 octets for the name. Ignore public, mapped, self and loopback answers. The iPhone has no production loopback mode. Bind the selected local address, validate both actual endpoints on readiness and revalidate the path after changes. Use the first candidate with an eligible route. Direct private subnets take precedence over point-to-point VPNs, which can have host masks. A failed path ends the session. Reconnect starts a fresh handshake.

### Enrollment v1

The QR payload and the compact string are identical. Use ASCII `nearview://pair/` followed by canonical unpadded base64url, at most 2,800 octets including the prefix. Integers are big-endian. The binary fields in order are

| Field | Encoding |
|---|---|
| Version | u8 = 1 |
| Expiry | u64 Unix seconds, strictly in the future and at most 120 seconds away |
| Port | u16, nonzero |
| Host pin | first 16 octets of SHA-256 over the DER leaf certificate |
| Token | 24 random octets, reject all zero |
| Candidate count | u8, 1–8 |
| Candidates | repeated u8 byte length followed by that many ASCII address or name bytes |

Reject duplicates after numeric normalization or DNS case folding, invalid candidates, trailing bytes, malformed encoding and expired offers. The current host issues one address per selected listener. No application-wide URL handler is required. A code is a temporary secret and must never appear in diagnostics.

1. While sharing is stopped, the host opens a temporary listener with ALPN `nearview/pair/1`. Only enrollment bytes are valid on this connection. The viewer verifies the displayed host fingerprint and pins the host leaf before sending a proof. The host requires a valid TLS client certificate and initially treats that leaf as an untrusted candidate.
2. On the viewer-initiated reliable stream, the viewer sends exactly 32 bytes of HMAC-SHA-256 with the invitation token as key. The message is the 16-byte host pin, 16-byte **actual viewer leaf pin** and u64 expiry concatenated in that order. The host compares the proof, rejects its own pin and consumes the offer once before presenting the candidate for local comparison.
3. Only local approval after comparing the viewer fingerprint permits a non-replacing pin save. The host sends byte `01` after saving. The viewer replies `02` and waits for closure before completing enrollment. Denial, expiry, cancellation or a bad proof closes enrollment. If interrupted after approval, check both saved pins and re-pair if necessary.
4. A new, separate attended session still requires Start Sharing and Connect. A failed session pin never triggers enrollment. Manual comparison and entry of both fingerprints remain available.

## Optional address discovery

The owner may advertise `_nearview._udp` in `local.` only on an eligible RFC 1918 LAN listener. The instance name has a fresh random suffix. The TXT record contains exactly `v=1` and `ip=<private IPv4>`. A phone can show up to eight deduplicated, locally routable candidates on demand. Selection only populates the address field. Discovery uses port 49514 and the pre-enrolled peer fingerprint. No discovery field changes the wire version, authenticated identity or permissions.

## Stream framing

All integers are big-endian. **uN** means an unsigned N-bit integer, **iN** means two’s-complement signed. A bit field called **bool** occupies one byte, exactly 0 or 1. All IDs are nonzero u64 values. Lengths count octets. Bodies contain no padding. Messages can span multiple reads or share a read. No Swift object representation is used.

| Offset | Bytes | Field | Rule |
|---:|---:|---|---|
| 0 | 4 | magic | 0x4E565731, ASCII NVW1 |
| 4 | 1 | version | 1 |
| 5 | 1 | kind | Defined below |
| 6 | 2 | reserved | Zero |
| 8 | 8 | sessionGeneration | Fresh random value chosen by the viewer for this connection |
| 16 | 8 | id | Message-specific correlation ID |
| 24 | 4 | bodyLength | Exact length of the following body, excluding this 28-byte header |

For example, a view-only hello using session 1 and ID 1 is 30 bytes. Test vectors use simple fixed IDs. Production uses fresh random session and geometry values.

```text
4e 56 57 31 01 01 00 00 00 00 00 00 00 00 00 01
00 00 00 00 00 00 00 01 00 00 00 02 00 0f
```

The incremental [framer](Sources/SharedProtocol/Wire.swift) validates the header before accepting the body and caps each receive increment at 65,536 bytes. Reject a wrong magic, version, reserved field, zero ID, invalid length, unauthorized direction or incomplete final frame. Framing, session and negotiation failures close the stream. Invalid or stale input actions have no effect. There is no scan-ahead to resume after malformed framing. An orderly FIN with partial bytes is malformed. A transport error discards any unfinished suffix, including a partially paced picture. It can trigger a new authenticated View Only connection for the same attended share. A complete invalid message remains terminal even when accompanied by a transport error.

## Channel map

V means viewer, H means host. The payload column lists fields in wire order. The identifier column describes the header ID.

| Kind | Name | Direction | Identifier | Payload |
|---:|---|---|---|---|
| 1 | hello | V → H | 1 | capabilities u16 |
| 2 | view | H → V | 1 | geometry |
| 3 | config | H → V | first associated frame | video configuration, 16–12,320 bytes before detailed validation |
| 4 | picture | H → V | frameID | codedSequence u64, sync bool, length-prefixed NAL units |
| 5 | ack | V → H | matching frameID | thermal u8, 0 nominal through 3 critical |
| 6 | probe | V → H | T1 | T1 u64 |
| 7 | echo | H → V | probe ID | T1 u64, T2 u64, T3 u64 |
| 8 | refresh | V → H | local monotonic request time | empty |
| 9 | close | either | nonzero | empty |
| 10 | grant | H → V | nonce | grantToken u64, geometryGeneration u64 |
| 11 | challenge | H → V | host issue time | random challenge u64 |
| 12 | heartbeat | V → H | matching challenge ID | identical challenge u64 |
| 13 | input | V → H | eventID | reliable transition or text, below |
| 14 | motion | V → H | eventID | absolute position or cumulative motion, below |
| 15 | release | V → H | nonce | empty |
| 16 | revoke | H → V | nonce | grantToken u64 |
| 17 | geometry | H → V | nonzero | replacement geometry |
| 18 | metricsProbe | V → H | T1 | T1 u64, viewer counters (18 bytes) |
| 19 | metricsEcho | H → V | T1 | T1 u64, T2 u64, T3 u64, host counters (18 bytes) |
| 20 | timedPicture | H → V | frameID | source time u64, ordinary picture payload |
| 21 | accepted | H → V | 1 | geometry, selected capabilities u16 (v2) |
| 22 | audioJoin | V → H | 1 | empty, audio connection only |
| 23 | opus | H → V | audio sequence | host timestamp u64, one 1–1,275 byte Opus packet, audio connection only |
| 24 | featureStats | either | probe ID | 36-byte feature counters v1 |
| 25 | textConsent | either | text message sequence | local consent epoch u64 |
| 26 | textPayload | either | text message sequence | sender epoch u64, recipient epoch u64, 1–262,144 bytes UTF-8 |
| 27 | pathStats | either | probe ID | 24 bytes, path statistics v1 |
| 28 | feedbackJoin | both, viewer first | 1 | Empty, on the feedback connection only |
| 29 | sharing | both, host first | 1 | Nonzero host sharing generation u64 on the primary, echoed before accepted |
| 30 | endSharing | H → V | 1 | Empty, terminal signal from a stopped host |
| 31 | audioStats | both | probe ID | 55 bytes of diagnostic counters and output state |

A graceful close message is optional. End of stream, cancellation, path failure or a watchdog expiry also ends the session. A best-effort final release gets up to 80 ms before local cancellation. It is never the only means of releasing input.

A publisher abandoning a paced picture on transport failure or timeout aborts the stream. The receiver discards its incomplete frame and requires a fresh authenticated connection. A clean FIN partway through a frame remains malformed. Neither a reset nor a final release permits resuming an old input grant.

## Negotiation and geometry

The first viewer message is exactly one hello. The low bits are H.264 (0x01), HEVC (0x02), full-range video (0x04), SDR BT.709 (0x08), input support (0x10) and live counters (0x20). H.264 and BT.709 are required. The host verifies support for its selected encoding. A type 2 response is legal only on v1. Types 21–31 require v2 and their corresponding negotiation. A capability grants no authority. Production windows and loopback remain view only.

Both peers prefer TLS ALPN `nearview/2` and also offer `nearview/1`. The negotiated ALPN selects the grammar before hello. The NVW1 framing byte remains 1. Never retry a failed pin or TLS check with a different policy. For v1, emit only the low six bits because original readers reject extensions, and reply with the original 12-byte **view**. Both sides disable all v2 extensions. For v2, mask unknown bits on receipt, intersect known support, and reply with **accepted** instead of view. Reject selected known bits outside the offer, mismatched reply kinds or missing required codecs. In the remainder, “view” includes the v2 accepted geometry.

| Flag | Bit mask | Meaning |
|---|---:|---|
| `overlay_direct_connect` | 0x0040 | Private overlay endpoint support |
| `audio_opus_v1` | 0x0080 | Independent Opus stream |
| `clipboard_text_v1` | 0x0100 | Session-scoped text consent and transfer |
| `static_text_refine_v1` | 0x0200 | Settled text refresh |
| `idle_power_save_v1` | 0x0400 | Static video suppression |
| `path_stats_v1` | 0x0800 | Fixed-size path and freshness feedback |
| `feedback_stream_v1` | 0x1000 | Independent pinned feedback connection |
| `via_overlay` | 0x2000 | Viewer identified a private overlay route. This can constrain media but never authorizes an endpoint |
| `session_state_v1` | 0x4000 | Sharing generation, explicit Stop notification and, with Opus, audio status |

A full offer including the overlay hint ends in `7f ff`. The WAN mask before session state was `3f ff`. The original v2 mask is `07 ff`. A legacy viewer without input or counters still sends `00 0f`. The same numeric u16 representation is used in both directions.

The view or accepted body begins with a 12-byte geometry consisting of generation u64, width u16 and height u16 in unrotated coded pixels. Width is even from 64 to 1920 and height even from 64 to 1080. Generations are fresh, nonzero and distinct on change. A replacement invalidates pending pixels, decoder configuration and control. It requires a new configuration, IDR and local approval. The current Mac host stops on a display change and requires explicit reselection.

Repeated hello/view messages and messages for another session are errors. No media or input is valid before view. The viewer can be view-only for the whole connection. Control authorization cannot survive a new session.

## Sharing lifetime

An attended Start owns one nonzero random sharing generation and one bound listener. When both sides support `session_state_v1`, an armed host answers hello with **sharing** before **accepted**. An initial connection echoes the value. A returning phone echoes only the value remembered for that pairing and endpoint. The host requires an exact echo in the same session before admission or capture. Reject duplicate, out-of-order, zero or mismatched challenges. A one-shot source can omit the challenge and cannot be resumed. The generation is neither a credential nor a replacement for either certificate check.

The host creates fresh geometry, controls, consent epochs, media state and connection groups on each admission. It discards these on disconnect and keeps its listener available after teardown. Stop closes admission and revokes grants immediately. A connected peer can receive **endSharing** with up to 300 ms for delivery. The phone clears intent on that message, a changed generation or a manual Disconnect. If the phone is offline during Stop, a closed port or changed challenge prevents it from rejoining the ended share. No sharing state is persisted.

## Independent feedback

If `feedback_stream_v1` is selected, the viewer opens one additional bidirectional stream 0 on a new `nearview/2` QUIC connection with the same route checks and mutual certificate pins. The first message is kind 28 with the primary session generation and ID 1. The host verifies and echoes it. Wait for this echo before opening optional audio. A wrong role, session mismatch, repeat join, failure or four-second join timeout ends the session. Without this bit there is no feedback connection. Never guess support from RTT.

After the join, put probes, echoes, grants, challenges, heartbeats, input, motion, release, revoke, featureStats, pathStats, endSharing and audioStats exclusively on the feedback stream (kinds 6, 7, 10–16, 18, 19, 24, 27, 30 and 31). Leave media, ACKs, refresh requests and clipboard messages on the primary. Preserve every direction, per-message capability and input-lease check. Without the bit send these messages on the original primary stream. A QUIC keepalive protects a quiet primary and a silent audio stream. Application liveness still depends on session traffic.

## Live counters

A viewer negotiating 0x20 uses kinds 18, 19 and 20 in place of 6, 7 and 4 respectively. Different variants within a connection are rejected. A v1 host cannot signal a counters downgrade. Use the negotiated v1 offer without later guessing the variant. The current host still accepts the original phone and viewer capabilities and uses their original media and probes. The extra fields do not grant control or carry report text.

- Each clock message keeps the original prefix and matching header ID. The two counter blocks add 72 bytes per second at the ordinary 500 ms cadence or 144 bytes per second at a 250 ms overlay cadence. The viewer block is decoded, unique Metal presentations, viewer drops and previous measured RTT in microseconds (four u32), then decoder hardware and display mode (two u8). RTT ranges from 0 to 30,000,000, with 0xFFFFFFFF for unavailable. Presentations cannot exceed decoded frames and must be zero outside Metal.
- The host block is distinct captures, encoded frames, host drops and held-input cleanup attempts (four u32), then encoder hardware and capture kind (two u8). Encoded counts only the admitted attempt per distinct capture. Repeated recovery pictures and refinements are excluded. Encoded cannot exceed captured. Hardware flags are 0 unknown, 1 software and 2 hardware. Display is 0 unknown, 1 Metal Off, 2 Metal On or 3 AVFoundation. Capture is 0 unknown, 1 window, 2 display, 3 BGRA window or 4 BGRA display. All other tags and trailing bytes are invalid.
- Kind 20 adds eight bytes per picture, making a body of 22 to 4,194,321 bytes. Its nonzero host monotonic time in nanoseconds is the display timestamp or, when missing, capture receipt time. A stationary re-encode uses its new submission time. The receiver only uses it for [estimated software latency](ARCHITECTURE.md#owner-measurements). Media ordering, refresh, control and liveness use the original local rules. Peer counters are informational and may be stale or inaccurate.

### Feature counters v1

If at least one of audio, refinement or idle is negotiated, each peer also sends kind 24 alongside its probe or echo on the same connection. The identifier repeats T1. Every field below occurs exactly once in this order.

| Field | Encoding |
|---|---|
| Version | u8 = 1 |
| Captured, encoded, decoded, drop observations | four u32 audio block counts, encoded ≤ captured |
| Buffer depth | u8 milliseconds, 0–60 |
| Audio unavailable, currently idle | two bools |
| Refinements, idle entries | two u32 counts, at least one entry when idle |
| Average active, average idle | two u32 in decimal kb/s, 0xFFFFFFFF means unavailable |

Use capture, encode and video state from the host, decode and depth from the viewer, and combine local and remote drop observations. A sender discard and a corresponding sequence gap may both be observed. Each endpoint samples independently. The latest remote reading can lag a local count by a probe period or more. Never infer loss by subtracting these two snapshots. Rates use coded video octets and cumulative time in each state. Text counters stay local. These numbers cannot extend an input lease or authorize an action.

### Path statistics v1

Only with `path_stats_v1`, the host sends one kind 27 with the echo and the viewer sends one after measuring the echoed probe. Reuse the header ID of that probe. The body is exactly 24 bytes, in network order.

| Offset | Wire type | Meaning |
| --- | --- | --- |
| 0 | u8 | Version 1 |
| 1 | u8 | 0 LAN, 1 WAN / Overlay |
| 2 | u16 | Host target in decimal kb/s (1,000–30,000). Viewer must send zero |
| 4, 8, 12, 16 | four u32 | Latest, rolling minimum, smoothed RTT and jitter in microseconds |
| 20 | u32 | Cumulative local freshness drops, saturating at the field maximum |

The four times are all zero before sampling. Otherwise minimum RTT is positive and no larger than latest or smoothed RTT. No time exceeds 30,000,000 µs. Reject unknown versions, classes, role mismatches and trailing data. Compute queue inflation as smoothed minus minimum RTT. A smoothed value of at least 80,000 µs warrants a possible-relay warning. No relay state, device name, address or interface identifier is sent. Never echo the sum of both endpoints’ drop counts. The receiver retains a bounded list of outstanding probe IDs to match delayed replies.

## Audio v1

With `audio_opus_v1` selected, the viewer may open **one additional QUIC connection** to the same listener with the same pinned identities, network checks and ALPN `nearview/2`. Its stream 0 has independent flow control, buffering and scheduling. The first and only viewer message is audioJoin carrying the primary session generation in its header. Only that generation and kinds 22–23 are valid here. The primary stream rejects audio kinds. While the session expects live audio, the viewer requests a transport PING every two seconds of silence to stay below the six-second idle timeout. Close the child with the primary. A child failure disables audio without terminating video.

Encode 480 stereo frames at 48,000 Hz per raw Opus packet (10 ms). Use no container or length field beyond the header. Sequence starts at 1 and increases per capture block. Both sequence and nonzero monotonic source timestamp in nanoseconds must increase. Gaps are allowed. The reference receiver resets decoder history on a gap, estimates excess delay relative to its best observed transit time and discards stale bursts. It primes at 20 ms and clamps queued PCM to 60 ms on LAN and 40 ms on WAN by dropping old blocks. Mute silences and clears the buffer. Its local volume never changes the host mix.

When both `session_state_v1` and `audio_opus_v1` are selected, each peer may send [audioStats](Sources/SharedProtocol/AudioStatistics.swift) with probes or echoes. This never changes kinds 22–24 or a legacy reply. The audio destination is the exact endpoint of the primary, including its port. No second port or address is advertised.

| Field | Wire representation |
|---|---|
| Version | u8 = 1 |
| State | u8 flags for connected (1), engine running (2), effective mute (4). Reject reserved bits |
| Route | u8 unknown (0), speaker (1), headphones (2), Bluetooth (3), external (4) or system (5) |
| Output rate | u32 Hz, zero if unknown |
| Host | Two u64 values for non-silent captured stereo frames and completed Opus sends |
| Viewer | Four u64 values for received Opus packets, decoded frames, rendered frames and non-silent output frames |

All frame counts refer to the 48 kHz source clock. Each side zeroes the other side’s fields. Only the viewer supplies engine, mute, route and rate. Counts are sampled independently, so the latest peer value can trail a local value. They confer no permissions and carry no device names or audio samples.

## Clipboard text v1

Only `clipboard_text_v1` permits kinds 25 and 26. Start each session with both epochs zero. Send a fresh nonzero random local epoch on opt-in and zero on revocation. Each sender uses a single increasing sequence for both kinds. Reject repeated or reordered sequence IDs. Require both epochs to be active and match at delivery. Ignore a transfer crossing revocation or a new consent interval. Session close clears all epochs, hashes and pending work.

The remaining payload is exactly one plain UTF-8 string, with no terminator, file, rich representation, content hash or other metadata. The sender checks type exclusions before reading, debounces change counts and remembers a local digest to suppress echoes. Clipboard data never injects keystrokes. Macro shortcuts use ordinary granted input transitions or a single text commit. No macro definition is exchanged.

## Video

The fixed configuration prefix is version u8 = 1, preset u8, width u16, height u16, fps u8, requested Mb/s u8, fullRange bool and color u8 = 1 for SDR BT.709 primaries, transfer and matrix. Dimensions must match geometry. The nominal frame rates are 30 or 60 Hz. The initial ceiling is 6, 10, 15, 20 or 30 decimal megabits/s. The LAN ladder can step down to 4 or 2 Mb/s. The WAN target varies from 1,200 to 14,000 kb/s within the ceiling. A rate-only change leaves the decoding format intact. Video range is 420v and full range is 420f. BGRA is a host input experiment and never a wire format.

| Preset byte | Encoder | Required parameter sets |
|---:|---|---|
| 0 | H.264 RealTime | SPS 7, PPS 8 |
| 1 | H.264 low latency | SPS 7, PPS 8 |
| 2 | HEVC RealTime | VPS 32, SPS 33, PPS 34 |
| 3 | HEVC low latency | VPS 32, SPS 33, PPS 34 |

Append each parameter set in order as length u16 and that many raw NAL bytes, including its header, from 3 to 4,096 bytes each. No Annex B start codes. Validate the number, types, level suitability and forbidden bits, then reconstruct and validate the [CoreMedia description](Sources/MediaCore/Format.swift) before creating the decoder. The H.264 profile byte must be 66, 77 or 100. At 1080p60 the level byte must be at least 42. The tables are structural validation. VideoToolbox remains the bitstream decoder.

Each picture starts with the 9-byte sequence and sync prefix. It carries 5 to 4,194,304 bytes of access-unit data. Each of at most 1,024 NAL units is length u32 followed by its bytes. H.264 accepts types 1, 5, 6, 9, 12. HEVC accepts 0–31, 35, 38, 39, 40. At least one coded slice is required. A sync indication must agree with an H.264 IDR type 5 or HEVC IDR type 19 or 20. Send parameter sets only through config. Frame IDs are positive, below 2⁶³−1 and increase in capture order. They may skip when raw frames are superseded.

Coded sequence begins at one and advances on admission, including for a unit subsequently lost in a test. Local preflight rejects consume no sequence. After withholding a reference, start the next transmitted chain with a complete IDR. A new configuration invalidates prediction. Until an IDR arrives, a gap or decode failure suppresses dependent pictures and schedules a refresh. Both [receiver and sender](Sources/TransportCore/Delivery.swift) limit refresh work to once per 250 ms. An ack retires a matching outstanding frame after a decode attempt or deliberate dependency skip. An ack says nothing about display time. At most three LAN pictures or one to five WAN pictures await acknowledgements. WAN permits one active paced picture and no queue of encoded successors. New raw frames can be skipped while the window is full. The host ends a session if an ack is over two seconds late.

Live delivery is ordered and reliable. The deadline experiment expires aged units **before** QUIC submission. It cannot remove an already submitted stream range. Neither revision uses QUIC DATAGRAM.

### Settled video

With `static_text_refine_v1` selected and Text Priority enabled, the host waits 300 ms after the last activity and for outstanding acknowledgements to drain, then may encode the latest stationary image once at an elevated target. WAN limits that update to 20 ms of the current bitrate and at most 16,800 coded bytes. Elevated delay can defer it for up to 800 ms or suppress it. It may use the previous reference picture. Assign a fresh frame ID and coded sequence and use ordinary picture, sync and ack rules. Refinement has no new capture event. Balanced skips the extra picture. When only refinement is negotiated, unchanged callbacks still leave the dwell running. They do not cause an idle-state announcement.

With `idle_power_save_v1`, suppress unchanged video after the first capture. Once settled and acknowledged, enter idle. Continue probes, input lease checks and optional audio. The next changed frame immediately resumes normal processing. Accepted input wakes the state without manufacturing a duplicate picture. A refresh request can force a rate-limited recovery IDR from cached pixels even while stationary. The v1 encoded counter counts only fresh captures.

## Input and liveness

Every input or motion body starts with grantToken u64, geometryGeneration u64 and action u8, followed by exactly the fields below. The header admits 17–1,043 bytes and the action parser enforces exact sizes. All action types share one monotonically increasing event counter per viewer session. Duplicates, older events, expired tokens, stale geometry and incompatible kinds are ignored. A new grant starts with zero cumulative totals and an empty held ledger.

| Action | Kind | Fields | Meaning |
|---:|---|---|---|
| 1 | input | usage u16, down bool | USB keyboard page usage, including modifiers |
| 2 | input | button u8, down bool | 1 primary, 2 secondary |
| 3 | input | length u16, UTF-8 bytes | One explicit client-text commit |
| 4 | motion | x u32, y u32 | Absolute millionths of width and height, both 0–1,000,000 inclusive |
| 5 | motion | x i64, y i64 | Cumulative relative pointer motion in 1/64 point units |
| 6 | motion | x i64, y i64 | Cumulative scroll deltas in 1/64 pixel units |

The content origin is top left. Before sending absolute input, invert the local aspect fit, zoom, pan and rotation, and reject taps outside content. The host maps normalized coordinates to the selected display’s global point bounds. Round the cumulative position on each channel, preserving fractional remainders locally. For each cumulative channel subtract the previous accepted totals independently. Each total must have magnitude at most 2⁴² and each increment at most 1,048,576 fixed-point units. Intermediate motion can be superseded by newer totals. Absolute motion is latest-wins. Preserve transition ordering around a click, drag, key or text operation.

Text is 1–1,024 UTF-8 bytes and rejects U+0000–001F and U+007F–009F. Send it only with no held controls. Physical key transitions and committed Unicode are different modes. USB page 7 usages 4–56, 58–69, 73–82 and 224–231 are accepted. Caps Lock is excluded. Keyboard usages are restricted by [RemoteAction.validUSB](Sources/InputCore/Input.swift) and the host mapping. Repeated downs, unpaired ups and more than 32 simultaneously held keys/buttons are refused.

The Mac viewer expresses a primary click as an absolute position followed by down and up with the same grant and geometry. Ordering barriers keep those transitions distinct. A host-local action alone emits a grant. The host challenges roughly every 250 ms while approved. The viewer may echo only the current challenge and ID. A valid echo received before 250 ms records reachability once. An independent local tick checks consent, permissions and the current deadline before extending expiry to at most the issue time plus one second. A grant lasts at most five minutes from approval. Ordinary input and unsolicited heartbeats cannot extend it. Revoke, release, timeout and failure close input admission and release held state in reverse order. A new local action is required to regain control.

## Cross-platform viewers

The [Swift wire library](Sources/SharedProtocol/Wire.swift) and the [Rust wire library](Core/nearview-core/src/wire.rs) implement the same envelope. The [shared vectors](Tests/Fixtures/CoreParity.json) fix the bytes, body bounds, sender and feedback classification for every kind above. They also cover malformed segmentation, enrollment, reverse-order release, refresh throttling and the WAN controller. The [Swift tests](Tests/NearviewTests/CoreParityTests.swift) and [Rust tests](Core/nearview-core/tests/golden.rs) consume the same file. Each vector is an independent synthetic example. The [Android viewer](Apps/AndroidViewer/README.md) gets typed events and actions from [UniFFI](Core/nearview-core/bridge/src/lib.rs). Generated types never appear on the wire.

The current Rust viewer advertises `nearview/2` and `nearview/1` in that order. It offers H.264, BT.709, full range and input. It offers HEVC only if hardware is available and the user permits it. Under v2 it also supports the private overlay and route hint, feedback, path reports, refinement, idle and sharing state. Opus is optional. It leaves clipboard and live display counters off. It emits an ACK after accepting a compressed frame for decode or handling a decode refusal or dependency skip. Android output has no Metal presentation timestamp. The Mac remains responsible for encoder decisions.

## Proposed direct_p2p_ice_v1

**Inactive design.** This is a future, explicitly enabled UDP path between two already paired peers. Neither release nor development transport offers it. The [state machine](Core/nearview-core/src/ice.rs) operates on synthetic events and monotonic nanoseconds. There is no signaling endpoint, STUN server, NAT probe, public listener, relay or change to the private address allowlist.

### Version and consent

Reserve ALPN `nearview/3` and capability `0x8000` for `direct_p2p_ice_v1`. Keep NVW1 framing byte 1 and the v2 channel grammar. A v1 sender omits every extension. A v2 reader discards this bit. A v3 implementation must require H.264, BT.709, `session_state_v1` and the direct bit on both sides before using a nominated path. Before QUIC, the prospective peers must authenticate their version and feature proposals through the separate exchange below. Require the same negotiated selection again over QUIC. Reject a downgrade on that path. A private session can still use its original grammar independently.

Only an owner who can see Stop may initiate the exchange, for a single live sharing generation. Both sides must explicitly opt in on this attempt. No saved opt-in, enrollment, grant or return token can turn on ICE. Stop, screen lock, background, loss of the indicator or withdrawal of either consent must cancel gathering and checks, invalidate the attempt, clear held input and close any direct sockets. An ICE credential never grants control.

### Candidate exchange and checks

1. A future authenticated, confidential out-of-band exchange binds both existing pins, roles, one unpredictable attempt identifier, sharing generation, versions, flags, expiry and fresh credentials. Verify it before sending peer checks. Reject self, duplicate, stale, oversized and cross-attempt data. A rendezvous transport must be unable to replace either identity. The enrollment token and the ordinary pairing URI must never carry this information.
2. Each side would gather a bounded list of UDP host and server-reflexive candidates from the socket it intends to use, following STUN (RFC 8489). Require consent before disclosing a mapped address to an agreed server or the peer. Keep at most eight candidates per side, each with an opaque nonzero ID, address family, numeric address, port, priority and type. Exclude zero ports, loopback, multicast, unspecified, mapped and scoped addresses. Private destinations still require the local route policy. Public candidates exist only inside this authenticated attempt. Never log addresses, credentials or packet contents.
3. Follow ICE (RFC 8445) with the Mac controlling and the viewer controlled. Limit checks to candidate pairs from this exchange. Use short-term credentials, fresh STUN transactions, integrity validation, source matching, retransmission pacing and role conflict handling. Both peers send checks from the same sockets to create the UDP NAT mappings. Require successful checks in both directions and controlling-side nomination of exactly one pair. The scaffold accepts opaque candidate IDs only after a future ICE agent completes these checks.
4. On that exact socket pair require a new pinned TLS 1.3 QUIC handshake, the authenticated v3 selection and the original sharing generation echo. Start in View Only with new geometry, input state and media queues. Additional connections would need their own authorized path and pin checks. A server-reflexive discovery response, successful STUN exchange or possession of a sharing generation alone cannot admit a session.
5. Use authenticated consent responses with fresh transaction IDs on the nominated pair (RFC 7675). The local controller tracks each accepted response once with an increasing check serial. Require a fresh response within the shorter local limit below. A keepalive, input heartbeat or ordinary data cannot renew path consent. A changed path needs a fresh attended attempt. If direct connectivity fails, offer an explicit return to the private LAN or overlay connection.

| State | Required next event | Local deadline |
|---|---|---|
| Disabled | Opt-in, v3 support, required flags and nonzero sharing generation | No network activity |
| Gathering | Authenticated local and remote candidate IDs | 5 s |
| Checking | Verified checks and nomination of those same IDs | 8 s |
| Nominated | Pinned v3 handshake and sharing echo | 6 s |
| Connected | Fresh consent for the same attempt and pair | 15 s from admission or last accepted response |
| Failed or Stopped | Destroy this attempt and its credentials | Terminal |

Deadlines expire at equality. Tick only checks time. Wrong generation, clock reversal, route change, stale consent and out-of-order events fail closed. Stop always wins. A wire format for signaling, service ownership, denial-of-service controls, NAT compatibility and a physical cellular trial remain [open work](ROADMAP.md).

## Clocks and telemetry

Clock values use monotonic nanoseconds in the sender’s epoch. A probe records viewer send T1, host receipt T2, host reply T3 and viewer receipt T4. Following the four-timestamp method in RFC 5905 §8, compute RTT = (T4 − T1) − (T3 − T2) and host-minus-viewer offset = ((T2 − T1) + (T3 − T4)) / 2. Reject reversed local intervals, negative RTT or a viewer interval over 30 seconds. Match the latest outstanding probe. Link asymmetry biases offset. The viewer sends a probe about every half second while connected. Silence ends a host session after about four seconds and a viewer session after about six seconds, independently of the shorter input lease.

The local trace uses a separate relative origin for each writer. Its only fields are stage, ns and optional numeric frame, event and count. There is no on-wire trace upload. [The analyzer](Scripts/analyze.py) matches event IDs in generated pixels on one clock and reports unmatched events explicitly. Do not subtract relative times in independent host and phone files. Diagnostics contain no window titles, addresses, pins, invitation data, audio samples, clipboard text, macro names, key values or content hashes.

### Local stage dictionary

These labels describe the local JSONL files. They do not add fields to network messages. Every record carries a stage and a nonnegative relative time in nanoseconds. The writer can deliver asynchronous callbacks out of timestamp order. Correlate by ID within a single run, never by line number. The JSON reader enforces [stage-specific fields and counter ranges](Scripts/analyze.py).

| Stage | Observation | Correlation |
|---|---|---|
| I1 | Foreground controller begins an action | Event ID |
| I2 | Validated input is handed to the transport send function | Event ID |
| I3 | Host begins processing an eligible input packet before decoding its action | Event ID |
| I4 | The mock or local adapter returns success | Event ID |
| F1 | ScreenCaptureKit display time converted from Mach ticks, or generator sampling time | Frame ID |
| F2 | A complete frame arrives at capture admission | Frame ID |
| F3, F4 | Compression begins and returns a validated access unit | Frame ID, optional byte count at F4 |
| F5 | Sender starts submitting the picture | Frame ID |
| F6 | Sender-side Network.framework content processing completes | Frame ID |
| F7 | A full picture is received at the application | Frame ID |
| F8, F9 | Decode begins and returns a pixel buffer | Frame ID, optional synthetic event at F9 |
| F10 | Immediately before Metal commit or AVFoundation enqueue | Frame ID, optional synthetic event |
| F11 | Positive Metal drawable presentation time, converted to monotonic nanoseconds | Frame ID, optional synthetic event |

F6 may arrive after F7. Only one-clock tests can directly subtract I2 from I3 or F5 from F7. The physical trace analyzer uses a host-minus-phone clock offset and both trace origins to estimate those two cross-device intervals. It keeps I1–F11 on the phone clock. No wire fields change. The media-only synthetic test generates I1–I4 locally to check the visual marker. The interactive test sends a real protocol action into a mock adapter. Neither measures finger travel, a physical keyboard or optical response. In a normal session the receiver never scans private pixels for event IDs.

Source, captured, idle, duplicate, encoded, decoded, presented and dropped are separate occurrences. Queue counts outstanding frames before admission. Bitrate is a decimal Mb/s setting, thermal is 0–3 and probe is RTT in whole microseconds. Refresh counts recovery requests. A failure count is a category code. Values 1–7 respectively identify a GPU command error, an unavailable drawable presentation timestamp, a renderer error, a decode or synthetic marker failure, a failed held-input release, an unavailable capture display timestamp and a Mac window losing visibility after submission. Category 8 means drawable acquisition returned nil. A hidden window can keep decoding without presenting. Count its unmatched events and gaps, including time from the last F11 to a later final F9.

The following local diagnostics add no network fields. A GPU timestamp is independent of the queue on which the completion handler runs.

| Trace stage | Meaning |
|---|---|
| `gpuDone` | Successful command buffer’s positive GPU end time, keyed by frame. Can be reported after F11. |
| `drawableWait` | Elapsed acquisition time in whole microseconds for the selected frame. |
| `drawableRetry` | Latest unshown frame restored after an invalid presentation time. |
| `gpuBusy` | No in-flight slot at admission. A newer decoded frame may supersede this frame. |
| `visible`, `hidden` | Metal worker eligibility transitions. |
| `displayInterval` | Elapsed microseconds between successive active physical iPhone display-link timestamps. The refresh hint never delays a Metal commit. F11 remains the drawable timestamp. |
| `displayFallback` | A paced Metal frame remained pending without a display-link pulse for 36 ms. |
| `audioCapture`, `audioEncode`, `audioReceive`, `audioDecode` | Audio sequence in the numeric frame slot. Join stages only within their own media type. |
| `audioDepth`, `audioDrop`, `audioUnavailable` | Milliseconds after enqueue, number of observed drops, or unavailability with no payload. |
| `videoActive`, `videoIdle`, `videoEnd` | Start or resume active time, enter idle, stop accounting. |
| `videoBytes`, `refined` | Coded octet count for one access unit, or frame ID for one stationary refinement. |
| `linkClass`, `highRTT` | 0 LAN or 1 WAN / Overlay, and 0 or 1 for the high RTT / possible relay hint |
| `rttUS`, `minRTTUS`, `srttUS`, `jitterUS`, `queueDelayUS` | Local or last reported path readings in microseconds |
| `targetKbps`, `freshnessTotal` | Target in kb/s and combined freshness count at sample time |
| `wanBudget`, `codedAttemptBytes` | 100 ms window in whole 1,200-byte increments and each hardware output size before admission |
| `freshnessDrop`, `encoderSkipped`, `refinementDeferred`, `refinementSkipped`, `recoveryRequested` | Local occurrences, no payload |
| `textSent`, `textReceived` | One transfer. Count is a bucket code from 1 to 4 for ≤256, ≤4,096, ≤65,536 or ≤262,144 UTF-8 bytes. |

# Nearview wire protocol v3 and v1/v2 compatibility

The [v3 transport](#endpoint-pairing-and-transport-v3) adds EndpointId pairing and four streams on one connection. It reuses the negotiated v2 message formats. The private-address, certificate and multiple-connection rules below apply to the legacy transport.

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
| 32 | DisplayInventory | H → V | fresh inventory version | count u8 followed by 1–32 display entries, 16–481 bytes total |
| 33 | SelectDisplay | V → H | inventory version | display_id u32 |
| 34 | DisplaySwitched | H → V | new geometry generation | display_id u32, backing width u16, backing height u16, scale in thousandths u16 |

A graceful close message is optional. End of stream, cancellation, path failure or a watchdog expiry also ends the session. A best-effort final release gets up to 80 ms before local cancellation. It is never the only means of releasing input.

A publisher abandoning a paced picture on transport failure or timeout aborts the stream. The receiver discards its incomplete frame and requires a fresh authenticated connection. A clean FIN partway through a frame remains malformed. Neither a reset nor a final release permits resuming an old input grant.

## Negotiation and geometry

The first viewer message is exactly one hello. The low bits are H.264 (0x01), HEVC (0x02), full-range video (0x04), SDR BT.709 (0x08), input support (0x10) and live counters (0x20). H.264 and BT.709 are required. The host verifies support for its selected encoding. A type 2 response is legal only on v1. Types 21–34 require v2 or v3 and their corresponding negotiation. A capability grants no authority. Production windows and loopback remain view only.

On the legacy transport both peers prefer TLS ALPN `nearview/2` and also offer `nearview/1`. The negotiated ALPN selects the grammar before hello. The NVW1 framing byte remains 1. Never retry a failed pin or TLS check with a different policy. For v1, emit only the low six bits because original readers reject extensions, and reply with the original 12-byte **view**. Both sides disable all v2 extensions. For v2, mask unknown bits on receipt, intersect known support, and reply with **accepted** instead of view. Reject selected known bits outside the offer, mismatched reply kinds or missing required codecs. In the remainder, “view” includes the v2 accepted geometry.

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
| `multi_display_v1` | 0x8000 | Inventory, selection and active display events on a host-approved display share |

A full offer including the overlay hint and display switching ends in `ff ff`. Peers through v0.3 select at most `7f ff`. The WAN mask before session state was `3f ff`. The original v2 mask is `07 ff`. A legacy viewer without input or counters still sends `00 0f`. The same numeric u16 representation is used in both directions.

The view or accepted body begins with a 12-byte geometry consisting of generation u64, width u16 and height u16 in unrotated coded pixels. Width is even from 64 to 1920 and height even from 64 to 1080. Generations are fresh, nonzero and distinct on change. A replacement invalidates pending pixels, decoder configuration and control. It requires a new configuration, IDR and local approval. Single-source shares retain the original display-change cutoff.

Repeated hello/view messages and messages for another session are errors. No media or input is valid before view. The viewer can be view-only for the whole connection. Control authorization cannot survive a new session.

### Live displays

Only exchange kinds 32–34 when both sides negotiated `multi_display_v1`. On the Mac, a window or a display shared without **Allow switching between all displays** omits the bit. An older peer gets the single chosen source. Send inventory after admission and feedback join, then again after selection or a display configuration change. Sort the primary first, then by global x, y and ID. The [Swift](Sources/SharedProtocol/Displays.swift) and [Rust](Core/nearview-core/src/display.rs) readers reject extra bytes, unknown flags, duplicate or zero IDs, and inventories without exactly one primary and one active display.

Each entry occupies 15 bytes in network order. It contains a live `display_id` u32, backing pixel width and height, logical point width and height, scale factor in thousandths (five u16), then one flag byte. Each dimension is in 1–16,384. Scale is 250–8,000, with 2,000 representing 2×. Bit 0 means primary, bit 1 active and bit 2 built-in. Derive the safe local label from the one-based position and built-in flag, for example **Display 1 (Built-in)**. There is no string field, monitor serial, device name or global desktop origin. Discard the list on disconnect.

Selection is available in View Only. The host ignores a stale version, missing ID or already active choice. It re-enumerates before applying the choice and falls back to the primary if the current display disappears. Before rerouting, fence old frames, revoke control and release held keys and buttons against the old bounds. A new local approval is possible only after an acknowledgement of the new video. A display selection cannot grant input access. With display switching negotiated, discard an otherwise valid grant if primary geometry has already advanced beyond its generation. Independent feedback delivery can cause that race.

Keep the session, sharing generation, frame numbering and Opus stream. Even a same-size switch sends fresh kind 17 geometry, configuration and a bounded IDR on the primary. The control lane carries kind 34 and the new inventory. The lanes can arrive in either order. Only primary geometry replaces decoder state. The switch notification describes backing pixels while geometry describes the coded picture. Clear local zoom and pan on change. The host alone applies `CGDisplayBounds` to normalized points.

## Sharing lifetime

An attended Start owns one nonzero random sharing generation and one bound listener. When both sides support `session_state_v1`, an armed host answers hello with **sharing** before **accepted**. An initial connection echoes the value. A returning phone echoes only the value remembered for that pairing and endpoint. The host requires an exact echo in the same session before admission or capture. Reject duplicate, out-of-order, zero or mismatched challenges. A one-shot source can omit the challenge and cannot be resumed. The generation is neither a credential nor a replacement for either certificate check.

The host creates fresh geometry, controls, consent epochs, media state and connection groups on each admission. It discards these on disconnect and keeps its listener available after teardown. Stop closes admission and revokes grants immediately. A connected peer can receive **endSharing** with up to 300 ms for delivery. The phone clears intent on that message, a changed generation or a manual Disconnect. If the phone is offline during Stop, a closed port or changed challenge prevents it from rejoining the ended share. No sharing state is persisted.

## Independent feedback

On v1/v2, if `feedback_stream_v1` is selected, the viewer opens one additional bidirectional stream 0 on a new `nearview/2` QUIC connection with the same route checks and mutual certificate pins. The first message is kind 28 with the primary session generation and ID 1. The host verifies and echoes it. Wait for this echo before opening optional audio. A wrong role, session mismatch, repeat join, failure or four-second join timeout ends the session. Without this bit there is no feedback connection. Never guess support from RTT.

After the join, put probes, echoes, grants, challenges, heartbeats, input, motion, release, revoke, featureStats, pathStats, endSharing, audioStats and display messages exclusively on the feedback stream (kinds 6, 7, 10–16, 18, 19, 24, 27 and 30–34). Leave media, ACKs, refresh requests and clipboard messages on the primary. Preserve every direction, per-message capability and input-lease check. Without the bit send these messages on the original primary stream. A QUIC keepalive protects a quiet primary and a silent audio stream. Application liveness still depends on session traffic.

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

The four times are all zero before sampling. Otherwise minimum RTT is positive and no larger than latest or smoothed RTT. No time exceeds 30,000,000 µs. Reject unknown versions, classes, role mismatches and trailing data. Compute queue inflation as smoothed minus minimum RTT. For a private overlay, a smoothed value of at least 80,000 µs warrants a possible-relay warning. On v3, use the measured path for relay status and reserve the threshold for a high-delay warning. No relay state, device name, address or interface identifier is sent. Never echo the sum of both endpoints’ drop counts. The receiver retains a bounded list of outstanding probe IDs to match delayed replies.

## Audio v1

On v2 with `audio_opus_v1` selected, the viewer may open **one additional QUIC connection** to the same listener with the same pinned identities, network checks and ALPN `nearview/2`. Its stream 0 has independent flow control, buffering and scheduling. The first and only viewer message is audioJoin carrying the primary session generation in its header. Only that generation and kinds 22–23 are valid here. The primary stream rejects audio kinds. While the session expects live audio, the viewer requests a transport PING every two seconds of silence to stay below the six-second idle timeout. Close the child with the primary. A child failure disables audio without terminating video.

Encode 480 stereo frames at 48,000 Hz per raw Opus packet (10 ms). Use no container or length field beyond the header. Sequence starts at 1 and increases per capture block. Both sequence and nonzero monotonic source timestamp in nanoseconds must increase. Gaps are allowed. The reference receiver resets decoder history on a gap, estimates excess delay relative to its best observed transit time and discards stale bursts. After a sustained increase in path delay, six consecutive intervals with both source and arrival gaps of 5–18 ms can establish a new transit floor. Reset playout before admitting that block. A delayed burst cannot qualify by arriving all at once. The receiver primes at 20 ms and clamps queued PCM to 60 ms on LAN and 40 ms on WAN by dropping old blocks. Mute silences and clears the buffer. Its local volume never changes the host mix.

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

### Mobile projection

The [shared viewport](Core/nearview-core/src/viewport.rs) works in local points or dp. Fit the coded width and height by the smaller screen-to-video ratio, then multiply by a zoom clamped to 1–4. Each pan axis is limited to half the positive excess of the scaled picture over its viewport. Keep a pinched point under the moving centroid subject to those bounds. Subtract the resulting origin and divide by the displayed size to project a Touch position. Reject taps outside the canvas or in a letterbox bar.

Trackpad motion uses action 5. Multiply each delta by the Mac logical width divided by the displayed picture width, the local sensitivity (default 1) and `1 + 0.35 × min(2, distance / max(1, elapsed_ms))`. Use the coded width when an older peer has no inventory. Two-finger scrolling uses action 6 with its own accumulator. A double-tap drag, physical key or sticky modifier owns a reliable down/up transition. Any local cancellation releases the held state. An independent host cutoff remains mandatory on transport loss.

## Cross-platform viewers

The [Swift wire library](Sources/SharedProtocol/Wire.swift) and the [Rust wire library](Core/nearview-core/src/wire.rs) implement the same envelope. The [shared vectors](Tests/Fixtures/CoreParity.json) fix the bytes, body bounds, sender and feedback classification for every kind above. They also cover malformed segmentation, enrollment, reverse-order release, refresh throttling and the WAN controller. The [Swift tests](Tests/NearviewTests/CoreParityTests.swift) and [Rust tests](Core/nearview-core/tests/golden.rs) consume the same file. Each vector is an independent synthetic example. The [Android viewer](Apps/AndroidViewer/README.md) gets typed events and actions from [UniFFI](Core/nearview-core/bridge/src/lib.rs). Generated types never appear on the wire.

For the private transport the Rust viewer advertises `nearview/2` and `nearview/1` in that order. It offers H.264, BT.709, full range and input. It offers HEVC only if hardware is available and the user permits it. Under v2 it also supports the private overlay and route hint, feedback, path reports, refinement, idle, display selection and sharing state. Opus is optional. It leaves clipboard and live display counters off. It emits an ACK after accepting a compressed frame for decode or handling a decode refusal or dependency skip. Android output has no Metal presentation timestamp. The Mac remains responsible for encoder decisions.

## Endpoint pairing and transport v3

**Direct P2P (No VPN)** selects an iroh 1.7.0 endpoint. The host binds UDP 49515 for direct traffic. Viewers use an ephemeral port. Each platform keeps its own Ed25519 signing seed in device-protected storage. The 32-byte public key is the EndpointId. Display the first 16 bytes of SHA-256 of that key as eight groups of four uppercase hex digits. Compare the full key for admission. The short display value helps two people confirm the devices.

### Pairing code

Use `nearview://pair/3/` followed by canonical, unpadded base64url. Limit the complete URI to 550 ASCII bytes. Integers are unsigned and multi-byte integers use network order. The [encoder and parser](Core/nearview-core/src/p2p/address.rs) and [test vectors](Tests/Fixtures/CoreParity.json) define the following order.

| Field | Encoding and checks |
|---|---|
| Magic | Four bytes `NVP3` |
| Host | 32 raw EndpointId bytes. Reject zero and invalid public keys |
| LAN hint | One length byte and up to 54 bytes of canonical private IPv4 or bracketed ULA IPv6 socket address including a nonzero port. Exclude zone IDs, CGNAT and the Tailscale ULA prefix. Zero length omits the hint |
| Relay hint | One length byte and up to 240 bytes of canonical HTTPS origin including its final slash. Omit with zero length. Reject credentials, control characters, paths, query and fragment |
| Expiry | Eight bytes of Unix seconds. Require `now < expiry ≤ now + 120` |
| Token | 24 fresh random bytes. Reject all zero, trailing bytes and noncanonical encodings |

A saved target is `nv3.` and base64url of just the three destination fields (host key and two length-prefixed hints). The host stores the corresponding viewer key with empty hints. Keep the local relay preference separately. Never persist an invitation, proof, expiry or sharing generation. A saved peer must be removed before enrolling its replacement.

### Multiple relay origins

A zero- or one-relay invitation retains `nearview://pair/3/` and `nv3.`, including for one custom relay. Two through eight distinct HTTPS origins use `nearview://pair/4/` and magic `NVP4`. Replace the relay hint with a count u8 and that many nonempty length-prefixed canonical origins. Keep the host key, LAN hint, expiry and token in the same positions relative to this field. Preserve list order. Each origin including the final slash is at most 240 ASCII bytes. The combined origins and their length bytes occupy at most 600 bytes. The complete code is limited to 1,024 ASCII bytes. Store the expanded destination as `nv4.` plus the unpadded base64url destination fields. Reject a prefix or magic mismatch and any noncanonical round trip.

For a multi-relay proof, insert the four ASCII bytes `NVP4` immediately after the pairing ALPN in step 2 below. The proof covers the ordered list. Both forms retain the v3 pairing and session ALPNs. Older viewers need a single-origin or Auto code. A scanned custom list pre-fills local review. Scanning performs no relay probe or pairing by itself.

### Enrollment and admission

1. A temporary [enrollment endpoint](Core/nearview-core/src/p2p/mod.rs) accepts only `nearview/pair/3`. The viewer reviews the host fingerprint, selects policy locally and connects to that EndpointId. A scan alone starts no session.
2. On one bidirectional stream, the viewer sends 32 bytes of HMAC-SHA256 keyed by the token over the concatenation of the pairing ALPN, encoded destination fields, authenticated viewer EndpointId and big-endian expiry. The host checks the proof against its current invitation. It consumes the invitation once on a valid request, including when approval is later refused. No media or input handler is installed.
3. The host owner compares the viewer fingerprint before approval. The host writes byte 1, the viewer echoes byte 2 and the host confirms byte 3. Reject expiry, closure, cancellation and the wrong status. A partial exchange can require manual removal and re-pairing. Close the enrollment endpoint before sharing.
4. An attended Start accepts only `nearview/3`. The host checks the authenticated EndpointId against the one enrolled full key **before accepting application streams**. Close a self-connection, wrong ALPN or unknown key. The viewer checks the exact host key. Neither side retries a failed v3 check on a legacy transport.

### Session streams

The viewer opens four independent bidirectional [streams](Core/nearview-core/src/p2p/streams.rs) in order on one authenticated QUIC connection. Each starts with bytes `4e 56 03` and the single lane byte below. The host writes a single `03` on the last stream after validating all four prefaces. Keep the v2 NVW1 header, sender rules, negotiated capability mask (through `0xffff`), message limits, sharing challenge and [input lease](#input-and-liveness). No ICE flag is required.

| Lane | Use | Send priority |
|---|---|---|
| 0 | Hello, sharing challenge, accepted geometry, codec config, video and remaining primary messages | 1 |
| 1 | Feedback join and echo, input, release, heartbeat, control state and other feedback kinds | 4 |
| 2 | Negotiated audio join and Opus packets | 3 |
| 3 | Text consent and payload after mutual capability negotiation | 0 |

Require feedback and sharing-state support for v3. Keep unnegotiated lanes idle. Check kind, direction, body bound and lane before reading the body. Each stream has its own send and receive serialization. Video loss cannot hold a later control byte behind a missing video byte in stream order. Flow control, congestion and physical bandwidth still constrain the whole connection. Reconnect creates fresh streams, a new grant epoch, empty clipboard consent and a fresh decoder. The armed host keeps the EndpointId and sharing generation until Stop.

### Route selection and measurements

- **Auto** uses the N0 preset. The standard lookup publishes endpoint and home-relay information. Peers can meet via an encrypted relay, probe for direct UDP and change paths in either direction. An invitation can suggest a default relay. Auto ignores a non-default relay hint.
- **Direct only** disables relays and directory lookup. A reachable private hint is required. It cannot bootstrap two unrelated NATs without a reachable route. Re-pair if the saved LAN hint changes.
- **Custom Relays** uses the approved list with `RelayMode::Custom` and no default lookup. Only configured relays are eligible. Direct paths remain available. Pairing and storage preserve order while iroh selects a home using connectivity and latency. With alternatives, a failed home is removed from the live map for 30 seconds and restored from its original configuration. Never remove the final choice. For multi-relay policies, advertise a four-second QUIC idle timeout with a two-second keepalive. The transport can migrate a viable connection. Following a transport failure, return requires a fresh authenticated View Only session with the same pairing and sharing generation.

**Test Relays** runs [bounded probes](Core/nearview-core/src/p2p/probe.rs) concurrently. Resolve via the OS, validate TLS with public roots and time the HTTPS `GET /ping` round trip after setup. Return ordered reachability and optional milliseconds. Do not follow redirects. A four-second deadline includes DNS and TLS. A successful probe says nothing about relay admission or UDP reachability. The [deployment kit](Deploy/iroh-relay/README.md) and custom map use UDP 3478 for QAD.

Sample the selected iroh path, reset the minimum and packet counters on a path change, and feed RTT, rolling minimum, excess delay and loss into rate and freshness decisions. The HUD and report use **LAN** for a private IP path, **Direct P2P** for another IP path and **Custom Relay** or **Public Relay** for a relay path. These labels are local observations. The existing path report still carries the coarse LAN/WAN bit. Neither the route label nor the high-delay warning grants trust. Keep addresses, relay origins and IDs out of reports. See [privacy boundaries](SECURITY.md#network-boundary).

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

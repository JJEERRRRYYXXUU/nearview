# Nearview wire protocol v1

One attended viewer opens a mutually authenticated QUIC connection to a selected local IPv4 address on UDP port 49514. Test listeners may ask the OS for an ephemeral loopback port. Both endpoints require TLS 1.3, the locally enrolled certificate pin and ALPN `nearview/1`. A single viewer-initiated bidirectional reliable stream carries the messages below. There is no plaintext, fallback transport, 0-RTT application data, in-band enrollment or control request. See [security](SECURITY.md) for the trust ceremony and limitations.

## Optional address discovery

The owner may advertise `_nearview._udp` in `local.` while a private LAN listener is running. The instance name has a fresh random suffix. The TXT record contains exactly `v=1` and `ip=<private IPv4>`. A phone can show up to eight deduplicated, locally routable candidates on demand. Selection only populates the address field. Connect always uses port 49514 and the pre-enrolled peer fingerprint. No discovery field changes the wire version, authenticated identity or permissions.

## Stream framing

All integers are big-endian. **uN** means an unsigned N-bit integer, **iN** means two’s-complement signed. A bit field called **bool** occupies one byte, exactly 0 or 1. All IDs are nonzero u64 values. Lengths count octets. Bodies contain no padding. Messages can span multiple reads or share a read. No Swift object representation is used.

| Offset | Bytes | Field | Rule |
|---:|---:|---|---|
| 0 | 4 | magic | 0x4E565731, ASCII NVW1 |
| 4 | 1 | version | 1 |
| 5 | 1 | kind | 1 through 20, as below |
| 6 | 2 | reserved | Zero |
| 8 | 8 | sessionGeneration | Fresh random value chosen by the viewer for this connection |
| 16 | 8 | id | Message-specific correlation ID |
| 24 | 4 | bodyLength | Exact length of the following body, excluding this 28-byte header |

For example, a view-only hello using session 1 and ID 1 is 30 bytes. Test vectors use simple fixed IDs. Production uses fresh random session and geometry values.

```text
4e 56 57 31 01 01 00 00 00 00 00 00 00 00 00 01
00 00 00 00 00 00 00 01 00 00 00 02 00 0f
```

The incremental [framer](Sources/SharedProtocol/Wire.swift) validates the header before accepting the body and caps each receive increment at 65,536 bytes. Reject a wrong magic, version, reserved field, zero ID, invalid length, unauthorized direction or incomplete final frame. Framing, session and negotiation failures close the stream. Invalid or stale input actions have no effect. There is no scan-ahead to resume after malformed framing.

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

A graceful close message is optional. End of stream, cancellation, path failure or a watchdog expiry also ends the session. A best-effort final release gets up to 80 ms before local cancellation. It is never the only means of releasing input.

## Negotiation and geometry

The first viewer message is exactly one hello. Capability bits are H.264 (0x01), HEVC (0x02), full-range video (0x04), SDR BT.709 (0x08), support for input (0x10) and live counters (0x20). H.264 and BT.709 are required. Unknown bits are rejected. The host verifies support for its selected encoding. The Mac advertises 0x2F by default or 0x3F when the viewer opts into clicks on a private LAN. The phone advertises 0x1F. Windows and loopback cannot receive a production host grant. A capability advertises a feature. It cannot confer authority.

The host replies with **view** and a 12-byte geometry consisting of generation u64, width u16 and height u16 in unrotated coded pixels. Width is even from 64 to 1920 and height even from 64 to 1080. Generations are fresh, nonzero and distinct on change. A replacement invalidates pending pixels, decoder configuration and control. It requires a new configuration, IDR and local approval. The current Mac host stops on a display change and requires explicit reselection.

Repeated hello/view messages and messages for another session are errors. No media or input is valid before view. The viewer can be view-only for the whole connection. Control authorization cannot survive a new session.

## Live counters

A viewer setting 0x20 uses kinds 18, 19 and 20 in place of 6, 7 and 4 respectively. Different variants within a connection are rejected. Use the same build on both Macs. A host predating 0x20 rejects that hello. The current host still accepts the original phone and viewer capabilities and uses their original media and probes. The extra fields do not grant control or carry report text.

- Each clock message keeps the original prefix and matching header ID. At the existing 500 ms cadence, the two counter blocks add 72 bytes per second in total. The viewer block is decoded, unique Metal presentations, viewer drops and previous measured RTT in microseconds (four u32), then decoder hardware and display mode (two u8). RTT ranges from 0 to 30,000,000, with 0xFFFFFFFF for unavailable. Presentations cannot exceed decoded frames and must be zero outside Metal.
- The host block is distinct captures, encoded frames, host drops and held-input cleanup attempts (four u32), then encoder hardware and capture kind (two u8). Encoded cannot exceed captured. Hardware flags are 0 unknown, 1 software and 2 hardware. Display is 0 unknown, 1 Metal Off, 2 Metal On or 3 AVFoundation. Capture is 0 unknown, 1 window, 2 display, 3 BGRA window or 4 BGRA display. All other tags and trailing bytes are invalid.
- Kind 20 adds eight bytes per picture, making a body of 22 to 4,194,321 bytes. Its nonzero host monotonic time in nanoseconds is the display timestamp or, when missing, capture receipt time. The receiver only uses it for [estimated software latency](ARCHITECTURE.md#owner-measurements). Media ordering, refresh, control and liveness use the original local rules. Peer counters are informational and may be stale or inaccurate.

## Video

The fixed configuration prefix is version u8 = 1, preset u8, width u16, height u16, fps u8, requested Mb/s u8, fullRange bool and color u8 = 1 for SDR BT.709 primaries, transfer and matrix. Dimensions must match geometry. The nominal frame rates are 30 or 60 Hz. The initial ceiling is 6, 10, 15, 20 or 30 decimal megabits/s. Later rate-control steps can use 4 or 2 Mb/s without changing the decoding format. Video range is 420v and full range is 420f. BGRA is a host input experiment and never a wire format.

| Preset byte | Encoder | Required parameter sets |
|---:|---|---|
| 0 | H.264 RealTime | SPS 7, PPS 8 |
| 1 | H.264 low latency | SPS 7, PPS 8 |
| 2 | HEVC RealTime | VPS 32, SPS 33, PPS 34 |
| 3 | HEVC low latency | VPS 32, SPS 33, PPS 34 |

Append each parameter set in order as length u16 and that many raw NAL bytes, including its header, from 3 to 4,096 bytes each. No Annex B start codes. Validate the number, types, level suitability and forbidden bits, then reconstruct and validate the [CoreMedia description](Sources/MediaCore/Format.swift) before creating the decoder. The H.264 profile byte must be 66, 77 or 100. At 1080p60 the level byte must be at least 42. The tables are structural validation. VideoToolbox remains the bitstream decoder.

Each picture starts with the 9-byte sequence and sync prefix. It carries 5 to 4,194,304 bytes of access-unit data. Each of at most 1,024 NAL units is length u32 followed by its bytes. H.264 accepts types 1, 5, 6, 9, 12. HEVC accepts 0–31, 35, 38, 39, 40. At least one coded slice is required. A sync indication must agree with an H.264 IDR type 5 or HEVC IDR type 19 or 20. Send parameter sets only through config. Frame IDs are positive, below 2⁶³−1 and increase in capture order. They may skip when raw frames are superseded.

Coded sequence begins at one and advances for every encoded unit, including an encoded unit lost in a test. A new configuration invalidates prediction. Until an IDR arrives, a gap or decode failure suppresses dependent pictures and schedules a refresh. Both [receiver and sender](Sources/TransportCore/Delivery.swift) limit refresh work to once per 250 ms. An ack retires a matching outstanding frame after a decode attempt or deliberate dependency skip. An ack says nothing about display time. At most three frames await acknowledgements. New raw frames can be skipped while the window is full. The host ends a session if an ack is over two seconds late.

Live delivery is ordered and reliable. The deadline experiment expires aged units **before** QUIC submission. It cannot remove an already submitted stream range. Version 1 has no QUIC DATAGRAM mapping.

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

## Clocks and telemetry

Clock values use monotonic nanoseconds in the sender’s epoch. A probe records viewer send T1, host receipt T2, host reply T3 and viewer receipt T4. Following the [four-timestamp method](https://www.rfc-editor.org/rfc/rfc5905#section-8), compute RTT = (T4 − T1) − (T3 − T2) and host-minus-viewer offset = ((T2 − T1) + (T3 − T4)) / 2. Reject reversed local intervals, negative RTT or a viewer interval over 30 seconds. Match the latest outstanding probe. Link asymmetry biases offset. The viewer sends a probe about every half second while connected. Silence ends a host session after about four seconds and a viewer session after about six seconds, independently of the shorter input lease.

The local trace uses a separate relative origin for each writer. Its only fields are stage, ns and optional numeric frame, event and count. There is no on-wire trace upload. [The analyzer](Scripts/analyze.py) matches event IDs in generated pixels on one clock and reports unmatched events explicitly. Do not subtract relative times in independent host and phone files. The protocol carries no window titles, screenshots for diagnostics, file contents or clipboard messages.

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

## Impairment and endurance

### Ten minutes of real-time synthetic streaming

The standard Publisher and Receiver used disposable identities, mutually authenticated loopback QUIC and 1920 × 1080 H.264 RealTime at a 15 Mb/s ceiling. Both VideoToolbox sessions reported hardware. The receiver read frame markers from decoded pixels and waited for an offscreen Metal draw to finish on each delivered frame. The timer begins on the first rendered frame. Counts include that first frame. Adjacent counters are sampled independently with work still in flight.

The 600.001 s run reached **60.003 completed draws/s** with 0 detected errors and 0 gaps of at least 100 ms. The longest completion gap was 37.03 ms. The peak sampled unacknowledged count was 3 of 3. Resident memory sampled every 30 s ranged from 46.88 to 52.61 MiB. The first and final readings were 52.61 and 51.53 MiB. This is sampled process RSS, excluding visibility into separate OS processes and any peaks between samples. It does not certify leak freedom or live ScreenCaptureKit memory use.

| Seconds | Source | Encoded | Decoded | Rendered | Peak pending | Mb/s setting | Thermal category | RSS MiB |
|---|---|---|---|---|---|---|---|---|
| 30 | 1805 | 1803 | 1803 | 1803 | 3 | 15 | 0 | 52.61 |
| 120 | 7205 | 7203 | 7203 | 7203 | 3 | 15 | 0 | 50.52 |
| 240 | 14405 | 14403 | 14403 | 14403 | 3 | 15 | 0 | 49.38 |
| 360 | 21605 | 21603 | 21603 | 21603 | 3 | 15 | 0 | 49.88 |
| 480 | 28805 | 28803 | 28803 | 28803 | 3 | 15 | 0 | 49.92 |
| 600 | 36005 | 36003 | 36003 | 36003 | 3 | 15 | 0 | 51.53 |

A [separate ten-minute run](soak-baseline.json) before the outbound motion queue change recorded 36,003 draws, 0 errors and 0 gaps of at least 100 ms. Its longest gap was 44.37 ms. Both runs used synthetic desktop content. Neither applied real remote input.

See [all 20 checkpoints](soak.json). These are software completion measurements. The run did not sample a phone display, capture the Mac desktop or measure optical response.

### Deterministic virtual replay

The deterministic virtual clock covered 10 scenarios × 600 seconds × 60 slots/s. Each ran twice from seed 0x4e56 with equal counters. These are simulated packet sizes and time, not a wall-clock hardware soak. The time course includes a final five-second clean interval. The measured queue limit is three waiting units and an independent 8 MiB byte ceiling. A separate capacity test rejected an oversized backlog. The loss model splits units into 1,100-byte segments.

A modeled loss of any unprotected segment drops its whole access unit. Protection adds one modeled repair delay and the missing bytes’ serialization time. It does not re-sample a second loss on that retry. The seed fixes virtual loss decisions. The wall-clock runs vary with actual encoder output, scheduling and queue occupancy. Each side of a paired scenario may submit a different number of segments.

| Virtual case | Slots | Usable | Pre-encode skips | Post-encode drops | Dependent skips | IDR repairs | Max gap ms | Peak queued | Min Mb/s |
|---|---|---|---|---|---|---|---|---|---|
| loss-0.1 | 36000 | 31822 | 0 | 985 | 3193 | 882 | 266.7 | 3 | 15 |
| loss-1 | 36000 | 28976 | 28 | 1494 | 5502 | 1238 | 300.0 | 3 | 2 |
| loss-3 | 36000 | 16894 | 1349 | 4162 | 13595 | 2078 | 350.0 | 3 | 2 |
| loss-3-protected | 36000 | 27482 | 8518 | 0 | 0 | 0 | 116.7 | 3 | 2 |
| burst | 36000 | 35987 | 0 | 11 | 2 | 2 | 183.3 | 2 | 2 |
| capacity | 36000 | 35911 | 89 | 0 | 0 | 0 | 50.0 | 3 | 4 |
| thermal | 36000 | 36000 | 0 | 0 | 0 | 0 | 33.3 | 2 | 2 |
| outage-1 | 36000 | 35939 | 0 | 61 | 0 | 1 | 1050.0 | 2 | 15 |
| outage-5 | 36000 | 35698 | 0 | 302 | 0 | 1 | 5050.0 | 3 | 15 |
| outage-15 | 36000 | 34954 | 143 | 903 | 0 | 1 | 15066.7 | 3 | 15 |

Independent loss uses 0.1%, 1% and 3% with added RTT and jitter pairs 10/2, 30/5 and 60/10 ms. The burst covers submitted units 120–131. The capacity case steps down from 30 to 10 to 5 Mb/s. The thermal case supplies a serious thermal category. Outages start at three seconds and last for 1, 5 or 15 seconds. The virtual media model continues after an outage to test resynchronization. The actual attended app ends a silent session and requires manual reconnection. A separate lease test forces every integral outage from 1 to 15 seconds. No held input survives the one-second expiry. A 10,000-request storm results in 40 sender refreshes over 10 virtual seconds.

### Wall-clock loopback with actual H.264 access units

The same pre-submit model wraps a live authenticated QUIC stream. A 1080p synthetic source runs at 60 nominal slots/s. The first 60 slots use 0.1% loss at 30 Mb/s with a six-unit burst. Through slot 165 the profile uses 1% loss at 10 Mb/s and a one-second outage starting 1.5 seconds after setup. The stress interval uses 3% loss at 5 Mb/s. The final 60 slots are clean. These conditions intentionally overload the media path. The fixture keeps the link alive through a media-only outage. Neither row is raw QUIC packet-loss telemetry.

| Protection | Slots | Decoded | Raw skips | Encoded drops | Dependent skips | Refresh requests | Repairs | Last ID | Peak units | Peak bytes |
|---|---|---|---|---|---|---|---|---|---|---|
| IDR only | 1200 | 513 | 406 | 122 | 159 | 44 | 43 | 1200 | 3 | 373375 |
| All units | 1200 | 692 | 445 | 61 | 2 | 1 | 1 | 1200 | 3 | 308730 |

Protecting all units decoded 692 frames compared with 513 with IDR-only protection. Both streams verified the final ID directly from decoded pixels. A second refresh can be issued while a repair is outstanding. A repair counts once when a fresh IDR resolves that wait. The impaired paths fall below 60 frames/s. No stuck input, leaked prediction or queue growth was accepted as a recovery.

Source counters are available for [the virtual runs](impairment.json), [IDR-only loopback](impaired-loop.json) and [protected loopback](protected-loop.json).

From the repository root after building the lab, save a separate run under .build/repeat. Use a new directory for each repeat. The lab writes its counters relative to the current working directory.

~~~sh
(
set -e
repo=$PWD
mkdir -p .build/repeat
mkdir .build/repeat/resilience
cd .build/repeat/resilience
lab="$repo/.build/native/nearview-lab"
"$lab" soak 600
"$lab" faults 600
"$lab" impaired 1200
"$lab" impaired 1200 --protected
"$lab" revoke
"$lab" privacy
python3 "$repo/Scripts/impairment_report.py" --output ../Benchmarks
)
python3 Scripts/audit.py
~~~

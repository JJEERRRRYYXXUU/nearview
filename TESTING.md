# Testing Nearview

Run the [standard suite](README.md#verification) before the optional checks below. Start each command group in the repository root. Use a fresh run directory for each lab pass. Keep traces and screenshots under the ignored `.build/` directory. The optional image-quality cross-check uses NumPy. The camera analyzer also needs OpenCV.

## Mac session diagnostics

| Toolbar or Session menu | Shortcut | What to look for |
|---|---|---|
| VSync | ⌥⌘V | **Off (Lowest Latency)** is the initial setting. Choose **On (Tear-Free)** while scrolling. The Metal layer changes in place and the preference survives relaunch. |
| Show Telemetry HUD | ⌥⌘I | Compare unique source fps, actual Metal fps, RTT, estimated median software latency, codec, hardware decode, size, VSync and access. Clicks on the HUD stay local. |
| Export Session Report | ⇧⌘E | Either Mac saves a Markdown report during the session or after Stop, until the next attempt. Look for the checkmark. No clipboard or trace recording is needed. |

**Latency p50** estimates source to presentation from matching frames and clock probes. The last 300 valid samples are used at most. VSync changes start a fresh presentation timing window while cumulative counters continue. Give the HUD a couple of seconds to populate. A dash means unavailable. AVFoundation is a comparison renderer with no Metal presentation measurement or VSync control.

Find the report in `.build/reports/nearview-session-<UTC timestamp>.md` with `open .build/reports` after stopping. An app moved outside `.build/apps/` offers a save panel. Permission readings belong to the exporting app. Peer counts can trail by one exchange. Use the stopped host report for final cleanup counts. Review the [report fields](SECURITY.md#data-and-diagnostics) before sharing.

## Synthetic lab checks

Build the native lab and run a mock interactive session without enabling desktop capture or Accessibility. VideoToolbox, IOSurface, Metal and loopback networking must be available.

```sh
python3 Scripts/check-project.py
python3 Scripts/build-local.py
(
set -e
repo=$PWD
mkdir -p .build/repeat
mkdir .build/repeat/checks
cd .build/repeat/checks
lab="$repo/.build/native/nearview-lab"
"$lab" media 180
"$lab" network 120
"$lab" pipeline
"$lab" render
"$lab" viewport
"$lab" input
"$lab" interact 101
"$lab" privacy
"$lab" revoke
"$lab" faults 600
"$lab" impaired 1200
"$lab" impaired 1200 --protected
python3 "$repo/Scripts/analyze.py" .build/interactive.jsonl
)
python3 Scripts/audit.py --local-research
python3 -m unittest discover -s Scripts -p 'test_*.py' -q
python3 Scripts/quality.py
python3 Scripts/camera.py --self-test
```

For the full matrix, see [reproduction steps](BENCHMARKS.md#reproduce). To compare presentation timing and recovery, keep the test window visible and run the following commands after the native build. The `ready` sequence waits for the first reported picture. Use `--check-goals` to require the scrolling targets of 22 ms median and 28 ms p95.

```sh
.build/native/nearview-lab --help
(
set -e
lab="$PWD/.build/native/nearview-lab"
mkdir -p .build/repeat
mkdir .build/repeat/stream
cd .build/repeat/stream
"$lab" bench 60 --smoke
"$lab" soak 600
)
python3 Scripts/latency.py visible .build/repeat/visible
python3 Scripts/latency.py scrolling .build/repeat/scrolling
python3 Scripts/latency.py ready .build/repeat/ready
python3 Scripts/latency.py recovery .build/repeat/recovery
```

## App bundles and isolated previews

The product check verifies Mac signatures, expected symbols, fixture exclusions and Git-visible files. It uses Catalyst for the phone cross-check. Use `python3 -B Scripts/check-products.py --mac-only` with just the two Mac bundles.

~~~sh
python3 Scripts/build-local.py --rebuild
python3 Scripts/bundle.py
python3 Scripts/build-local.py --rebuild NearviewPhone
python3 Scripts/check-products.py
~~~

For local previews only, build the separate fixture targets. Run from the project root. Preview images and traces stay under `.build/`. The production executables have no fixture switch. The Mac viewer fixture uses a generated localhost stream and checks the toolbar, menu, reports and Escape. Its simulated permission readings go only to `.build/fixture-reports/`.

~~~sh
python3 Scripts/build-local.py --fixtures
.build/fixtures/NearviewHost --fixture --session
.build/fixtures/NearviewMac --fixture --session
.build/fixtures/NearviewMac --fixture --session --avfoundation --hevc
python3 Scripts/build-local.py --fixtures NearviewPhone
python3 Scripts/catalyst-preview.py
.build/catalyst-fixtures/NearviewPhone.app/Contents/MacOS/NearviewPhone --fixture
~~~

## Simulator

Run from the project root on Apple Silicon with Xcode and the iOS 27.3 Simulator runtime installed.

```sh
xcrun python3 -B Scripts/simulator.py
xcrun python3 -B Scripts/simulator.py --model 'iPhone 17e'
```

Each run creates a fresh Simulator, tests both unsigned production configurations, runs the isolated stream checks, then removes the temporary device. The runner prints the results directory under `.build/ios-pass/`. Screenshots stay local. The [saved results](Benchmarks/ios-simulator.json) contain numeric measurements, layout coordinates and status only. Use `--build-only` to skip launching or `--device <Simulator-UDID>` for an existing disposable Simulator. The latter leaves the Release build there and skips production screenshots.

## Attended Wi-Fi benchmark

Keep the Mac and iPhone unlocked on the same private Wi-Fi subnet. Stop other Nearview shares first. Install the [regular viewer](README.md#physical-iphone-setup). Set `PHONE_UDID` to the hardware identifier in Xcode’s Devices and Simulators window. Use `--interface` with the Wi-Fi interface name if it differs from the default. The [driver](Scripts/device.py) signs a separate `.checks` app. The [gesture test](Scripts/device_gestures.py) also provisions a temporary XCUITest runner. Allow Local Network on the test app if prompted. These use Apple development signing resources.

```sh
python3 -B Scripts/build-local.py NearviewLab
python3 -B Scripts/device.py --device "$PHONE_UDID" --install
for codec in h264 hevc; do
  for mode in check measure measure; do
    python3 -B Scripts/device.py --device "$PHONE_UDID" --run "$mode" --codec "$codec" || break 2
  done
done
for mode in background stop endurance; do
  python3 -B Scripts/device.py --device "$PHONE_UDID" --run "$mode" || break
done
python3 -B Scripts/device_gestures.py --device "$PHONE_UDID"
python3 -B Scripts/device.py --device "$PHONE_UDID" --uninstall
```

Each run prints a directory name under `.build/reports/`. Analyze one with `python3 -B Scripts/wifi.py --session .build/reports/<printed-directory>`. Keep the raw files private. The [published aggregate](Benchmarks/wifi.json) also includes the pre-fix experiments. Raw replay requires a local session index and the matching private traces. The release contains only aggregates. Uninstall removes only the test viewer and reopens the regular app. Test enrollment never pairs the regular app.

## Local source handoff

Run `python3 Scripts/handoff.py` in the reviewed Git checkout when the index matches the working tree and there are no untracked project files. It checks the source inventory, extracts a fresh copy, verifies the benchmark report, reruns Python tests, rebuilds the lab and both Mac apps and checks their signatures before replacing `.build/handoff/Nearview-v0.1-source.zip`. Verify with `(cd .build/handoff && shasum -a 256 -c Nearview-v0.1-source.zip.sha256)`. The ZIP omits toolchains, private traces, reports, signing records, build products and Git history.

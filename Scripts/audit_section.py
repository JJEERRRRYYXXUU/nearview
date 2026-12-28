"""Render the audited latency and reliability evidence in the main project report."""

from decimal import Decimal, ROUND_HALF_UP

from latency import PRIMARY, VISIBLE, direct_hardware, meets_target
from optimization import COMPARISON, METRICS, verify


def fmt(value, digits=2):
    if value is None:
        return "—"
    return format(Decimal(str(value)).quantize(Decimal(1).scaleb(-digits), rounding=ROUND_HALF_UP), "f")


def columns(stats, digits=3):
    return [fmt(stats[k], digits) for k in METRICS] if stats else ["—"] * 3


def table(head, rows):
    def line(entries):
        return "| " + " | ".join(map(str, entries)) + " |"

    return "\n".join([line(head), line(["---"] * len(head)), *[line(row) for row in rows]])


def coverage_summary(result):
    if "codecWindows" not in result or "afterPicture" not in result:
        return []
    batches = [
        ("Initial with controls", result["runs"]),
        ("Repeat with controls", result["repeat"]["runs"]),
        ("Final with controls", result["final"]["runs"]),
        ("Post-endurance scrolling", result["postSoak"]["runs"]),
        ("First picture before input", result["afterPicture"]["runs"]),
        ("Coding comparison", {k: v["result"] for k, v in result["codecWindows"].items()}),
    ]

    def counts(label, records):
        return [
            label,
            len(records),
            sum(t["interrupted"] for t in records),
            sum(t["hidden"] for t in records),
            sum(t["timeouts"] for t in records),
            sum(len(t["gaps"]) for t in records),
            sum(t["misses"] for t in records),
            sum(t["complete"] for t in records),
        ]

    reports = [counts(label, list(batch.values())) for label, batch in batches]
    all_trials = [t for _, batch in batches for t in batch.values()]
    reports.append(counts("Total", all_trials))
    return [
        "### Interruption accounting",
        "Each attempt in these six sequences used 1,001 inputs. This table counts reliability across workloads. The latency comparison below uses a single workload. Shorter exploratory probes, speed-hint tests, forced pressure and intentional hiding are listed separately.",
        table(
            [
                "Sequence",
                "Runs",
                "Interrupted",
                "Hidden spans",
                "Timeouts",
                "Gaps ≥100 ms",
                "Misses",
                "Matched",
            ],
            reports,
        ),
        "All recorded interruptions in these sequences coincided with AppKit coverage during Space changes. The runs resumed on the newest available decoded frame. The strict runner also rejects GPU admission refusals, late discarded drawables and unmatched markers. A zero in the interruption column alone does not qualify a run. The initial sequence passed all five presentation checks. Later failures are retained below.",
    ]


def all_runs(result):
    if "postSoak" not in result:
        return []
    rows = []
    for label, cohort, count in [("Final build", "lastBuild", 6), ("Across builds", "allRuns", 12)]:
        for subset, wording in [("all", "All attempts"), ("visible", "Uninterrupted")]:
            group = result[cohort][subset]["paths"]
            sample = group["I1-F11"]
            denominator = count * 1001 if subset == "all" else sample["n"]
            rows.append(
                [
                    label,
                    wording,
                    f"{sample['n']:,}/{denominator:,}",
                    *columns(sample, 2),
                    fmt(group["F3-F4"]["p95"]),
                    fmt(group["F10-F11"]["p95"]),
                ]
            )
    data = result["postSoak"]["runs"]
    before = result["before"]
    latest = result["lastBuild"]["all"]["paths"]
    baseline, observed = before["I1-F11"], latest["I1-F11"]
    gain = 100 * (1 - observed["median"] / baseline["median"])
    steady = result.get("afterPicture", {}).get("after", {}).get("I1-F11")
    rows.insert(
        0,
        [
            "Original",
            "Reference",
            "1,001/1,001",
            *columns(baseline, 2),
            fmt(before["F3-F4"]["p95"]),
            fmt(before["F10-F11"]["p95"]),
        ],
    )
    interrupted = sum(r["interrupted"] for r in data.values())
    return [
        f"**{fmt(baseline['median'])} → {fmt(observed['median'])} ms median** ({fmt(gain, 1)}% lower) and **{fmt(baseline['p95'])} → {fmt(observed['p95'])} ms p95** on the final renderer. The pooled median met 22 ms. The p95 was {fmt(observed['p95'] - 28)} ms over the 28 ms goal. The largest change was submission to reported presentation, from {fmt(before['F10-F11']['median'])} to {fmt(latest['F10-F11']['median'])} ms median. These are synthetic loopback results. See the [separate Wi-Fi results](#physical-iphone-18-pro-max-over-real-wi-fi) for the phone. Optical latency remains unmeasured.",
        *(
            [
                f"**Variation between runs.** In a [separate five-run check](#first-picture-before-mock-control) that waited for a first image, scrolling measured {fmt(steady['median'])} ms median and {fmt(steady['p95'])} ms p95. Hardware encode and display both took longer. The 22 ms median is not consistent across all tests."
            ]
            if steady
            else []
        ),
        "### Scrolling results including the post-endurance check",
        f"Three additional 1,001-event trials used the final renderer after the second ten-minute test. **{interrupted}/3 were interrupted.** One unmarked drawable failed the separate startup check. The final-build rows combine its three interleaved and three consecutive trials, including this attempt. The last two rows cover all twelve scrolling attempts or their uninterrupted subset. Quantiles use individually matched responses. One input was superseded while the panel was hidden. The [per-stage comparison](#matched-stages-in-milliseconds) uses the final build with all six attempts.",
        table(
            ["Build", "Trial selection", "Matched", "Median ms", "p95", "p99", "Encode p95", "F10 → F11 p95"],
            rows,
        ),
        *coverage_summary(result),
        "### Three interleaved comparisons",
    ]


def post_soak(result):
    if "postSoak" not in result:
        return []
    data = result["postSoak"]
    group = data["runs"]
    stats = data["after"]["I1-F11"]
    rows = []
    for label in COMPARISON:
        r = group[label]
        rows.append(
            [
                label.upper(),
                r["complete"],
                r["misses"],
                r["hidden"],
                r["timeouts"],
                len(r["gaps"]),
                "Yes" if r["interrupted"] else "No",
                *columns(r["times"], 2),
            ]
        )
    interrupted = sum(r["interrupted"] for r in group.values())
    discarded = [
        d for group_details in data["discards"].values() for d in group_details if d["submittedMS"] >= 0
    ]
    verdict = (
        ("Both latency targets passed." if data["goalsMet"] else "At least one latency target was missed.")
        if data["eligible"]
        else "The strict sequence failed. The pooled times describe matched responses only."
    )
    return [
        "### Three consecutive trials after the second endurance run",
        "The same lab binary ran three consecutive 1,001-event scrolling trials, without a change-only or paced control between them. This follow-up is separate from the three five-run sequences above. Every attempt is included.",
        table(
            [
                "Run",
                "Matched",
                "Missed",
                "Occlusions",
                "Drawable timeouts",
                "Gaps ≥100 ms",
                "Interrupted",
                "Median ms",
                "p95 ms",
                "p99 ms",
            ],
            rows,
        ),
        f"**{interrupted}/3 interrupted** and {stats['n']:,}/3,003 complete paths. Pooled median / p95 / p99 were **{' / '.join(columns(stats, 2))} ms**. {verdict}",
        *[
            f"The extra check rejects a zero-time drawable submitted after the first I1. In trial A, frame {d['frame']} was decoded {fmt(-d['decodedMS'], 3)} ms before I1, submitted {fmt(d['submittedMS'], 3)} ms after I1 and discarded {fmt(d['failureMS'], 3)} ms after I1. It carried no input marker. The first event reached F11 on frame 7. The runner returned failure and retained the raw trace. This is a startup ordering issue distinct from a visibility interruption."
            for d in discarded
        ],
    ]


def after_picture(result):
    if "afterPicture" not in result:
        return []
    data = result["afterPicture"]
    trials = data["runs"]
    names = {
        "a": "Scrolling A",
        "b": "Scrolling B",
        "c": "Scrolling C",
        "paced": "CADisplayLink",
        "change": "Update on input",
    }
    rows = []
    for label in VISIBLE:
        r = trials[label]
        rows.append(
            [
                names[label],
                fmt(r["startupMS"]),
                fmt(r["leadMS"]),
                r["coldSubmissionsDiscarded"],
                r["misses"],
                "Yes" if r["interrupted"] else "No",
                *columns(r["times"], 2),
            ]
        )
    interruptions = sum(r["interrupted"] for r in trials.values())
    misses = sum(r["misses"] for r in trials.values())
    stats = data["after"]["I1-F11"]
    qualification = "passed" if data["eligible"] else "failed"
    misses_table = [
        [
            names[key],
            d["event"],
            d["frame"],
            d["replacement"],
            d["nextFrame"],
            fmt(d["decodeMS"], 3),
            fmt(d["submitMS"], 3),
        ]
        for key, items in data["superseded"].items()
        for d in items
    ]
    ms = data["after"]
    ref = result["lastBuild"]["all"]["paths"]
    return [
        "### First picture before mock control",
        "A separate lab option waits up to two seconds for a real F11 before granting mock control. A timeout fails the run. The worker checks for the first callback before the timed sequence. No polling occurs in the renderer. All startup callbacks remain in the trace. The original test still starts on the grant without a presentation barrier. This diagnostic uses the same three scrolling runs interleaved with paced and change-driven controls. It is excluded from all cold-start summaries.",
        table(
            [
                "Run",
                "First F1 → F11 ms",
                "F11 → first I1 ms",
                "Cold discards",
                "Missed",
                "Interrupted",
                "Median ms",
                "p95",
                "p99",
            ],
            rows,
        ),
        f"**{interruptions}/5 interrupted**, {misses} missing out of 5,005. The strict presentation check {qualification}. Across the three scrolling trials, {stats['n']:,} matched responses measured **{' / '.join(columns(stats, 2))} ms** at median / p95 / p99. Measuring after a visible frame separates startup from interactive use. It does not remove the first-picture delay.",
        *[
            f"Scrolling {label.upper()} also failed the GPU check. Both in-flight slots were occupied when frame {events[0]['frame']} arrived. The pump returned that frame to the mailbox twice, {' and '.join(fmt(e['beforeMS']) for e in events)} ms before the first I1. A newer decoded frame superseded it. This is recorded backpressure with no missing scrolling input or drawable timeout."
            for label, events in data["pressure"].items()
        ],
        "For the missing markers below, F9 had decoded the expected marker but the next F10 used a newer one that later reached F11. Both time differences start at the skipped marker’s last F9. The paced control waits for a display tick and samples only the latest available frame. The code retains no stale queue to replay these responses.",
        table(
            [
                "Run",
                "Marker",
                "Frame",
                "Replacement marker",
                "Next submitted frame",
                "Next F9 ms",
                "Next F10 ms",
            ],
            misses_table,
        ),
        "The following intervals explain differences between the two scrolling populations. The startup wait ends before I1. The sets ran at different times. This comparison cannot attribute a change in the later stages to that wait.",
        table(
            ["Stage", "Original start p50", "p95", "After picture p50", "p95"],
            [
                [k, fmt(ref[k]["median"]), fmt(ref[k]["p95"]), fmt(ms[k]["median"]), fmt(ms[k]["p95"])]
                for k in ("I4-F1", "F3-F4", "F5-F7", "F8-F9", "I1-F10", "F10-F11", "I1-F11")
            ],
        ),
    ]


def report(result, matrix):
    verify(result, matrix)
    previous, after = result["before"], result["pooled"]["visible"]["paths"]
    base, now = previous["I1-F11"], after["I1-F11"]
    trials = result["runs"]
    stage_population = result["lastBuild"]["all"] if "lastBuild" in result else result["pooled"]["visible"]
    stage_paths = stage_population["paths"]
    costs = stage_population["costs"]
    all_scrolling = result["pooled"]["all"]["paths"]["I1-F11"]
    repeat = result["repeat"]["runs"]
    names = {
        "a": "Scrolling A",
        "b": "Scrolling B",
        "c": "Scrolling C",
        "paced": "CADisplayLink control",
        "change": "Update on input",
    }
    delta = 100 * (1 - now["median"] / base["median"])
    overhead = 100 * (1 - now["p95"] / base["p95"])
    labels = dict(
        zip(
            PRIMARY,
            [
                "Prepare input",
                "QUIC input",
                "Validate and apply to mock",
                "Next 60 Hz source sample",
                "Generate NV12 frame",
                "Hand off to encoder",
                "Hardware H.264 encode",
                "Prepare access unit",
                "QUIC video, end to end",
                "Unpack",
                "Hardware decode",
                "Select, acquire, submit",
                "Drawable reported visible",
            ],
        )
    )
    labels.update(
        {
            "F5-F6": "Sender completion¹",
            "F6-F7": "Signed receive remainder¹",
            "I1-F9": "Input to decode",
            "I1-F10": "Input to submission",
            "F10-gpuDone": "Submission to GPU finish²",
            "gpuDone-F11": "GPU finish to display²",
            "I1-F11": "**Input to reported display**",
        }
    )
    order = (
        PRIMARY[:9]
        + ["F5-F6", "F6-F7"]
        + PRIMARY[9:]
        + ["F10-gpuDone", "gpuDone-F11", "I1-F9", "I1-F10", "I1-F11"]
    )
    rows = []
    for k in order:
        label = k.replace("gpuDone", "GPU").replace("-", " → ")
        rows.append(
            [
                label,
                labels[k],
                *columns(previous.get(k)),
                *columns(stage_paths[k]),
                fmt(stage_paths[k]["minimum"], 4),
                fmt(stage_paths[k]["p01"], 4),
            ]
        )
    results = []
    final = result["final"]
    groups = [("Initial", trials), ("Repeat", repeat), ("Final", final["runs"])]
    aggregate = []
    for (label, group), batch in zip(groups, [result, result["repeat"], final]):
        aggregate.append(
            [
                label,
                sum(i["interrupted"] for i in group.values()),
                sum(i["misses"] for i in group.values()),
                *columns(batch["after"]["I1-F11"], 2),
                *columns(batch["after"]["F3-F4"], 2)[:2],
                *columns(batch["after"]["F10-F11"], 2)[:2],
            ]
        )
    watchdogs = sum(g["paced"]["fallback"] for _, g in groups)
    total, invalid, cold, late, matched, occluded = 0, 0, 0, 0, 0, []
    for label, group in groups:
        for k in VISIBLE:
            t = group[k]
            total += t["events"]
            matched += t["times"]["n"]
            invalid += t["interrupted"]
            cold += t["coldSubmissionsDiscarded"]
            late += t["coldSubmissionsDiscarded"] - t["preInputDiscards"]
            if t["hidden"]:
                occluded.append(
                    f"{label} {names[k]} recorded {fmt(t['hiddenMS'])} ms hidden during {t['settings']['spaceChanges']} Space change{'s' if t['settings']['spaceChanges'] != 1 else ''} and missed {t['misses']} of {t['events']:,} markers."
                )
            results.append(
                [
                    label + " · " + names[k],
                    f"{t['complete']:,}/{t['events']:,}",
                    *columns(t["times"], 2),
                    fmt(t["fps"]),
                    t["misses"],
                    len(t["gaps"]),
                    fmt(t["tail"]),
                    t["coldSubmissionsDiscarded"],
                    t["hidden"],
                ]
            )
    target = (
        "Both targets passed."
        if meets_target(now)
        else " ".join(
            f"The {name} passed the {limit} ms goal."
            if now[name] <= limit
            else f"The {name} exceeded {limit} ms by {fmt(now[name] - limit)} ms."
            for name, limit in [("median", 22), ("p95", 28)]
        )
    )
    section = [
        "## Latency audit · before and after",
        *all_runs(result),
        f"**{fmt(base['median'])} → {fmt(now['median'])} ms median** ({fmt(delta, 1)}% lower) and **{fmt(base['p95'])} → {fmt(now['p95'])} ms p95** ({fmt(overhead, 1)}% lower). {target} The largest change was F10 → F11, from {fmt(previous['F10-F11']['median'])} to {fmt(after['F10-F11']['median'])} ms median. The initial set had 0/5 interrupted trials, the first clean rebuild had {aggregate[1][1]}/5 and the final build had {aggregate[2][1]}/5. One input was missed during a Space change. There were zero drawable timeouts and zero gaps of at least 100 ms in these sets.",
        f"The original reference is one 1,001-event run. Each of the three sets interleaved three scrolling trials with a paced control and a change-driven control. The interleaved comparison includes every complete scrolling run without an interruption in those sets ({now['n']:,} events). Including all nine of those scrolling runs regardless of visibility ({all_scrolling['n']:,} matched responses from 9,009 inputs) gives **{fmt(all_scrolling['median'])} / {fmt(all_scrolling['p95'])} / {fmt(all_scrolling['p99'])} ms** at p50 / p95 / p99. Neither target holds consistently across runs.",
        "The next table includes every scrolling response in each set, even on an occlusion. It counts interruptions and misses over all five trials per set. The repeat used a clean build with terminal mailbox closure. The final build also spaces retries for a discarded static frame and rejects errors from dismissed sessions. Both changes leave the normal immediate submission path intact.",
        table(
            [
                "Set",
                "Interrupted of 5",
                "Missed of 5,005",
                "Scrolling median ms",
                "p95",
                "p99",
                "Encode median",
                "p95",
                "F10 → F11 median",
                "p95",
            ],
            aggregate,
        ),
        "The comparison uses 1920 × 1080 continuous synthetic scrolling at 60 Hz, 420v, H.264 RealTime at a 15 Mb/s ceiling, a mock input injector, authenticated loopback QUIC and a 480 × 270 pt Mac Metal surface. The lab waits for the exact previous decoded marker and then waits 3–15 ms before the next input in both versions. It follows each I1 to the first matching [drawable presentation time](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime). A command submission, GPU completion or unrelated later frame cannot collect credit. These results omit live desktop capture, Wi-Fi, a phone and optical response.",
        table(
            [
                "Workload",
                "Matched",
                "Median ms",
                "p95",
                "p99",
                "Unique fps",
                "Missed",
                "Gaps ≥100 ms",
                "Tail ms",
                "Cold discards",
                "Hidden",
            ],
            results,
        ),
        f"Across {len(results)} trials, {matched:,} of {total:,} inputs reached F11. {invalid} of {len(results)} trials failed the interruption check. "
        + " ".join(occluded),
        f"Metal discarded {cold} drawables submitted before their trial’s first input. Of those callbacks, {late} arrived after I1."
        f" Each zero-time callback remains a category 2 error and never becomes F11. No input-bearing submission was discarded by Metal. A skipped mailbox frame is counted separately. No GPU admission was refused. The paced controls recorded {watchdogs} watchdog wake-ups in total.",
        "### Space changes during the full trials",
        "The verifier rejects the entire run on any occlusion. On return, the renderer selected the latest decoded frame in all three cases. In the 41.55 ms interval, marker 355 reached F9 on frame 596 while the panel was hidden. Frame 597 already carried 356 by the time it returned. Returning to 596 would have displayed stale input. The lost response is absent from the percentiles and remains in the miss count.",
        table(
            [
                "Trial",
                "Hidden ms",
                "F9 while hidden",
                "Marker missed",
                "Newest F9",
                "First F10",
                "Resume F10 ms",
                "Resume F11 ms",
            ],
            [
                [
                    trial,
                    fmt(span["hiddenMS"]),
                    ", ".join(str(x) for x in span["frames"]),
                    ", ".join(str(x["event"]) for x in span["unmatched"]) or "—",
                    span["newest"],
                    span["resumed"],
                    fmt(span["submitMS"], 3),
                    fmt(span["shownMS"], 3),
                ]
                for trial in ("repeat-a", "final-b")
                for span in result["coverage"][trial]
            ],
        ),
        "### Matched stages in milliseconds",
        f"Each row follows the same complete response paths in its column, using one host clock. The first columns show the original trial and the next three use {stage_paths['I1-F11']['n']:,} matched events across the six scrolling attempts on the final renderer. All post-endurance responses are included. The last two columns give the lowest observed value and the first percentile under the new settings. They describe this machine and workload. An absolute platform limit cannot be inferred from a finite sample.",
        table(
            [
                "Interval",
                "Operation",
                "Before p50",
                "p95",
                "p99",
                "After p50",
                "p95",
                "p99",
                "After min",
                "After p01",
            ],
            rows,
        ),
        "¹ F5 → F6 measures the sender’s content-processed callback. F6 can occur after reception, so the F6 → F7 difference is signed. F5 → F7 already covers both. Only this whole interval is included in the path sum. ² [GPU end time](https://developer.apple.com/documentation/metal/mtlcommandbuffer/gpuendtime) splits F10 → F11. It was unavailable in the historical traces. The path means reconcile exactly before rounding. Percentiles cannot be added.",
        "### What still costs time",
        f"Of {costs['over28']} responses over 28 ms, {costs['overAtF10']} were already late at submission and {costs['overAtGPU']} by GPU completion. The other {costs['over28'] - costs['overAtGPU']} crossed the deadline between GPU completion and F11. The observed GPU-finish endpoint was {fmt(costs['preGPUFinish']['median'])} ms median and {fmt(costs['preGPUFinish']['p95'])} ms p95. It sets a lower bound if only the final display wait can change. The waiting time after GPU completion includes compositor scheduling and display timing. These clocks cannot resolve panel scanout or the precise reason for an individual missed refresh.",
        table(
            ["Per-event subtraction, other intervals held fixed", "Median ms", "p95", "p99"],
            [
                [name, *columns(costs[key], 2)]
                for key, name in [
                    ("preGPUFinish", "Remove GPU finish → display"),
                    ("noPhase", "Remove the source phase"),
                    ("noEncode", "Remove encode"),
                    ("noTransport", "Remove both QUIC intervals"),
                ]
            ],
        ),
        "These four calculations subtract a measured interval separately from every response and recompute the percentiles. They estimate sensitivity to each interval. The original recordings supply all timings. Even free transport would miss the p95 goal. The motion workload has one 16.67 ms source timer. Its sample time and marker are captured under one lock. The generator now copies the fixed header and the two wrapped body spans directly into the pooled NV12 buffer when strides allow. The live capture hands its original CVPixelBuffer to the encoder. There is no extra capture timer or full-frame staging image.",
        f"The separate change-driven test coalesces changes on one timer with a 60 Hz ceiling. It reached {fmt(trials['change']['times']['median'])}/{fmt(trials['change']['times']['p95'])} ms median/p95 at {fmt(trials['change']['fps'])} fps. This models an otherwise idle desktop. It cannot replace the 60 Hz motion comparison.",
    ]
    section.extend(diagnostics(result))
    section.extend(additional_probes(result))
    section.extend(encoder_options(result))
    section.extend(release_matrix(result, matrix))
    section.extend(reliability(result))
    return "\n\n".join(section)


def diagnostics(result):
    runs, dev = result["runs"], result["experiments"]
    active = [
        group[k]
        for group in (runs, result["repeat"]["runs"], result["final"]["runs"])
        for k in COMPARISON
        if not group[k]["interrupted"]
    ]
    selected = result["pooled"]["visible"]["paths"]
    cases = []
    for name, label in [
        ("3sync", "3 drawables, sync"),
        ("2sync", "2 drawables, sync"),
        ("2async", "2 drawables, sync off"),
        ("3async", "3 drawables, sync off"),
    ]:
        cases.append((dev.get("recheck-layers-" + name, dev["m" + name]), label))
    cases.extend(
        [
            (dev[key], label)
            for key, label in [
                ("mlink2", "CAMetalDisplayLink, 2, sync"),
                ("mlink2off", "CAMetalDisplayLink, 2, sync off"),
                ("mlink-pump", "Immediate control for Metal link"),
                ("refresh-a", "Immediate with maximum refresh hint"),
                ("refresh-b", "Adjacent no-hint control"),
                ("long-speed", "Encoder speed priority"),
            ]
        ]
    )

    def condition(t):
        if t["interrupted"]:
            return "Interrupted"
        return "HW confirmed" if direct_hardware(t["settings"]) else "HW unconfirmed"

    candidates = []
    for k in ["base", "delay", "ll", "ll-delay", "speed", "all"]:
        t = dev.get("recheck-encoder-" + k, dev["enc-" + k])
        s = t["settings"]["encoder"]
        candidates.append(
            [
                k,
                "Yes" if s["lowLatencyRequested"] else "No",
                s.get("speedSetStatus", "—"),
                s.get("delaySetStatus", "—"),
                s.get("maxDelay", "—"),
                *columns(t["encode"]),
                condition(t),
            ]
        )
    return [
        "### Renderer and encoder controls",
        "The selected Mac path draws immediately on a serial queue using two drawables, with [transaction presentation](https://developer.apple.com/documentation/quartzcore/cametallayer/presentswithtransaction) disabled. **VSync** is off initially. Turn it on if you see [tearing](https://developer.apple.com/documentation/quartzcore/cametallayer/displaysyncenabled). The iPhone keeps platform synchronization and three drawables. Its separate physical results include an active ProMotion refresh request. The comparison controls use the same decoded frames, shader and Metal timestamps. Short probes are sensitive to display phase and machine load.",
        table(
            ["Window probe", "Events", "I1 → F11 p50", "p95", "F9 → F10 p50", "F10 → F11 p50", "Status"],
            [
                [
                    label,
                    t["events"],
                    *columns(t["times"], 2)[:2],
                    fmt(t["submit"]["median"], 3),
                    fmt(t["display"]["median"]),
                    condition(t),
                ]
                for t, label in cases
            ],
        ),
        f"All {len(active)} uninterrupted scrolling trials confirmed two drawables, sync off and no transaction wait. The longest of their p95 drawable acquisition times was {fmt(max(r['draw']['p95'] for r in active), 3)} ms. The optional maximum-rate diagnostic averaged {fmt(dev['refresh-a']['settings']['refreshHz'], 1)} callbacks/s. The measured control and [CAMetalDisplayLink at one frame of requested latency](https://developer.apple.com/documentation/quartzcore/cametaldisplaylink/preferredframelatency) gave no reason to make a display tick a prerequisite for presenting a decoded frame.",
        "The selected sessions reported **UsingHardwareAcceleratedVideoEncoder = true**, hardware decode, **RealTime = true**, **AllowFrameReordering = false** and **MaxFrameDelayCount = 0**. The readback is from the same live session after the serial worker drains. The hardware requirement is set at session creation. The 12 ms callback fallback called CompleteFrames "
        + ", ".join(str(t["settings"]["encoder"]["completedForTimeout"]) for t in active)
        + " times in the eligible scrolling trials in table order. Each encoder accepts a single in-flight sample. It can deliver before the next submission, so a pending look-ahead frame is unnecessary.",
        table(
            [
                "H.264 probe",
                "Low-latency RC",
                "Speed set status",
                "Delay set status",
                "Delay readback",
                "Encode p50",
                "p95",
                "p99",
                "Status",
            ],
            candidates,
        ),
        "Status 0 means accepted, −12900 means the setter was unsupported, and — means unrequested or unavailable. A readback of zero is distinct from a successful write. The ordinary encoder already reported zero [maximum frame delay](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_maxframedelaycount). Sessions created with [low-latency rate control](https://developer.apple.com/documentation/videotoolbox/kvtvideoencoderspecification_enablelowlatencyratecontrol) did not return the direct hardware flag here. Those probes remain diagnostic. Speed priority gave no repeatable overall win. The default stays H.264 RealTime without optional hints.",
        f"**Transport.** The measured input and video median transit intervals were {fmt(selected['I2-I3']['median'], 3)} and {fmt(selected['F5-F7']['median'], 3)} ms. Both include framing and dispatch. The [UDP-based QUIC stream](https://www.rfc-editor.org/rfc/rfc9000.html) has no TCP Nagle switch. It can still experience [pacing](https://www.rfc-editor.org/rfc/rfc9002.html#name-pacing) and ordered delivery stalls. The app schedules the first waiting packet immediately, reads from one byte up to 64 KiB per callback and uses 8 MiB initial stream and connection windows. Its largest encoded unit was {max(r['largestPayload'] for r in active):,} bytes and peak unacknowledged depth was {max(r['peakPending'] for r in active)}. Loopback supplied no evidence of a systematic multi-millisecond batching delay. The reliable transport and input ordering stay intact.",
    ]


def encoder_options(result):
    if not result.get("codecProbes"):
        return []
    modes = ("default", "cavlc", "one", "both")
    names = dict(default="Default", cavlc="CAVLC", one="One reference", both="Both")
    rows = []
    for index, sequence in enumerate([modes, modes[::-1]]):
        for mode in sequence:
            r = result["codecProbes"][f"{index}-{mode}"]
            setting = r["setting"]
            rows.append(
                [
                    index + 1,
                    names[mode],
                    setting.get("studyEntropyStatus", "—"),
                    setting.get("studyReferenceStatus", "—"),
                    {1: "CAVLC", 2: "CABAC"}[setting["entropyCode"]],
                    fmt(r["encode"]["median"], 3),
                    fmt(r["encode"]["p95"], 3),
                    fmt(r["received"]["median"]),
                    fmt(r["received"]["p95"]),
                ]
            )
    items = [
        "### H.264 coding and reference frames",
        "A second isolated copy of the lab varied [H.264 entropy coding](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_h264entropymode) and [the reference count](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_referencebuffercount) before encoder preparation. Each row followed 251 inputs through hardware encode, authenticated loopback, hardware-required decode and marker recovery. The second pass reversed the first. A status of 0 means accepted. A dash means the setting was left alone. This encoder returned −12900 on every request for one reference frame. It identified CABAC as the default and returned CAVLC when requested.",
        table(
            [
                "Pass",
                "Request",
                "Entropy status",
                "Reference status",
                "Readback",
                "Encode median",
                "p95",
                "I1 → F9 median",
                "p95",
            ],
            rows,
        ),
    ]
    if result.get("codecWindows"):
        rows = []
        for label, doc in sorted(result["codecWindows"].items()):
            trial = doc["result"]
            rows.append(
                [
                    int(label[0]) + 1,
                    "CAVLC" if label.endswith("cavlc") else "CABAC",
                    fmt(trial["encode"]["median"]),
                    fmt(trial["encode"]["p95"]),
                    fmt(trial["display"]["median"]),
                    *columns(trial["times"], 2),
                    trial["misses"],
                    "Yes" if trial["interrupted"] else "No",
                ]
            )
        items.extend(
            [
                "CAVLC reduced the median encoding time in both headless passes. The next four on-screen runs kept the original 60 Hz source, 15 Mb/s ceiling, 1,001 events, two drawables and immediate presentation. They are separate from the main comparison.",
                table(
                    [
                        "Order",
                        "Readback",
                        "Encode median",
                        "p95",
                        "F10 → F11 median",
                        "I1 → F11 median",
                        "p95",
                        "p99",
                        "Missed",
                        "Interrupted",
                    ],
                    rows,
                ),
            ]
        )
        for label, doc in sorted(result["codecWindows"].items()):
            for span in doc.get("coverage", []):
                items.append(
                    f"Run {1 + int(label[0])} logged a {fmt(span['hiddenMS'])} ms Space-change occlusion. The first F10 on return used frame {span['resumed']} against newest frame {span['newest']} and arrived after {fmt(span['submitMS'], 3)} ms. Its failure status remains separate from the other runs."
                )
    if result.get("codecQuality"):
        runs = result["codecQuality"]
        rows = []
        for a, b in zip(runs["default"], runs["cavlc"]):
            rows.append(
                [
                    a["target"],
                    fmt(a["actualMbps"]),
                    fmt(b["actualMbps"]),
                    fmt(a["psnr"]),
                    fmt(b["psnr"]),
                    fmt(a["ssim"], 5),
                    fmt(b["ssim"], 5),
                    fmt(a["edge"], 3),
                    fmt(b["edge"], 3),
                ]
            )
        items.extend(
            [
                "For quality, each condition used 30 warm-up and 180 measured frames on the reliable 1080p60 Metal path. Compare the actual payload rates at each requested level. Higher PSNR and SSIM and lower text-edge error are preferable. These draws were offscreen.",
                table(
                    [
                        "Mb/s",
                        "CABAC rate",
                        "CAVLC rate",
                        "CABAC dB",
                        "CAVLC dB",
                        "CABAC SSIM",
                        "CAVLC SSIM",
                        "CABAC edge",
                        "CAVLC edge",
                    ],
                    rows,
                ),
            ]
        )
        a, b = runs["default"][2], runs["cavlc"][2]
        overhead = 100 * (b["actualMbps"] / a["actualMbps"] - 1)
        items.append(
            f"Keep the hardware default. At the 15 Mb/s setting, CAVLC used {fmt(overhead)}% more payload ({fmt(b['actualMbps'])} versus {fmt(a['actualMbps'])} Mb/s) for nearly identical luma quality. The lower-rate samples lost quality. The two visible CAVLC p95 measurements straddled the controls and both exceeded 28 ms. No entropy or reference-count override ships in the apps."
        )
    return items


def release_matrix(result, reference):
    """Side-by-side software matrix from this pass and the unmodified historical evidence."""
    if "releaseMatrix" not in result:
        return []
    records = result["releaseMatrix"]

    def identifier(row):
        return row["profile"], row["target"], row["renderer"], row["path"]

    older = {identifier(r): r for r in reference["rows"]}
    comparison = []
    for row in records:
        if (row["target"], row["renderer"], row["path"]) != (15, "Metal", "reliable"):
            continue
        original = older[identifier(row)]
        comparison.append(
            [
                row["profile"],
                *columns(original["timings"]["F1-F10"], 2),
                *columns(row["timings"]["F1-F10"], 2),
                fmt(row["psnr"]),
                fmt(row["ssim"], 5),
                fmt(row["edge"], 3),
                row["hardwareEncode"],
            ]
        )
    summary = []
    for path in ("reliable", "deadline"):
        for renderer in ("Metal", "AVFoundation"):
            cases = [r for r in records if r["renderer"] == renderer and r["path"] == path]

            def total(key):
                return sum(r[key] for r in cases)

            rates = [r["uniqueFPS"] for r in cases]
            summary.append(
                [
                    renderer,
                    path,
                    len(cases),
                    total("submitted"),
                    total("frames"),
                    f"{fmt(min(rates))}–{fmt(max(rates))}",
                    total("expired"),
                    total("recovered"),
                ]
            )
    frames = sum(r["frames"] for r in records)
    warmup = sum(r["warmup"] for r in records)
    confirmed = sum(r["hardwareEncode"] == "true" for r in records)
    return [
        "### Full media matrix on the rebuilt lab",
        f"The current lab repeated all 100 cases, with {warmup:,} warm-up and {frames:,} measured source frames. Each profile ran at 6, 10, 15, 20 and 30 Mb/s with both renderers and both delivery policies. Metal used an offscreen texture. AVFoundation used immediate enqueue. F10 marks submission and these cells have no F11. The separate scrolling runs above measure actual drawable presentation.",
        table(
            [
                "Renderer",
                "Delivery",
                "Cases",
                "Submitted",
                "Source",
                "Submitted fps range",
                "Expired",
                "Recovered",
            ],
            summary,
        ),
        f"All 100 decoder sessions reported hardware. {confirmed} encoders confirmed hardware and {len(records) - confirmed} returned no hardware readback. Every encoder was created with the hardware requirement. E1 and E3 use RealTime H.264 and HEVC, respectively. E2 and E4 request low-latency rate control for those codecs. E5 converts to BGRA before H.264 RealTime. Both policies include three intentional 24 ms holds per case. Reliable delivery sends the delayed unit. The 20 ms deadline drops it, skips the dependent frame and requests a fresh IDR. The apps use reliable delivery.",
        "The paired cells below use 15 Mb/s, reliable delivery and Metal. Values are F1 → F10 in milliseconds followed by the new quality samples. Each cell ran once on each build. Hardware scheduling and machine load can affect the differences.",
        table(
            [
                "Profile",
                "Before median",
                "p95",
                "p99",
                "Rebuilt median",
                "p95",
                "p99",
                "PSNR dB",
                "SSIM",
                "Edge error",
                "Encoder HW",
            ],
            comparison,
        ),
        "The [new quality and delivery CSV](Benchmarks/quality-audit.csv) and [new timing CSV](Benchmarks/stages-audit.csv) contain one row per case and one row per stage, respectively. The releaseMatrix array in the [audit measurements](Benchmarks/optimization.json) holds all original counters from this run. The earlier matrix and its CSVs are preserved below.",
    ]


def reliability(result):
    history, stress, experiments = result["history"], result["stress"], result["experiments"]
    paced = history["paced-interrupted"]
    initial = {k: v for k, v in experiments.items() if not k.startswith("recheck-")}
    bad = {k: v for k, v in initial.items() if v["interrupted"]}
    checks = {k: v for k, v in experiments.items() if k.startswith("recheck-")}
    followup = (
        f" A later control sweep recorded {sum(t['interrupted'] for t in checks.values())} interruptions in {len(checks)} probes."
        if checks
        else ""
    )
    probeNames = {
        "before": "Original",
        "after": "First fix",
        "recovery": "Animation disabled",
        "recheck": "Rebuilt panel",
        "final": "Final build",
    }
    tests = []
    for run in probeNames:
        if run not in stress:
            continue
        for name in ("pressure", "cover"):
            d = stress[run][name]
            tests.append(
                [
                    probeNames[run],
                    name,
                    fmt(d["duration"]),
                    d["decoded"],
                    d["sent"],
                    fmt(d["mainGap"]),
                    d["behind"],
                    fmt(d["submitMS"]),
                    fmt(d["shownMS"]),
                ]
            )
    endurance = []
    for idx, samples in enumerate(result["endurance"]):
        last = samples[-1]
        memory = [x["rssBytes"] / 1048576 for x in samples]
        endurance.append(
            [
                idx + 1,
                fmt(last["seconds"], 1),
                f"{last['rendered']:,}",
                fmt((last["rendered"] - 1) / last["seconds"], 3),
                last["peakPending"],
                last["errors"],
                last["freezes"],
                fmt(last["maxGapMS"]),
                fmt(min(memory), 1) + "–" + fmt(max(memory), 1),
            ]
        )
    return [
        "### Interrupted trials and recovery",
        f"The original paced trial kept decoding through frame {paced['F9']['frame']} at {fmt(paced['F9']['ms'])} ms, but its last submission was frame {paced['F10']['frame']} at {fmt(paced['F10']['ms'])} ms. Its last valid F11 was frame {paced['F11']['frame']}. The next drawable returned a zero presentation time {fmt(paced['zeroTime'][-1]['afterSubmit'])} ms after submission. This left {fmt(paced['tail'])} ms of decoded output without presentation and {paced['misses']} unmatched markers. The stall is localized downstream of decode. That recording lacked visibility and drawable-wait instrumentation, so the initiating cause cannot be reconstructed uniquely.",
        "Both later interrupted traces recorded AppKit occlusion, including a comparable 898 ms invalid drawable callback. One lost 265 markers, the other 70. A covered surface can legitimately stop displaying. The old renderer also took a frame out of the mailbox **before** a blocking [nextDrawable()](https://developer.apple.com/documentation/quartzcore/cametallayer/nextdrawable()) call on the main thread. The controlled hold below reproduced that separate failure and measured exactly how stale its first submission was. There is no evidence of a texture-cache lifetime failure.",
        table(
            [
                "Renderer",
                "Intervention",
                "Held ms",
                "Decoded",
                "Submitted",
                "Main gap ms",
                "Frames behind",
                "Resume F10 ms",
                "Resume F11 ms",
            ],
            tests,
        ),
        "Pressure holds two of three drawables for about 240 ms. Cover orders out only the synthetic window for 1.25 s. The main-queue probe fires every 8 ms. Frames behind compares the first post-release F10 with the newest F9 at that instant. The two recovery columns measure from release to that submission and the first reported presentation of that or a newer frame. The first revised covered run continued submitting briefly until AppKit delivered its visibility change. These deliberately interrupted experiments are never latency samples.",
        "The Metal worker acquires the drawable while keeping the single waiting frame replaceable. It takes the newest frame only after acquisition, rechecks visibility and consumer identity, and checks for work again when disarming. Nil drawable and busy-GPU paths use bounded backoff. Only the latest unshown frame is retried. The final build spaces the two possible retries by 8 and 17 ms. A newer decoded frame bypasses the delay. A retried frame is attributed to the last F10 before its first valid F11 and the corresponding GPU timestamp. A missing display-link callback has a 36 ms fallback. Geometry changes invalidate the old subscriber. Stop closes the mailbox against late decodes. CVMetalTexture wrappers and their source pixel buffer live until GPU completion.",
        f"Before the final window configuration, {len(bad)} of {len(initial)} development probes were interrupted. The rejected probes were {', '.join('' + k + ' (' + str(t['misses']) + ' missed)' for k, t in sorted(bad.items()))}. Their visibility records and metrics remain in [the audit data](Benchmarks/optimization.json).{followup} The final test uses a nonactivating floating panel at the lower left that can follow application sets and Spaces. It never exempts a hidden interval. All five initial trials reported zero occlusions. The rebuilt and final sets each failed the visibility check once. All three brief hidden intervals were followed by fresh submissions. No run in these three sequences showed a gap ≥100 ms. The actual viewer still pauses when hidden. No test guarantees that a future window will stay visible.",
        "### Repeat impairment and media checks",
        "All 20 short matrix cells ran with the rebuilt pipeline. Reliable cells submitted 60 of 60 source frames. Every deliberately expired unit in the deadline controls recovered. The ten 600-second virtual scenarios ran twice each. Both 1,200-frame hardware loopbacks with modeled loss decoded the final frame. Their queue accounting is included in the audit data. The longer original comparison and fault-model details appear below.",
        table(
            [
                "Protection",
                "Source",
                "Decoded",
                "Superseded",
                "Skipped",
                "Expired",
                "IDR repairs",
                "Peak queued",
                "Last ID",
            ],
            [
                [
                    "All units" if r["protected"] else "IDR only",
                    r["frames"],
                    r["decoded"],
                    r["rawSuperseded"],
                    r["skipped"],
                    r["stats"]["dropped"],
                    r["recoveries"],
                    r["stats"]["peakUnits"],
                    r["lastID"],
                ]
                for r in result["hardening"]["loss"]
            ],
        ),
        "### Post-change endurance",
        table(
            [
                "Run",
                "Seconds",
                "Offscreen renders",
                "fps",
                "Peak pending",
                "Errors",
                "Gaps ≥100 ms",
                "Max gap ms",
                "RSS MiB",
            ],
            endurance,
        ),
        "Each run used real-time 1080p60 generation, hardware encode and decode, authenticated loopback and a completed **offscreen** Metal draw. Queue depth and RSS are sampled every 30 s. Per-frame gap accounting is continuous. Offscreen endurance supplies no F11 or optical timing.",
        *post_soak(result),
        *after_picture(result),
        "### Repeat the checks",
        "Run from the repository root with the built-in display awake. Use a fresh output directory for each trial set. Raw traces stay local. The runner preserves a failed attempt and returns an error for interruptions. Keep the test window visible and avoid switching Spaces. The visible, scrolling and ready suites each write a qualification.json summary. Add `--check-goals` to make a missed 22/28 ms target return failure independently of the visibility check.",
        "~~~sh\npython3 Scripts/build-local.py NearviewLab\npython3 Scripts/latency.py visible .build/repeat/visible\npython3 Scripts/latency.py scrolling .build/repeat/scrolling\npython3 Scripts/latency.py ready .build/repeat/ready\npython3 Scripts/latency.py recovery .build/repeat/recovery\npython3 Scripts/latency.py layers .build/repeat/layers\npython3 Scripts/latency.py encoder .build/repeat/encoder\npython3 Scripts/analyze.py .build/repeat/visible/a/.build/presentation.jsonl\npython3 Scripts/verify-report.py\n~~~",
        "The [timing data](Benchmarks/optimization.json) preserve the trial sequences, the per-stage aggregates, discarded and interrupted trials, controls, and 30 s endurance checkpoints. The offline verifier compares the saved reference and rebuilds the report. On the original machine, `python3 Scripts/verify-report.py --local-traces` independently joins the seven primary traces, recomputes all displayed percentiles and verifies the new matrix against the original local data. [The aggregation script](Scripts/optimization.py) additionally needs the original local traces and audit directory to recompute the pooled percentiles. The raw traces are intentionally ignored by Git.",
        "## Original matrix and reference trials",
    ]


def additional_probes(result):
    study = result["schedule"]
    modes = [
        ("default", "Standard"),
        ("drain", "Call CompleteFrames on every encode"),
        ("rate60", "60 fps maximum hint"),
        ("rate120", "120 fps maximum hint"),
        ("look0", "Suggest zero look-ahead"),
        ("timers", "Timer precision request"),
        ("burst", "120 hint, drain and timer request"),
    ]
    rows = []
    for mode, label in modes:
        a, b = [study[f"{idx}-{mode}"] for idx in range(2)]
        rows.append(
            [
                label,
                *columns(a["encode"], 2)[:2],
                *columns(b["encode"], 2)[:2],
                fmt(a["input"]["p95"]),
                fmt(b["input"]["p95"]),
            ]
        )
    visible = []
    for label, t in sorted(study.items()):
        if t["visible"]:
            visible.append(
                [
                    "Drain" if t["mode"] == "drain" else "Standard",
                    *columns(t["encode"], 2)[:2],
                    fmt(t["input"]["p95"]),
                    *columns(t["display"], 2),
                ]
            )
    return [
        "### Does forcing encoder completion help?",
        "An isolated copy of the lab compared seven settings, then reversed their order. Each run followed 251 inputs to decode with the same 60 Hz source. The encoder columns include every encoded frame, even frames without a new input. All seven configurations required H.264 hardware. These exploratory runs are separate from the full presentation trials.",
        table(
            ["Change", "Encode median A", "p95 A", "Encode median B", "p95 B", "I1 → F9 p95 A", "p95 B"], rows
        ),
        "The [maximum real-time frame rate](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_maximumrealtimeframerate) hint set either 60 or 120. Both retained 60 as the expected rate and actual source cadence. The [zero look-ahead suggestion](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_suggestedlookaheadframecount) was accepted but had higher median encode latency in both passes. The [timer precision request](https://developer.apple.com/documentation/foundation/processinfo/activityoptions/latencycritical) used a process activity that allowed normal idle sleep. No system setting changed.",
        "Four additional 501-event window runs compared the usual 12 ms fallback with calling CompleteFrames immediately after every submission. In order, they yielded the following milliseconds.",
        table(["Mode", "Encode median", "p95", "I1 → F9 p95", "I1 → F11 median", "p95", "p99"], visible),
        "The last standard run beat both drain runs. The first standard run trailed both. This variation gives no consistent reason to force a drain or adopt extra power or rate hints in the apps.",
    ]

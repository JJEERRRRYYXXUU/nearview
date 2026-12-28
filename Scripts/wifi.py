#!/usr/bin/env python3
"""Audit two independent Nearview clocks and publish only closed, aggregate measurements."""

import argparse
import bisect
import itertools
import json
import math
import re
import statistics
from pathlib import Path

from analyze import analyze, parse_record, summary, unique_fields
from audit import audit

ROOT = Path(__file__).resolve().parents[1]
PROFILES = ("h264", "hevc")
STAGES = ("rtt", "encode", "network", "decode", "metal", "total")
STOP = ("transport", "timeout", "closed")


def check(ok, message):
    if not ok:
        raise ValueError(message)


def number(value, lo=0, hi=2**63 - 1):
    return type(value) is int and lo <= value <= hi


def closed(obj, fields, optional=""):
    required = set(fields.split())
    check(
        isinstance(obj, dict) and required <= obj.keys() <= required | set(optional.split()),
        "Unknown or missing operational fields",
    )


def read(path):
    return json.loads(path.read_text(), object_pairs_hook=unique_fields)


def audit_report(text, codec, phone=None):
    # Match the entire Markdown record, including field shapes and units.
    label = {"h264": r"H\.264", "hevc": "HEVC"}[codec]
    pattern = "\n".join(
        (
            r"# Nearview Session Report",
            rf"- iOS [0-9]{{1,2}} · {label} · 1920 × 1080 · 60 fps",
            r"- Hardware decode confirmed · Metal · platform synchronization",
            r"- Elapsed ms \d+ · RTT median µs \d+",
            r"- Decoded \d+ · GPU completed \d+ · presented \d+",
            r"- Mailbox replacements \d+ · thermal state [0-3]",
            r"- Invalid IDs 0 · order errors 0 · maximum patch error \d+",
            r"- Cleared and disconnected · (?:transport|timeout|closed)",
            "",
        )
    )
    check(len(text) < 1024 and re.fullmatch(pattern, text, flags=re.ASCII), "Unexpected report data")
    if phone is not None:
        clocks = sorted(row[2] for row in phone["clocks"])
        rtt = clocks[(len(clocks) - 1) // 2] // 1000
        expected = [
            f"RTT median µs {rtt}",
            f"Decoded {phone['decoded']} · GPU completed {phone['gpu']} · presented {phone['presented']}",
            f"Mailbox replacements {phone['mailboxDrops']} · thermal state {phone['thermal']}",
            f"maximum patch error {phone['patchMax']}",
            f"disconnected · {phone['stop']}",
        ]
        check(all(line.endswith(v) for line, v in zip(text.splitlines()[3:], expected)), "Report mismatch")


def transfer(item):
    closed(item, "reports sent resent packets")
    check(all(number(n) for n in item.values()), "Bad network counters")


def validate(host, phone):
    closed(
        host,
        "origin readback samples authenticated abrupt heldBefore heldAfter failedReleases pending drops transfer stop",
    )
    closed(
        host["readback"],
        "hardware hardwareProperty realTime reordering lowLatencyRequested completedForTimeout",
        "prioritizeSpeed delaySetStatus speedSetStatus maxDelay windowBytes",
    )
    for key, value in host["readback"].items():
        if key in (
            "prioritizeSpeed",
            "hardware",
            "hardwareProperty",
            "realTime",
            "reordering",
            "lowLatencyRequested",
        ):
            check(type(value) is bool, "Bad encoder flag")
        else:
            check(number(value, -(2**31)), "Bad encoder counter")
    check(
        host["authenticated"] is True
        and host["readback"]["hardwareProperty"] is True
        and host["readback"]["hardware"] is True
        and host["readback"]["realTime"] is True
        and host["readback"]["reordering"] is False,
        "Missing authenticated hardware encoder",
    )
    check(host["stop"] in STOP and type(host["abrupt"]) is bool, "Unexpected stop")
    check(
        all(number(host[k]) for k in "origin heldBefore heldAfter failedReleases pending drops".split()),
        "Bad host counter",
    )
    check(host["heldAfter"] == host["failedReleases"] == host["pending"] == 0, "Host did not drain")
    transfer(host["transfer"])
    for row in host["samples"]:
        closed(row, "ns rss pending thermal rate", "transfer")
        check(
            all(number(row[k]) for k in "ns rss pending thermal rate".split())
            and row["pending"] <= 3
            and row["thermal"] <= 3
            and row["rate"] in (2, 4, 6, 10, 15),
            "Bad host sample",
        )
        if "transfer" in row:
            transfer(row["transfer"])
    flags = "active cleared covered reconnected"
    counts = (
        "origin hardware decoded submitted gpu presented failures markers verified invalid orderErrors "
        "patchMax ceiling received rotations mailboxDrops thermal"
    )
    closed(phone, flags + " " + counts + " stop clocks memory", "displayUS gestures")
    check(
        all(type(phone[k]) is bool for k in flags.split()) and all(number(phone[k]) for k in counts.split()),
        "Bad phone scalar",
    )
    check(
        phone["hardware"] == 1 and phone["active"] and phone["cleared"] and phone["stop"] in STOP,
        "Phone hardware or cutoff unverified",
    )
    check(
        phone["invalid"] == phone["orderErrors"] == 0
        and phone["patchMax"] <= 16
        and phone["decoded"] == phone["verified"] > 0
        and phone["thermal"] <= 3,
        "Frame integrity failure",
    )
    check(
        phone["clocks"]
        and all(
            len(row) == 3
            and number(row[0])
            and number(row[1], -(2**63))
            and number(row[2], 1, 30_000_000_000)
            for row in phone["clocks"]
        ),
        "Invalid clock probes",
    )
    check(all(number(v, 1, 30_000_000) for v in phone.get("displayUS", [])), "Invalid display intervals")
    check(type(phone.get("gestures", False)) is bool, "Invalid gesture flag")
    for row in phone["memory"]:
        check(
            len(row) == 5 and all(number(x) for x in row) and row[1] > 0 and row[2] <= 3 and row[3] <= 1,
            "Bad memory or thermal sample",
        )


def records(path):
    with path.open() as f:
        return [parse_record(line) for line in f]


def frames(rows, stage):
    return {r["frame"]: r["ns"] for r in rows if r["stage"] == stage}


def longest(ids, complete):
    """Count a streak only if every single source ID decoded and finished on Metal."""
    run = best = previous = 0
    for fid in ids:
        check(fid > previous, "Out-of-order frame")
        run = (run + 1 if fid == previous + 1 else 1) if fid in complete else 0
        previous, best = fid, max(run, best)
    return best


def timing(host, phone, tx, rx, samples=None):
    # For a ClockSample, offset = host minus phone. Convert only the cross-machine
    # interval. All local times and I1 to F11 remain in their own original timebase.
    probes = phone["clocks"]
    check(all(b[0] > a[0] for a, b in zip(probes, probes[1:])), "Unordered probes")
    shifts = [(t, host["origin"] - phone["origin"] - offset, rtt) for t, offset, rtt in probes]
    sent = frames(tx, "F5")
    received = frames(rx, "F7")
    check(sent and received and received.keys() <= sent.keys(), "Missing sender timestamp")
    # One minimum-RTT echo per ten seconds minimizes queueing bias. Nearest
    # probe by phone time avoids interpolating high-RTT spikes or clock origins.
    anchors = [
        min(group, key=lambda p: p[2])
        for _, group in itertools.groupby(shifts, key=lambda p: p[0] // 10_000_000_000)
    ]
    path = []
    for fid, arrival in received.items():
        _, shift, _ = min(anchors, key=lambda p: abs(p[0] - arrival))
        path.append((arrival - sent[fid] - shift) / 1e6)

    def actions(rows, stage):
        return {r["event"]: r["ns"] for r in rows if r["stage"] == stage}

    outgoing = actions(rx, "I2")
    incoming = actions(tx, "I3")
    uplink = []
    for tag, tick in outgoing.items():
        _, shift, _ = min(anchors, key=lambda p: abs(p[0] - tick))
        if tag in incoming:
            uplink.append((incoming[tag] + shift - tick) / 1e6)
    ids = list(received)
    gaps = [(i, j) for i, j in zip(ids, ids[1:]) if received[j] - received[i] >= 100_000_000]
    ticks = sorted(r["ns"] for r in rx if r["stage"] == "displayInterval")
    callbacks = [
        bisect.bisect_right(ticks, received[j]) - bisect.bisect_left(ticks, received[i]) for i, j in gaps
    ]
    ends = [received[j] for _, j in gaps]
    if samples is not None:
        samples.setdefault("uplink", []).extend(uplink)
        samples.setdefault("rtt", []).extend(p[2] / 1e6 for p in shifts)
        samples.setdefault("network", []).extend(path)
    return {
        "rtt": summary(p[2] / 1e6 for p in shifts),
        "network": summary(path),
        "negativeEstimates": sum(v < 0 for v in path),
        "uplink": summary(uplink),
        "negativeUplink": sum(v < 0 for v in uplink),
        "arrivalGaps": len(gaps),
        "sentWithin25": sum(0 <= sent[j] - sent[i] <= 25_000_000 for i, j in gaps),
        "minGapTicks": min(callbacks, default=0),
        "gapSpacing": summary((b - a) / 1e9 for a, b in zip(ends, ends[1:])),
        "anchors": len(anchors),
        "halfRTT": summary(p[2] / 2e6 for p in anchors),
    }


def rate(times):
    check(len(times) > 1 and times[-1] > times[0], "Missing stream interval")
    return round((len(times) - 1) * 1e9 / (times[-1] - times[0]), 3)


def presentation(tx, rx):
    ids = [r["frame"] for r in rx if r["stage"] == "decoded"]
    gpu = frames(rx, "gpuDone")
    decoded = set(ids)
    submitted = frames(rx, "F10")
    arrivals = frames(rx, "F7")
    shown = {}
    for r in rx:
        if r["stage"] == "F11":
            fid = r["frame"]
            shown[fid] = min(shown.get(fid, r["ns"]), r["ns"])
    # Stop may land between F8 and decoder return. Only a single terminal frame
    # can be in flight, and no interior decode gap is accepted.
    check(
        list(arrivals)[: len(ids)] == ids and len(ids) == len(decoded) and 0 <= len(arrivals) - len(ids) <= 1,
        "Invalid decode sequence",
    )
    check(
        shown.keys() <= gpu.keys() <= submitted.keys() <= decoded,
        "Missing decode, submission or GPU completion",
    )
    ordered = sorted(shown, key=shown.get)
    check(ordered == sorted(ordered), "Presentation order")
    times = [shown[k] for k in ordered]
    gaps = [(b - a) / 1e6 for a, b in zip(times, times[1:])]
    source = list(frames(tx, "F1").values())
    check(len(source) >= len(arrivals) and len(source) >= len(times), "Invalid frame count")
    return {
        "sourceFPS": rate(source),
        "presentFPS": rate(times),
        "duration": round((times[-1] - times[0]) / 1e9, 3),
        "source": len(source),
        "encoded": len(frames(tx, "F4")),
        "decoded": len(ids),
        "uniqueGPU": len(gpu),
        "presented": len(times),
        "omitted": len(source) - len(times),
        "sourceStreak": longest(ids, gpu),
        "shownStreak": longest(ids, shown),
        "decodedStreak": max(
            (len(list(group)) for ok, group in itertools.groupby(ids, key=gpu.__contains__) if ok), default=0
        ),
        "gaps": summary(gaps),
        "freezes": sum(g >= 100 for g in gaps),
        "maxQueue": max(r["count"] for r in tx if r["stage"] == "queue"),
        "rates": sorted({r["count"] for r in tx if r["stage"] == "bitrate"}),
    }


def markers(tx, rx):
    events = {}
    for side in (tx, rx):
        for row in side:
            stage = row["stage"]
            if stage in ("I1", "I2", "I3", "I4"):
                check(row["event"] not in events.setdefault(stage, {}), "Duplicate marker")
                events[stage][row["event"]] = row["ns"]
    for key in ("I1", "I2", "I3", "I4"):
        check(list(events.get(key, {})) == list(range(1, 1025)), "Missing input or application")
    source = frames(tx, "F1")
    decoded = {}
    first = {}
    for row in rx:
        stage, event = row["stage"], row.get("event")
        if stage not in ("F9", "F10", "F11"):
            continue
        fid = row["frame"]
        if stage == "F9":
            decoded[fid] = event
            if event:
                check(
                    event in events["I4"] and source[fid] >= events["I4"][event],
                    "Marker preceded mock action",
                )
        else:
            check(fid in decoded and decoded[fid] == event, "Unverified display tag")
        if stage == "F11" and event:
            first[event] = min(first.get(event, (math.inf, 0)), (row["ns"], fid))
    times = []
    phases = []
    for event, (t, fid) in first.items():
        check(t >= events["I1"][event], "Marker preceded input")
        times.append((t - events["I1"][event]) / 1e6)
        phases.append((source[fid] - events["I4"][event]) / 1e6)
    return summary(times), summary(phases), phases


def memory(values):
    check(len(values) >= 120 and all(x > 0 for x in values), "Missing steady memory samples")

    def mib(window):
        return round(statistics.median(window) / (1024**2), 2)

    return {
        "first30": mib(values[:30]),
        "last30": mib(values[-30:]),
        "steady": mib(values[30:]),
        "peak": mib([max(values)]),
    }


def endurance(host, phone, frameset):
    readings = phone["memory"]
    check(
        frameset["duration"] >= 180 and len(readings) > 170 and readings[-1][0] - readings[0][0] >= 180e9,
        "Short endurance interval",
    )
    check(
        all(0 < b[0] - a[0] <= 3e9 and b[4] > a[4] for a, b in zip(readings, readings[1:])),
        "Missing checkpoint or no new presentation",
    )
    check(all(x["rss"] for x in host["samples"]), "Missing host memory readback")
    return {
        "hostMiB": memory([r["rss"] for r in host["samples"]]),
        "phoneMiB": memory([r[1] for r in readings]),
        "samples": len(readings),
        "thermal": [k for k, _ in itertools.groupby(r[2] for r in readings)],
        "hostThermal": [k for k, _ in itertools.groupby(r["thermal"] for r in host["samples"])],
        "peakMailboxSampled": max(r[3] for r in readings),
        "peakPendingSampled": max(r["pending"] for r in host["samples"]),
        "transfer": host["transfer"],
    }


def trial(folder, kind, codec, samples=None):
    host, phone = read(folder / "host.json"), read(folder / "phone.json")
    validate(host, phone)
    audit_report((folder / "report.md").read_text(), codec, phone)
    files = [folder / "host.jsonl", folder / "phone.jsonl"]
    rows = audit(files)
    mac, mobile = [analyze(f, samples=samples) for f in files]
    tx, rx = map(records, files)
    check(
        not mac["error_categories"] and not (mobile["error_categories"].keys() - {"2"}),
        "Capture, codec, renderer or GPU failure",
    )
    for name, key in (
        ("decoded", "decoded"),
        ("gpu", "gpuDone"),
        ("submitted", "F10"),
        ("presented", "F11"),
        ("failures", "failure"),
        ("markers", "I1"),
        ("received", "F7"),
    ):
        check(phone[name] == mobile["counts"][key], "Phone readback differs from trace")
    check(
        [(r["ns"], r["count"]) for r in rx if r["stage"] == "probe"]
        == [(t, rtt // 1000) for t, _, rtt in phone["clocks"]],
        "Clock readback mismatch",
    )
    ticks = [r["count"] / 1000 for r in rx if r["stage"] == "displayInterval"]
    info = presentation(tx, rx)
    check(
        info["maxQueue"] <= 3 and 0 < info["presented"] <= info["decoded"] and phone["ceiling"] == 120,
        "Bad admission or ceiling",
    )
    check(info["encoded"] <= info["source"] and len(frames(tx, "F1")) == mac["counts"]["F1"], "Bad source")
    discarded = [r for r in rx if r["stage"] == "failure"]
    first = next(i for i, v in enumerate(rx) if v["stage"] == "F11")
    data = {
        "traceRows": rows,
        **info,
        "encoder": host["readback"]["hardwareProperty"],
        "decoder": phone["hardware"] == 1,
        "patchMax": phone["patchMax"],
        "invalid": phone["invalid"],
        "orderErrors": phone["orderErrors"],
        "windowBytes": host["readback"].get("windowBytes"),
        "peakFrameBytes": max(r["count"] for r in tx if r["stage"] == "F4"),
        "payloadMbps": round(
            sum(r["count"] for r in tx if r["stage"] == "F4") * 8 / 1e6 / info["duration"], 3
        ),
        "hostDrops": host["drops"],
        "replaced": phone["mailboxDrops"],
        "thermalEnd": phone["thermal"],
        "discarded": len(discarded),
        "startupDiscards": sum(r["stage"] == "failure" for r in rx[:first]),
        "refreshes": mobile["counts"]["refresh"],
        "retries": mobile["counts"]["drawableRetry"],
        "displayLink": summary(ticks),
        "ceiling": phone["ceiling"],
        "cleared": phone["cleared"],
        "held": host["heldAfter"],
        "pending": host["pending"],
    }
    if kind in ("measure", "pilot", "endurance"):
        data.update(timing(host, phone, tx, rx, samples))
        data.update(
            encode=mac["ms"]["F3-F4"],
            decode=mobile["ms"]["F8-F9"],
            metal=mobile["ms"]["F10-F11"],
            render=mobile["ms"]["F9-F10"],
            gpu=mobile["ms"]["F10-gpuDone"],
            package=mac["ms"]["F4-F5"],
            processed=mac["ms"]["F5-F6"],
            parse=mobile["ms"]["F7-F8"],
            capture=mac["ms"]["F1-F2"],
            queue=mac["ms"]["F2-F3"],
        )
        check(data["negativeEstimates"] == 0, "Clock uncertainty crossed zero")
    if kind in ("measure", "pilot"):
        total, phase, phase_values = markers(tx, rx)
        check(
            total == mobile["input_to_presented_ms"]
            and total["n"] >= 1000
            and mobile["unmatched_present"] + total["n"] == 1024,
            "Marker replay differs",
        )
        if samples is not None:
            samples.setdefault("cadence", []).extend(ticks)
            samples.setdefault("phase", []).extend(phase_values)
        data.update(
            total=total,
            phase=phase,
            misses=mobile["unmatched_present"],
            budget={k: round(50 - total[k], 4) for k in ("median", "p95", "p99")},
        )
    elif kind == "check":
        check(phone["rotations"] == 4 and info["sourceStreak"] >= 500, "Missing physical rotation or streak")
        data["rotations"] = phone["rotations"]
    elif kind == "endurance":
        data.update(endurance(host, phone, info))
    elif kind == "gestures":
        check(phone.get("gestures") is True and not phone["markers"], "Gesture verification missing")
        data["gestures"] = True
    elif kind == "background":
        check(
            phone["covered"] and phone["cleared"] and phone["active"],
            "Missing privacy shield or clean resume",
        )
        data["covered"] = True
    elif kind == "stop":
        check(
            host["abrupt"]
            and host["heldBefore"] == 1
            and phone["reconnected"]
            and host["stop"] == "transport"
            and phone["markers"] == 1,
            "No abrupt stop with a held input",
        )
        data.update(heldBefore=host["heldBefore"], failedReleases=host["failedReleases"], reconnected=True)
    else:
        check(kind == "first", "Unknown trial")
    return data


SAMPLE_KEYS = {
    "total": "I1-F11",
    "rtt": "rtt",
    "network": "network",
    "phase": "phase",
    "prepare": "I1-I2",
    "uplink": "uplink",
    "apply": "I3-I4",
    "processed": "F5-F6",
    "encode": "F3-F4",
    "decode": "F8-F9",
    "metal": "F10-F11",
    "cadence": "cadence",
    "capture": "F1-F2",
    "queue": "F2-F3",
    "package": "F4-F5",
    "parse": "F7-F8",
    "render": "F9-F10",
    "gpu": "F10-gpuDone",
}


def pool(folders, codec):
    check(len(folders) == 2 and len(set(folders)) == 2, "Need two separate sessions")
    samples = {}
    trials = [trial(folder, "measure", codec, samples) for folder in folders]
    metrics = {k: summary(samples[s]) for k, s in SAMPLE_KEYS.items()}
    check(metrics["total"]["n"] == sum(t["total"]["n"] for t in trials), "Bad pooled response count")
    return {
        "trials": trials,
        **metrics,
        "budget": {k: round(50 - metrics["total"][k], 4) for k in ("median", "p95", "p99")},
        "misses": sum(r["misses"] for r in trials),
    }


def collect(path):
    selection = read(path)
    names = set()

    def folder(key, kind, codec="h264", phase="trial"):
        value = selection[key]
        check(
            re.fullmatch(rf"wifi-{codec}-{kind}-[0-9a-f]{{8}}", value), "Expected a local session directory"
        )
        if phase != "first":
            check(value not in names, "Reused session")
            names.add(value)
        return path.parent / value / phase

    data = {"permissions": read(ROOT / ".build/wifi/host-permissions.json")}
    for c in PROFILES:
        data[c] = {
            "pilot": trial(folder(c + "Pilot", "measure", c), "pilot", c),
            "check": trial(folder(c + "Check", "check", c), "check", c),
            "measured": pool([folder(c + n, "measure", c) for n in ("A", "B")], c),
        }
    data["h264"]["uncapped"] = trial(folder("uncapped", "measure"), "measure", "h264")
    data["hevc"]["uncapped"] = pool(
        [folder("hevcUncapped" + n, "measure", "hevc") for n in ("A", "B")], "hevc"
    )
    data["hevc"]["uncappedCheck"] = trial(folder("hevcUncappedCheck", "check", "hevc"), "check", "hevc")
    data["hevc"]["cappedProbe"] = trial(folder("hevcProbe", "measure", "hevc"), "measure", "hevc")
    for action in ("endurance", "stop", "background", "gestures"):
        data[action] = trial(folder(action, action), action, "h264")
    data["first"] = trial(folder("stop", "stop", phase="first"), "first", "h264")
    verify(data)
    return data


def sessions(data):
    """Each physical connection exactly once, including first connect before the stop test."""
    for c in PROFILES:
        group = data[c]
        yield group["pilot"]
        yield group["check"]
        yield from group["measured"]["trials"]
    yield data["h264"]["uncapped"]
    yield from data["hevc"]["uncapped"]["trials"]
    yield data["hevc"]["uncappedCheck"]
    yield data["hevc"]["cappedProbe"]
    for name in ("endurance", "background", "first", "stop", "gestures"):
        yield data[name]


def verify(data):
    closed(data, "h264 hevc endurance background first stop permissions gestures")
    closed(data["permissions"], "screen accessibility post")
    check(all(type(v) is bool for v in data["permissions"].values()), "Invalid permission report")

    def check_summary(group):
        closed(group, "n median p95 p99 max")
        values = [group[q] for q in ("median", "p95", "p99", "max")]
        check(
            number(group["n"], 1)
            and all(type(x) in (int, float) and math.isfinite(x) for x in values)
            and values == sorted(values),
            "Invalid distribution",
        )

    def validate_trial(row):
        closed(
            row,
            "traceRows sourceFPS presentFPS duration source encoded decoded uniqueGPU presented omitted sourceStreak "
            "shownStreak decodedStreak gaps freezes maxQueue rates encoder decoder patchMax invalid orderErrors "
            "windowBytes peakFrameBytes payloadMbps hostDrops replaced thermalEnd discarded startupDiscards refreshes "
            "retries displayLink ceiling cleared held pending",
            "encode network decode metal render gpu package processed parse capture queue rtt uplink negativeEstimates "
            "negativeUplink arrivalGaps sentWithin25 minGapTicks gapSpacing anchors halfRTT total phase misses budget rotations "
            "hostMiB phoneMiB samples thermal hostThermal peakMailboxSampled peakPendingSampled transfer "
            "gestures covered heldBefore failedReleases reconnected",
        )
        for key, value in row.items():
            if key in ("phoneMiB", "hostMiB"):
                closed(value, "first30 last30 steady peak")
                check(
                    all(type(v) in (int, float) and 0 < v <= value["peak"] for v in value.values()),
                    "Invalid RSS",
                )
            elif key in ("thermal", "hostThermal"):
                check(
                    isinstance(value, list) and value and all(number(v, 0, 3) for v in value),
                    "Invalid thermal states",
                )
            elif key == "rates":
                check(
                    isinstance(value, list) and value and all(v in (2, 4, 6, 10, 15) for v in value),
                    "Invalid rates",
                )
            elif key == "transfer":
                transfer(value)
            elif key == "budget":
                closed(value, "median p95 p99")
            elif isinstance(value, dict):
                check_summary(value)
            else:
                check(
                    value is None
                    or type(value) is bool
                    or (type(value) in (int, float) and math.isfinite(value) and value >= 0),
                    "Non-numeric aggregate",
                )
        check(
            row["decoder"] is True
            and row["encoder"] is True
            and row["cleared"] is True
            and row["invalid"] == row["orderErrors"] == row["held"] == row["pending"] == 0
            and row["patchMax"] <= 16
            and 0 <= row["maxQueue"] <= 3,
            "Unsafe or unverified run",
        )
        check(
            row["source"] >= row["encoded"] >= row["decoded"] >= row["uniqueGPU"] >= row["presented"] > 0
            and row["omitted"] == row["source"] - row["presented"]
            and row["gaps"]["n"] == row["presented"] - 1
            and row["shownStreak"] <= row["sourceStreak"] <= row["decodedStreak"] <= row["decoded"]
            and row["startupDiscards"] <= row["discarded"],
            "Frame reconciliation",
        )

    def validate_response(row, n):
        closed(row["budget"], "median p95 p99")
        check(
            number(row["misses"])
            and row["misses"] + row["total"]["n"] == n
            and row["total"]["n"] >= 1000
            and row["phase"]["n"] == row["total"]["n"],
            "Unmatched responses",
        )
        for field in STAGES:
            group = row[field]
            check_summary(group)
            check(0 < group["median"] and group["max"] < 30000, "Invalid percentiles")
        for q in ("median", "p95", "p99"):
            check(row["budget"][q] == round(50 - row["total"][q], 4), "Invalid optical budget")

    def validate_pool(m, window):
        closed(m, "trials budget misses " + " ".join(SAMPLE_KEYS))
        check(len(m["trials"]) == 2, "Missing repeat")
        validate_response(m, 2048)
        for row in m["trials"]:
            validate_response(row, 1024)
            check(
                row["displayLink"]
                and row["ceiling"] == 120
                and row["negativeEstimates"] == 0
                and row["windowBytes"] == window,
                "Unexpected cadence, clock or video settings",
            )
        for k in SAMPLE_KEYS:
            check_summary(m[k])
            if k in ("prepare", "uplink", "apply"):
                check(m[k]["n"] == 2048, "Incomplete input path")
            else:
                source = "displayLink" if k == "cadence" else k
                check(m[k]["n"] == sum(r[source]["n"] for r in m["trials"]), "Bad sample pool")
        check(m["misses"] == sum(t["misses"] for t in m["trials"]), "Bad unmatched count")

    for row in sessions(data):
        validate_trial(row)
    for codec in PROFILES:
        group = data[codec]
        extra = "uncappedCheck cappedProbe" if codec == "hevc" else ""
        closed(group, "check pilot measured uncapped " + extra)
        check(
            group["check"]["rotations"] == 4
            and group["check"]["sourceStreak"] >= 500
            and group["check"]["windowBytes"] == 375_000,
            "Incomplete orientation or decoder/GPU sequence",
        )
        validate_response(group["pilot"], 1024)
        validate_pool(group["measured"], 375_000)
    validate_response(data["h264"]["uncapped"], 1024)
    validate_response(data["hevc"]["cappedProbe"], 1024)
    validate_pool(data["hevc"]["uncapped"], None)
    soak = data["endurance"]
    check(
        soak["duration"] >= 180
        and soak["samples"] >= 170
        and soak["peakMailboxSampled"] <= 1
        and soak["peakPendingSampled"] <= 3
        and soak["transfer"]["reports"] > 0
        and soak["sentWithin25"] <= soak["arrivalGaps"]
        and soak["windowBytes"] == 375_000,
        "Incomplete endurance",
    )
    stop = data["stop"]
    check(
        data["background"]["covered"] is True
        and stop["reconnected"] is True
        and stop["heldBefore"] == 1
        and stop["failedReleases"] == 0,
        "Failed recovery",
    )
    check(data["gestures"]["gestures"] is True, "Missing pinch and drag")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--session", type=Path, help="One wifi-… result directory emitted by device.py")
    group.add_argument("--collect", type=Path, help="Local index of the complete physical run")
    args = parser.parse_args()
    if args.session:
        name = re.fullmatch(
            r"wifi-(h264|hevc)-(measure|check|endurance|background|stop|gestures)-[0-9a-f]{8}",
            args.session.name,
        )
        check(name, "Choose an isolated physical result directory")
        codec, kind = name.groups()
        data = trial(args.session / "trial", kind, codec)
        if kind == "stop":
            data["first"] = trial(args.session / "first", "first", codec)
    else:
        data = collect(args.collect)
    print(json.dumps(data, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()

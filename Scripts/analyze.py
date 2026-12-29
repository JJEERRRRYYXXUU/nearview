#!/usr/bin/env python3
"""Single-origin trace analysis. Never subtract host timestamps from client timestamps."""

import argparse
import collections
import json
import math
import pathlib

PATH_COUNTS = {
    "linkClass": (0, 1), "targetKbps": (1000, 30_000), "highRTT": (0, 1),
    "rttUS": (1, 30_000_000), "minRTTUS": (1, 30_000_000), "srttUS": (1, 30_000_000),
    "queueDelayUS": (0, 30_000_000), "jitterUS": (0, 30_000_000),
    "freshnessTotal": (0, 2**32 - 1), "wanBudget": (18_000, 210_000),
    "codedAttemptBytes": (5, 4 * 1024 * 1024),
}
PATH_EVENTS = {"freshnessDrop", "encoderSkipped", "refinementDeferred", "refinementSkipped", "recoveryRequested"}

STAGES = set(
    "I1 I2 I3 I4 F1 F2 F3 F4 F5 F6 F7 F8 F9 F10 F11 source captured idle duplicate encoded decoded presented dropped queue bitrate thermal failure refresh probe visible hidden gpuDone drawableWait drawableRetry gpuBusy displayFallback displayInterval "
    "audioCapture audioEncode audioReceive audioDecode audioDepth audioDrop audioUnavailable "
    "textSent textReceived videoActive videoIdle videoBytes videoEnd refined".split()
) | PATH_COUNTS.keys() | PATH_EVENTS


def unique_fields(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate trace field")
    return obj


# Each row has its own contract. E.g. a key code must never ride along as a
# count in an input record, and a thermal category can only be 0 through 3.
SHAPES = {
    **{stage: ({"count"}, set()) for stage in PATH_COUNTS},
    **{stage: (set(), set()) for stage in PATH_EVENTS},
    **{stage: ({"event"}, set()) for stage in ("I1", "I2", "I3", "I4")},
    **{
        stage: ({"frame"}, set())
        for stage in ("F1", "F2", "F3", "F5", "F6", "F7", "F8", "captured", "encoded", "decoded", "presented")
    },
    **{stage: ({"frame"}, {"event"}) for stage in ("F9", "F10", "F11")},
    **{stage: (set(), {"frame"}) for stage in ("source", "dropped")},
    **{
        stage: (set(), set())
        for stage in ("idle", "duplicate", "refresh", "visible", "hidden", "displayFallback")
    },
    **{stage: ({"count"}, set()) for stage in ("probe", "bitrate", "thermal", "displayInterval")},
    **{stage: ({"frame"}, set()) for stage in ("audioCapture", "audioEncode", "audioReceive", "audioDecode", "refined")},
    **{stage: (set(), set()) for stage in ("audioUnavailable", "videoActive", "videoIdle", "videoEnd")},
    **{stage: ({"count"}, set()) for stage in ("audioDepth", "audioDrop", "textSent", "textReceived", "videoBytes")},
    "F4": ({"frame"}, {"count"}),
    "drawableWait": ({"frame", "count"}, set()),
    **{stage: ({"frame"}, set()) for stage in ("drawableRetry", "gpuBusy", "gpuDone")},
    "queue": ({"frame", "count"}, set()),
    "failure": ({"count"}, {"frame"}),
}
COUNTS = {
    **PATH_COUNTS,
    "audioDepth": (0, 60),
    "audioDrop": (1, 65535),
    "textSent": (1, 4),
    "textReceived": (1, 4),
    "videoBytes": (5, 4 * 1024 * 1024),
    "F4": (5, 4 * 1024 * 1024),
    "queue": (0, 5),
    "probe": (0, 30_000_000),
    "displayInterval": (1, 30_000_000),
    "thermal": (0, 3),
    "bitrate": (1, 30),
    "failure": (1, 8),
    "drawableWait": (0, 60_000_000),
}


def parse_record(line):
    if len(line) > 256:
        raise ValueError("oversized trace record")
    obj = json.loads(line, object_pairs_hook=unique_fields)
    if not isinstance(obj, dict) or not isinstance(obj.get("stage"), str) or obj["stage"] not in SHAPES:
        raise ValueError("unexpected trace stage")
    stage = obj["stage"]
    required, optional = SHAPES[stage]
    fields = obj.keys() - {"stage", "ns"}
    if "ns" not in obj or not required <= fields <= required | optional:
        raise ValueError("unexpected fields for trace stage")
    if any(type(v) is not int or not 0 <= v < 2**64 for k, v in obj.items() if k != "stage"):
        raise ValueError("bad trace unit")
    if obj.get("event", 1) == 0 or not 0 < obj.get("frame", 1) < 2**63 - 1:
        raise ValueError("invalid trace identifier")
    if "count" in obj:
        lo, hi = COUNTS[stage]
        if stage == "wanBudget" and obj["count"] % 1200:
            raise ValueError("invalid rate window")
        if not lo <= obj["count"] <= hi:
            raise ValueError("invalid stage counter")
    return obj


def summary(values):
    values = sorted(values)
    if not values:
        return None

    def pct(p):
        return round(values[math.ceil(p * len(values)) - 1], 4)

    return {"n": len(values), "median": pct(0.5), "p95": pct(0.95), "p99": pct(0.99), "max": pct(1)}


def resolve_retries(stages, attempts):
    """Attribute a displayed frame to the last commit before its first visible timestamp."""
    for frame, commits in attempts["F10"].items():
        if len(commits) < 2 or frame not in stages["F11"]:
            continue
        shown = stages["F11"][frame]
        eligible = [t for t in commits if t <= shown]
        if not eligible:
            continue
        stamp = max(eligible)
        stages["F10"][frame] = stamp
        finishes = [t for t in attempts["gpuDone"][frame] if stamp <= t <= shown]
        if finishes:
            stages["gpuDone"][frame] = max(finishes)
        else:
            # A previous, discarded command's GPU time cannot stand in for a missing callback.
            stages["gpuDone"].pop(frame, None)


def correlated_path(stages, first_presentations, starts):
    """Attribute the exact frame of the first reported response on a shared clock."""
    labels = ["I1", "I2", "I3", "I4", "F1", "F2", "F3", "F4", "F5", "F7", "F8", "F9", "F10", "F11"]
    durations = collections.defaultdict(list)
    missing = 0
    reversed_time = 0
    for event in starts:
        if event not in first_presentations:
            missing += 1
            continue
        presented, frame = first_presentations[event]
        try:
            values = [stages[name][event if name.startswith("I") else frame] for name in labels[:-1]] + [
                presented
            ]
        except KeyError:
            missing += 1
            continue
        if not all(x <= y for x, y in zip(values, values[1:])):
            reversed_time += 1
            continue
        for i, (x, y) in enumerate(zip(values, values[1:])):
            durations[labels[i] + "-" + labels[i + 1]].append(y - x)
        durations["I1-F11"].append(values[-1] - values[0])
    return dict(
        complete=len(durations.get("I1-F11", [])),
        incomplete=missing,
        reversed_time=reversed_time,
        intervals={
            name: dict(**summary(values), mean=round(math.fsum(values) / len(values), 6))
            for name, values in durations.items()
        },
    )


def video_activity(records, end):
    """Account for coded access-unit bytes by interval on the host clock."""
    seconds = dict(active=0.0, idle=0.0)
    sizes = dict(active=0, idle=0)
    state = None
    since = 0
    intervals = []
    for t, stage, size in sorted(records + [(end, "videoEnd", 0)], key=lambda item: item[0]):
        if stage == "videoBytes":
            if state is not None:
                sizes[state] += size
            continue
        if state is not None:
            seconds[state] += (t - since) / 1000
            if state == "idle":
                intervals.append((since, t))
        state = {"videoActive": "active", "videoIdle": "idle", "videoEnd": None}[stage]
        since = t
    rates = {k: round(sizes[k] * 8 / seconds[k], 2) if seconds[k] > 0 else None for k in sizes}
    saving = None
    if rates["active"] and rates["idle"] is not None:
        saving = round(100 * (1 - rates["idle"] / rates["active"]), 3)
    return dict(
        seconds=seconds,
        bytes=sizes,
        bits_per_second=rates,
        saving_percent=saving,
        idle_intervals_ms=[[round(a, 4), round(b, 4)] for a, b in intervals],
    ), intervals


def active_gaps(timestamps, idle, threshold):
    """Only subtract documented idle time on this clock. Keep stalls on either side."""
    first = 0
    for a, b in zip(timestamps, timestamps[1:]):
        if b - a < threshold:
            continue
        while first < len(idle) and idle[first][1] <= a:
            first += 1
        i = first
        while i < len(idle) and idle[i][0] < b:
            start, end = idle[i]
            if start - a >= threshold:
                yield round(start - a, 4)
            a = max(a, end)
            i += 1
        if b - a >= threshold:
            yield round(b - a, 4)


def path_summary(readings, totals):
    """Read the last chronological sample, keep both endpoints' counts distinct."""
    def series(stage):
        return [value for _, value in sorted(readings.get(stage, ()), key=lambda pair: pair[0])]

    def last(stage):
        data = series(stage)
        return data[-1] if data else None

    def distribution(stage, scale=1):
        values = [x / scale for x in series(stage)]
        return dict(summary(values), latest=values[-1]) if values else None

    rates = series("targetKbps")
    high = last("highRTT")
    return dict(
        link={0: "LAN", 1: "WAN / Overlay"}.get(last("linkClass")),
        high_rtt_possible_relay=None if high is None else bool(high),
        rtt_ms=distribution("rttUS", 1000), minimum_rtt_ms=distribution("minRTTUS", 1000),
        srtt_ms=distribution("srttUS", 1000), jitter_ms=distribution("jitterUS", 1000),
        queue_delay_ms=distribution("queueDelayUS", 1000), target_kbps=distribution("targetKbps"),
        rate_cuts=sum(a > b for a, b in zip(rates, rates[1:])),
        rate_increases=sum(a < b for a, b in zip(rates, rates[1:])),
        local_freshness_drops=totals["freshnessDrop"], reported_freshness_total=last("freshnessTotal"),
        encoder_skips=totals["encoderSkipped"], deferred_refinements=totals["refinementDeferred"],
        skipped_refinements=totals["refinementSkipped"], recoveries=totals["recoveryRequested"],
        window_bytes=distribution("wanBudget"), attempted_bytes=distribution("codedAttemptBytes"),
        submitted_bytes=distribution("videoBytes"),
    )


def analyze(path, freeze_ms=100, require_media=False, samples=None):
    if not math.isfinite(freeze_ms) or freeze_ms <= 0:
        raise ValueError("freeze threshold must be positive and finite")
    stages = collections.defaultdict(dict)
    totals = collections.Counter()
    starts, ends, decoded = {}, {}, {}
    first_presentations = {}
    attempts = {key: collections.defaultdict(list) for key in ("F10", "gpuDone")}
    markers = {}
    errors = collections.Counter()
    waits, depths, activity = [], [], []
    readings = collections.defaultdict(list)
    buckets = collections.Counter()
    audio_drops = 0
    latest = 0
    with open(path) as trace:
        for line in trace:
            obj = parse_record(line)
            stage, t = obj["stage"], obj["ns"] / 1e6
            if stage.startswith("I"):
                stages[stage].setdefault(obj["event"], t)
            totals[stage] += 1
            latest = max(latest, t)
            if stage in PATH_COUNTS or stage == "videoBytes":
                readings[stage].append((obj["ns"], obj["count"]))
            if stage == "audioDepth":
                depths.append(obj["count"])
            if stage == "audioDrop":
                audio_drops += obj["count"]
            if stage in ("textSent", "textReceived"):
                buckets[str(obj["count"])] += 1
            if stage in ("videoActive", "videoIdle", "videoBytes", "videoEnd"):
                activity.append((t, stage, obj.get("count", 0)))
            if stage == "drawableWait":
                waits.append(obj["count"] / 1000)
            if stage == "failure":
                errors[str(obj.get("count", 0))] += 1
            if "frame" in obj:
                fid = obj["frame"]
                if stage in attempts:
                    attempts[stage][fid].append(t)
                if "event" in obj and markers.setdefault(fid, obj["event"]) != obj["event"]:
                    raise ValueError("conflicting event markers for a frame")
                if stage == "F11":
                    stages[stage][fid] = min(t, stages[stage].get(fid, math.inf))
                else:
                    stages[stage].setdefault(fid, t)
            if "event" in obj:
                e = obj["event"]
                if stage == "I1":
                    starts.setdefault(e, t)
                if stage == "F11":
                    if t < ends.get(e, math.inf):
                        ends[e] = t
                        if "frame" in obj:
                            first_presentations[e] = (t, obj["frame"])
                        else:
                            first_presentations.pop(e, None)
                if stage == "F9":
                    decoded[e] = min(decoded.get(e, math.inf), t)

    resolve_retries(stages, attempts)

    def delta(a, b, name=None):
        values = [b[k] - v for k, v in a.items() if k in b and b[k] >= v]
        if samples is not None and name is not None:
            samples.setdefault(name, []).extend(values)
        return summary(values)

    pairs = [
        ("audioCapture", "audioEncode"),
        ("audioReceive", "audioDecode"),
        ("I1", "I2"),
        ("I2", "I3"),
        ("I3", "I4"),
        ("F1", "F2"),
        ("F2", "F3"),
        ("F3", "F4"),
        ("F4", "F5"),
        ("F5", "F6"),
        ("F5", "F7"),
        ("F7", "F8"),
        ("F8", "F9"),
        ("F9", "F10"),
        ("F10", "F11"),
        ("F10", "gpuDone"),
        ("gpuDone", "F11"),
    ]
    times = {
        a + "-" + b: delta(stages[a], stages[b], a + "-" + b) for a, b in pairs if stages[a] and stages[b]
    }
    if require_media:
        expected = set(stages["source"])
        if not expected:
            raise ValueError("no source frames")
        for name in "source captured F1 F2 F3 F4 encoded F8 F9 decoded".split():
            if set(stages[name]) != expected or totals[name] != len(expected):
                raise ValueError("incomplete stage " + name)
        for i in expected:
            seq = [stages[s][i] for s in ["F1", "F2", "F3", "F4", "F8", "F9"]]
            if seq != sorted(seq):
                raise ValueError("nonmonotonic media stages")
    endpoint = "F11" if stages["F11"] else "F9"
    ts = sorted(stages[endpoint].values())
    extras = {}
    deliberate = []
    if PATH_EVENTS.intersection(totals) or PATH_COUNTS.keys() & totals.keys():
        extras["path"] = path_summary(readings, totals)
    if activity:
        video, deliberate = video_activity(activity, latest)
        video.update(refinements=totals["refined"], idle_entries=totals["videoIdle"])
        extras["video_activity"] = video
    if any(name.startswith("audio") for name in totals):
        extras["audio"] = dict(captured=totals["audioCapture"], encoded=totals["audioEncode"],
                               decoded=totals["audioDecode"], drops=audio_drops, depth_ms=summary(depths),
                               unavailable=bool(totals["audioUnavailable"]))
    if buckets:
        extras["clipboard"] = dict(sent=totals["textSent"], received=totals["textReceived"], size_buckets=buckets)
    gaps = list(active_gaps(ts, deliberate, freeze_ms))
    rate = round((len(ts) - 1) * 1000 / (ts[-1] - ts[0]), 3) if len(ts) > 1 and ts[-1] > ts[0] else None

    def misses(target):
        return sum(1 for key, t in starts.items() if target.get(key, -1) < t)

    return dict(
        **extras,
        **({"drawable_wait_ms": summary(waits)} if waits else {}),
        counts=totals,
        error_categories=errors,
        response_path=correlated_path(stages, first_presentations, starts),
        ms=times,
        input_to_decoded_ms=delta(starts, decoded),
        input_to_presented_ms=delta(starts, ends, "I1-F11"),
        unmatched_decode=misses(decoded),
        unmatched_present=misses(ends),
        rate_endpoint=endpoint,
        unique_fps=rate,
        tail_after_presentation_ms=round(max(0, max(stages["F9"].values()) - max(stages["F11"].values())), 4)
        if stages["F11"] and stages["F9"]
        else None,
        freeze_threshold_ms=freeze_ms,
        freeze_gaps_ms=gaps,
        freeze_total_ms=round(sum(gaps), 3),
    )


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("trace", nargs="+", type=pathlib.Path)
    p.add_argument("--require-media", action="store_true")
    p.add_argument("--freeze-ms", type=float, default=100)
    args = p.parse_args()
    for path in args.trace:
        print(json.dumps(analyze(path, args.freeze_ms, args.require_media), sort_keys=True))

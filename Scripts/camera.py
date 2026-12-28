#!/usr/bin/env python3
"""Measure LED-to-patch gaps offline in an original fixed-rate camera recording.

Only region means are inspected. No decoded picture, location or filename is stored.
Use an independently known capture cadence. Retimed exports are not valid inputs.
"""

import argparse
import json
import math
import pathlib
import tempfile

from analyze import summary


def box(text):
    values = tuple(map(int, text.split(",")))
    if len(values) != 4 or min(values) < 0 or min(values[2:]) <= 0:
        raise ValueError("expected x,y,width,height")
    return values


def transitions(values, lo, hi, stable=2):
    """Hysteresis, with the first frame of each stable run used as the edge."""
    if not (0 <= lo < hi <= 255 and stable >= 1):
        raise ValueError("invalid thresholds")
    current = candidate = None
    n = 0
    changes = []
    for i, value in enumerate(values):
        edge = 1 if value >= hi else (0 if value <= lo else None)
        if edge is None or edge == current:
            candidate = None
            n = 0
            continue
        if edge != candidate:
            candidate = edge
            n = 1
        else:
            n += 1
        if n >= stable:
            if current is not None:
                changes.append((i - stable + 1, edge))
            current = edge
            candidate = None
            n = 0
    return changes


def measure(led, patch, rate, low=70, high=175, stable=2, max_ms=300):
    if (
        not math.isfinite(rate)
        or not 0 < rate <= 10000
        or len(led) != len(patch)
        or not led
        or not 0 < max_ms <= 10000
    ):
        raise ValueError("invalid capture rate or empty clip")
    triggers = [i for i, state in transitions(led, low, high, stable) if state]
    flips = [i for i, _ in transitions(patch, low, high, stable)]
    j = 0
    durations = []
    for i, onset in enumerate(triggers):
        while j < len(flips) and flips[j] < onset:
            j += 1
        next_trigger = triggers[i + 1] if i + 1 < len(triggers) else len(led)
        if j < len(flips) and flips[j] < next_trigger:
            dt = (flips[j] - onset) * 1000 / rate
            if dt <= max_ms:
                durations.append(dt)
                j += 1
    return dict(
        capture_hz=rate,
        frame_period_ms=round(1000 / rate, 5),
        frames=len(led),
        triggers=len(triggers),
        unmatched=len(triggers) - len(durations),
        extra_patch_edges=len(flips) - len(durations),
        led_to_patch_ms=summary(durations),
    )


def analyze_clip(path, led, patch, rate, **kwargs):
    import cv2

    if not path.is_file():
        raise ValueError("a local recording is required")
    x1, y1, w1, h1 = led
    x2, y2, w2, h2 = patch
    if not (x1 + w1 <= x2 or x2 + w2 <= x1 or y1 + h1 <= y2 or y2 + h2 <= y1):
        raise ValueError("regions overlap")
    stream = cv2.VideoCapture(str(path))
    first = []
    second = []
    try:
        while True:
            ok, frame = stream.read()
            if not ok:
                break
            height, width = frame.shape[:2]
            for region, values in [(led, first), (patch, second)]:
                x, y, w, h = region
                if min(x, y) < 0 or min(w, h) <= 0 or x + w > width or y + h > height:
                    raise ValueError("region outside recording")
                values.append(
                    float(cv2.mean(cv2.cvtColor(frame[y : y + h, x : x + w], cv2.COLOR_BGR2GRAY))[0])
                )
    finally:
        stream.release()
    return measure(first, second, rate, **kwargs)


def self_test():
    import cv2
    import numpy as np

    with tempfile.TemporaryDirectory(dir=".build") as folder:
        path = pathlib.Path(folder) / "fixture.avi"
        video = cv2.VideoWriter(str(path), cv2.VideoWriter_fourcc(*"MJPG"), 240, (160, 96))
        if not video.isOpened():
            raise RuntimeError("MJPG unavailable")
        for i in range(160):
            frame = np.full((96, 160, 3), 16, dtype=np.uint8)
            if i == 4 or any(t <= i < t + 5 for t in [10, 40, 80, 120]):
                frame[24:56, 8:40] = 240
            if 22 <= i < 91 or i >= 132:
                frame[24:56, 104:136] = 240
            video.write(frame)
        video.release()
        result = analyze_clip(path, (12, 28, 24, 24), (108, 28, 24, 24), 240)
        if not (
            result["triggers"] == 4
            and result["unmatched"] == 1
            and result["led_to_patch_ms"]["median"] == 50
            and result["extra_patch_edges"] == 0
        ):
            raise ValueError("bad fixture result")
        if measure([0, 0, 255, 255], [0, 0, 0, 0], 240)["unmatched"] != 1:
            raise ValueError("unmatched count")
        result["synthetic_fixture"] = True
        return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("clip", nargs="?", type=pathlib.Path)
    parser.add_argument("--led", type=box)
    parser.add_argument("--patch", type=box)
    parser.add_argument("--capture-fps", type=float)
    parser.add_argument("--low", type=int, default=70)
    parser.add_argument("--high", type=int, default=175)
    parser.add_argument("--stable", type=int, default=2)
    parser.add_argument("--max-ms", type=float, default=300)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        pathlib.Path(".build").mkdir(exist_ok=True)
        result = self_test()
    elif args.clip and args.led and args.patch and args.capture_fps:
        result = analyze_clip(
            args.clip,
            args.led,
            args.patch,
            args.capture_fps,
            low=args.low,
            high=args.high,
            stable=args.stable,
            max_ms=args.max_ms,
        )
    else:
        parser.error("supply a local clip, two regions and --capture-fps or use --self-test")
    print(json.dumps(result, indent=2, sort_keys=True))

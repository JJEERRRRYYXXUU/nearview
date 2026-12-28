#!/usr/bin/env python3
"""Validate every generated telemetry record without echoing its content."""

import collections
import hashlib
import pathlib
import re
import sys

from analyze import parse_record

P = pathlib.Path


def audit(paths):
    counts = collections.Counter()
    for path in paths:
        with open(path) as handle:
            rows = 0
            for line in handle:
                record = parse_record(line)
                counts[record["stage"]] += 1
                rows += 1
            if not rows:
                raise ValueError("empty trace")
    if not counts:
        raise ValueError("empty audit")
    return sum(counts.values())


def source_scan():
    # No generic string logger or payload debug output in any user-facing component.
    issues = []
    for root in [P("Apps")] + [
        p for p in P("Sources").iterdir() if p.name not in ("NearviewLab", "Verification")
    ]:
        for file in root.rglob("*.swift"):
            for i, line in enumerate(file.read_text().splitlines(), 1):
                if re.search(r"\b(print|debugPrint|dump|NSLog|os_log|Logger|fputs)\s*\(", line):
                    issues.append(str(file) + ":" + str(i))
    if issues:
        raise ValueError("unstructured logging in " + ", ".join(issues))


def research_traces(build):
    """Include every local lab trace once. Exclude only the separate matrix summaries."""
    paths = sorted(build.glob("*.jsonl"))
    for folder in (
        "audit",
        "repeat",
        "polish/vsync",
        "polish/toggle",
        "polish/final-vsync",
        "polish/toggle-final",
    ):
        paths.extend(sorted((build / folder).rglob("*.jsonl")))
    seen = set()
    for path in paths:
        if path.name in {"matrix.jsonl", "smoke.jsonl", "before-color.jsonl"}:
            continue
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(262144), b""):
                digest.update(block)
        key = digest.digest()
        if key not in seen:
            seen.add(key)
            yield path


if __name__ == "__main__":
    if sys.argv[1:] == ["--local-research"]:
        paths = list(research_traces(P(".build")))
    elif len(sys.argv) > 1:
        paths = list(map(P, sys.argv[1:]))
    else:
        paths = sorted(P(".build").glob("h*_*time*.jsonl")) + sorted(
            P(".build").glob("h*_low_latency*.jsonl")
        )
        paths += [
            P(".build") / (s + ".jsonl")
            for s in ["interactive", "presentation", "paced"]
            if (P(".build") / (s + ".jsonl")).exists()
        ]
    source_scan()
    print("Audit passed for", len(paths), "traces,", audit(paths), "records and app logging call sites.")

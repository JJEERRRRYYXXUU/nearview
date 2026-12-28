#!/usr/bin/env python3
"""Independent NumPy cross-check of Nearview's Swift synthetic fidelity measurements."""

import argparse
import json
import math
import pathlib
import subprocess

import numpy as np


def evaluate(source, decoded):
    a, ac = source
    b, bc = decoded
    if (
        a.shape != b.shape
        or ac.shape != bc.shape
        or a.shape[0] != ac.shape[0] * 2
        or a.shape[1] != ac.shape[1]
    ):
        raise ValueError("expected equal-size NV12 planes")
    h, w = a.shape
    if h % 8 or w % 8:
        raise ValueError("expected complete 8 × 8 windows")
    a, b, ac, bc = [np.asarray(x, dtype=np.float64) for x in (a, b, ac, bc)]
    psnr = 10 * math.log10(255**2 * h * w / max(1, ((a - b) ** 2).sum()))

    def means(x):
        return x.reshape(h // 8, 8, w // 8, 8).mean((1, 3))

    u, v = means(a), means(b)
    cov = means(a * b) - u * v
    denom = means(a * a + b * b) - u * u - v * v
    score = (
        (2 * u * v + 6.5025) * (2 * cov + 58.5225) / ((u * u + v * v + 6.5025) * (denom + 58.5225))
    ).mean()
    y, x = np.where(np.abs(np.diff(a[161:], axis=1)) > 32)
    y += 161
    x += 1
    chroma = x & ~1
    err = (
        np.abs(a[y, x] - b[y, x])
        + np.abs(ac[y // 2, chroma] - bc[y // 2, chroma])
        + np.abs(ac[y // 2, chroma + 1] - bc[y // 2, chroma + 1])
    )
    return dict(psnrDB=float(psnr), ssim=float(score), edgeMAE=float(err.mean() / 3) if len(err) else 0)


def generated():
    y, x = np.indices((544, 960))
    bars = np.where((x // 5 + y // 11) % 2 == 0, 44, 207)
    u = x[::2]
    chroma = np.where(u % 2 == 0, 82, 197)
    return (bars, chroma), (bars + (x + y) % 5 - 2, chroma + np.where(u % 2 == 0, -4, 7))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=pathlib.Path, default=pathlib.Path(".build/native/nearview-lab"))
    args = parser.parse_args()
    result = json.loads(subprocess.check_output([str(args.binary), "quality"], text=True))
    reference = evaluate(*generated())
    for key, expected in reference.items():
        if not math.isclose(result[key], expected, rel_tol=1e-9, abs_tol=1e-9):
            raise SystemExit("mismatch in " + key)
    print(json.dumps(reference, sort_keys=True))

#!/usr/bin/env python3
"""Build compact plotting data for the generic-vs-Y304 base3d comparison."""

from __future__ import annotations

import csv
import json
import math
from collections import defaultdict
from pathlib import Path


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ORDINARY = HERE / "ordinary-64x5m-bin005.csv"
Y304 = (
    ROOT
    / "highest_terrain"
    / "experiments"
    / "seed_tail_distribution_20260722"
    / "full-5b-gpu0.csv"
)
THEORY = (
    ROOT
    / "highest_terrain"
    / "experiments"
    / "base3d_staged_distribution_20260723"
    / "dense-tail-summary.csv"
)
OUTPUT = HERE / "comparison-data.json"


def load_histogram(path: Path, expected_seed: int | None = None):
    counts: dict[int, int] = defaultdict(int)
    samples_by_seed: dict[int, int] = {}
    observed_minimum = math.inf
    observed_maximum = -math.inf
    source_width = None
    with path.open(newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            seed = int(row["seed"])
            if expected_seed is not None and seed != expected_seed:
                continue
            lower = float(row["bin_lower"])
            upper = float(row["bin_upper"])
            width = upper - lower
            if source_width is None:
                source_width = width
            key = round(lower / width)
            counts[key] += int(row["count"])
            samples_by_seed[seed] = int(row["samples"])
            observed_minimum = min(observed_minimum, float(row["observed_minimum"]))
            observed_maximum = max(observed_maximum, float(row["observed_maximum"]))
    if not counts or source_width is None:
        raise RuntimeError(f"no rows loaded from {path}")
    return {
        "counts": counts,
        "width": source_width,
        "samples": sum(samples_by_seed.values()),
        "seed_count": len(samples_by_seed),
        "observed_minimum": observed_minimum,
        "observed_maximum": observed_maximum,
    }


def aggregate_pdf(hist, minimum=-1.2, maximum=1.26, width=0.02):
    bins = int(round((maximum - minimum) / width))
    result = []
    for i in range(bins):
        lower = minimum + i * width
        upper = lower + width
        count = 0
        for key, value in hist["counts"].items():
            source_lower = key * hist["width"]
            if lower - 1e-9 <= source_lower < upper - 1e-9:
                count += value
        result.append(
            {
                "x": round((lower + upper) / 2, 6),
                "density": count / hist["samples"] / width,
            }
        )
    return result


def moments(hist):
    total = hist["samples"]
    weighted = 0.0
    weighted2 = 0.0
    for key, count in hist["counts"].items():
        center = (key + 0.5) * hist["width"]
        weighted += center * count
        weighted2 += center * center * count
    mean = weighted / total
    variance = max(0.0, weighted2 / total - mean * mean)
    return mean, math.sqrt(variance)


def survival_at(hist, threshold):
    count = 0
    for key, value in hist["counts"].items():
        lower = key * hist["width"]
        if lower + 1e-9 >= threshold:
            count += value
    return count / hist["samples"], count


def tail_curve(hist, minimum, maximum, step):
    result = []
    count_steps = int(round((maximum - minimum) / step))
    for i in range(count_steps + 1):
        threshold = minimum + i * step
        probability, count = survival_at(hist, threshold)
        if count:
            result.append(
                {
                    "x": round(threshold, 6),
                    "p": probability,
                    "count": count,
                }
            )
    return result


ordinary = load_histogram(ORDINARY)
y304 = load_histogram(Y304, expected_seed=532837685)

theory_random = []
theory_favorable = []
with THEORY.open(newline="", encoding="utf-8") as handle:
    for row in csv.DictReader(handle):
        x = float(row["threshold"])
        theory_random.append(
            {
                "x": x,
                "p": float(row["random_phase_full_base_endpoint_approx"]),
            }
        )
        theory_favorable.append(
            {
                "x": x,
                "p": float(row["optimal_phase_full_base_endpoint_approx"]),
            }
        )

selected_thresholds = [0.8, 0.9, 1.0, 1.0723, 1.1, 1.1765, 1.2]
comparison = []
for threshold in selected_thresholds:
    ordinary_p, ordinary_count = survival_at(ordinary, threshold)
    y304_p, y304_count = survival_at(y304, threshold)
    comparison.append(
        {
            "x": threshold,
            "ordinary_p": ordinary_p,
            "ordinary_count": ordinary_count,
            "y304_p": y304_p,
            "y304_count": y304_count,
            "ratio": y304_p / ordinary_p if ordinary_p else None,
        }
    )

ordinary_mean, ordinary_std = moments(ordinary)
y304_mean, y304_std = moments(y304)

payload = {
    "ordinary": {
        "description": "64 ordinary seeds, natural phases, 5M hashed Y248 density-grid positions each",
        "samples": ordinary["samples"],
        "seed_count": ordinary["seed_count"],
        "observed_minimum": ordinary["observed_minimum"],
        "observed_maximum": ordinary["observed_maximum"],
        "mean": ordinary_mean,
        "stddev": ordinary_std,
        "pdf": aggregate_pdf(ordinary),
        "tail": tail_curve(ordinary, 0.6, 1.2, 0.01),
    },
    "y304": {
        "seed": 532837685,
        "x": -8868449,
        "z": -7107441,
        "base_y": 253,
        "top_y": 304,
        "height": 52,
        "verification": "VERIFIED_EXACT",
        "description": "5B hashed Y248 density-grid positions",
        "samples": y304["samples"],
        "observed_minimum": y304["observed_minimum"],
        "observed_maximum": y304["observed_maximum"],
        "mean": y304_mean,
        "stddev": y304_std,
        "pdf": aggregate_pdf(y304),
        "tail": tail_curve(y304, 0.6, 1.25, 0.01),
        "zero_hit_95pct_upper": 3.0 / y304["samples"],
    },
    "theory": {
        "random_phase_ccdf": theory_random,
        "favorable_phase_envelope_ccdf": theory_favorable,
    },
    "height_gates": [
        {"label": "Y303", "x": 1.0723},
        {"label": "Y304", "x": 1.1765},
        {"label": "Y305", "x": 1.3849},
    ],
    "selected_thresholds": comparison,
}

with OUTPUT.open("w", encoding="utf-8") as handle:
    json.dump(payload, handle, ensure_ascii=False, indent=2)
    handle.write("\n")

print(OUTPUT)
print(
    f"ordinary mean={ordinary_mean:.6f} std={ordinary_std:.6f}; "
    f"Y304 mean={y304_mean:.6f} std={y304_std:.6f}"
)
for row in comparison:
    print(
        f">={row['x']:.4f}: ordinary={row['ordinary_p']:.6g} "
        f"Y304={row['y304_p']:.6g} ratio={row['ratio']}"
    )

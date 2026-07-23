#!/usr/bin/env python3
"""Validate and adapt the 12.5k/50k/250k n08/n09/n10 front gate."""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import os
from pathlib import Path
import tempfile


FIELDS = [
    "raw_offset",
    "seed",
    "total_points",
    "n08",
    "n09",
    "n10",
    "max",
    "phase_features",
    "n08_points",
    "n09_points",
    "n10_points",
]


def atomic_csv(path: Path, fieldnames: list[str], rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w", newline="", encoding="utf-8", dir=path.parent, delete=False
    ) as handle:
        temporary = Path(handle.name)
        writer = csv.DictWriter(handle, fieldnames=fieldnames, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, path)


def atomic_json(path: Path, value: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", dir=path.parent, delete=False
    ) as handle:
        temporary = Path(handle.name)
        json.dump(value, handle, indent=2, sort_keys=True)
        handle.write("\n")
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, path)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("raw_csv", type=Path)
    parser.add_argument("sorted_csv", type=Path)
    parser.add_argument("compat_csv", type=Path)
    parser.add_argument("sidecar_json", type=Path)
    parser.add_argument("start_seed", type=int)
    parser.add_argument("raw_count", type=int)
    parser.add_argument("direction", type=int, choices=(-1, 1))
    args = parser.parse_args()

    with args.raw_csv.open(newline="", encoding="utf-8") as handle:
        reader = csv.DictReader(handle)
        if reader.fieldnames != FIELDS:
            raise SystemExit(
                f"unexpected multistage header: {reader.fieldnames!r}; wanted {FIELDS!r}"
            )
        rows = list(reader)

    offsets: set[int] = set()
    for row_number, row in enumerate(rows, start=2):
        try:
            offset = int(row["raw_offset"])
            seed = int(row["seed"])
            total = int(row["total_points"])
            n08 = int(row["n08"])
            n09 = int(row["n09"])
            n10 = int(row["n10"])
            maximum = float(row["max"])
            phase_features = int(row["phase_features"])
            n08_points = int(row["n08_points"])
            n09_points = int(row["n09_points"])
            n10_points = int(row["n10_points"])
        except (TypeError, ValueError) as error:
            raise SystemExit(f"invalid numeric field at row {row_number}: {error}")
        if not 0 <= offset < args.raw_count or offset in offsets:
            raise SystemExit(f"invalid/duplicate raw_offset at row {row_number}: {offset}")
        offsets.add(offset)
        if seed != args.start_seed + args.direction * offset:
            raise SystemExit(f"seed/offset mismatch at row {row_number}")
        if (total, n08_points, n09_points, n10_points) != (
            250_000,
            12_500,
            50_000,
            250_000,
        ):
            raise SystemExit(f"sample denominator mismatch at row {row_number}")
        if n08 < 26 or n09 < 15 or n10 < 10:
            raise SystemExit(f"threshold failure in emitted row {row_number}")
        if phase_features != 6 or not math.isfinite(maximum):
            raise SystemExit(f"phase/max mismatch at row {row_number}")

    rows.sort(key=lambda row: int(row["raw_offset"]))
    atomic_csv(args.sorted_csv, FIELDS, rows)

    compat_fields = [
        "rank",
        "seed",
        "points",
        "n07",
        "n08",
        "n09",
        "max",
        "elapsed_ms",
    ]
    compat_rows = []
    for rank, row in enumerate(rows, start=1):
        compat_rows.append(
            {
                "rank": str(rank),
                "seed": row["seed"],
                "points": "0",
                "n07": "0",
                "n08": row["n08"],
                "n09": row["n09"],
                "max": row["max"],
                "elapsed_ms": "0.000",
            }
        )
    atomic_csv(args.compat_csv, compat_fields, compat_rows)

    atomic_json(
        args.sidecar_json,
        {
            "format": "multistage-p13-deep-26-15-10-n10-250k-v1",
            "start_seed": args.start_seed,
            "raw_count": args.raw_count,
            "direction": args.direction,
            "selected_seeds": len(rows),
            "phase_octaves": [-15, -14, -13],
            "sample_stages": [
                {"metric": "n08", "points": 12_500, "minimum": 26},
                {"metric": "n09", "points": 50_000, "minimum": 15},
                {"metric": "n10", "points": 250_000, "minimum": 10},
            ],
            "n10_semantics": "active cumulative-prefix stage",
            "legacy_compatibility": {
                "points": 0,
                "points_semantics": "not_applicable_for_mixed_denominators",
                "n07": 0,
                "full_metrics_csv": str(args.sorted_csv),
            },
            "sha256": {
                "raw_csv": sha256(args.raw_csv),
                "sorted_csv": sha256(args.sorted_csv),
                "compat_csv": sha256(args.compat_csv),
            },
        },
    )
    print(f"validated={len(rows)} start={args.start_seed} direction={args.direction}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

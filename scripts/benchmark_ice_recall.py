#!/usr/bin/env python3
"""Run independent ice-spike recall batches and sum confusion counts.

This benchmark is intentionally slow. Its default three batches reproduce the
384-window experiment documented by the ice-spike case study.
"""

from __future__ import annotations

import argparse
from collections import defaultdict
from pathlib import Path
import re
import subprocess
import sys


REPO_ROOT = Path(__file__).resolve().parents[1]
RUNNER = REPO_ROOT / "scripts" / "run_official.py"
MATRIX = re.compile(
    r"^matrix=(?P<label>\S+) TP=(?P<TP>\d+) FN=(?P<FN>\d+) "
    r"FP=(?P<FP>\d+) TN=(?P<TN>\d+)"
)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--starts", nargs="+", type=int, default=[0, 30000, 60000])
    parser.add_argument("--seed-count", type=int, default=30000)
    parser.add_argument("--threads", type=int, default=16)
    parser.add_argument("--samples", type=int, default=128)
    parser.add_argument("--carvers", choices=["true", "false"], default="true")
    parser.add_argument("--dump-rows", choices=["true", "false"], default="false")
    parser.add_argument("--cache", type=Path)
    parser.add_argument("--xmx", default="6g")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    totals: dict[str, dict[str, int]] = defaultdict(
        lambda: {name: 0 for name in ("TP", "FN", "FP", "TN")}
    )
    for start in args.starts:
        command = [sys.executable, str(RUNNER), "--xmx", args.xmx]
        if args.cache:
            command.extend(["--cache", str(args.cache)])
        command.extend(
            [
                "mcseed.IceSpikeRecallBenchmark",
                str(start),
                str(args.seed_count),
                str(args.threads),
                str(args.samples),
                args.carvers,
                args.dump_rows,
            ]
        )
        print(f"\n=== independent batch firstSeed={start} ===", flush=True)
        process = subprocess.Popen(
            command,
            cwd=REPO_ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        assert process.stdout is not None
        for line in process.stdout:
            print(line, end="")
            match = MATRIX.match(line.strip())
            if match:
                label = match.group("label")
                for field in ("TP", "FN", "FP", "TN"):
                    totals[label][field] += int(match.group(field))
        return_code = process.wait()
        if return_code:
            return return_code

    print("\n=== summed confusion counts (sum counts; do not average rates) ===")
    for label, counts in sorted(totals.items()):
        recall_denominator = counts["TP"] + counts["FN"]
        precision_denominator = counts["TP"] + counts["FP"]
        recall = counts["TP"] / recall_denominator if recall_denominator else float("nan")
        precision = (
            counts["TP"] / precision_denominator if precision_denominator else float("nan")
        )
        print(
            f"matrix={label} TP={counts['TP']} FN={counts['FN']} "
            f"FP={counts['FP']} TN={counts['TN']} "
            f"recall={recall:.6f} precision={precision:.6f}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())


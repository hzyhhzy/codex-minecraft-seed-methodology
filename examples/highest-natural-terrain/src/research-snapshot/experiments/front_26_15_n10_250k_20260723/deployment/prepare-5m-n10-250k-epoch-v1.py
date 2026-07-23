#!/usr/bin/env python3
"""Reuse the audited 5M range validator with the active 250k n10 contract."""

from __future__ import annotations

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import runpy
import tempfile


ROOT = Path("/root/autodl-tmp/mc_seed_record_search")
POLICY = "highest-terrain-5m-n10-250k-v1"
COUNT = 5_000_000
TARGETS = [(0, 0, 1_000_020_000_000), (1, 1, 10_000_020_000_000)]
PLAN = ROOT / "tools/multistage-p13-deep-26-15-10-n10-250k-v1/deep-26-15-10-n10-250k-progressive13.plan"
ADAPTER = ROOT / "tools/multistage-p13-deep-26-15-10-n10-250k-v1/multistage_output_adapter_26_15_10_n10_250k.py"
REFINER = ROOT / "tools/refine-record060-t092-v1/base3d_grid_scan_record060_t092_sm89"


def atomic_json(path: Path, value: object) -> None:
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as f:
        temporary = Path(f.name)
        json.dump(value, f, indent=2, sort_keys=True)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(temporary, path)


def main() -> int:
    base = ROOT / "migration/prepare-5m-contiguous-epoch-v1.py"
    namespace = runpy.run_path(str(base), run_name="prepare_5m_epoch_library")
    entry = namespace["main"]
    entry.__globals__.update(
        ROOT=ROOT,
        POLICY=POLICY,
        COUNT=COUNT,
        TARGETS=TARGETS,
        PLAN=PLAN,
        ADAPTER=ADAPTER,
        REFINER=REFINER,
    )
    with redirect_stdout(io.StringIO()):
        result = entry()
    if result:
        return int(result)

    contract_path = ROOT / "control" / POLICY / "epoch-contract.json"
    contract = json.loads(contract_path.read_text(encoding="utf-8"))
    contract["format"] = "highest-terrain-5m-n10-250k-epoch-v1"
    contract["front_gate"] = {
        "phase_octaves": [-15, -14, -13],
        "sample_stages": [
            {"metric": "n08", "points": 12_500, "minimum": 26},
            {"metric": "n09", "points": 50_000, "minimum": 15},
            {"metric": "n10", "points": 250_000, "minimum": 10},
        ],
        "n10_stage": "active cumulative-prefix stage",
    }
    atomic_json(contract_path, contract)
    print(json.dumps(contract, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

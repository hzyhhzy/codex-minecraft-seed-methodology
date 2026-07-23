"""Assemble the converged analytic and real-permutation tail calculations."""

from __future__ import annotations

import csv
import json
from pathlib import Path


HERE = Path(__file__).resolve().parent
THRESHOLDS = [
    1.00,
    1.025,
    1.05,
    1.0723,
    1.075,
    1.10,
    1.125,
    1.15,
    1.175,
    1.1765,
    1.20,
    1.25,
    1.30,
    1.32,
    1.35,
    1.38,
    1.3849,
]
EXACT_ENDPOINT_MASS = 0.9253578984375
ANALYTIC_ENDPOINT_MASS = 0.924168719217358


def load_json(name: str) -> dict:
    return json.loads((HERE / name).read_text(encoding="utf-8"))


def indexed(rows: list[dict]) -> dict[float, dict]:
    return {round(float(row["threshold"]), 7): row for row in rows}


def load_real_permutation() -> dict[float, dict]:
    result = {}
    with (HERE / "target130-real-permutation-convolution-tail-grid.csv").open(
        newline="", encoding="utf-8"
    ) as handle:
        for row in csv.DictReader(handle):
            result[round(float(row["threshold"]), 7)] = {
                key: float(value) for key, value in row.items()
            }
    # The compact calibration grid intentionally omits 1.25, but the pooled
    # convolution JSON contains it.
    pooled = load_json(
        "target130-optimal-phase-top32-640m-pooled-convolution.json"
    )
    for row in pooled["branch_models"]["independent"]["tails"]:
        key = round(float(row["threshold"]), 7)
        if key == 1.25 and key not in result:
            result[key] = {
                "threshold": key,
                "measured_aggregate": float(row["measured"]),
                "independent": float(row["predicted"]),
                "joint_first3": float("nan"),
                "joint_first4": float("nan"),
            }
    return result


def run() -> None:
    low = load_json("iid-perlin-saddlepoint-optfix-lowgrid-q10x3.json")
    high = load_json("iid-perlin-saddlepoint-optfix-q14x4.json")
    exact_gates = load_json(
        "iid-perlin-saddlepoint-optfix-exact-gates-q14x4.json"
    )
    high_random_convergence = load_json("iid-perlin-saddlepoint-q18x6.json")
    real = load_real_permutation()

    low_random = indexed(low["random_phase"])
    low_optimal = indexed(low["optimal_phase"])
    high_random = indexed(high["random_phase"])
    high_optimal = indexed(high["optimal_phase"])
    gate_random = indexed(exact_gates["random_phase"])
    gate_optimal = indexed(exact_gates["optimal_phase"])
    q18_random = indexed(high_random_convergence["random_phase"])

    rows = []
    for threshold in THRESHOLDS:
        key = round(threshold, 7)
        if key in gate_random:
            random_row = gate_random[key]
            optimal_row = gate_optimal[key]
            analytic_source = "q14x4_exact_height_gate"
        elif key >= 1.30:
            random_row = high_random[key]
            optimal_row = high_optimal[key]
            analytic_source = "q14x4_boundary_refined"
        else:
            random_row = low_random[key]
            optimal_row = low_optimal[key]
            analytic_source = "q10x3_boundary_refined"

        # For the deep random-phase tail, the q18x6 quadrature is the strongest
        # available convergence check.  Optimal phases still come from the
        # boundary-refined q14 calculation.
        if key in q18_random:
            random_row = q18_random[key]
            random_source = "q18x6"
        else:
            random_source = analytic_source

        actual = real.get(key)
        optimal_branch = float(optimal_row["tail"])
        random_branch = float(random_row["tail"])
        optimal_full = EXACT_ENDPOINT_MASS * optimal_branch
        random_full = EXACT_ENDPOINT_MASS * random_branch
        actual_independent = (
            actual["independent"] if actual is not None else None
        )
        actual_measured = (
            actual["measured_aggregate"] if actual is not None else None
        )
        calibration_ratio = (
            actual_independent / optimal_full
            if actual_independent is not None and optimal_full
            else None
        )
        height_label = {
            1.0723: "topY303/baseY252 optimistic necessary gate",
            1.1765: "topY304/baseY253 optimistic necessary gate",
            1.3849: "topY305/baseY254 optimistic necessary gate",
        }.get(key)
        rows.append(
            {
                "threshold": threshold,
                "height_mapping": height_label,
                "analytic_source_optimal": analytic_source,
                "analytic_source_random": random_source,
                "optimal_phase_limit_branch_tail": optimal_branch,
                "optimal_phase_full_base_endpoint_approx": optimal_full,
                "random_phase_limit_branch_tail": random_branch,
                "random_phase_full_base_endpoint_approx": random_full,
                "random_to_optimal_phase_ratio": (
                    random_full / optimal_full if optimal_full else None
                ),
                "optimal_minus15_q": optimal_row["octaves"][0]["best_q"],
                "optimal_theta": optimal_row["theta"],
                "random_theta": random_row["theta"],
                "real_permutation_target130_measured_aggregate": (
                    actual_measured
                ),
                "real_permutation_target130_independent_convolution": (
                    actual_independent
                ),
                "real_permutation_over_threshold_specific_analytic": (
                    calibration_ratio
                ),
            }
        )

    result = {
        "scope": (
            "Pointwise base3d(Y=248) tails.  Optimal phase chooses each of "
            "the 16 lower/upper octave vertical phases independently for "
            "each finite threshold; it is a conditional upper-envelope "
            "population, not an unconditional random-seed probability."
        ),
        "method": {
            "single_sampler": (
                "exact Minecraft 16-gradient table, iid-corner conditional "
                "MGF, segmented Gauss integration over X/Z/Y phase"
            ),
            "composition": (
                "deterministic log-MGF addition followed by a "
                "Bahadur-Rao/saddlepoint tail approximation"
            ),
            "random_seed_phase": (
                "uniformly integrates every octave Y-origin phase; assumes "
                "the xoroshiro-derived phases are effectively independent"
            ),
            "optimal_phase": (
                "checks both sides of every vertical-smear boundary, a "
                "9-node dense grid per smooth segment, then bounded local "
                "optimisation"
            ),
            "main_endpoint_mass_exact_32_seed_640m": EXACT_ENDPOINT_MASS,
            "main_endpoint_mass_analytic_convolution": ANALYTIC_ENDPOINT_MASS,
        },
        "calibration": {
            "population": (
                "32 random Minecraft permutations, 20,000,000 horizontal "
                "points each, pooled to 640,000,000 component samples at "
                "the h=1.30 rate-optimal phase vector"
            ),
            "composition": (
                "real-permutation component histograms combined by "
                "deterministic convolution; no Monte Carlo recombination"
            ),
            "warning": (
                "The real-permutation phase vector is fixed at the 1.30 "
                "optimum, so its 1.38/1.3849 rows are deliberately not a "
                "threshold-specific calibration."
            ),
        },
        "height_gate_mapping": {
            "topY303_baseY252": 1.0723,
            "topY304_baseY253": 1.1765,
            "topY305_baseY254": 1.3849,
            "meaning": (
                "optimistic necessary raw base3d gates under the most "
                "favourable terrain spline; not sufficient ice-spike "
                "probabilities"
            ),
        },
        "rows": rows,
    }
    (HERE / "dense-tail-summary.json").write_text(
        json.dumps(result, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )

    csv_fields = [
        "threshold",
        "height_mapping",
        "optimal_phase_limit_branch_tail",
        "optimal_phase_full_base_endpoint_approx",
        "random_phase_limit_branch_tail",
        "random_phase_full_base_endpoint_approx",
        "random_to_optimal_phase_ratio",
        "optimal_minus15_q",
        "real_permutation_target130_measured_aggregate",
        "real_permutation_target130_independent_convolution",
        "real_permutation_over_threshold_specific_analytic",
        "analytic_source_optimal",
        "analytic_source_random",
    ]
    with (HERE / "dense-tail-summary.csv").open(
        "w", newline="", encoding="utf-8"
    ) as handle:
        writer = csv.DictWriter(handle, fieldnames=csv_fields)
        writer.writeheader()
        writer.writerows(
            {field: row.get(field) for field in csv_fields} for row in rows
        )


if __name__ == "__main__":
    run()

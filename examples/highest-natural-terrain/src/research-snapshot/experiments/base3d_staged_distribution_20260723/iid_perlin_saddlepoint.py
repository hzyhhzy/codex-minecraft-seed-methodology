"""Deterministic saddlepoint model for the far positive tail of base3d.

This is an isolated numerical experiment, not production-search code.

The model keeps Mojang's vertical-smear rule exactly.  For one Improved
Perlin sampler, conditional on local phases (x, q, z), its output is a linear
combination of the eight corner gradients.  Approximating those eight hashed
gradients as independent draws from Minecraft's exact 16-entry gradient table
gives a conditional MGF which factorises exactly over corners.  Gauss
quadrature then integrates the horizontal phases and, for the random-seed
model, the seed-dependent vertical origin phase q.

The sixteen octave MGFs are composed additively in log space.  No Monte Carlo
is used to combine octave distributions.  A one-dimensional saddlepoint
approximation estimates the tail of either lower or upper limit stack.  Since
the main stack clamps to T=0 or T=1 with large probability, the far base3d
tail is asymptotically dominated by those atoms; the script reports that
endpoint-mixture estimate separately.

Two branch models are reported:

* random_phase: integrate every octave's vertical origin phase uniformly.
  This is the population estimate for random seeds under the PRNG-independence
  approximation.
* optimal_phase: for every octave and tilt, choose the vertical phase which
  maximises that octave's MGF.  This is a deliberately optimistic conditional
  distribution.  The ratio between the random-phase and optimal-phase tilted
  normalisers is reported as an effective phase-volume penalty.

The gradient-independence approximation ignores the weak correlations caused
by a finite 256-entry permutation and the fact that all samplers are derived
from one xoroshiro stream.  The output is intended for order-of-magnitude
reasoning and must be validated where direct sampling is still possible.
"""

from __future__ import annotations

import argparse
import json
import math
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from numpy.polynomial.legendre import leggauss
from scipy.optimize import brentq, minimize_scalar


SCALE = 684.412
CELL_Y = 31.0

# Exact table implied by Minecraft's ImprovedNoise gradient switch.  Duplicate
# rows are intentional: the official 16-entry table is not 12 unique vectors.
GRADIENTS = np.asarray(
    [
        (1, 1, 0),
        (-1, 1, 0),
        (1, -1, 0),
        (-1, -1, 0),
        (1, 0, 1),
        (-1, 0, 1),
        (1, 0, -1),
        (-1, 0, -1),
        (0, 1, 1),
        (0, -1, 1),
        (0, 1, -1),
        (0, -1, -1),
        (1, 1, 0),
        (0, -1, 1),
        (-1, 1, 0),
        (0, -1, -1),
    ],
    dtype=np.float64,
)


def fade(value: np.ndarray) -> np.ndarray:
    return value**3 * (value * (value * 6.0 - 15.0) + 10.0)


def logsumexp(values: np.ndarray, axis=None) -> np.ndarray:
    maximum = np.max(values, axis=axis, keepdims=True)
    result = np.log(np.sum(np.exp(values - maximum), axis=axis)) + np.squeeze(
        maximum, axis=axis
    )
    return result


def smear_boundaries(a: float) -> np.ndarray:
    y_max = CELL_Y * a
    boundaries = {0.0, 1.0}
    # While q <= y_max, floor(q/a) changes at multiples of a.  Above y_max
    # the limited value is fixed at y_max and hence yOffset is constant.
    multiple = a
    while multiple < min(1.0, y_max) - 1.0e-14:
        boundaries.add(multiple)
        multiple += a
    if 0.0 < y_max < 1.0:
        boundaries.add(y_max)
    return np.asarray(sorted(boundaries), dtype=np.float64)


def segmented_gauss_nodes(a: float, order: int) -> tuple[np.ndarray, np.ndarray]:
    """Integrate q uniformly while respecting vertical-smear discontinuities."""

    edges = smear_boundaries(a)
    roots, weights = leggauss(order)
    all_nodes: list[np.ndarray] = []
    all_weights: list[np.ndarray] = []
    for left, right in zip(edges[:-1], edges[1:]):
        half = 0.5 * (right - left)
        centre = 0.5 * (right + left)
        all_nodes.append(centre + half * roots)
        all_weights.append(half * weights)
    nodes = np.concatenate(all_nodes)
    quadrature_weights = np.concatenate(all_weights)
    quadrature_weights /= quadrature_weights.sum()
    return nodes, quadrature_weights


def smear_local_y(q: np.ndarray, a: float) -> np.ndarray:
    y_max = CELL_Y * a
    limited = np.minimum(q, y_max)
    y_offset = np.floor(limited / a + float(np.float32(1.0e-7))) * a
    return q - y_offset


@dataclass
class ComponentStats:
    log_mgf: float
    mean: float
    variance: float


class PerlinPhaseModel:
    """Quadrature representation of one octave's Perlin sampler."""

    def __init__(
        self,
        legacy_octave: int,
        horizontal_order: int,
        vertical_order: int,
    ) -> None:
        self.legacy_octave = legacy_octave
        self.a = math.ldexp(SCALE, legacy_octave)

        horizontal_roots, horizontal_weights = leggauss(horizontal_order)
        horizontal_nodes = 0.5 * (horizontal_roots + 1.0)
        horizontal_weights = 0.5 * horizontal_weights
        x_grid, z_grid = np.meshgrid(
            horizontal_nodes, horizontal_nodes, indexing="ij"
        )
        x_weights, z_weights = np.meshgrid(
            horizontal_weights, horizontal_weights, indexing="ij"
        )
        x = x_grid.ravel()
        z = z_grid.ravel()
        xz_weights = (x_weights * z_weights).ravel()

        q, q_weights = segmented_gauss_nodes(self.a, vertical_order)
        self.q = q
        self.q_weights = q_weights
        self.smear_edges = smear_boundaries(self.a)
        self.x = x
        self.z = z
        self.xz_weights = xz_weights
        self.xz_log_weights = np.log(xz_weights)

        # One row per (q,x,z) phase.  Keeping q as a separate leading axis
        # lets us report the best vertical phase and integrate it uniformly.
        q3 = q[:, None]
        x3 = x[None, :]
        z3 = z[None, :]
        eta = smear_local_y(q3, self.a)
        fx = fade(x3)
        fy = fade(q3)
        fz = fade(z3)

        corner_values = []
        for iy in (0, 1):
            wy = (1.0 - fy) if iy == 0 else fy
            dy = eta - iy
            for iz in (0, 1):
                wz = (1.0 - fz) if iz == 0 else fz
                dz = z3 - iz
                for ix in (0, 1):
                    wx = (1.0 - fx) if ix == 0 else fx
                    dx = x3 - ix
                    interpolation_weight = wx * wy * wz
                    # Shape: q, xz, gradient.
                    dot = (
                        dx[..., None] * GRADIENTS[:, 0]
                        + dy[..., None] * GRADIENTS[:, 1]
                        + dz[..., None] * GRADIENTS[:, 2]
                    )
                    corner_values.append(
                        (interpolation_weight[..., None] * dot).astype(
                            np.float32
                        )
                    )
        # q, xz, corner, gradient
        self.corner_values = np.stack(corner_values, axis=2)

        # The integration nodes intentionally avoid discontinuities.  The
        # optimum search must do the opposite: vertical smear can make one
        # side of a boundary exceptionally favourable.  Include both sides of
        # every boundary plus a modest dense grid inside every smooth segment.
        epsilon = 1.0e-9
        candidates: list[float] = []
        for boundary in self.smear_edges:
            candidates.extend(
                [
                    max(0.0, boundary - epsilon),
                    min(1.0 - np.finfo(float).eps, boundary),
                    min(1.0 - np.finfo(float).eps, boundary + epsilon),
                ]
            )
        for left, right in zip(self.smear_edges[:-1], self.smear_edges[1:]):
            # Chebyshev-like interior coverage resolves narrow high-tilt
            # optima better than equally spaced endpoints alone.
            roots, _ = leggauss(9)
            candidates.extend(
                (0.5 * (left + right) + 0.5 * (right - left) * roots).tolist()
            )
        self.optimal_candidate_q = np.unique(
            np.clip(np.asarray(candidates), 0.0, 1.0 - np.finfo(float).eps)
        )

    def phase_stats(
        self, tilt: float
    ) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """Return log MGF, first derivative, and second derivative for each q."""

        q_count, xz_count, _, _ = self.corner_values.shape
        phase_log_mgf = np.zeros((q_count, xz_count), dtype=np.float64)
        phase_mean = np.zeros_like(phase_log_mgf)
        phase_variance = np.zeros_like(phase_log_mgf)

        for corner in range(8):
            values = self.corner_values[:, :, corner, :].astype(
                np.float64, copy=False
            )
            logits = tilt * values
            maximum = np.max(logits, axis=2, keepdims=True)
            weights = np.exp(logits - maximum)
            denominator = np.sum(weights, axis=2)
            mean = np.sum(weights * values, axis=2) / denominator
            second = np.sum(weights * values * values, axis=2) / denominator
            phase_log_mgf += (
                np.squeeze(maximum, axis=2)
                + np.log(denominator)
                - math.log(16.0)
            )
            phase_mean += mean
            phase_variance += np.maximum(0.0, second - mean * mean)

        # Integrate x,z for each fixed vertical phase q.
        weighted_log = phase_log_mgf + self.xz_log_weights[None, :]
        q_log_mgf = logsumexp(weighted_log, axis=1)
        normalized = np.exp(weighted_log - q_log_mgf[:, None])
        q_mean = np.sum(normalized * phase_mean, axis=1)
        q_second = np.sum(
            normalized * (phase_variance + phase_mean * phase_mean), axis=1
        )
        q_variance = np.maximum(0.0, q_second - q_mean * q_mean)
        return q_log_mgf, q_mean, q_variance

    def horizontal_stats_at_q(
        self, tilt: float, q_values: np.ndarray
    ) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """Integrate x,z for arbitrary q values, preserving smear sides."""

        q_values = np.atleast_1d(q_values).astype(np.float64)
        q3 = q_values[:, None]
        x3 = self.x[None, :]
        z3 = self.z[None, :]
        eta = smear_local_y(q3, self.a)
        fx = fade(x3)
        fy = fade(q3)
        fz = fade(z3)
        q_count = q_values.size
        xz_count = self.x.size
        phase_log_mgf = np.zeros((q_count, xz_count), dtype=np.float64)
        phase_mean = np.zeros_like(phase_log_mgf)
        phase_variance = np.zeros_like(phase_log_mgf)

        for iy in (0, 1):
            wy = (1.0 - fy) if iy == 0 else fy
            dy = eta - iy
            for iz in (0, 1):
                wz = (1.0 - fz) if iz == 0 else fz
                dz = z3 - iz
                for ix in (0, 1):
                    wx = (1.0 - fx) if ix == 0 else fx
                    dx = x3 - ix
                    interpolation_weight = wx * wy * wz
                    values = interpolation_weight[..., None] * (
                        dx[..., None] * GRADIENTS[:, 0]
                        + dy[..., None] * GRADIENTS[:, 1]
                        + dz[..., None] * GRADIENTS[:, 2]
                    )
                    logits = tilt * values
                    maximum = np.max(logits, axis=2, keepdims=True)
                    weights = np.exp(logits - maximum)
                    denominator = np.sum(weights, axis=2)
                    mean = np.sum(weights * values, axis=2) / denominator
                    second = (
                        np.sum(weights * values * values, axis=2) / denominator
                    )
                    phase_log_mgf += (
                        np.squeeze(maximum, axis=2)
                        + np.log(denominator)
                        - math.log(16.0)
                    )
                    phase_mean += mean
                    phase_variance += np.maximum(
                        0.0, second - mean * mean
                    )

        weighted_log = phase_log_mgf + self.xz_log_weights[None, :]
        q_log_mgf = logsumexp(weighted_log, axis=1)
        normalized = np.exp(weighted_log - q_log_mgf[:, None])
        q_mean = np.sum(normalized * phase_mean, axis=1)
        q_second = np.sum(
            normalized * (phase_variance + phase_mean * phase_mean), axis=1
        )
        q_variance = np.maximum(0.0, q_second - q_mean * q_mean)
        return q_log_mgf, q_mean, q_variance

    def random_phase_stats(self, tilt: float) -> ComponentStats:
        q_log_mgf, q_mean, q_variance = self.phase_stats(tilt)
        weighted_log = q_log_mgf + np.log(self.q_weights)
        log_mgf = float(logsumexp(weighted_log))
        normalized = np.exp(weighted_log - log_mgf)
        mean = float(np.sum(normalized * q_mean))
        second = float(
            np.sum(normalized * (q_variance + q_mean * q_mean))
        )
        return ComponentStats(log_mgf, mean, max(0.0, second - mean * mean))

    def optimal_phase_stats(
        self, tilt: float, refine: bool = True
    ) -> tuple[ComponentStats, float, float]:
        q_log_mgf, q_mean, q_variance = self.horizontal_stats_at_q(
            tilt, self.optimal_candidate_q
        )
        index = int(np.argmax(q_log_mgf))
        best_q = float(self.optimal_candidate_q[index])

        # Refine only inside the smooth smear segment containing the best
        # candidate.  Explicit boundary-side candidates remain in competition,
        # so bounded optimisation cannot silently cross a discontinuity.
        segment = int(
            np.clip(
                np.searchsorted(self.smear_edges, best_q, side="right") - 1,
                0,
                self.smear_edges.size - 2,
            )
        )
        left = float(self.smear_edges[segment])
        right = float(self.smear_edges[segment + 1])
        epsilon = min(1.0e-9, 0.1 * (right - left))
        lower = left + epsilon
        upper = right - epsilon
        if refine and lower < upper:
            refined = minimize_scalar(
                lambda value: -float(
                    self.horizontal_stats_at_q(
                        tilt, np.asarray([value])
                    )[0][0]
                ),
                bounds=(lower, upper),
                method="bounded",
                options={"xatol": 2.0e-11, "maxiter": 48},
            )
            if refined.success:
                refined_log, refined_mean, refined_variance = (
                    self.horizontal_stats_at_q(
                        tilt, np.asarray([refined.x])
                    )
                )
                if float(refined_log[0]) > float(q_log_mgf[index]):
                    best_q = float(refined.x)
                    q_log_mgf = np.asarray([refined_log[0]])
                    q_mean = np.asarray([refined_mean[0]])
                    q_variance = np.asarray([refined_variance[0]])
                    index = 0
        optimum = ComponentStats(
            float(q_log_mgf[index]),
            float(q_mean[index]),
            float(q_variance[index]),
        )
        random_q_log, random_q_mean, random_q_variance = self.phase_stats(tilt)
        random = self.random_phase_stats_from_phase(
            random_q_log, random_q_mean, random_q_variance
        )
        effective_volume = math.exp(random.log_mgf - optimum.log_mgf)
        return optimum, best_q, effective_volume

    def random_phase_stats_from_phase(
        self,
        q_log_mgf: np.ndarray,
        q_mean: np.ndarray,
        q_variance: np.ndarray,
    ) -> ComponentStats:
        weighted_log = q_log_mgf + np.log(self.q_weights)
        log_mgf = float(logsumexp(weighted_log))
        normalized = np.exp(weighted_log - log_mgf)
        mean = float(np.sum(normalized * q_mean))
        second = float(
            np.sum(normalized * (q_variance + q_mean * q_mean))
        )
        return ComponentStats(log_mgf, mean, max(0.0, second - mean * mean))


class LimitStackModel:
    def __init__(self, horizontal_order: int, vertical_order: int) -> None:
        self.components = [
            PerlinPhaseModel(octave, horizontal_order, vertical_order)
            for octave in range(-15, 1)
        ]
        self.weights = [math.ldexp(1.0, -octave - 16) for octave in range(-15, 1)]

    def stats(
        self, theta: float, phase_mode: str, refine_optimal: bool = True
    ) -> tuple[ComponentStats, list[dict]]:
        total_log_mgf = 0.0
        total_mean = 0.0
        total_variance = 0.0
        diagnostics = []
        for octave, weight, model in zip(
            range(-15, 1), self.weights, self.components
        ):
            scaled_tilt = theta * weight
            if phase_mode == "random":
                stats = model.random_phase_stats(scaled_tilt)
                phase = None
                volume = 1.0
            elif phase_mode == "optimal":
                stats, phase, volume = model.optimal_phase_stats(
                    scaled_tilt, refine=refine_optimal
                )
            else:
                raise ValueError(phase_mode)
            total_log_mgf += stats.log_mgf
            total_mean += weight * stats.mean
            total_variance += weight * weight * stats.variance
            diagnostics.append(
                {
                    "octave": octave,
                    "weight": weight,
                    "tilt": scaled_tilt,
                    "conditional_mean": weight * stats.mean,
                    "conditional_variance": weight * weight * stats.variance,
                    "best_q": phase,
                    "effective_phase_volume": volume,
                }
            )
        return (
            ComponentStats(total_log_mgf, total_mean, total_variance),
            diagnostics,
        )


def saddlepoint_tail(
    model: LimitStackModel, threshold: float, phase_mode: str
) -> dict:
    def equation(theta: float) -> float:
        return (
            model.stats(
                theta,
                phase_mode,
                refine_optimal=False if phase_mode == "optimal" else True,
            )[0].mean
            - threshold
        )

    high = 1.0
    while equation(high) < 0.0 and high < 1.0e7:
        high *= 2.0
    if high >= 1.0e7 and equation(high) < 0.0:
        raise RuntimeError(
            f"threshold {threshold} is at or above the modeled endpoint"
        )
    theta = brentq(equation, 0.0, high, xtol=1.0e-10, rtol=1.0e-11)
    stats, diagnostics = model.stats(
        theta,
        phase_mode,
        refine_optimal=True,
    )
    # The root uses the dense boundary-aware q grid for speed; one final
    # locally refined evaluation can move the tilted mean slightly.  One
    # Newton correction is sufficient because the grid already brackets the
    # optimum closely.
    if phase_mode == "optimal" and stats.variance > 0.0:
        theta += (threshold - stats.mean) / stats.variance
        stats, diagnostics = model.stats(
            theta,
            phase_mode,
            refine_optimal=True,
        )
    rate = theta * threshold - stats.log_mgf
    # First-order saddlepoint/Bahadur-Rao upper-tail approximation.
    log_tail = (
        -rate
        - math.log(theta)
        - 0.5 * math.log(2.0 * math.pi * stats.variance)
    )
    return {
        "threshold": threshold,
        "phase_mode": phase_mode,
        "theta": theta,
        "rate": rate,
        "variance_under_tilt": stats.variance,
        "log_tail": log_tail,
        "tail": math.exp(log_tail) if log_tail > -745.0 else 0.0,
        "octaves": diagnostics,
    }


def run(args: argparse.Namespace) -> dict:
    model = LimitStackModel(args.horizontal_order, args.vertical_order)
    thresholds = [float(value) for value in args.thresholds.split(",")]
    output = {
        "model": {
            "corner_gradients": "iid exact Minecraft 16-entry table",
            "horizontal_quadrature_order": args.horizontal_order,
            "vertical_quadrature_order_per_smear_segment": args.vertical_order,
            "cell_y": CELL_Y,
            "limit_octaves": list(range(-15, 1)),
            "weights": model.weights,
        },
        "random_phase": [],
        "optimal_phase": [],
    }
    for threshold in thresholds:
        random_result = saddlepoint_tail(model, threshold, "random")
        optimal_result = saddlepoint_tail(model, threshold, "optimal")
        # This ratio includes both the exponential phase-volume cost and
        # saddlepoint prefactors.  It is more useful than multiplying the
        # per-octave effective volumes at two different saddlepoints.
        optimal_result["random_to_optimal_tail_ratio"] = math.exp(
            random_result["log_tail"] - optimal_result["log_tail"]
        )
        output["random_phase"].append(random_result)
        output["optimal_phase"].append(optimal_result)
        print(
            f"h={threshold:.5f} "
            f"random={random_result['tail']:.12e} "
            f"optimal={optimal_result['tail']:.12e} "
            f"phase_penalty="
            f"{optimal_result['random_to_optimal_tail_ratio']:.6e} "
            f"theta_random={random_result['theta']:.6f} "
            f"theta_opt={optimal_result['theta']:.6f}",
            flush=True,
        )

    # For random seeds, lower and upper samplers have the same modeled branch
    # law.  At a very high threshold, interior blends require two branches to
    # be high simultaneously, while the main stack has large atoms at 0 and 1.
    # The multiplier is deliberately configurable and separately labelled.
    for result in output["random_phase"]:
        result["base3d_endpoint_mixture_tail"] = (
            args.main_endpoint_mass * result["tail"]
        )
        result["main_endpoint_mass_assumed"] = args.main_endpoint_mass
    output_path = Path(args.output)
    output_path.write_text(
        json.dumps(output, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    return output


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--thresholds", default="1.1,1.175,1.2,1.25,1.3,1.32,1.35,1.38"
    )
    parser.add_argument("--horizontal-order", type=int, default=14)
    parser.add_argument("--vertical-order", type=int, default=4)
    parser.add_argument(
        "--main-endpoint-mass",
        type=float,
        default=0.9253578984375,
        help=(
            "P(T=0 or T=1); default is the 32-seed target130 pooled exact "
            "frequency.  The deterministic main-stack convolution gives "
            "0.924168719217358 and is reported as a numerical cross-check."
        ),
    )
    parser.add_argument(
        "--output",
        default="iid-perlin-saddlepoint.json",
    )
    return parser.parse_args()


if __name__ == "__main__":
    run(parse_args())

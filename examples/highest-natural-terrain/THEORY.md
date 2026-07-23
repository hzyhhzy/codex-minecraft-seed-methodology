# Theory and far-tail derivation

> **[中文](THEORY.zh-CN.md)**

This document explains why the record search became a search for an extreme
value of `overworld/base_3d_noise`, how that noise is assembled from Perlin
octaves, and how the unobserved tail beyond `1.3` was estimated without
expecting ordinary Monte Carlo to hit it.

The scope is Minecraft Java Edition 26.2, the default Overworld, and the
official-JAR local terrain and feature models described by this case study.
The probability calculations are mathematical models calibrated against real
Minecraft permutation tables. They are not exhaustive-world proofs.

## Coordinate and height convention

Technical material in this document uses block coordinates:

```text
topY  = Y coordinate of the highest packed-ice block
baseY = Y coordinate of the natural snow block under the spike body
H     = topY - baseY + 1
```

Displayed height is defined as:

```text
displayed height = topY + 1
```

Therefore `topY=303`, `topY=304`, and `topY=305` are respectively displayed
heights 304, 305, and 306. For the maximal `H=52` spike body,
`topY=baseY+51`. Keeping the raw coordinates in the equations avoids an
off-by-one change to the terrain predicate.

## 1. From a tall spike to a high terrain base

The Java 26.2 `SpikeFeature` random choices allow a maximum body height of 52
blocks. The exact H52 branch has probability `1/28,800` per real feature
attempt. Once H is fixed at 52, improving the record means raising the natural
snow base:

```text
baseY=252 -> topY=303
baseY=253 -> topY=304
baseY=254 -> topY=305
```

This decomposes the event into two very different problems:

1. find a terrain column with an exceptionally high, correctly surfaced snow
   base in the right biome; and
2. align that column with the rare H52 feature RNG state and a valid feature
   placement.

The analysis below studies the first problem's strongest numerical driver. It
does not silently multiply independent probabilities for the second problem;
the seed-derived systems and nearby columns are not all independent.

## 2. The upper slide creates sharp terrain gates

Let `S` denote the official `overworld/sloped_cheese` value at Y=248 after the
four Y=248 noise-cell corners have been bilinearly interpolated to the target
column. Before `squeeze`, the upper slide gives:

```text
Q248 = 0.32 S - 0.025
Q256 = -0.05
```

For a block coordinate `b` in the upper Y=248..256 density cell:

```text
t    = (b - 248) / 8
Q(b) = (1-t) Q248 + t Q256
```

Solid terrain at `b` requires, at minimum, `Q(b)>0`. Rearranging:

```text
S > [0.05 t/(1-t) + 0.025] / 0.32
```

| Required natural base | Necessary `S248` |
|---:|---:|
| `baseY=252` | `0.2343750000` |
| `baseY=253` | `0.3385416667` |
| `baseY=254` | `0.5468750000` |
| `baseY=255` | `1.1718750000` |
| `baseY=256` | no finite `S` can pass |

These are necessary gates, not height predictions. Caves/noodles may remove
solid terrain, and the surface rules still have to produce the required snow
base. At Y=256 the slide is fixed at `-0.05`; `squeeze` preserves the negative
sign, and the later removal paths do not turn it into ordinary positive
terrain. Consequently an ordinary fresh-Overworld terrain base at Y=256 is
strictly impossible under this model. This statement does not limit blocks
placed later by features or structures.

## 3. Why `base_3d_noise` is the critical variable

`sloped_cheese` combines climate-controlled terrain splines with
`base_3d_noise`. In the most favorable ice-spikes-compatible windswept-style
spline found in this study, the relevant parameters are approximately:

```text
offset      = -0.4033
factor      =  0.625
jaggedness  =  0
```

Evaluating that favorable baseline turns the `S248` gates into the following
optimistic raw-noise prerequisites:

| Technical target | Terrain base | Necessary raw `base3d` |
|---:|---:|---:|
| `topY=303` | `baseY=252` | about `1.0723` |
| `topY=304` | `baseY=253` | about `1.1765` |
| `topY=305` | `baseY=254` | about `1.3849` |

Over this range, the favorable spline contributes an offset of approximately
`-0.838`, so the raw gate is about `S_required+0.838`. This is a convenient
summary of that evaluated spline, not a universal identity for every climate
point.

There are two optimism layers in this table:

- the terrain spline is assumed to be at its favorable known value; and
- the tail calculation begins with one Y=248 density-grid value, whereas the
  actual column depends on four spatially related corners and interpolation.

Passing the raw gate is therefore necessary in the modeled favorable case,
but never sufficient for a snow base or an ice spike.

```mermaid
flowchart TD
    A[raw base3d at Y=248] --> B[climate terrain spline]
    B --> C[sloped_cheese S248]
    C --> D[upper-slide interpolation]
    D --> E[positive final terrain density]
    E --> F[caves, noodles, aquifers]
    F --> G[surface snow and getBaseHeight]
    G --> H[H52 SpikeFeature placement]
```

## 4. Construction of `base3d`

At block-corner Y=248 the official noise chunk evaluates density-cell
coordinates:

```text
C = (floor(blockX/4), 31, floor(blockZ/4)).
```

The lower and upper branches each contain sixteen Improved-Perlin samplers.
Using the official octave labels `j=-15,...,0`:

```text
w_j = 2^(-j-16)

L = sum(j=-15..0) w_j P^L_j
U = sum(j=-15..0) w_j P^U_j
```

The weights are:

```text
j=-15: 1/2
j=-14: 1/4
j=-13: 1/8
...
j=0:   1/65536
```

Thus the first three octaves carry seven eighths of the branch's nominal
weight. They do not determine the final value alone, but they dominate both
the high tail and cheap seed-level rejection.

The interpolation, or `main`, branch has eight octaves `j=-7,...,0`:

```text
M = sum(j=-7..0) 2^(-j) P^M_j
T = clamp(0.5 + M/20, 0, 1)

base3d = (1-T)L + T U
```

The names “min” and “max” are sometimes used for L and U in informal code.
They are misleading: the formula does not take `min(L,U)` or `max(L,U)`.
`T` chooses a convex blend, with nonzero point masses at `T=0` and `T=1`
because of the clamp. The complete stack contains 16+16+8=40 Perlin samplers.
Climate, erosion, continentalness, weirdness, and the terrain spline are not
part of `base3d`; they enter later through `sloped_cheese`.

## 5. One Improved-Perlin sampler

For a local fractional position `u=(u_x,u_y,u_z)`, one sampler is the
fade-weighted sum over the eight cube corners:

```text
P(u) = sum(corner c) W_c(u) <G_c, D_c(u)>.
```

`D_c` is the displacement from corner `c`, `G_c` is selected from
Minecraft's exact 16-entry gradient table, and `W_c` is the product of the
three fade/interpolation weights. This geometric construction makes nearby
coordinates smooth and strongly correlated; an extreme value is normally a
spatial peak, not an isolated independent draw.

The legacy sampler also applies vertical smear. At fixed Y=248:

```text
q   = frac(inputY + originY)
a   = yScale
m   = 31 a
eta = q - floor(min(q,m)/a + 1e-7F) a
```

Here `frac(x)=x-floor(x)`. The fade uses `q`, while the gradient dot products
use vertical displacements `eta` and `eta-1`. The discontinuity introduced by
this transformation is why the seed-derived Y origin phase materially changes
the positive tail.

For a lower/upper octave `j`, a useful phase coordinate is:

```text
phase_j =
    frac(originY_j + cellY * 684.412 * 2^j),
cellY = 31.
```

“Phase matching” does not mean that all forty waves share a single phase. It
means that the seed's dominant lower/upper octaves can all make favorable
contributions at one horizontal location, while the main stack selects the
stronger branch. The horizontal permutation phases must align as well.

The phase that optimizes a finite tail threshold is not the phase that
maximizes an octave's absolute endpoint. For example, the rate-optimal
`-15` phase changes substantially as the target moves deeper into the tail:

| Target `base3d` | `q_-15` | `q_-14` | `q_-13` | `q_-12` | `q_-11` | `q_-10` |
|---:|---:|---:|---:|---:|---:|---:|
| `1.30` | `.776611` | `.960783` | `.919010` | `.835464` | `.783081` | `.778611` |
| `1.32` | `.766267` | `.960783` | `.919010` | `.835464` | `.785880` | `.779738` |
| `1.35` | `.742234` | `.960783` | `.919010` | `.835464` | `.790948` | `.782195` |
| `1.38` | `.693482` | `.960783` | `.919010` | `.835464` | `.795792` | `.785334` |
| `1.3849` | `.684668` | `.960783` | `.919010` | `.835464` | `.796985` | `.786336` |

At target `1.30`, reusing the absolute-endpoint-optimal phase instead of
solving the finite-threshold optimum underestimates the modeled tail by about
40 times.

## 6. Continuous period and the integer-lattice caveat

Every Improved-Perlin permutation repeats after 256 noise coordinates. For
lower/upper, the lowest-frequency horizontal scale gives the shorter
continuous repeat:

```text
4 * 256 * 32768 / 684.412
  = 49,026.656458... blocks.
```

That repeat does not align the main stack. A common continuous X/Z period for
lower, upper, and main is:

```text
Pcell  = 5 * 256 * 32768 / 684.412
       = 61,283.3205729882 density cells

Pblock = 4 Pcell
       = 245,133.282291953 blocks.
```

For the main stack the same shift advances its lowest-frequency input by
4096, exactly 16 permutation periods. This is why the longer factor-five
period is used for the shared mother tile.

Minecraft samples integer density cells, but `Pcell` is not an integer.
Mapping a copy to:

```text
copyCell = round(motherCell + tileIndex * Pcell)
```

introduces up to half a density-cell displacement on each axis. The
low-frequency shape remains similar, while high-frequency details can change
substantially. Therefore the mother tile is a powerful lossy search device,
not an exact periodic equivalence.

Grid rounding must be applied to the complete field. It is incorrect to round
the `-15` peak and then independently add `-14`, because one common X/Z
displacement changes every octave and later octaves can move or create the
combined peak.

## 7. Building the tail one octave at a time

Ordinary Monte Carlo cannot directly resolve probabilities such as `1e-20`.
The approach used here permits sampling or numerical quadrature for each
component distribution, but combines the component laws deterministically.

Under an explicitly declared independent-corner approximation, the
conditional moment-generating function (MGF) for one Perlin sampler is:

```text
M_P(s | u) =
  product(corner c)
    [ (1/16) sum(gradient g)
        exp(s W_c(u) <g,D_c(u)>) ].
```

The horizontal phase is integrated by numerical quadrature. The vertical
smear boundaries are retained, and vertical phase is either integrated for
the random-phase population or optimized separately for the favorable-phase
population.

For ordinary probability mass functions, one lower branch could be assembled
recursively:

```text
f_-15 = distribution((1/2) P_-15)
f_j   = f_(j-1) * distribution(w_j P_j),
```

where `*` denotes convolution, not another Monte Carlo draw. Upper is handled
the same way. The main distribution is transformed through the clamp, keeping
the atoms at `T=0` and `T=1`, and the final blend is integrated:

```text
Pr(base3d > h)
  = integral Pr((1-t)L + tU > h) dF_T(t).
```

At the extreme thresholds in this study, the two main endpoint atoms dominate.
Their deterministically convolved total mass is `0.9241687192`; a direct
640-million-point histogram gives `0.9253578984`, a 0.13% cross-check.

### Exponential tilting and the saddlepoint

A direct floating-point FFT convolution has an absolute numerical floor near
the probabilities of interest. Instead define the cumulant-generating
function for weighted octave `j`:

```text
K_j(theta) = log E[exp(theta w_j P_j)]
K(theta)   = sum_j K_j(theta).
```

Choose `theta>0` so that:

```text
K'(theta) = h.
```

Then tilt each law:

```text
f_j^theta(x)
  = exp(theta x - K_j(theta)) f_j(x).
```

Under the tilted law the rare target lies near the center of the numerical
mass. The tilted component distributions can be convolved safely and then
multiplied by `exp(K(theta)-theta h)` to recover the original scale. A
saddlepoint/Bahadur--Rao approximation gives the fast tail estimate:

```text
Pr(L > h)
  ~= exp(K(theta)-theta h)
      / [theta sqrt(2 pi K''(theta))].
```

For a finite target, the favorable-phase calculation solves:

```text
K*(theta)  = sum_j max_q K_j(theta w_j, q)
K*'(theta) = h.
```

The random-phase calculation replaces each `max_q` with a deterministic
phase integral. No Monte Carlo is used to combine octaves in either case.

```mermaid
flowchart LR
    A[one-octave conditional laws] --> B[MGF / CGF]
    B --> C[solve saddlepoint theta]
    C --> D[tilt every octave law]
    D --> E[deterministic convolution]
    E --> F[integrate main clamp and phases]
    F --> G[restore original far-tail mass]
```

## 8. Pointwise tail result and calibration

The resulting modeled probability that one sampled Y=248 density-grid point
exceeds each threshold is:

| Raw `base3d` threshold | Favorable vertical phases | Random vertical phases |
|---:|---:|---:|
| `1.0723` | `1.73e-5` | `7.94e-8` |
| `1.1765` | `2.58e-7` | `2.23e-10` |
| `1.30` | `8.18e-12` | `1.15e-16` |
| `1.32` | `3.05e-13` | `1.62e-18` |
| `1.35` | `3.56e-16` | `5.98e-22` |
| `1.38` | `5.07e-20` | `1.83e-26` |
| `1.3849` | `8.73e-21` | `1.19e-27` |

The favorable-phase `topY=304` terrain gate is about 67 times rarer than the
`topY=303` gate. With vertical phases integrated, it is about 356 times
rarer. Earlier end-to-end observations suggested roughly 500 times as a
useful complete-event order of magnitude, but those observations did not come
from one frozen, unbiased population and are not a precise probability ratio.

The far-tail model was calibrated with real Minecraft-style permutations:

- 32 permutation sets with 20 million horizontal samples each, 640 million
  samples total; and
- 16 ordinary sequential seeds with 20 million samples each, 320 million
  samples total.

At thresholds `1.30..1.35`, actual-permutation marginal convolution and the
threshold-specific analytical model agree within about 6--15%. The
actual-permutation check at `1.38` retained the `1.30`-optimal phase and is
about four times lower, so it is not a like-for-like optimum. A factor-ten
uncertainty allowance near `1.38` is intentionally conservative.

The model is still not exact. All forty samplers are initialized sequentially
from one 64-bit seed, their permutations are finite, and their spatial phases
are related. Joint empirical blocks for `-15..-13` and `-15..-12` improved the
observable-range fit, but ordinary samples cannot populate their unobserved
deep tail. A future block-CGF importance sampler would address that dependence
more cleanly.

## 9. Empirical distribution versus a record-producing seed

![Empirical and modeled base3d distributions](figures/base3d-distribution-comparison.zh-CN.png)

The figure uses Chinese labels but the datasets are unambiguous:

- blue: 64 ordinary seeds, five million hashed Y=248 density-grid points per
  seed, 320 million samples total;
- orange: record seed `532837685`, five billion hashed points;
- green: the mathematical random-phase tail;
- dashed pink: the per-threshold favorable-phase envelope.

The ordinary sample has mean `-5.89e-7`, standard deviation `0.24448`, and
observed maximum `1.137045`. The selected record seed has mean `-1.95e-5`,
standard deviation `0.32845`, and observed maximum `1.241846`.

Its mean is not materially shifted upward; the distinguishing signal is a
broader distribution and a much heavier positive tail. Relative exceedance
rates at `0.8`, `0.9`, `1.0`, and `1.1` are approximately 10.13x, 13.59x,
18.02x, and 94.9x. At `1.1765`, the ordinary 320-million-point sample has no
hit; comparing the record seed's measured `1.272e-7` with the mathematical
random-phase estimate `2.23e-10` gives about 570x enrichment. That last ratio
mixes an empirical selected seed with a mathematical population estimate and
must be read only as a scale indicator.

The preserved numerical sources are
[`data/base3d-distribution-comparison.json`](data/base3d-distribution-comparison.json)
and
[`data/base3d-dense-tail-summary.csv`](data/base3d-dense-tail-summary.csv).

## 10. From one point to a seed maximum

One common continuous mother tile contains nominally:

```text
N = (Pblock/4)^2
  = 3,755,645,380.45 density-grid sites.
```

Those sites are not independent. A smooth peak contributes a cluster of
nearby exceedances. Let `theta_e(h)` be the extremal index, approximately the
reciprocal of the mean cluster size. Then:

```text
Pr(max_tile > h | seed phase)
  ~= 1 - exp[-theta_e(h) N q_seed(h)].
```

The measured medium-tail cluster geometry supports a planning range
`theta_e=0.2..0.7`, with `0.1..1` retained as broad sensitivity. A rigorous
upper bound is simply:

```text
Pr(max_tile > h) <= N p_point(h).
```

Seed-to-seed vertical phase heterogeneity also matters. The correct random-seed
average is:

```text
P_seed(h)
  = E_phase{1 - exp[-theta_e(phase,h) N q(h | phase)]},
```

not `1-exp[-theta_e N E(q)]`. At moderate thresholds the latter is a Jensen
upper-side approximation. At `h=1.3849` the event is sufficiently rare that
linearization is safe.

Applying the random-phase tail and `theta_e=0.2..0.7` gives one seed with a
`base3d`-capable common-tile point above `1.3849` per approximately:

```text
3.19e17 .. 1.12e18 ordinary 64-bit seeds.
```

Across all `2^64` Java seed values, the central model therefore predicts only
about 16.5..57.9 raw-`base3d`-capable seeds. Allowing a full factor-ten model
error widens that count to about 1.65..579.

## 11. What this says about `topY=305`

The previous count is emphatically not a count of valid `topY=305` ice-spike
worlds. Each raw-noise-capable opportunity must still survive:

- the joint geometry and bilinear interpolation of four Y=248 corners;
- a sufficiently favorable ice-spikes climate and terrain spline;
- official final density, caves/noodles, aquifers, and surface snow;
- a genuine natural base at `baseY=254`;
- the `1/28,800` H52 random branch at a usable source chunk;
- placement filters, neighboring writes, and ordered feature replay.

These filters are correlated, so multiplying guessed marginal probabilities
would give false precision. Nevertheless, beginning with only tens of
optimistic raw-noise-capable seeds in all `2^64` values and then adding several
rare requirements makes **zero valid `topY=305` spikes in the complete seed
space entirely plausible**.

It is not a non-existence proof. The period-to-lattice conversion is
approximate, the far tail has model uncertainty, the four-corner joint tail is
not yet derived, and other generation histories are outside this local model.
A proof would need certified continuous bounds or an exhaustive equivalence
reduction plus exact enumeration, followed by the complete biome, terrain,
surface, and feature predicates.

## 12. Limits of the derivation

Keep the following boundaries attached to every reuse of these numbers:

- The raw gates assume the most favorable known compatible spline.
- A single-point tail is not the four-corner terrain-column probability.
- The Perlin corner factorization and cross-octave independence are modeled
  approximations, although they were calibrated on real permutations.
- Favorable-phase probabilities condition each octave on a
  threshold-specific best phase. They are not random-seed probabilities.
- The common period is exact in continuous noise coordinates but only
  approximate after rounding to Minecraft's integer density lattice.
- The extremal-index range is fitted from much lower, observable thresholds.
- Neither caves, surface snow, climate, H52, nor feature order is contained in
  the `base3d` tail.
- The official-JAR local reference omits some complete saved-world effects,
  including structures, blending, and arbitrary load history.

The positive `topY=304` records in this case are backed by official-JAR local
terrain checks and ordered feature replay. The `topY=305` discussion is a
carefully calibrated rarity model, not a claimed discovery and not a theorem.

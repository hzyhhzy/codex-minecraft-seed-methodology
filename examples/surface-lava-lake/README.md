# Surface Lava Lakes: A Two-Stage Seed-Filtering Case Study

This example records a reusable method for finding Minecraft Java Edition 26.2
seeds with a surface lava lake near a fixed point. The original search used the
64 chunks at `chunkX, chunkZ = -4..3`, approximately the block square
`[-64, 63] × [-64, 63]` around `(0, 0)`.

The important result is not the lava-lake predicate itself. It is the shape of
the solution:

1. reproduce the cheap placement decisions exactly;
2. instantiate expensive world-generation state only for survivors;
3. sample only the terrain volume the feature inspects;
4. send the small surviving set to a substantially more faithful local
   generator;
5. validate a few regressions in complete official worlds;
6. profile the whole pipeline before considering a GPU port.

The code is intentionally version-locked. It is a case study and reference
implementation, not a promise that the same constants or private server APIs
will work in another Minecraft release.

## Selected files

| File | Role |
|---|---|
| [`LavaSeedFilter.java`](src/main/java/mcseed/LavaSeedFilter.java) | Fast placement, biome, noise-terrain, aquifer, shape, and boundary candidate filter. |
| [`LocalLakeVerifier.java`](src/reference/java/mcseed/LocalLakeVerifier.java) | Higher-fidelity verifier over locally generated `ProtoChunk` instances. |
| [`LocalChunkPipeline.java`](../../shared/java/mcseed/LocalChunkPipeline.java) | Shared in-memory `BIOMES → NOISE → SURFACE → CARVERS` pipeline. |
| [`ThreadScalingBenchmark.java`](src/reference/java/mcseed/ThreadScalingBenchmark.java) | Same-JVM scaling benchmark with deterministic result comparison. |
| [`RngPrefilterBenchmark.java`](src/reference/java/mcseed/RngPrefilterBenchmark.java) | Isolates the official Java placement-RNG cost. |
| [`rng_prefilter_bench.cu`](cuda/rng_prefilter_bench.cu) | CUDA microbenchmark for the placement gate only. |

The repository-level [`scripts/`](../../scripts/) directory provides shared,
cross-platform setup, compilation, execution, and benchmark runners. The setup
script verifies the pinned outer and inner JAR hashes and extracts 39 libraries;
the run helper executes only the named research class, not the Minecraft server
main program.

From the repository root:

```bash
python scripts/setup_minecraft.py
python scripts/build_examples.py --official

# Fast scan: firstSeed count, followed by options.
python scripts/run_official.py mcseed.LavaSeedFilter 0 100000 --threads=16 --quiet

# Higher-fidelity local check: firstSeed count minChunk maxChunk.
python scripts/run_official.py mcseed.LocalLakeVerifier 51 1 -4 3

# Same-JVM 1/2/4/8/16-worker benchmark.
python scripts/run_official.py mcseed.ThreadScalingBenchmark 3000 1000
```

Do not copy generated `.cache/`, `build/`, `logs/`, `.jfr`, `.exe`, or complete
world directories into a methodology repository. Preserve benchmark evidence
as text or tables, and make the inputs and commands reproducible instead.

## The vanilla 26.2 mechanism

For `minecraft:lake_lava_surface`, the relevant placement chain is:

1. a rarity filter with probability approximately `1/200` per source chunk;
2. `in_square`, which draws an X and Z inside that chunk;
3. `WORLD_SURFACE_WG`, which selects Y;
4. a biome feature filter;
5. the lake feature's randomized shape and boundary validation.

Java 26.2 uses Xoroshiro for decoration. In this version the surface lava lake
is in generation step `1` (`LAKES`) at feature index `1`, so the feature seed
offset is:

```text
featureIndex + 10000 * generationStep = 1 + 10000 = 10001
```

That number is a version-specific fact, not a stable API. A wrong generation
step, feature index, or call order produces plausible-looking but unrelated
coordinates.

For 64 source chunks, the expected number of rarity successes is `64/200 =
0.32`. The chance that at least one chunk passes is:

```text
1 - (199/200)^64 ≈ 27.44%
```

This selectivity is valuable because roughly 72.6% of seeds can be rejected
before allocating a `RandomState` or evaluating terrain noise.

After placement, vanilla creates a `16 × 16 × 8` boolean lake volume by taking
the union of four to seven randomized ellipsoids. The implementation checks the
six-neighbor boundary of that volume. Above the midpoint (`localY >= 4`), a
boundary liquid rejects the placement. Below it, a boundary block must be solid
or already lava. These details matter: testing only the origin block or the
heightmap produces many false positives.

## Stage 1: fast candidate filtering

[`LavaSeedFilter`](src/main/java/mcseed/LavaSeedFilter.java) follows the
placement order source chunk by source chunk. Its most important optimization
is deliberately simple:

```text
placement RNG first
    └─ no rarity hit in any of 64 chunks → reject without RandomState
       rarity hit → lazily create RandomState and continue
```

For each rarity hit it then:

- draws the in-chunk X/Z position with the official `WorldgenRandom`;
- asks the vanilla generator for `WORLD_SURFACE_WG` Y;
- checks whether the sampled biome includes the placed feature;
- advances the same random stream through the exact lake-shape draws;
- constructs a vanilla `NoiseChunk` with the overworld density router, default
  fluid picker, empty beardifier, and empty blender;
- interpolates only the required `16 × 16 × 8` terrain box;
- applies the vanilla boundary predicate and returns on the first match.

The small-box sampler is a useful pattern for other features. It aligns the
requested block box to the generator's noise-cell width and height, advances
the interpolation slices in vanilla order, and samples only cells intersecting
the feature volume. `--verify-sampler` in the original runner compared all
2,048 sampled states against `getBaseColumn` for the same columns and failed on
any mismatch. A custom sampler should have an equivalent oracle before it is
used for millions of seeds.

This fast layer uses real 26.2 registry data, Xoroshiro, density functions,
noise terrain, biome source, and aquifer. It deliberately does **not** include:

- structure beardifier effects;
- surface material replacement;
- caves and ravines from carvers;
- earlier placed features or complete feature ordering;
- old-chunk blending.

It is therefore a high-quality candidate filter, not a block-for-block model of
a saved world.

## Stage 2: local vanilla-like verification

The shared [`LocalChunkPipeline`](../../shared/java/mcseed/LocalChunkPipeline.java)
loads the official data-pack registries and creates fresh `ProtoChunk` objects.
For each requested chunk it executes:

```text
BIOMES → NOISE → SURFACE → CARVERS
```

The carver stage reproduces the vanilla `17 × 17` origin-chunk search around a
target chunk. A single `RandomState` is shared across chunks of the same seed,
and generated chunks are cached by packed chunk position.

[`LocalLakeVerifier`](src/reference/java/mcseed/LocalLakeVerifier.java) repeats
the placement RNG, reads `WORLD_SURFACE_WG` from the generated origin chunk,
uses the seed-perturbed `BiomeManager`, and reads boundary blocks from the
origin or neighboring chunks as necessary. Chunk generation remains lazy: a
rarity hit that does not inspect a neighboring chunk does not generate it.

This stage is far more expensive, so it belongs after the candidate filter. It
still omits structures, old-chunk blending, and earlier placed features. It is
best described as the last in-memory verifier before complete-world testing,
not as the final authority.

## Validation ladder

A reusable seed-search project should validate independent layers, rather than
only comparing the final number of matches.

### 1. Sampler equivalence

Compare the custom interpolated noise box with a slower official column API at
every sampled block. This catches cell alignment, floor division, interpolation
order, Y indexing, aquifer, and default-block mistakes.

### 2. Fast versus local verification

For candidate seeds, compare placement coordinates and outcomes between the
small-box filter and the `SURFACE/CARVERS` local verifier. Differences should be
explained by a declared fidelity gap, not silently normalized away.

### 3. Complete official worlds

Generate the target chunks with the official 26.2 server, save the world, and
scan the MCA/NBT data near the predicted origin. Three retained regression
seeds were checked this way:

| Seed | Predicted lake origin | Official-world result |
|---:|---:|---|
| `51` | `(61, 64, 30)` | Corresponding exposed surface lava lake found. |
| `82` | `(5, 63, 36)` | Corresponding exposed surface lava lake found. |
| `94` | `(-39, 69, -42)` | Corresponding exposed surface lava lake found. |

Three positive examples are useful regressions, but they are not a statistical
precision/recall study. A portable project should retain both positive and
negative official-world fixtures, record the exact server hash and generation
commands, and automate the final region scan. Merely finding high-altitude lava
nearby is weaker evidence than matching the predicted feature origin and shape.

### 4. Parallel determinism

The thread benchmark scans the exact same seed interval at every thread count
and compares the complete ordered list of matches. On a 10,000-seed check, both
one and sixteen threads returned the same 251 seeds. Correctness comparison is
part of the benchmark, not a separate afterthought.

## CPU benchmark results

Test system: Ryzen 9 5950X, 16 cores / 32 hardware threads. One initialized JVM
and one immutable `LavaSeedFilter` were shared. Every worker owned its mutable
`WorldgenRandom`, `RandomState`, `NoiseChunk`, and sampling arrays. Continuous
seed ranges were statically partitioned, futures were consumed in range order,
and output therefore remained seed-sorted.

After warm-up, the same 3,000 seeds were measured in three differently ordered
rounds and the median was reported:

| Workers | Median seeds/s | Speedup | Parallel efficiency |
|---:|---:|---:|---:|
| 1 | 269.7 | 1.00× | 100.0% |
| 2 | 399.4 | 1.48× | 74.0% |
| 4 | 758.8 | 2.81× | 70.3% |
| 8 | 1,512.3 | 5.61× | 70.1% |
| 16 | 2,803.5 | 10.40× | 65.0% |

Two longer checks bracket the practical result:

- the same 10,000 seeds: `263.4 seeds/s` on one thread and `2,472.8
  seeds/s` on sixteen threads, a `9.39×` speedup;
- 100,000 seeds on sixteen threads: `2,960.2 seeds/s`.

The defensible summary for this machine is therefore **roughly 9.4–10.4×
speedup and 2,500–3,000 seeds/s at 16 workers**, not an ideal 16×. The observed
limits were allocation and reconstruction of `RandomState`, density-router
rewrites, Perlin noise, garbage collection, and memory bandwidth—not a shared
lock in the scan loop.

Benchmarking lessons:

- initialize registries once and exclude their several-second startup from the
  steady-state rate;
- use one long-lived JVM and sufficiently large ranges;
- warm both single-thread and parallel paths;
- vary the order of thread-count trials to reduce thermal/turbo bias;
- compare full ordered outputs at every concurrency level;
- fix heap size for formal comparisons (the original scaling run used
  `-Xms8g -Xmx8g`);
- remember that creating a new thread pool for every short trial is included in
  the measured time here.

Static contiguous partitioning has low scheduling overhead, but seeds that pass
the rarity gate are much more expensive than immediate rejects. For very small
ranges this can create load imbalance; use larger ranges or bounded work blocks
before reaching for fine-grained per-seed tasks.

## Why the GPU did not help end to end

The CUDA kernel in [`rng_prefilter_bench.cu`](cuda/rng_prefilter_bench.cu)
implements only the Xoroshiro decoration seed and 64 rarity tests. On an RTX
4060 it reached approximately **1.1–1.3 billion seeds/s**. The official Java
RNG-only benchmark already reached about **522,000 seeds/s on one CPU core**.

That headline GPU rate is misleading for the complete search. Placement RNG
was only about **0.057%** of the fast filter's wall time. Even making that phase
free would move a 300 seeds/s pipeline to only about 300.17 seeds/s. This is a
direct Amdahl's-law result, not a CUDA optimization failure.

A GPU front end could matter only after porting most of the expensive survivor
work as well:

- `RandomState` and the density router;
- Java-compatible double-precision Perlin/ImprovedNoise behavior;
- heightmap and biome sampling;
- aquifer decisions;
- the `16 × 16 × 8` shape-boundary terrain sample.

The CPU should still perform the branch-heavy `SURFACE/CARVERS/features` final
verification on the small survivor set. For the original 100 seeds/s goal, the
16-thread CPU implementation was already about 25–30 times faster than needed.

The CUDA code also demonstrates several portability traps: Java's signed
overflow must be reproduced with defined unsigned arithmetic, the low 32 bits
of `WorldgenRandom.nextLong()` are sign-extended, and the float rarity threshold
must match Java's 24-bit `nextFloat()` comparison. Always cross-check GPU hit
counts against an independent official-Java implementation; a CPU function
compiled from the same CUDA source can share the same bug.

## Important pitfalls

- **Pin the exact server artifacts.** The prototype used the official 26.2
  outer server JAR SHA-1
  `823e2250d24b3ddac457a60c92a6a941943fcd6a` and inner server JAR SHA-256
  `183c0499c5f855570ee487dd38e141a53f0121f83a0b07a3bac2d8b6698823e8`.
  It expected 39 runtime library JARs and Java 25 or newer.
- **Private server internals are brittle.** The fast and shared pipelines use
  reflection to obtain `globalFluidPicker` and the empty beardifier marker.
  Fail loudly on a version mismatch instead of silently substituting terrain.
- **Use floor division at negative coordinates.** `/` is not a replacement for
  `Math.floorDiv` when boxes or chunks cross zero.
- **Keep height conventions explicit.** `getBaseHeight` returns a first-air
  style value, while chunk heightmap APIs and feature origins can differ by one.
  Preserve dedicated off-by-one regressions.
- **Do not reorder random calls.** Placement, biome rejection, shape draws, and
  feature simulation share a stream. An optimization that skips a draw changes
  every later decision.
- **Do not assume biome APIs are interchangeable.** The fast layer samples the
  biome source, while the local layer has access to a seed-perturbed
  `BiomeManager` and generated chunk biomes. Treat this as part of the fidelity
  boundary and regression-test it at biome edges.
- **Features cross chunk borders.** The lake box is centered around an in-chunk
  origin but extends eight blocks horizontally. Local verification must lazily
  load neighboring chunks rather than clipping the box to its source chunk.
- **The local verifier is still not a saved world.** Structures, blending, and
  earlier features can change boundary blocks. Feature ordering matters whenever
  previous writes affect placement or shape validation.
- **RNG rarity is not final selectivity.** About 27.44% of seeds have a rarity
  hit in the 64 chunks, but only about 2.5% survived the complete fast predicate
  in a representative 10,000-seed interval.
- **Quiet mode should not imply free output storage.** The original scan still
  accumulated boxed matching seeds so it could preserve and compare ordering.
  A production count-only benchmark should avoid retaining results.
- **Close data-pack resources.** `LocalChunkPipeline` owns resources loaded by
  `WorldLoader` and implements `AutoCloseable` for a reason.
- **Keep logs inside the project working directory.** Minecraft/Log4j writes a
  relative `logs/` directory during registry initialization.

## Portable workflow

When adapting this case study to another feature or Minecraft version:

1. Pin the server and libraries by cryptographic hash.
2. Resolve the placed feature from registries; verify its generation step,
   feature index, modifiers, count, and RNG implementation.
3. Compute the cheap gate's expected selectivity before writing terrain code.
4. Implement the exact placement gate and keep expensive state lazy.
5. Reproduce only the smallest terrain volume the feature actually reads.
6. Validate custom sampling block-for-block against a slower official oracle.
7. Add a local `BIOMES/NOISE/SURFACE/CARVERS` verifier for survivors.
8. Retain complete-world positive and negative regressions.
9. Benchmark each phase separately, then benchmark the end-to-end pipeline.
10. Add concurrency only after single-thread outputs are stable, and compare the
    complete ordered result at every worker count.
11. Consider a GPU only if profiling shows that a sufficiently large,
    data-parallel phase dominates total wall time.

That sequence is the transferable result of the surface-lava-lake experiment:
make cheap exact decisions first, spend fidelity only on survivors, and let
measured end-to-end cost—not an attractive microbenchmark—choose the next
optimization.

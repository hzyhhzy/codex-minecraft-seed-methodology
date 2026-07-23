# Algorithm and usage

> **[中文](ALGORITHM_AND_USAGE.zh-CN.md)**

This document describes the final search policy that produced the frozen
height-305 result set, the interfaces between its stages, and the source
snapshot preserved with this case.

It is deliberately more precise than a normal usage guide. This was a
research pipeline assembled and changed during a record search, not a polished
turnkey miner. The exact front-door plan and result table survived, but the
byte-identical frozen remote source tar was unavailable when this public
snapshot was assembled. In particular, the included H52 CUDA and preliminary
Java verifier are readable post-freeze descendants, and the exact final
remote `v6` runner was not captured as a complete local closure. Do not claim
that a single command here rebuilds the frozen binaries or reproduces the
original 23-result campaign.

## Coordinate convention and exact target

Code, formulas, filenames, and CSV fields use raw block coordinates:

```text
topY = Y coordinate of the highest packed-ice block
displayed height = topY + 1
ice-spike body height = topY - baseY + 1
```

The production predicate was:

```text
Minecraft Java Edition 26.2, default Overworld
baseY >= 253
ice-spike body height = 52
topY >= 304
feature attempt = 1
search anywhere inside the world border
```

Thus a retained technical result with `baseY=253`, `topY=304`, and body
height 52 is called **height 305** in human-facing prose. The earlier
`topY=303` record is called height 304.

The production system was allowed to miss seeds and coordinates. Its objective
was verified height-305 discoveries per hour, not exhaustive recall.

## Fidelity ladder

The pipeline has several distinct evidence levels:

1. **Seed-level statistical gates.** Cheap, intentionally lossy predictors of
   whether a seed has a heavy positive `base3d` tail.
2. **Coordinate-level `base3d` scan and refinement.** Full `base3d`
   evaluations at retained grid points, preceded by lossy early exits.
3. **GPU H52 placement-RNG expansion.** Exact attempt-1 height RNG around
   retained mother peaks, but no terrain or biome proof.
4. **Official-JAR preliminary terrain check.** Official 26.2 noise, biome,
   surface, base-height, and necessary density checks.
5. **Ordered LocalChunk feature replay.** Real local terrain blocks and
   ordered `SpikeFeature` writes for the candidate and its modeled
   predecessors.

Only rows that passed levels 4 and 5 were published in
[`data/verified-topY304.csv`](data/verified-topY304.csv). The labels used in
the frozen table are:

- `PRELIMINARY_PASSED`: the official-JAR terrain stage retained the row;
- `VERIFIED_EXACT`: ordered LocalChunk replay placed the spike with the
  recorded base and top.

`VERIFIED_EXACT` is exact relative to the documented local replay model. It
does not reconstruct every possible structure, preceding placed feature,
blend state, or saved-world chunk-ticket history.

## Source map

Read [`src/README.md`](src/README.md) before using the code. The table below is
the map of the curated snapshot. It is a **readable post-freeze research
snapshot and source map**, not byte-identical production source and not a
promise that every historical build wrapper is portable.

| Path | Role |
|---|---|
| `src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/deep-26-15-10-n10-250k-progressive13.plan` | Exact final fixed-threshold front-gate plan |
| `src/research-snapshot/cuda/base3d_grid_scan.cu` | Full `base3d` oracle, binary record definitions, and fallback modes |
| `src/research-snapshot/cuda/base3d_dominant_threshold.cuh` | Dominant-octave exact early-reject evaluator |
| `src/research-snapshot/cuda/base3d_single_pair_threshold.cuh` | Lossy first-pair cutoff used by final refinement |
| `src/research-snapshot/cuda/base3d_grid_scan_dominant_candidate.cu` | Tile/refine readable descendant |
| `src/research-snapshot/cuda/base3d_grid_scan_phase_gate_candidate.cu` | Cheap seed-phase front gate |
| `src/research-snapshot/cuda/base3d_grid_scan_phase_fixed_candidate.cu` | Fixed-threshold phase scheduler |
| `src/research-snapshot/cuda/progressive_phase_gate_stream.cu` | Progressive `-15/-14/-13` phase features |
| `src/research-snapshot/cuda/base3d_grid_scan_multistage_candidate.cu` | Configuration-driven phase and sample front end |
| `src/research-snapshot/cuda/base3d_tile_h52_expander.cu` | Reviewed H52 expansion oracle descendant |
| `src/research-snapshot/cuda/base3d_tile_h52_expander_packed_pipeline.cu` | Packed, overlapped H52 batch descendant |
| `src/research-snapshot/experiments/cheap_phase_gate_20260722/` and `progressive_octave_gate_20260722/` | Frozen phase-model lookup tables |
| `src/research-snapshot/src/main/java/mcseed/terrain/TileH52OfficialVerifier.java` | Preliminary official-JAR verifier descendant |
| `../ice-spike-height/src/reference/java/mcseed/LocalChunkSpikeVerifier.java` | Shared ordered LocalChunk replay core |
| `src/reference/java/mcseed/LocalChunkOfficialResultVerifier.java` | Preserved terminal adapter from preliminary rows to exact LocalChunk rows |
| `src/research-snapshot/scripts/build-base3d-multistage-candidate.ps1` | Original-layout Windows CUDA front-gate build |
| `src/research-snapshot/scripts/build-base3d-dominant-candidate-linux.sh` | Original-layout Linux CUDA tile/refine build |
| `src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/multistage_output_adapter_26_15_10_n10_250k.py` | Validates and adapts final front-gate output |
| `src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/run-fast-finalizer-ab.sh` | Historical A/B invocation contract for the fast finalizer; environment-specific and not runnable here |

Several older experimental CUDA files are retained because they explain the
evolution of the design. They are not all required by the final path. The
standalone `fast_finalize_campaign.py` and exact remote runner are not included;
their file contracts are documented below from reviewed local evidence.

## Final production chain

### Stage 0: directed raw-seed batches

Each GPU lane received a signed start seed, a raw count, and a direction
`+1` or `-1`. The final batch size was five million raw seeds. Lanes used
disjoint intervals in production.

A completed interval was not considered durable merely because temporary
files existed. The runner appended a ledger row only after downstream
verification and publication had reached its defined terminal state. The
runner/ledger automation itself is not completely reproduced by the curated
snapshot.

### Stage 1: fixed dominant-octave phase gates

Before constructing all Perlin permutation tables for a seed, the GPU derived
cheap Y-origin phase features from the dominant lower/upper octave pairs.
There was no per-batch top-N ranking. Fixed thresholds made the admission rule
independent of the other seeds in a batch:

| Cumulative feature set | Score threshold | Intended cumulative retention |
|---|---:|---:|
| lower/upper `-15` | `0.397521377` | about 20% |
| through lower/upper `-14` | `1.2486385` | about 5% |
| through lower/upper `-13` | `3.84906721` | about 1% |

![Progressive phase-gate weights and fixed cutoffs](figures/progressive-phase-weight-curves.png)

These scores are learned lookup-table scores, not raw octave amplitudes and
not `base3d` values. This gate is intentionally lossy. Of the first three
known technical `topY=304` examples, seeds `81786104` and `532837685`
survived the final progressive phase policy while `402922133` did not.

### Stage 2: cumulative tail sampling

Survivors entered a deterministic cumulative point sequence. Later stages
continued the same prefix instead of resampling unrelated points:

| Total sampled points | Predicate |
|---:|---|
| 12,500 | count of `base3d >= 0.8` is at least 26 |
| 50,000 | count of `base3d >= 0.9` is at least 15 |
| 250,000 | count of `base3d >= 1.0` is at least 10 |

The corresponding minimum observed rates are 0.208%, 0.030%, and 0.004%.
Counters stop being updated after their last predicate, so the output records
the denominator attached to each metric.

The final phase-plus-sampling front admitted roughly 4,540 seeds from a
five-million batch, about 0.0908%. A survivor is only enriched for a heavy
global `base3d` tail. It is not known to contain an ice-spikes biome, a
`baseY=253` platform, or an H52 placement.

### Stage 3: front-output validation and adaptation

The multistage executable writes:

```text
raw_offset,seed,total_points,n08,n09,n10,max,phase_features,
n08_points,n09_points,n10_points
```

The adapter verifies:

- `seed == start_seed + direction * raw_offset`;
- unique in-range offsets;
- final denominators `12500`, `50000`, and `250000`;
- `n08>=26`, `n09>=15`, and `n10>=10`;
- six phase features and a finite sampled maximum.

It then writes:

- a sorted full-metrics CSV;
- a legacy-compatible `prefilter.csv`;
- a JSON sidecar containing policy parameters and SHA-256 values.

The compatibility CSV has fields:

```text
rank,seed,points,n07,n08,n09,max,elapsed_ms
```

`points=0` and `n07=0` mean “not applicable to this mixed-denominator
policy”; they must not be interpreted as measured zeros.

### Stage 4: common-tile scan and local refinement

For every selected seed, the final refiner used:

```text
coarse grid step:                  64 blocks
lossy lower/upper -15 pair cutoff: 0.60
full coarse base3d threshold:      0.92
local radius around coarse hit:    32 blocks
local refinement step:             4 blocks
strict retained base3d threshold:  1.17
top-K limit:                       0 (unlimited)
coarse-hit capacity:               1,000,000
```

The exact batch-mode argument vector is:

```text
tile-refine-batch MANIFEST 64 0.92 32 4 1.17 0 1000000
```

The `0.60` first-pair cutoff is compiled in with
`DOMINANT_LOSSY_STAGE1_CUTOFF=0.60`; it is not a command-line argument.
Retained points are evaluated by the full `base3d` implementation. The cutoff
therefore introduces false negatives, not approximate `base3d` values in the
output.

The scanned common tile is approximately 245,133.282 blocks on each axis.
Replicas on Minecraft's integer density lattice are not exactly identical, so
all copied coordinates must be recomputed or checked at their true world
coordinates downstream.

### Stage 5: H52/R48 GPU expansion

Refined mother peaks were clustered, copied across the world border, and
expanded through source chunks within radius 48. The packed GPU kernel tested
the exact first-attempt decoration RNG needed for:

```text
lift = 3
cone height = 10
rare tall-spike branch succeeds
extra height = 39
body height H = 52
```

This event has probability `1/28,800` per eligible real attempt. The GPU stage
knows the seed, source chunk, feature X/Z, attempt, mother peak, replica, and
distance. It does not know whether the feature position is in the correct
biome or on a real snow surface.

Production retained attempt 1 only. Attempts 2 and 3 depend on terrain and
earlier feature writes and were intentionally left out of the high-throughput
path.

### Stage 6: official Java preliminary verification

`TileH52OfficialVerifier` loads the official Java 26.2 registries and
Overworld noise settings in a command-line JVM. It does **not** launch the
Minecraft client or server main program.

For every H52 coordinate it checks, in increasing cost order:

1. staged/fuzzy ice-spikes biome conditions;
2. the four Y=248 `sloped_cheese` corners needed by the top density cell;
3. official biome at the actual feature position;
4. official `getBaseHeight`;
5. cave/noodle effects represented by the official height call;
6. the real surface block and candidate snow base.

For the record target, production used `minimumBaseY=253`, 52 worker threads,
and `attemptPolicy=first`. Its output is still labeled `PRELIMINARY`: it has
not yet replayed all packed-ice writes in feature order.

### Stage 7: ordered LocalChunk replay

Every preliminary positive was fed to
`LocalChunkOfficialResultVerifier`, which uses the shared
`LocalChunkSpikeVerifier` machinery. It generates the touched local chunks,
replays modeled predecessor sources and attempts in order, observes their
packed-ice writes, and then replays the candidate `SpikeFeature`.

Terminal rows are either:

- `VERIFIED_EXACT`, with `actual_base_y`, `actual_top_y`, and actual height;
- `REJECTED`.

The final publisher required the preliminary target count to equal the
LocalChunk terminal-row count. A row entered the public result table only
when both stages agreed.

### Stage 8: publication and cleanup

The reviewed `fast_finalize_campaign.py` used in production validated all
per-seed files before publishing a manifest or readiness marker. Its source is
not in this curated snapshot; the retained A/B harness records its invocation
and fail-closed contract. The production automation preserved:

- batch start/count/direction and selected-seed count;
- policy and executable provenance;
- front-output and manifest hashes;
- official summary;
- LocalChunk result rows;
- an append-only completed-interval ledger;
- the compact public result row.

Large `.refine.bin` and `.h52bin` files are reproducible intermediates. They
may be deleted only after the official and LocalChunk terminal outputs have
been validated and the completed interval has been durably ledgered.

## File contracts

### Refine batch manifest

One whitespace-delimited job per line:

```text
<seed> [output.refine.bin]
```

Blank lines and `#` comments are ignored. `-` discards candidate output.

The refine binary is an x86/native-ABI array of 24-byte records:

```text
uint64 linear_index
int32  block_x
int32  block_z
double base3d
```

It has no magic header. Check that the file length is divisible by 24. Treat it
as little-endian x86 research data rather than a stable cross-platform format.

### H52 batch manifest

One whitespace-delimited job per line:

```text
<seed> <input.refine.bin> [output.csv-or-h52bin]
```

CSV output has:

```text
seed,mother_x,mother_z,mother_base3d,tile_x,tile_z,
replica_x,replica_z,source_chunk_x,source_chunk_z,
attempt,failed_prefix,feature_x,feature_z,distance
```

Production used compact `.h52bin` output. Its explicit little-endian
`H52CAND1` v1 contract is:

```text
header: 40 bytes
record: 52 bytes
flags bit 0: exact attempt-1 data
file size = 40 + count * 52
```

Each record stores mother X/Z and `base3d`, tile and replica indices, source
chunk X/Z, feature X/Z, and distance. The Java verifier checks magic, version,
sizes, flags, seed, count, and exact file length before accepting it.

### Campaign manifest

The finalizer emits:

```text
rank,seed,n08,n09,sampled_max,mother_candidates,h52_candidates,
refine_file,h52_file,radius
```

`TileH52OfficialVerifier` also accepts a smaller CSV containing `seed` plus
`input` or `h52_file`, and an optional `output`.

### Official output

Per-seed preliminary CSV:

```text
seed,source_chunk_x,source_chunk_z,attempt,rng_status,
feature_x,feature_z,base_y,packed_ice_top_y,top_face_y,tier,
actual_base3d_y248,s248,mother_x,mother_z,mother_base3d,
tile_x,tile_z,replica_x,replica_z,distance,status
```

`packed_ice_top_y` is raw `topY`. `top_face_y` is `topY+1`.

## Building the preserved components

### Requirements

- NVIDIA CUDA toolkit with C++17-capable `nvcc`;
- an NVIDIA GPU compatible with the selected architecture; final production
  used two RTX 4090D GPUs and `sm_89`;
- Python 3;
- JDK 25 or newer for Minecraft Java 26.2 classes;
- the pinned official 26.2 server bundle and its 39 libraries;
- enough temporary space for per-seed refine and H52 files.

The repository does not redistribute Mojang binaries. From the repository
root, prepare the pinned runtime with:

```bash
python scripts/setup_minecraft.py
```

The pinned artifacts are:

```text
official outer server bundle SHA-1:
823e2250d24b3ddac457a60c92a6a941943fcd6a

inner server-26.2.jar SHA-256:
183c0499c5f855570ee487dd38e141a53f0121f83a0b07a3bac2d8b6698823e8

bundled library count: 39
```

### CUDA front gate on Windows

From `examples/highest-natural-terrain`:

```powershell
.\src\research-snapshot\scripts\build-base3d-multistage-candidate.ps1 `
    -CudaArch sm_89 -SampleThreads 128
```

The historical PowerShell builder also records the compiler log and SHA-256.
The mirror under `src/research-snapshot/` preserves its expected sibling
`cuda/` and `experiments/` layout. Its output is
`src/research-snapshot/build/cuda/`.

The multistage source is ordinary CUDA C++ and can be built on Linux, but the
snapshot does not currently claim a validated one-click Linux front-gate
builder. Preserve the original relative include relationships when adapting
it.

### CUDA tile refiner on Linux

The final production compile-time policy was:

```bash
mkdir -p build/cuda

CUDA_ARCH=sm_89 \
DOMINANT_SCAN_THREADS=256 \
DOMINANT_SKIP_KEY_DEDUP=1 \
DOMINANT_LOSSY_STAGE1_CUTOFF=0.60 \
bash src/research-snapshot/scripts/build-base3d-dominant-candidate-linux.sh \
    src/research-snapshot/cuda \
    build/cuda/base3d_grid_scan_record060_t092
```

The build script prints SHA-256 values for the source closure and output
binary. Change `CUDA_ARCH` for another GPU only after rerunning correctness
and throughput checks.

### Packed H52 executable

The packed translation unit includes the reviewed H52 oracle:

```bash
nvcc -O3 -std=c++17 -arch=sm_89 -Xptxas=-v \
    -o build/cuda/base3d_tile_h52_expander_packed_pipeline \
    src/research-snapshot/cuda/base3d_tile_h52_expander_packed_pipeline.cu

build/cuda/base3d_tile_h52_expander_packed_pipeline selftest
```

### Official Java classes

Return to the repository root for the commands in this subsection. First build
the repository's shared official-JAR sources:

```bash
python scripts/build_examples.py --official
```

The repository build helper already includes the two case-specific verifier
source roots. For a manual or partial rebuild on a POSIX shell, the equivalent
extra compilation is:

```bash
OFFICIAL_CP="$(cat build/official-classpath.txt)"
javac -encoding UTF-8 -cp "$OFFICIAL_CP" -d build/official \
    examples/highest-natural-terrain/src/research-snapshot/src/main/java/mcseed/terrain/TileH52OfficialVerifier.java \
    examples/highest-natural-terrain/src/reference/java/mcseed/LocalChunkOfficialResultVerifier.java
```

The terminal adapter's shared LocalChunk dependencies are also built by the
same repository helper.

The repository helper launches a command-line JVM, not Minecraft:

```bash
python scripts/run_official.py \
    mcseed.terrain.TileH52OfficialVerifier
```

With no arguments the class prints its accepted modes.

## Running the components

The following is a component-level reproduction. It intentionally stops short
of pretending to be the missing final remote runner. Run GPU commands from
`examples/highest-natural-terrain`; run the repository Java helpers from the
repository root.

### 1. Run the front gate

```bash
<multistage-binary> \
    multistage 0 5000000 1 \
    src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/deep-26-15-10-n10-250k-progressive13.plan \
    campaign/front-raw.csv 0
```

For a smoke test, reduce the raw count. `0` in the last position selects the
compiled default launch-work partition; it is not a threshold.
The preserved Windows builder normally writes
`src/research-snapshot/build/cuda/base3d_grid_scan_multistage_candidate.exe`.
Use the corresponding executable path on the platform where the snapshot has
actually been built.

Validate and adapt the output:

```bash
python src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/multistage_output_adapter_26_15_10_n10_250k.py \
    campaign/front-raw.csv \
    campaign/front-sorted.csv \
    campaign/prefilter.csv \
    campaign/prefilter-contract.json \
    0 5000000 1
```

### 2. Refine selected seeds

Materialize a whitespace manifest with one selected seed and one output path
per line, then run:

```bash
build/cuda/base3d_grid_scan_record060_t092 \
    tile-refine-batch campaign/refine-jobs.txt \
    64 0.92 32 4 1.17 0 1000000
```

The missing production runner performed this materialization and wrote
`refine-provenance.txt`; the file contract above is the stable interface.

### 3. Expand H52 positions

Create:

```text
<seed> <seed-N-refine.bin> binary:<seed-N-h48.h52bin>
```

for every selected seed, then run the packed batch path:

```bash
build/cuda/base3d_tile_h52_expander_packed_pipeline \
    batch-packed campaign/h52-jobs.txt 32 48 0 0
```

Here `32` is the mother-clustering radius, `48` is the hotspot radius, and
zeroes mean no mother limit and automatic output capacity.

### 4. Finalize the GPU campaign

After `selected-seeds.txt`, `prefilter.csv`, `prefilter-contract.json`,
`refine-provenance.txt`, every `.refine.bin`, and every `.h52bin` exist:

```bash
python <restored-fast_finalize_campaign.py> campaign \
    --policy deep-26-15-10-n10-250k-progressive13 \
    --start-seed 0 \
    --raw-seeds 5000000 \
    --refiner-format record060-t092-v1 \
    --refiner-sha256 <SHA256-OF-REFINER> \
    --refiner-argv "64 0.92 32 4 1.17 0 1000000" \
    --emit-nonzero-official-manifest
```

This is the reviewed historical interface, not a runnable command until the
missing finalizer source is restored. The preserved
`run-fast-finalizer-ab.sh` is an environment-specific A/B harness, not a
replacement. The reviewed finalizer failed closed on count, size, seed, magic,
policy, or hash mismatches.

### 5. Run official preliminary verification

```bash
python scripts/run_official.py --xms 2g --xmx 12g \
    mcseed.terrain.TileH52OfficialVerifier \
    batch campaign/official-manifest.csv campaign/official-output \
    253 52 first
```

For repeated batches, use `multi` or `multi-stream` so registry and noise
bootstrap cost is paid once:

```text
multi <jobs.csv>
multi-stream <maximumThreads>
```

A `multi` jobs CSV requires `manifest` and `output_directory`; optional fields
include `minimum_base_y`, `threads`, `attempt_policy`, `summary`,
`completion`, `failure`, and `log`.

### 6. Run exact LocalChunk replay

The original production wrapper consumed the preliminary output directory:

```text
mcseed.LocalChunkOfficialResultVerifier \
    <official-output-directory> <localchunk-results.csv> 253
```

Use it only if the adapter source is present and compiled. Otherwise inspect
each preliminary row and run the shared
`mcseed.LocalChunkSpikeVerifier` as documented in the sibling
[ice-spike-height case](../ice-spike-height/README.md). Do not relabel
preliminary rows as exact merely because the adapter is unavailable.

## Performance

The final two complete five-million-seed batches at freeze time were:

| Lane | Front phase/sample | Refine | H52/R48 | Stage sum | Front survivors | H52 rows |
|---|---:|---:|---:|---:|---:|---:|
| GPU 0 | 8.034 s | 30.757 s | 14.074 s | 52.865 s | 4,544 | 4,161,085 |
| GPU 1 | 8.049 s | 31.486 s | 14.327 s | 53.862 s | 4,540 | 4,237,646 |

This is approximately 92,800--94,600 raw seeds/s per GPU and 187,000/s for
two concurrent lanes. These are summed stage times, not a claim that every
queue, publication, and maintenance action has identical wall time.

The official verifier measured 2,266,745 coordinates in 3.040 seconds of warm
compute with 52 threads, about 745,600 coordinates/s. A cold invocation took
about 9.093 seconds because roughly 6.053 seconds were bootstrap. This is why
the production design kept Java resident.

## Measured optimization history

| Change | Measured effect | Evidence boundary |
|---|---:|---|
| Two RTX 4090D lanes versus the earlier single RTX 5090 campaign | about 1.34x aggregate raw-seed rate | Hardware and pipeline differed |
| Dominant-octave early rejection inside the full evaluator | about 1.50x whole GPU pipeline | Cross-checked on retained output |
| Two-stage seed propensity policy | 1.227x | Historical-sample recall 99.04%, not zero-loss |
| Packed H52 pipeline | 1.175x | Byte-equivalent output in its cross-check |
| The previous two changes together | about 1.29x | Mixed measured/projected composition |
| Final `.60/.92` refiner versus strict baseline | 4.403x | Kept 17/26 tested `>=1.17` peaks, 8/8 `>=1.20` peaks, and all three early records |
| Seven jobs in a shared JVM versus seven cold JVMs | 40.9 s to 9.47 s, 4.32x | Mixed bootstrap-plus-compute test |
| Projected persistent-Java production throughput | 2.25--3.2x | Projection from queue mix |
| Final two-lane stage rate versus early two-lane baseline | about 11.8x | Not an equal-recall comparison; final policy is more aggressive |

Recursive `du` and synchronous cleanup were also moved off the hot path.
A cached size probe and asynchronous verified-file cleanup removed long GPU
idle gaps, but no clean isolated speedup was assigned to that maintenance
change.

## False positives, false negatives, and evidence limits

### What a positive means

- A front-gate positive means only elevated seed-level tail propensity.
- A refiner positive means a true full `base3d` value at least 1.17 at a
  retained sampled point.
- An H52 positive means exact attempt-1 height RNG near a retained mother.
- `PRELIMINARY_PASSED` means official terrain and biome checks retained it.
- `VERIFIED_EXACT` means the documented ordered local replay produced the
  recorded packed ice.

### Known false-negative mechanisms

- fixed `-15/-14/-13` phase thresholds;
- finite 12.5k/50k/250k tail samples;
- first-pair cutoff 0.60;
- coarse step 64 and threshold 0.92;
- local refinement only within radius 32;
- H52 search only within radius 48;
- attempt 1 only;
- approximate period replication and integer-grid phase loss;
- production target restricted to `baseY>=253` plus H52.

The first-pair `.60/.92` test retained only 17 of 26 independently retained
`base3d>=1.17` peaks. This is acceptable for discovery throughput, but it is
not a high-recall filter.

### Known false-positive mechanisms before Java

- extreme `base3d` under an unfavorable terrain spline;
- wrong climate or biome;
- insufficient four-corner Y248 density;
- caves/noodle or surface effects lowering the base;
- an H52 RNG position landing off snow;
- earlier local spike writes changing or blocking placement;
- coordinate drift from approximate period replication.

The official and LocalChunk stages exist specifically to remove these cases.

## Rejected or not-yet-deployed optimizations

The following are useful future work, not properties of the frozen search:

- **49k lower/upper decomposition plus 25 main phases.** A CPU prototype
  reached about 2.64x end-to-end on samples, but integer-grid errors reached
  about 0.071 and it was not moved to production GPU code.
- **Strict progressive octave bounds.** Compute cheap dominant octaves, then
  reject only when a mathematically safe upper bound from all remaining
  octaves cannot reach the threshold.
- **Fuse Refine and H52.** Stream retained mothers directly into the H52
  kernel and eliminate per-seed `.refine.bin` writes.
- **Persistent CUDA context.** Earlier measurements suggested another
  approximately 1.08--1.10x could be available by avoiding process startup.
- **R32 instead of R48 for H52.** All three early records survived and the
  geometric area is 44.9% of R48; the estimated chain gain was 20--25%, but
  three positives are not enough to establish recall.
- **Skip zero-H52 seeds in Java.** About 37.3% of selected seeds in a recent
  batch had no H52 rows. A nonzero-only manifest was estimated to save about
  10.3 seconds per five-million batch, but the full production integration was
  not frozen as the mainline.
- **GPU climate prefilter.** Useful only if official Java becomes the
  bottleneck; climate windows must remain heuristic.
- **Attempt 2/3 replay.** More complete but terrain-dependent and more
  expensive.
- **Alternative record combinations.** Search `baseY=254 + H51` and
  `baseY=255 + H50`, not only `baseY=253 + H52`.
- **Peak-shape scoring.** Broad high plateaus may give more H52 opportunities,
  but narrow peaks cannot be hard-rejected because a verified record seed has
  a narrow cap.
- **Joint four-corner/climate tail model.** Needed for a defensible
  height-306 probability rather than a single-point necessary bound.

## Safe interpretation

The preserved pipeline demonstrates that a deliberately lossy hierarchy can
turn an otherwise infeasible all-position world search into a productive
record search. It does not demonstrate exhaustive absence below any rejected
seed, exact recall, a universal seed-search recipe, or a formal proof that no
other natural feature can exceed the ice-spike route.

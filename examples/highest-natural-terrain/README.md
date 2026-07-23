# Highest natural terrain: 23 height-305 ice spikes

> **[中文](README.zh-CN.md)**

This case study records a deliberately lossy, GPU-heavy search for the highest
natural generation found in Minecraft Java Edition 26.2. The practical route
was to combine the highest possible ice-spike body with an exceptionally high
natural snow platform.

The search found **23 different world seeds with a height-305 ice spike**.
Every published row was checked by the official Java world-generation classes
and by an ordered local `SpikeFeature` replay.

## Height convention

Human-facing text in this README uses height above the world's Y=0 plane:

```text
displayed height = highest block Y + 1
```

Thus the earlier record, whose highest packed-ice block was at Y=303, is called
**height 304**. The results here have their highest packed-ice block at Y=304
and are called **height 305**.

Technical documents, source code, CSV fields, formulas, and historical file
names keep block coordinates such as `topY=304`. This avoids changing
world-generation equations by one block when reproducing the work.

## Result

All 23 results share the same limiting construction:

```text
natural snow base block: Y=253
ice-spike body height:   52 blocks
highest packed ice:      Y=304
displayed height:        305
feature attempt:         first attempt
verification:            PRELIMINARY_PASSED + VERIFIED_EXACT
```

The 52-block body is the maximum allowed by the Java 26.2 `SpikeFeature`
random choices. The new record therefore came from raising the terrain base by
one block above the previous height-304 examples.

| # | World seed | Block X | Block Z |
|---:|---:|---:|---:|
| 1 | `81786104` | `-17197045` | `15028440` |
| 2 | `402922133` | `-24733667` | `1342289` |
| 3 | `532837685` | `-8868449` | `-7107441` |
| 4 | `684766351` | `-20145205` | `-1830815` |
| 5 | `728793987` | `29197772` | `-8447311` |
| 6 | `953561355` | `-17803375` | `-5834351` |
| 7 | `1578835391` | `16264580` | `-28231739` |
| 8 | `1001138673424` | `-28766721` | `3304991` |
| 9 | `1880682108` | `2211404` | `11525188` |
| 10 | `1002362776796` | `14861692` | `-12621360` |
| 11 | `3026314997` | `-10712247` | `21959332` |
| 12 | `1002562036632` | `14691864` | `-25396311` |
| 13 | `3157467175` | `-29671826` | `-7906958` |
| 14 | `1002777007848` | `-3063408` | `29352104` |
| 15 | `3428408588` | `-28998187` | `27832686` |
| 16 | `3836682868` | `-21971602` | `7845024` |
| 17 | `3888077239` | `19813583` | `-28161400` |
| 18 | `1003403378048` | `-19303908` | `23122512` |
| 19 | `1003442802081` | `-27259619` | `-16412778` |
| 20 | `1003656324444` | `-807083` | `-27233741` |
| 21 | `4339007646` | `20094140` | `7840199` |
| 22 | `4413241917` | `9891018` | `6030803` |
| 23 | `1003983628951` | `-28485793` | `-22131884` |

The machine-readable table, including source chunks, attempts, raw `baseY`
and `topY`, campaign IDs, and verification states, is
[`data/verified-topY304.csv`](data/verified-topY304.csv). Its SHA-256 in the
frozen source archive is
`c12899619abfb0906e87ec730ee79b92f2a0e71aadf2686f518831c262957497`.

## Time, hardware, and search volume

The project began with no prior working knowledge of Minecraft terrain noise.
With Codex doing most of the research, implementation, experimentation, and
verification, and with several decisive suggestions from
[@M33Galaxy](https://github.com/M33Galaxy), the first height-305 result was
found within 16 hours. The initial production work used a rented RTX 5090.
The search later moved to two RTX 4090D GPUs; less than 30 hours after the
first result, the verified total had reached 23.

The frozen ledgers account for:

- **8,698,500,000 raw-seed evaluations**;
- **8,667,500,000 distinct seed values**, after removing 31 million deliberate
  re-evaluations while policies changed;
- one verified height-305 result per approximately **378.2 million
  evaluations**, or per **376.8 million distinct tested values**.

That ratio is the observed discovery rate of a changing, intentionally lossy
pipeline. It is **not** an unbiased probability for a uniformly random
Minecraft seed.

The final two-GPU configuration processed a five-million-seed batch per GPU in
about 53 seconds. Its stage-time throughput was approximately 93,000--95,000
raw seeds/s per GPU, or about **187,000 raw seeds/s** for two lanes. The Java
verification queue was not persistently backlogged at the freeze point.

## What the search did

The central observation was that a height-305 spike needs both of these rare
events:

1. terrain with a snow base at block Y=253 or higher; and
2. the maximum 52-block ice-spike body, whose probability is `1/28,800` per
   real feature attempt.

In the favorable windswept-style terrain spline used by an ice-spikes biome,
reaching that base requires an extreme positive value of
`overworld/base_3d_noise` near the Y=248 density layer. This turned the problem
into a cascade:

```mermaid
flowchart LR
    A[64-bit world seeds] --> B[cheap -15/-14/-13 octave gates]
    B --> C[staged base3d tail sampling]
    C --> D[scan one approximate common noise tile]
    D --> E[refine peaks above 1.17]
    E --> F[copy peaks across the world]
    F --> G[GPU H52 attempt-1 gate in R48]
    G --> H[official Java biome and terrain]
    H --> I[ordered local SpikeFeature replay]
    I --> J[verified height 305]
```

The production front end used fixed thresholds rather than retaining an
arbitrary top-N from each batch. It intentionally discarded many seeds and
coordinates. That was acceptable because the objective was to maximize
verified records per hour, not to prove that every seed had been exhausted.

The shortest useful summary of the final stages is:

- use the dominant `-15`, `-14`, and `-13` octaves to reject most seeds before
  a full noise initialization;
- estimate each surviving seed's high-tail density at `0.8`, `0.9`, and `1.0`;
- scan and locally refine the approximately repeating `base3d` mother tile;
- expand promising peaks through the world and search nearby source chunks
  for exact first-attempt H52 random-number states;
- only then pay for official biome, density, surface, base-height, and feature
  replay.

See [Algorithm and usage](ALGORITHM_AND_USAGE.md) for exact parameters,
commands, formats, benchmarks, and rejected optimizations.

## How rare are heights 304, 305, and 306?

The terrain equations give optimistic, necessary `base3d` gates in the most
favorable known ice-spikes spline:

| Displayed height | Technical top block | Terrain base | Necessary `base3d` |
|---:|---:|---:|---:|
| 304 | `topY=303` | `baseY=252` | about `1.0723` |
| 305 | `topY=304` | `baseY=253` | about `1.1765` |
| 306 | `topY=305` | `baseY=254` | about `1.3849` |

These are prerequisites, not complete generation probabilities.

For one optimally phased point, the modeled tails at the first two gates differ
by about 67 times. Averaging over random vertical phases makes the ratio about
356 times. Early full-pipeline observations and independent external
experience suggested roughly **500 times** as a useful order-of-magnitude
ratio between complete height-304 and height-305 events. The later production
run stopped recording every height-304 result, so 500 must not be presented as
a final same-population measurement.

Height 306 is in a different regime. Its optimistic single-point `base3d`
prerequisite is about `3e13` times rarer than the height-305 prerequisite under
the best-phase model. After integrating random phase, common-tile size, and
spatial clustering, the current model estimates only one
**base3d-capable** seed per roughly `3.19e17` to `1.12e18` seeds. That is about
16.5--57.9 such seeds in the complete `2^64` Java seed space, with a deliberately
broad factor-ten uncertainty range of roughly 1.65--579.

Those numbers are still before four-corner interpolation, climate, the terrain
spline, caves, a snow surface, the `1/28,800` H52 event, and correct feature
placement. It is therefore entirely plausible that **no height-306 ice spike
exists in the complete seed space**, but this project has not proved
non-existence.

See [Theory and tail derivation](THEORY.md) for the equations, octave
distributions, exponential tilting, and the point-to-seed conversion.

## Evidence and limitations

The positive claims are substantially stronger than the negative claims:

- every listed result passed the official-JAR terrain path and an ordered
  LocalChunk replay, including the real snow base and packed-ice writes;
- the GPU front end is deliberately lossy, so an unreported seed is not
  evidence that no qualifying spike exists;
- production searched only the exact first feature attempt; attempts two and
  three were not exhausted;
- the noise period is approximate on Minecraft's integer density lattice;
- thresholds and recall were tuned on small, discovery-biased positive sets;
- the result is pinned to Java Edition 26.2 default-overworld behavior;
- the work identifies ice spikes as the strongest demonstrated route, but
  does not formally exhaust every tree, feature, structure, or generation
  history that might affect a claim about the absolute theoretical maximum.

The source snapshot is a research artifact, not a polished turnkey miner.
Reproducing the exact campaign requires compatible CUDA hardware, a pinned
official 26.2 runtime, substantial temporary storage, and careful review of
the documented evidence levels.

## Documents in this case

- [Algorithm and usage](ALGORITHM_AND_USAGE.md): exact production stages,
  build/run notes, formats, performance, and future optimizations.
- [Theory and tail derivation](THEORY.md): terrain-height equations, Perlin
  octaves, phase matching, deterministic convolution, and height-306
  probability modeling.
- [`data/`](data/): the frozen 23-result table and reduced distribution data.
- [`src/`](src/): a curated source snapshot of the research pipeline.

## Credits

Codex carried out most of the research, implementation, experimentation, and
verification.
[@M33Galaxy](https://github.com/M33Galaxy) contributed several key directions,
especially starting from windswept-style terrain capable of `baseY>=253`, and
the dominant-octave, periodicity, and “crunchness” ideas. Those suggestions
saved many hours; the final pipeline also tested, corrected, or declined parts
that did not survive official-world or end-to-end validation.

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

Height above the world's Y=0 plane is defined here as:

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

<sub>The two main seed spans that produced the listed results were 0 through
4,519,999,999 and 1,000,000,000,000 through 1,004,039,999,999. Earlier policy
changes left gaps in the lower span; other short experiments and deliberate
re-evaluations are reflected in the audited totals below.</sub>

| # | World seed | Block X | Block Z | `/tp` command | Chunkbase |
|---:|---:|---:|---:|:---|:---:|
| 1 | `81786104` | `-17197045` | `15028440` | `/tp @s -17197045 306 15028440` | [Open](https://www.chunkbase.com/apps/seed-map#seed=81786104&platform=java_26_2&dimension=overworld&x=-17197045&z=15028440&zoom=0.5) |
| 2 | `402922133` | `-24733667` | `1342289` | `/tp @s -24733667 306 1342289` | [Open](https://www.chunkbase.com/apps/seed-map#seed=402922133&platform=java_26_2&dimension=overworld&x=-24733667&z=1342289&zoom=0.5) |
| 3 | `532837685` | `-8868449` | `-7107441` | `/tp @s -8868449 306 -7107441` | [Open](https://www.chunkbase.com/apps/seed-map#seed=532837685&platform=java_26_2&dimension=overworld&x=-8868449&z=-7107441&zoom=0.5) |
| 4 | `684766351` | `-20145205` | `-1830815` | `/tp @s -20145205 306 -1830815` | [Open](https://www.chunkbase.com/apps/seed-map#seed=684766351&platform=java_26_2&dimension=overworld&x=-20145205&z=-1830815&zoom=0.5) |
| 5 | `728793987` | `29197772` | `-8447311` | `/tp @s 29197772 306 -8447311` | [Open](https://www.chunkbase.com/apps/seed-map#seed=728793987&platform=java_26_2&dimension=overworld&x=29197772&z=-8447311&zoom=0.5) |
| 6 | `953561355` | `-17803375` | `-5834351` | `/tp @s -17803375 306 -5834351` | [Open](https://www.chunkbase.com/apps/seed-map#seed=953561355&platform=java_26_2&dimension=overworld&x=-17803375&z=-5834351&zoom=0.5) |
| 7 | `1578835391` | `16264580` | `-28231739` | `/tp @s 16264580 306 -28231739` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1578835391&platform=java_26_2&dimension=overworld&x=16264580&z=-28231739&zoom=0.5) |
| 8 | `1880682108` | `2211404` | `11525188` | `/tp @s 2211404 306 11525188` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1880682108&platform=java_26_2&dimension=overworld&x=2211404&z=11525188&zoom=0.5) |
| 9 | `3026314997` | `-10712247` | `21959332` | `/tp @s -10712247 306 21959332` | [Open](https://www.chunkbase.com/apps/seed-map#seed=3026314997&platform=java_26_2&dimension=overworld&x=-10712247&z=21959332&zoom=0.5) |
| 10 | `3157467175` | `-29671826` | `-7906958` | `/tp @s -29671826 306 -7906958` | [Open](https://www.chunkbase.com/apps/seed-map#seed=3157467175&platform=java_26_2&dimension=overworld&x=-29671826&z=-7906958&zoom=0.5) |
| 11 | `3428408588` | `-28998187` | `27832686` | `/tp @s -28998187 306 27832686` | [Open](https://www.chunkbase.com/apps/seed-map#seed=3428408588&platform=java_26_2&dimension=overworld&x=-28998187&z=27832686&zoom=0.5) |
| 12 | `3836682868` | `-21971602` | `7845024` | `/tp @s -21971602 306 7845024` | [Open](https://www.chunkbase.com/apps/seed-map#seed=3836682868&platform=java_26_2&dimension=overworld&x=-21971602&z=7845024&zoom=0.5) |
| 13 | `3888077239` | `19813583` | `-28161400` | `/tp @s 19813583 306 -28161400` | [Open](https://www.chunkbase.com/apps/seed-map#seed=3888077239&platform=java_26_2&dimension=overworld&x=19813583&z=-28161400&zoom=0.5) |
| 14 | `4339007646` | `20094140` | `7840199` | `/tp @s 20094140 306 7840199` | [Open](https://www.chunkbase.com/apps/seed-map#seed=4339007646&platform=java_26_2&dimension=overworld&x=20094140&z=7840199&zoom=0.5) |
| 15 | `4413241917` | `9891018` | `6030803` | `/tp @s 9891018 306 6030803` | [Open](https://www.chunkbase.com/apps/seed-map#seed=4413241917&platform=java_26_2&dimension=overworld&x=9891018&z=6030803&zoom=0.5) |
| 16 | `1001138673424` | `-28766721` | `3304991` | `/tp @s -28766721 306 3304991` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1001138673424&platform=java_26_2&dimension=overworld&x=-28766721&z=3304991&zoom=0.5) |
| 17 | `1002362776796` | `14861692` | `-12621360` | `/tp @s 14861692 306 -12621360` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1002362776796&platform=java_26_2&dimension=overworld&x=14861692&z=-12621360&zoom=0.5) |
| 18 | `1002562036632` | `14691864` | `-25396311` | `/tp @s 14691864 306 -25396311` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1002562036632&platform=java_26_2&dimension=overworld&x=14691864&z=-25396311&zoom=0.5) |
| 19 | `1002777007848` | `-3063408` | `29352104` | `/tp @s -3063408 306 29352104` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1002777007848&platform=java_26_2&dimension=overworld&x=-3063408&z=29352104&zoom=0.5) |
| 20 | `1003403378048` | `-19303908` | `23122512` | `/tp @s -19303908 306 23122512` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1003403378048&platform=java_26_2&dimension=overworld&x=-19303908&z=23122512&zoom=0.5) |
| 21 | `1003442802081` | `-27259619` | `-16412778` | `/tp @s -27259619 306 -16412778` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1003442802081&platform=java_26_2&dimension=overworld&x=-27259619&z=-16412778&zoom=0.5) |
| 22 | `1003656324444` | `-807083` | `-27233741` | `/tp @s -807083 306 -27233741` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1003656324444&platform=java_26_2&dimension=overworld&x=-807083&z=-27233741&zoom=0.5) |
| 23 | `1003983628951` | `-28485793` | `-22131884` | `/tp @s -28485793 306 -22131884` | [Open](https://www.chunkbase.com/apps/seed-map#seed=1003983628951&platform=java_26_2&dimension=overworld&x=-28485793&z=-22131884&zoom=0.5) |

Each `/tp` command places the player at Y=306, one block above the highest
packed-ice block.

The machine-readable table, including source chunks, attempts, raw `baseY`
and `topY`, campaign IDs, and verification states, is
[`data/verified-topY304.csv`](data/verified-topY304.csv). Its SHA-256 in the
frozen source archive is
`c12899619abfb0906e87ec730ee79b92f2a0e71aadf2686f518831c262957497`.

## Time, hardware, and search volume

At the outset, the author, [@hzyhhzy](https://github.com/hzyhhzy), had
virtually no background in Minecraft terrain-noise algorithms. With Codex's
help, a few brief but crucial pointers from
[@M33Galaxy](https://github.com/M33Galaxy), and ideas from
[MinecraftAtHome/COMMISSION](https://github.com/MinecraftAtHome/COMMISSION),
the project found its first height-305 result just 16 hours after it began,
measured from before any terrain research or code existed. The first production
search used a rented RTX 5090. During the following 24 hours, Codex continued
the optimization, experimentation, and verification, the search moved to two
RTX 4090D GPUs, and the exact verified total reached 23.

The frozen ledgers account for:

- **8,698,500,000 raw-seed evaluations**;
- **8,667,500,000 distinct seed values**, after removing 31 million deliberate
  re-evaluations while policies changed;
- roughly one verified height-305 result per **380 million evaluated seeds**.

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

The tail model, early archives, and external experience all put a complete
height-305 result roughly **300–500 times** harder to find than height 304.
The later campaign did not retain every height-304 result under the same
policy, so the final set of 23 cannot narrow this to a precise ratio.

Height 306 is in a different regime. Its optimistic single-point `base3d`
prerequisite is about `3e13` times rarer than the height-305 prerequisite under
the best-phase model. Put intuitively, at the level of this necessary gate
alone, one height-306-class noise event is expected for roughly **30 trillion**
height-305-class events. After integrating random phase, common-tile size, and
spatial clustering, the current model expects only on the order of tens of
**base3d-capable** seeds in the complete `2^64` Java seed space, with broad
uncertainty.

Those numbers are still before four-corner interpolation, climate, the terrain
spline, caves, a snow surface, the `1/28,800` H52 event, and correct feature
placement. Height 305 may therefore already be the highest natural terrain
that actually exists anywhere in the 64-bit seed space, but this project has
not proved that exhaustively.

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
the dominant-octave, periodicity, and “crunchness” ideas. Those few pointers
avoided many false starts and saved the project a great deal of time. The
search design and GPU implementation also drew on ideas from
[MinecraftAtHome/COMMISSION](https://github.com/MinecraftAtHome/COMMISSION).

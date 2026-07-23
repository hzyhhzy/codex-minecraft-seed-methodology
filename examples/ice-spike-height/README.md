# Ice-spike height screening in Minecraft Java Edition 26.2

This example is a case study in building a high-throughput seed filter without
mistaking a fast approximation for world-generation ground truth. The concrete
query is:

```text
seed centerX centerZ [candidateSourceChunkX candidateSourceChunkZ]...
```

For each row, find an ice spike whose visible main body is at least 48 blocks
tall in a roughly `center +/- 32` square. Spawn finding is intentionally outside
the example: the center is supplied by the caller. The same design can be put
behind a spawn locator, a biome search, or any other upstream anchor finder.

The important result is not a single perfect filter. It is an evidence ladder:

1. a very fast, no-Minecraft-JAR RNG and shared-write model;
2. a slower local reference backed by the official 26.2 JAR and real terrain;
3. an independently generated and retained saved world for final confirmation.

The first layer is useful for discovery and ranking. The second is a much better
reference, but it still omits parts of a complete world and its real chunk-load
history. Only the third can settle a disputed candidate.

## Query and height contract

The threshold is inclusive. `minimumHeight=48` means `height >= 48`, not
`height > 48`.

For a successful ice-spike attempt, this project records:

```text
height = topY - baseY + 1
```

- `baseY` is the Y coordinate of the snow block on which the attempt starts.
- `topY` is the Y coordinate of the highest main-body packed-ice block predicted
  by the feature's vertical construction.
- Both endpoints are included.
- Packed ice extended below `baseY` by the root loop is not counted.
- A highest block at `topY=303` therefore has air above it at Y=304; the height
  is not inferred from a player or camera Y coordinate.

The search square is deliberately loose in this research artifact. Some source
enumeration code represents it as the 64-block interval ending at
`center + radius - 1`, while hit predicates use `abs(delta) <= radius`. That
one-edge difference was acceptable for the original search. A consumer that
needs exact geometry should first choose one interval convention and apply it
to source enumeration, hit filtering, and the reference benchmark alike.

### Why 52 is the ceiling

After an attempt reaches a valid ice-spikes placement on snow, the vertical RNG
components are:

```text
lift       in [0, 3]
coneHeight in [7, 10]
extra      = 0 normally, or [10, 39] after the rare tall-spike roll
height     = lift + coneHeight + extra
```

Thus the theoretical maximum is `3 + 10 + 39 = 52`. World-height clipping can
only reduce it. A 53-block main body is impossible under these 26.2 rules.

Conditioned on reaching the height draws for an eligible attempt:

| Event | RNG probability |
|---|---:|
| `height >= 48` | `7 / 6400`, about one in 914 attempts |
| `height == 52` | `1 / 28800` |

An exact 52 is therefore 31.5 times rarer than the combined 48-through-52
event. These probabilities do not include the chance of finding ice-spikes
biome terrain, landing on snow, or placing the attempt inside the query window.

## Why the RNG calculation alone is insufficient

The standalone core reproduces the version-specific parts that are cheap to
compute:

- Java 26.2 worldgen Xoroshiro128++ behavior;
- decoration seeding from the world seed and source-chunk origin;
- feature step 4, feature index 0;
- three attempts per source chunk;
- in-chunk X/Z selection, lift, cone height, cone radius, tall-spike roll, edge
  erosion, and root RNG;
- sparse packed-ice writes made by earlier attempts and source chunks.

That is enough to reproduce an RNG trace, but an ice-spike feature is not a pure
function of `seed, chunkX, chunkZ`. It reads and modifies terrain while consuming
the same random stream used by later attempts.

### Terrain changes later RNG

The root loop walks downward until it reaches a non-replaceable block. Its
length, and therefore the number of later skip/length random draws, depends on
the actual slope, caves, surface layers, and packed ice already present. A
terrain difference in attempt 1 can move or resize attempts 2 and 3, rather than
merely changing their Y values.

This is why a flat-snow result must not be described as an approximate real
height. It is an exact result in a different, synthetic terrain. X/Z, attempt
number, and nominal height are valuable proposal data, but all of them can
diverge on later attempts after terrain-dependent RNG consumption.

### Source chunks interfere with one another

An ice spike can write outside its 16x16 source chunk. An earlier neighboring
source may place packed ice under or through a later candidate. The later
attempt can then fail its snow check, begin at another height, or consume a
different sequence of random values.

The code uses an explicit modeled source order:

1. Chebyshev distance from a supplied load-anchor chunk;
2. source chunk X;
3. source chunk Z.

For a radius-32 area, the standalone full-area mode replays the 5x5 source focus
plus a one-source-chunk halo, or 7x7 = 49 sources, on one shared sparse terrain
image. If an upstream stage supplies candidate source chunks, hinted mode
replays the union of each hint's direct 3x3 neighborhood.

The JAR-backed verifier is more selective. For each candidate, it replays the
candidate plus only direct 3x3 neighbors that sort earlier under the modeled
order. Multiple candidates share the union of those predecessor sets. This
captures direct cross-source blockers at much lower cost, but it does not
compute a transitive predecessor closure: an earlier neighbor may itself depend
on a still earlier source just outside the candidate's 3x3 neighborhood.

Most importantly, `seed + center` does not encode the ticket insertion and
chunk loading history of an existing world. The anchor and tie-break order are
model inputs, not facts recovered from the seed.

## The fidelity ladder

### 1. Standalone RNG and flat-snow replay

`StandaloneIceSpikeFilter` has no Minecraft runtime dependency and targets Java
17. Natural terrain is injected through `SurfaceOracle`; the default is flat
snow at Y=64 over three replaceable layers.

It exposes three useful operations:

- `proposeSources(...)` simulates each possible source in isolation. This is a
  cheap proposal pass and is never a final decision.
- `findArea(...)` replays the complete focus and halo on one shared flat terrain
  image.
- `findHinted(...)` avoids rediscovering locations when an upstream filter has
  retained exact `sourceChunkX/sourceChunkZ` hints.

The batch CLI calls the no-hint path `--prior=biome`. This name means that an
upstream process has only established that the area is plausibly an ice-spikes
environment. The standalone program itself does not calculate an official
biome in that mode. Likewise, a boolean "RNG positive" flag without the source
coordinates is not enough to accelerate replay: the source has to be located
again. Preserve source metadata between stages.

### 2. JAR-backed synthetic-height filter

`mcseed.ice.IceSpikeSeedFilter` uses official registries, biome sampling,
decoration RNG, and noise `getBaseHeight`, but presents the feature with a
synthetic snow/dirt/stone column. It is a useful intermediate design and owns
the `Hit` record currently shared by the reference code. It is not the strict
terrain reference: slopes, caves, carvers, structures, and unusual surface
interruptions can still change the root RNG path.

When transplanting the example, moving `Hit` to a small independent record is a
good cleanup. The local verifier should not need to depend on the larger
synthetic filter just for a data-transfer type.

### 3. Official-JAR local terrain reference

`LocalChunkPipeline` invokes the official 26.2 chunk generator through BIOMES,
NOISE, SURFACE, and optionally CARVERS. `LocalChunkSpikeVerifier` lazily creates
only touched `ProtoChunk`s, samples the exact biome at each placement, scans the
motion-blocking column while observing earlier packed-ice writes, and replays
the three attempts on those blocks.

This is the reference used by the recall experiment, but it is still a local
model. It omits at least:

- structures and their Beardifier effects;
- other placed features that run before ice spikes;
- blending with old chunks;
- the transitive predecessor closure described above;
- the real ticket/load history of a saved world.

Consequently, "official-JAR local reference" is the precise label. "Confirmed
in an official world" is not.

### 4. Complete saved-world confirmation

A final high-value candidate should be generated in an unmodified 26.2 world
with the exact seed and world settings. Record the chunk loading procedure,
retain `level.dat` and the relevant region files, and scan the blocks rather
than relying only on a screenshot. If different load procedures give different
results, load order is part of the reproducible result.

## Regression cases

### RNG equivalence

`StandaloneRngReference` compares decoration seeds, bounded `nextInt` calls,
and `nextFloat` bit patterns against the official 26.2 classes for normal,
negative, extreme, and known-case inputs. This is the first regression to run
after adapting the implementation to another version.

`StandaloneIceSpikeRegression` also verifies a synthetic order-sensitive case,
seed 1571. A diagonal source suppresses a target only when it sorts before the
target. This ensures that shared replay is real behavior rather than a seed
blacklist.

### Seed 3829: a direct neighboring blocker

Seed 3829 demonstrates why isolated candidate replay is unsound:

| Role | Source | Attempt | Origin | Base/top | Height |
|---|---|---:|---|---|---:|
| isolated false candidate | `(-6,-3)` | 2 | `(-81,-41)` | `65..116` | 52 |
| earlier blocker | `(-5,-3)` | 3 | `(-80,-40)` | `64..86` | 23 |

With load anchor `(-1,-3)`, the blocker sorts before the candidate. Its root
writes packed ice next to/under the candidate and the ordered SURFACE and
SURFACE+CARVERS local replays reject the alleged 52. The flat standalone suite
deliberately does not claim that it can reproduce this real-terrain divergence;
3829 belongs in the JAR-backed regression layer.

This case also warns against validating a filter only on its own positive
outputs. An isolated model can be internally deterministic and still answer the
wrong world-generation question.

### The confirmed `known52` case

The retained local-reference regression is:

```text
seed   98765432158571307
source (741625,-977229), attempt 1
origin (11866010,-15635664)
local-reference baseY=252, topY=303, height=52
```

The standalone RNG trace agrees on source, attempt, X/Z, and nominal height.
Both the SURFACE-only and SURFACE+CARVERS local-JAR models have produced the
`252..303` result. The user has additionally verified the spike in a fully
generated vanilla world. Its supporting snow block is at Y=252 and its highest
packed-ice block is at Y=303, so its inclusive body height is 52 blocks. The
top face, and the usual player-standing coordinate convention, is Y=304.

An earlier version of this document incorrectly associated a reported Y=86
observation with `known52`. Y=86 belongs to the separate seed-3829 regression
described immediately above: it is the top block of the earlier neighboring
23-block spike that prevents the isolated false candidate. It has no bearing
on seed `98765432158571307`.

The local command remains a partial replay rather than a general complete-world
verifier. In this particular case, however, its result agrees with the separate
complete-world inspection, so `known52` is retained as a confirmed vanilla
52-block spike and as a regression at every model layer.

## The three speed regimes

The following are historical measurements on a Ryzen 9 5950X while other user
processes were present. Treat them as scale indicators, not portable promises.
Times exclude sample construction where noted.

| Regime | Work performed | Observed 16-thread rate |
|---|---|---:|
| official biome/environment gate | official 26.2 biome queries, no terrain chunks | about 2,800-3,300 rows/s |
| standalone fast model | 7x7 flat shared replay | 3,318 rows/s |
| standalone with source hints | union of hinted direct neighborhoods | 18,736 rows/s |
| local terrain, known source | SURFACE+CARVERS and ordered candidate verification | 4.1 candidates/s |
| local terrain, full area | enumerate every source intersecting the radius-32 window | 0.94 windows/s |

The official registry has an approximately six-second cold start. Amortize it
over a large batch in one JVM rather than launching one JVM per seed.

More detailed fast-path measurements were:

| Fast path | Mean worker time | 16-thread wall throughput | Comment |
|---|---:|---:|---|
| full 7x7 shared flat replay | 2.962 ms/row | 3,318 rows/s | 5,000 rows |
| boolean RNG prior, no source hint | 2.845 ms/row | 3,254 rows/s | source must be rediscovered |
| retained source hint | 0.473 ms/row | 18,736 rows/s | direct-neighborhood replay |
| isolated RNG location + exact candidate biome | 1.633 ms/row | 8,774 rows/s | timed 512-row subset |
| source hint + exact candidate biome | 4.399 ms/row | 3,297 rows/s | 107 of 108 passed the exact biome gate |

For strict known-source verification, eight threads produced about 2.6
candidates/s and sixteen threads about 4.1 candidates/s: doubling threads gave
only 1.6x throughput. Mean candidate latency increased from 2.91 s to 3.40 s
because the terrain generator was contending for CPU and memory bandwidth.
Thread count therefore needs measurement; it is not a linear multiplier.

In one funnel, 108 of 2,070 independently selected biome windows were nominated
by the flat model, a 5.22% nomination rate. Combining that rate with the strict
16-thread candidate rate gave a rough end-to-end estimate of 78 original
rows/s, or 12.8 ms per original input. That estimate is distribution-specific
and, as the next section shows, bought speed by losing about half of the local
reference positives.

## The 384-window recall experiment

The fast model must be tested on inputs selected independently of its own RNG
decision. Otherwise false negatives never enter the evaluation.

### Sampling design

Three disjoint seed intervals were used:

```text
0..29999
30000..59999
60000..89999
```

From each interval, the first 128 rows passing only a deterministic nine-point
ice-spikes biome condition were retained, for 384 rows total. The nine points
are the Cartesian product of relative X/Z offsets `{-24, 0, +24}`, queried at
Y=64. No tall-spike RNG is consulted during selection.

For each seed, candidate centers are visited in a deterministic Chebyshev
spiral of radius four. Probe positions are spaced by 64 chunks and use block
center `(chunk << 4) + 8`. This deliberately finds interior-like ice-spikes
windows; it is not a claim that every block in the radius-32 square has that
biome, and it is not representative of arbitrary seed/X/Z rows.

Each selected row then receives a full local reference scan:

- enumerate all source chunks intersecting the center's approximate +/-32
  square;
- generate official local terrain with CARVERS enabled;
- use the center chunk as the modeled load anchor;
- replay ordered candidates with `minimumHeight=48`;
- derive both the `>=48` and exact-52 truth from the same returned hit list.

Two quick decisions are measured separately: isolated `proposeSources` and
shared-flat `findArea`. On these 384 rows their row-level `>=48` yes/no answers
happened to be identical. That coincidence must not be generalized: in a
different 5,000-row fast-only experiment, isolated replay nominated 261 rows
while shared replay retained 256.

### Confusion matrix for `height >= 48`

| Fast decision | Local reference: yes | Local reference: no |
|---|---:|---:|
| yes | TP = 14 | FP = 10 |
| no | FN = 13 | TN = 347 |

Derived quantities:

- recall: `14 / 27 = 51.9%`;
- miss rate among local-reference positives: `13 / 27 = 48.1%`;
- Wilson 95% interval for that miss rate: approximately `30.7%-66.0%`;
- precision: `14 / 24 = 58.3%`;
- incorrectly discarded rows among all inputs: `13 / 384 = 3.39%`;
- hidden positives among quick negatives: `13 / 360 = 3.61%`.

The reference generated 12,207 local chunks. Across the three batches it took
about 410 seconds of wall time with 16 threads, averaging roughly 31.8 generated
chunks per row and 0.94 fully referenced windows per second.

These percentages are relative to the current official-JAR **local** reference
and this interior-like biome sample distribution. They are not a theorem about
complete saved worlds or arbitrary coordinates. Their practical conclusion is
still strong: the flat model is suitable when misses are allowed, but it cannot
be marketed as a high-recall filter.

## Why the experiment does not measure 52 recall

None of the 384 independently selected windows contained a local-reference
height-52 spike. `0/384` means the event is rare at this sample size; it does not
mean the fast model has zero false negatives for 52. There is no empirical 52
recall estimate in this project.

A valid follow-up should use stratified sampling:

1. retain a broad biome-only probability sample as the population anchor;
2. deliberately oversample RNG states capable of producing 52, including
   source metadata and attempt number;
3. run the local reference on all strata, including negative-control rows;
4. retain each row's selection probability;
5. apply inverse-probability or equivalent population weights when estimating
   recall and prevalence.

The raw hit rate of an RNG-enriched stratum is not a population hit rate. Also,
because real terrain can change attempt-2/3 RNG progression, an enriched set
selected only by the flat model cannot by itself measure misses outside that
model. Keep unbiased controls and ultimately verify promising 52s in saved
worlds.

## Files in this example

Paths below are relative to the methodology repository root.

```text
examples/ice-spike-height/
|-- README.md
`-- src/
    |-- standalone/java/mcseed/standalone/
    |   |-- StandaloneIceSpikeFilter.java
    |   |-- KnownAreaBatch.java
    |   |-- StandaloneIceSpikeRegression.java
    |   `-- StandaloneKnownAreaBenchmark.java
    `-- reference/java/mcseed/
        |-- StandaloneRngReference.java
        |-- LocalChunkSpikeVerifier.java
        |-- IceSpikeRecallBenchmark.java
        `-- ice/IceSpikeSeedFilter.java
shared/java/mcseed/LocalChunkPipeline.java
```

| File | Purpose |
|---|---|
| `StandaloneIceSpikeFilter.java` | Java-17 no-JAR RNG, injectable surface oracle, isolated proposal, shared area replay, and hinted replay |
| `KnownAreaBatch.java` | parallel ordered-output CLI for `seed centerX centerZ` rows and optional source hints |
| `StandaloneIceSpikeRegression.java` | known RNG trace and synthetic direct-neighbor ordering regression |
| `StandaloneKnownAreaBenchmark.java` | no-hint, boolean-prior, and source-hint throughput comparison |
| `StandaloneRngReference.java` | bit-for-bit RNG comparison against official 26.2 classes |
| `IceSpikeSeedFilter.java` | JAR-backed biome/noise-height synthetic model and current reference `Hit` DTO |
| `LocalChunkSpikeVerifier.java` | lazy real-terrain generation and ordered local candidate replay |
| `IceSpikeRecallBenchmark.java` | independent biome sampling, fast decisions, full-area local reference, confusion matrices, and timing distributions |
| `LocalChunkPipeline.java` | shared official BIOMES/NOISE/SURFACE/CARVERS pipeline used by multiple examples |

The directory intentionally excludes spawn-finding code, exploratory probes,
server automation, generated worlds, caches, and old performance drivers. They
are not required to understand or transplant the fixed-center methodology.

## Build and run

The recommended repository-level commands are cross-platform:

```bash
# Java 17 standalone model and its deterministic regression
python scripts/build_examples.py --standalone
java -cp build/ice-standalone mcseed.standalone.StandaloneIceSpikeRegression

# Pinned Java 26.2 local-reference code; needs JDK 25+
python scripts/setup_minecraft.py
python scripts/build_examples.py --official
python scripts/run_official.py mcseed.StandaloneRngReference
```

To reproduce the three-batch recall experiment and sum raw confusion counts:

```bash
python scripts/benchmark_ice_recall.py
```

That last command is intentionally slow. The explicit PowerShell compilation
and invocation commands below expose every source set and argument for auditing;
equivalent `javac`/`java` commands work on other platforms.

### Standalone layer

The standalone sources target Java 17 and need no Minecraft files.

```powershell
$Example = (Resolve-Path .\examples\ice-spike-height).Path
$StandaloneOut = Join-Path $Example build\standalone-classes
New-Item -ItemType Directory -Force $StandaloneOut | Out-Null

$StandaloneSources = @(
    Get-ChildItem "$Example\src\standalone\java" -Recurse -Filter '*.java' -File |
        ForEach-Object FullName
)
& javac --release 17 -encoding UTF-8 -d $StandaloneOut $StandaloneSources
```

Run the deterministic regression and benchmark:

```powershell
& java -cp $StandaloneOut mcseed.standalone.StandaloneIceSpikeRegression
& java -cp $StandaloneOut mcseed.standalone.StandaloneKnownAreaBenchmark `
    30000 16 32 48 2000
```

The benchmark arguments are:

```text
seedCount threads radius minimumHeight warmupRows
```

Create an input file with biome-only rows or retained source hints:

```text
# Upstream environment/biome prior only
98765432158571307 11866010 -15635664

# Same row with an upstream candidate source chunk
98765432158571307 11866010 -15635664 741625 -977229
```

Then run either mode:

```powershell
& java -cp $StandaloneOut mcseed.standalone.KnownAreaBatch `
    --input=.\input.txt --prior=biome --threads=16 `
    --radius=32 --min-height=48 --anchor=center --emit-misses

& java -cp $StandaloneOut mcseed.standalone.KnownAreaBatch `
    --input=.\input-with-source-hints.txt --prior=rng --threads=16 `
    --radius=32 --min-height=48 --anchor=center --emit-misses
```

`modelBaseY` and `modelTopY` in this CLI's output belong to the selected
`SurfaceOracle`; with the default oracle they are not official terrain Y values.

### Official-JAR reference layer

Use a Java 25-or-newer JDK. The official server bundle must be unpacked into an
inner server JAR plus all bundled libraries; the outer bundle alone is not a
sufficient compilation classpath. A portable cache layout is:

```text
.cache/minecraft-26.2/
|-- server-26.2.jar
`-- libs/
    `-- *.jar
```

The source snapshot was developed against this pinned bundle:

```text
URL: https://piston-data.mojang.com/v1/objects/823e2250d24b3ddac457a60c92a6a941943fcd6a/server.jar
outer bundle SHA-1: 823E2250D24B3DDAC457A60C92A6A941943FCD6A
inner server-26.2.jar SHA-256: 183C0499C5F855570EE487DD38E141A53F0121F83A0B07A3BAC2D8B6698823E8
bundled library count: 39
```

Verify those values in setup automation. Do not silently substitute a later
26.2 artifact: worldgen implementation details are the subject under test.

Compile the standalone core, all reference sources, and the shared pipeline
together:

```powershell
$Repo = (Resolve-Path .).Path
$Example = Join-Path $Repo examples\ice-spike-height
$ReferenceOut = Join-Path $Example build\reference-classes
$MinecraftJar = (Resolve-Path `
    "$Repo\.cache\minecraft-26.2\server-26.2.jar").Path
$Libraries = @(
    Get-ChildItem "$Repo\.cache\minecraft-26.2\libs" `
        -Recurse -Filter '*.jar' -File | ForEach-Object FullName
)
$MinecraftCp = (@($MinecraftJar) + $Libraries) -join [IO.Path]::PathSeparator

New-Item -ItemType Directory -Force $ReferenceOut | Out-Null
$ReferenceSources = @()
$ReferenceSources += @(
    Get-ChildItem "$Example\src\standalone\java" `
        -Recurse -Filter '*.java' -File | ForEach-Object FullName
)
$ReferenceSources += @(
    Get-ChildItem "$Example\src\reference\java" `
        -Recurse -Filter '*.java' -File | ForEach-Object FullName
)
$ReferenceSources += (Resolve-Path `
    "$Repo\shared\java\mcseed\LocalChunkPipeline.java").Path

& javac -encoding UTF-8 -cp $MinecraftCp `
    -d $ReferenceOut $ReferenceSources
$ReferenceCp = (@($ReferenceOut, $MinecraftJar) + $Libraries) `
    -join [IO.Path]::PathSeparator
```

Check standalone RNG against the official classes:

```powershell
& java -cp $ReferenceCp mcseed.StandaloneRngReference
```

Exercise the local `known52` regression. This command is expected to print the
local-reference `baseY=252 topY=303 height=52`. The command itself is only a
local replay, but its result matches the separately verified complete world:

```powershell
& java -Xms1g -Xmx6g -cp $ReferenceCp mcseed.LocalChunkSpikeVerifier `
    98765432158571307 741625 -977229 `
    11866010 -15635664 32 52 `
    741625 -977229
```

Exercise the three parts of seed 3829:

```powershell
# Isolated candidate: local model reports a 52.
& java -Xms1g -Xmx6g -cp $ReferenceCp mcseed.LocalChunkSpikeVerifier `
    3829 -6 -3 -81 -41 32 52

# Earlier neighboring source: 23 blocks, topY=86.
& java -Xms1g -Xmx6g -cp $ReferenceCp mcseed.LocalChunkSpikeVerifier `
    3829 -5 -3 -80 -40 0 23

# Ordered candidate with anchor (-1,-3): the alleged tall hit is rejected.
& java -Xms1g -Xmx6g -cp $ReferenceCp mcseed.LocalChunkSpikeVerifier `
    3829 -6 -3 -81 -41 32 48 -1 -3
```

### Reproduce the recall experiment

`IceSpikeRecallBenchmark` arguments are:

```text
firstSeed seedCount threads maxSamples carvers dumpRows
```

Run all three independent batches in the same configuration:

```powershell
& java -Xms1g -Xmx12g -cp $ReferenceCp mcseed.IceSpikeRecallBenchmark `
    0 30000 16 128 true false
& java -Xms1g -Xmx12g -cp $ReferenceCp mcseed.IceSpikeRecallBenchmark `
    30000 30000 16 128 true false
& java -Xms1g -Xmx12g -cp $ReferenceCp mcseed.IceSpikeRecallBenchmark `
    60000 30000 16 128 true false
```

Set the sixth argument to `true` to emit every row. By default the program emits
reference positives and disagreements, followed by matrices and timing
distributions. Registry initialization and sample generation are reported
separately and excluded from the benchmark interval.

The program currently summarizes one invocation at a time. To reproduce the
384-row statistics, sum TP, FN, FP, and TN across the three outputs and compute
ratios from the summed counts. Do not average the three per-batch percentages.

## Transfer checklist

When adapting this example to another feature or Minecraft version:

1. write an explicit observable and inclusive/exclusive boundary contract;
2. pin the exact official artifact and verify its hashes;
3. compare the standalone RNG bit-for-bit with official classes;
4. model every terrain-dependent random-consumption path, not just the final
   nominal size draw;
5. treat cross-chunk writes and source ordering as first-class state;
6. retain candidate location metadata so later stages do not repeat discovery;
7. build the recall sample without consulting the fast decision;
8. report a confusion matrix and its sampling distribution, not only throughput;
9. keep adversarial regressions such as 3829 instead of seed blacklists;
10. archive and scan a complete saved world before promoting a rare candidate
    to ground truth.

That separation of proposal, local reference, and saved-world evidence is the
reusable method. The particular 48/52 thresholds are only this example's test
case.

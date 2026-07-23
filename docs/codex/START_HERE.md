# Start here: researching a new seed filter

This guide is for a Codex agent that has been asked to find seeds satisfying a new Minecraft world-generation condition. The first objective is not code. It is a falsifiable specification and an evidence plan.

## 1. Write a predicate card

Record this before inspecting implementation details:

```text
Minecraft edition and exact version:
World preset / dimension / data packs:
Input rows:
Search center and how it is obtained:
Horizontal window and boundary tolerance:
What object or block pattern counts:
Measurement formula and threshold operator:
Does the user allow missed matches?
What must be returned for a match:
Required throughput and hardware:
Strongest acceptable verification layer:
```

Small wording choices are algorithmic choices. “Higher than 48” differs from “at least 48.” An ice-spike body measured as `topY - baseY + 1` differs from its total packed-ice column including roots. A loose ±32 square permits a different source-chunk halo from a strict Euclidean radius.

If the center is “spawn,” determine whether the task means the spawn search suggestion, the final safe spawn block, a player's saved spawn, or simply a convenient origin. Do not pay for final spawn computation if the user accepts `(0,0)` or a coarse spawn anchor.

## 2. Choose the evidence target

Use the weakest model that can answer the user's real question, but name it precisely.

| Layer | What it can establish | Typical omissions |
|---|---|---|
| Mathematics / placement RNG | Whether a feature attempt is possible; coordinates and nominal random parameters | Biome, terrain, blocking, feature order |
| Synthetic terrain | Exact behavior under an explicit flat or mocked surface | Real slopes, caves, fluids, conditional RNG changes |
| Official biome/noise calls | Version-correct climate or terrain values at selected points | Full chunk state and neighboring writes |
| Official-JAR local chunk pipeline | Behavior on locally generated `BIOMES → NOISE → SURFACE → CARVERS` chunks | Structures, blending, earlier decorations, real load history unless added |
| Complete generated-world inspection | What exists in a particular generated save under a documented procedure | Other generation/load procedures may still produce ordering differences |

A faster layer can nominate candidates for a slower layer. It cannot prove its own recall.

## 3. Recover the version-specific rule

Read [Finding the rules](FINDING_THE_RULES.md). In brief:

1. Pin and hash the official artifact.
2. Inspect runtime registries and data before guessing constants.
3. Trace both the placed-feature chain and configured-feature algorithm.
4. Identify the random-source family, decoration step, feature index, and every conditional random draw.
5. Identify the heightmap and generation stage on which it is read.
6. Determine how far the feature can write and which earlier sources can interfere.

Write a tiny probe that exposes each recovered constant. A magic number with no probe or explanation is future version drift waiting to happen.

## 4. Build the filter in layers

A practical order is:

1. **Pure arithmetic/RNG rejection.** Avoid registries and terrain allocation for seeds that cannot possibly match.
2. **Climate or biome rejection.** Sample only as much area as the user's miss tolerance permits.
3. **Cheap terrain quantities.** Height/noise columns may be enough for some predicates.
4. **Local chunk generation and ordered feature replay.** Generate only chunks that can affect a surviving candidate.
5. **Full-world confirmation.** Reserve it for finalists if the claim requires it.

Carry useful metadata forward. A boolean saying “some source chunk may work” forces the next layer to search again; returning `sourceChunkX/Z`, attempt number, predicted position, and model height can turn a window scan into a small local replay.

See [Filter playbook](FILTER_PLAYBOOK.md) for architecture and [Performance](PERFORMANCE.md) before parallelizing or proposing a GPU port.

## 5. Make errors measurable

At minimum preserve:

- one known positive;
- one known negative;
- one threshold boundary case;
- one negative-coordinate case;
- one neighboring-write or ordering case if features can overlap;
- one counterexample to the fast model.

Then select evaluation inputs without consulting the shortcut under test. Run the stronger reference on every selected row and publish raw `TP/FN/FP/TN` counts. For rare events, plan stratified sampling and report the weights; a positive-only validation answers precision, not recall.

Read [Testing and evidence](TESTING_AND_EVIDENCE.md) before stating accuracy.

## 6. Benchmark the actual pipeline

Separate:

- one-time registry/JVM initialization;
- sample preparation;
- steady-state work per original input;
- work per survivor;
- output or serialization cost.

Use identical input intervals for every worker count and compare result lists, not just counts. Report hardware, Java version, JVM options, thread count, sample size, window, threshold, and whether the process was warm.

## 7. Package a reusable case

A stable example should contain:

```text
examples/<case>/
  README.md              conclusions, predicate, evidence, and limits
  README.zh-CN.md        translated conclusions when the case is bilingual
  ALGORITHM_AND_USAGE.*  mechanisms, commands, formats, and benchmarks
  THEORY.*               derivations when theory materially drives the filter
  src/...                smallest readable implementations and regressions
  scripts/ or data/      only if case-specific
```

Update the root README only with results that remain meaningful outside a transient experiment. Never commit downloaded game files or generated worlds.

The three current examples have deliberately different lessons. Start with
[`highest-natural-terrain`](../../examples/highest-natural-terrain/README.md)
for a large, deliberately lossy GPU record search with exact positive
verification; use
[`surface-lava-lake`](../../examples/surface-lava-lake/README.md) for a
throughput-oriented local predicate; and use
[`ice-spike-height`](../../examples/ice-spike-height/README.md) for a direct
demonstration of why a fast approximation needs an independently selected
recall test.

## Completion checklist

- [ ] Predicate and version are explicit.
- [ ] Placement/configuration chain is documented.
- [ ] RNG family, step, feature index, and consumption order are verified.
- [ ] Terrain stage, heightmap, biome sampling, and write radius are explicit.
- [ ] Every model omission is listed next to its result.
- [ ] Regressions cover a counterexample, not only happy paths.
- [ ] Recall sampling is independent of the fast decision.
- [ ] Throughput is per original input and includes survivor costs where claimed.
- [ ] Threaded outputs equal the single-thread output.
- [ ] GPU work, if proposed, targets a measured dominant cost.
- [ ] No client/server was launched without explicit user authorization.

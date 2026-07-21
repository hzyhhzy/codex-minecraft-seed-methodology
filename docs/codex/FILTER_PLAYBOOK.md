# Filter architecture playbook

This playbook turns a precise world-generation predicate into a high-throughput implementation while keeping its error modes visible.

## Decompose the decision

List every necessary condition and estimate its cost and pass rate:

| Condition | Cost per input | Fraction passing | Exact or heuristic? | Metadata produced |
|---|---:|---:|---|---|
| placement RNG | very low | problem-specific | often exact | source chunk, attempt, position, random dimensions |
| climate/biome | low to medium | problem-specific | exact only at sampled points | biome samples |
| terrain/height | medium | problem-specific | depends on model | base/top estimates |
| shape/block fit | medium to high | problem-specific | stage-dependent | candidate geometry |
| ordered local replay | high | small survivor set | reference within stated model | accepted/rejected reason |
| saved-world scan | very high | finalists | strongest practical evidence | final blocks |

For two serial tests A then B, a rough expected cost is:

```text
E[cost] = cost(A) + passRate(A) × cost(B)
```

Place a test early when it is cheap, rejects many rows, and does not violate the recall target. Do not insert a moderately expensive prefilter simply because it sounds selective; measure the product.

## Separate location from verification

Many tasks have two subproblems:

1. locate possible source chunks/attempts;
2. decide whether real world state lets them survive.

Keep the location result as structured metadata:

```text
seed
query center and window
source chunk X/Z
attempt index
predicted feature origin
nominal dimensions or height
fast-model reason
model/version identifier
```

Returning only a boolean discards work. In the ice-spike example, retaining source chunk coordinates changes a 7×7 replay into the union of small direct-neighbor replays and improves measured throughput by several times.

## Make priors explicit in ordinary language

Avoid unexplained labels such as “A/B mode,” “boolean prior,” or “source hint.” Say what the caller knows:

- “The coordinates are already known to be in an ice-spikes biome.”
- “The caller also supplies the source chunk that can generate a tall spike.”
- “The caller only says some source exists but does not supply its coordinates.”

The third statement rarely saves location work. Benchmark inputs under the exact information contract users will actually have.

## Derive the window and halo

Let the target predicate cover a horizontal window `W`. A feature generated from outside `W` may extend into it, and a neighbor outside the candidate sources may alter it. Derive:

```text
candidate source region = W expanded by maximum feature reach
replay region          = candidate sources expanded by interference reach
```

If strict edges do not matter, round these regions to whole chunks. This simplifies work partitioning and usually costs little. Still document the resulting effective square.

## Shared state and execution order

If features overlap, never evaluate every source against a fresh world and treat the union as final. Options, from cheapest to strongest, include:

1. isolated-source proposal only;
2. shared synthetic state in a deterministic order;
3. candidate plus directly earlier neighboring sources;
4. transitive predecessor closure;
5. full local source window;
6. a complete documented world-generation procedure.

Each option answers a different question. A direct-neighbor replay can reject obvious blocking false positives, but it does not prove that a predecessor was itself unaffected by an even earlier source.

## Use an injectable terrain boundary

When creating a no-JAR implementation, isolate terrain queries behind a small interface such as:

```text
firstAirY(x, z)
naturalBlock(x, y, z)
```

Then the feature RNG and geometry can be tested against flat fixtures, adversarial slopes, and an official terrain adapter. This makes the assumption executable. Do not describe output from a flat implementation as an approximate real height; it is an exact result for the flat model and may follow a different later RNG trace from real terrain.

## Handle allowed misses intentionally

If misses are acceptable, choose where they are spent:

- skip seeds whose center or sparse sample is in the wrong biome;
- cap the radius searched for a compatible biome;
- scan a loose square rather than exact boundary intersections;
- accept a fast synthetic-terrain ranking before expensive replay;
- keep visually exceptional candidates found incidentally outside the main window.

These are product policies, not silent implementation details. Output enough provenance to let the user revisit discarded strata later.

## Output design

Use deterministic, machine-readable records. For hits, include model-qualified height and coordinates. For misses, optionally include a stage/reason code during research. At process end, print a summary containing:

```text
inputs, matches, threads, elapsed time, inputs/s
survivors at each stage
generated chunks or terrain queries
version/model identifier
```

Never mix a synthetic `modelTopY` with a real generated `topY` under one unlabeled field.

## Batch architecture

For large input lists:

- initialize registries once per JVM;
- use a bounded fixed worker pool;
- give workers chunks of rows rather than one executor task per tiny operation;
- keep per-seed mutable RNG/terrain state thread-local;
- share only immutable registry/configuration objects known to be safe;
- preserve input order in output when reproducibility matters;
- avoid synchronized logging in hot loops;
- separate parse and output costs from the core benchmark.

Verify 1-thread and N-thread hit records are identical before trusting speedup.

## When to stop optimizing

Stop when one of these holds:

- measured throughput already exceeds the user's target with margin;
- the next cost is a deliberately chosen accuracy layer;
- further speed would require porting a large official subsystem without enough candidate volume;
- the statistical uncertainty in recall is more important than another micro-optimization.

Document the next bottleneck and the evidence needed to justify future work.


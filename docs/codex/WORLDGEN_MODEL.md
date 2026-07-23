# A working model of Minecraft Java world generation

This is not a complete reimplementation guide. It identifies the boundaries that matter when turning a world-generation question into a seed filter. Names and behavior in this repository refer to Java Edition 26.2 unless a case says otherwise.

## World generation is versioned state, not a seed-only function

It is tempting to write `world = f(seed)`. For reliable research the useful model is closer to:

```text
blocks and features = f(
    edition,
    exact version,
    world seed,
    dimension and preset,
    registries and data packs,
    chunk generation stages,
    neighboring chunk state,
    feature execution order,
    blending and structure state,
    load / ticket history when order is observable
)
```

The seed is necessary, but it is not the whole experiment. Copying constants from another release can produce plausible coordinates while being systematically wrong.

## Registries and data drive the feature graph

Vanilla bootstraps registries containing biomes, configured features, placed features, noise settings, dimensions, world presets, and many other objects. A placed feature normally combines:

- a **configured feature**, which implements the block-placement shape or algorithm; and
- a sequence of **placement modifiers**, which decide how many attempts occur and transform/filter positions.

For example, a surface lake's placement chain may include rarity, a random position within the chunk, a heightmap lookup, and a biome filter before the lake-shape algorithm runs. Reimplementing only the configured feature misses the probability and position. Reimplementing only placement RNG misses whether the shape fits the terrain.

Prefer reading the bootstrapped runtime registry for the pinned version. Human-maintained wiki descriptions are useful orientation but are not evidence for feature indices, modifier order, or data-pack contents.

## Biomes are sampled, not painted rectangles

Modern Overworld biomes are selected from climate/noise parameters. Important distinctions include:

- block coordinates versus quart coordinates;
- the Y coordinate supplied to biome lookup;
- raw biome-source sampling versus `BiomeManager` sampling with its seed-dependent spatial perturbation;
- one-point checks versus a region-wide biome requirement;
- the biome at a feature origin versus biomes touched by the completed feature.

A center-point biome test is a cheap prior, not proof that a ±32 area is in that biome. A nine-point test is stronger but still defines a sampling rule, not a geometric fact about every block.

If the user allows misses, a cheap climate check may legitimately discard borderline seeds. Record that policy and measure accuracy on inputs drawn by the same policy.

## Chunk generation stages matter

The official chunk pipeline evolves a chunk through status stages. A local research pipeline in this repository creates enough state to run approximately:

```text
BIOMES → NOISE → SURFACE → CARVERS
```

Each stage changes what later code observes. The exact production pipeline can also involve structures and their terrain adaptation, old-chunk blending, light, and multiple decoration steps. A locally generated `ProtoChunk` that omits these is useful but is not a saved-world oracle.

Do not call an API merely because its name mentions height or surface and assume it is interchangeable with generated blocks. A density/noise-column estimate, `getBaseHeight`, a populated heightmap, and the final top block can disagree because they correspond to different stages or predicates.

## Heightmaps are named predicates over stage-specific blocks

Heightmaps such as `WORLD_SURFACE_WG` and `MOTION_BLOCKING` answer different questions. Their value also depends on when the map is maintained and which writes have occurred.

When reverse-engineering a feature, record:

1. the exact heightmap enum used by its placement modifier;
2. whether the returned Y is the top block or first air and whether code adds one;
3. which stages populated the relevant blocks before lookup;
4. whether a later surface replacement, carver, fluid, structure, or feature can change the final visual result.

An off-by-one here often looks like a random false positive because it changes the configured feature's boundary checks.

## Randomness has families, derivation, and a consumption trace

Java world generation uses more than one random implementation across systems and versions. In the Java 26.2 examples, decoration uses Xoroshiro-backed `WorldgenRandom`, but legacy random paths still exist elsewhere. Verify rather than generalize.

A placed feature's random state is commonly derived through operations conceptually corresponding to:

```text
decorationSeed = setDecorationSeed(worldSeed, chunkBlockX, chunkBlockZ)
featureRandom  = setFeatureSeed(decorationSeed, featureIndex, decorationStep)
```

The exact API and constants are version-specific. The feature index is its position in the resolved decoration list, not a stable universal identifier. The decoration step is likewise part of the seed derivation.

Matching the initial seed is insufficient. You must match every call and branch:

- `nextInt` bounds and rejection behavior;
- `nextFloat`/`nextDouble` ordering;
- skipped attempts;
- loops whose length depends on terrain or existing blocks;
- early returns;
- random draws made while building roots, shapes, or boundary noise.

The ice-spike case is a good warning. Natural terrain changes how far a root extends and therefore how many random values attempt 1 consumes. Attempts 2 and 3 can then receive entirely different positions and heights. The flat model is not merely a few blocks wrong in Y; the later RNG trace can diverge.

## Features can write outside their source chunk

A feature is scheduled from a source chunk but may write into neighboring chunks. Therefore:

- the search window must be expanded by a source halo based on maximum horizontal reach;
- earlier source chunks may block or alter a candidate inside the target window;
- generating source chunks independently and merging hits can be wrong;
- a hit's useful provenance includes its source chunk and attempt number, not only final X/Z.

The correct halo follows the algorithm's maximum reach, not an arbitrary “one neighbor” habit. If reach is data-dependent, derive a conservative bound or prove which branches can produce a qualifying object.

## Ordering is a model input

When overlapping features read and write shared block state, execution order is observable. A deterministic research model may define an anchor and order source chunks by distance and coordinates. This makes experiments reproducible, but it does not reconstruct an existing save's ticket insertion history from `seed + coordinate`.

State this distinction:

- **deterministic local order:** a documented order chosen by the checker;
- **complete generation procedure:** an explicit sequence used to create a validation world;
- **unknown existing-world history:** cannot always be recovered from the seed alone.

Replaying only the direct 3×3 predecessors of a candidate can be a valuable optimization. It does not include the transitive predecessors that may have changed those neighbors first unless a closure is computed.

## Coordinates and windows

Use floor division for negative coordinates:

```java
int chunkX = Math.floorDiv(blockX, 16);
```

Truncating division maps `-1` to chunk `0`, which is wrong; it belongs to chunk `-1`. Apply the same care to quart coordinates and packed chunk keys.

Define whether a window is:

- a square (`abs(dx) <= r && abs(dz) <= r`);
- a circle (`dx*dx + dz*dz <= r*r`);
- strict or inclusive;
- based on feature center, any occupied block, bounding-box intersection, or source origin.

For a deliberately loose window, still choose one deterministic implementation so regressions are reproducible.

## Spawn is its own algorithm

World spawn is not necessarily `(0,0)` and “spawn” can refer to different intermediate or final positions. It may require biome/location search and a safe-height adjustment. Before adding that cost, ask whether the task genuinely depends on the final spawn block. Many high-throughput experiments should first use a fixed center to isolate the feature problem.

## What the shared local pipeline does and does not do

`shared/java/mcseed/LocalChunkPipeline.java` loads the Java 26.2 registries and produces local chunks through biome, noise, surface, and optional carver stages. It supports the stronger reference paths used by the local-area examples. The highest-natural-terrain case adds a more specialized official-JAR verifier and ordered `SpikeFeature` replay after its lossy GPU search.

Unless an example explicitly extends it, it omits at least:

- structure placement and structure terrain adaptation/beardification;
- old-chunk blending;
- all earlier placed features in the relevant decoration sequence;
- a faithful recreation of arbitrary saved-world chunk loading;
- final region serialization and post-generation inspection.

Consequently “official-JAR local reference” means that official implementation code is used for the named stages. It does not mean “bit-for-bit final vanilla world.”

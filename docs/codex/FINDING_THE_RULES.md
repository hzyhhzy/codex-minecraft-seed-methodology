# Finding the version-specific rules

Seed filtering usually fails because one hidden constant, stage, or conditional random draw was guessed. This document gives a repeatable way to recover those details for Minecraft Java 26.2 and to redo the work for later versions.

## Pin the artifact first

The examples use the official Java 26.2 server bundle:

```text
URL:
https://piston-data.mojang.com/v1/objects/823e2250d24b3ddac457a60c92a6a941943fcd6a/server.jar

outer bundle SHA-1:
823E2250D24B3DDAC457A60C92A6A941943FCD6A

inner META-INF/versions/26.2/server-26.2.jar SHA-256:
183C0499C5F855570EE487DD38E141A53F0121F83A0B07A3BAC2D8B6698823E8

expected bundled library JAR count:
39
```

Run `python scripts/setup_minecraft.py`. It downloads into `.cache`, verifies the outer hash, reads the known inner entry and library entries, verifies the inner hash, and refuses basename collisions. The repository does not redistribute these files.

When porting to another version, obtain its URL and digest from Mojang's official version metadata, update every pinned value together, and preserve the old case's provenance rather than silently relabeling it.

## Start with runtime data

Bootstrapped registries answer many questions without decompilation:

- Does the placed feature exist under the expected resource key?
- Which configured feature does it refer to?
- Which placement modifiers and parameters are resolved?
- Which biomes' generation settings contain it?
- Which world preset and noise settings are active?

Useful registry and bootstrap entry points in 26.2 include:

```text
SharedConstants
Bootstrap
VanillaRegistries
Registries.PLACED_FEATURE
Registries.CONFIGURED_FEATURE
WorldPresets
BiomeGenerationSettings
```

Write a small probe that prints stable semantic facts, not entire opaque objects. Keep probe output with the investigation notes or turn it into an assertion.

## Trace both halves of a feature

Search the pinned official implementation and mappings for:

```text
PlacedFeature
ConfiguredFeature
PlacementModifier
BiomeFilter
HeightmapPlacement
LakeFeature
IceSpikeFeature
```

For the placed half, record each modifier in order. For the configured half, transcribe the control flow that affects:

- return success/failure;
- final coordinates and dimensions;
- every world read and write;
- every random draw;
- maximum horizontal and vertical reach.

Do not copy large decompiled methods into documentation. Independently implement the minimum needed behavior, cite class/method identities and artifact hashes, and keep downloaded mappings/decompiled output outside the repository.

## Recover decoration step and feature index empirically

The feature seed depends on its resolved decoration step and index. Names such as “LAKES” or “SURFACE_STRUCTURES” are not enough; ordering can change with registry/data-pack composition.

Preferred approach:

1. Ask the biome/generator's resolved feature lists for the pinned registry state.
2. Locate the exact placed-feature holder/key.
3. Record its decoration step and zero-based index as observed at runtime.
4. Compare one or more RNG-derived positions against an official execution trace or known generated chunk.

If a private value must be accessed reflectively, isolate the reflection, fail with a version-specific error, and cover it with a regression. Reflection field names are not a stable API.

## Trace the RNG, not only its seed

Search and inspect:

```text
WorldgenRandom
XoroshiroRandomSource
LegacyRandomSource
setDecorationSeed
setFeatureSeed
RandomSource
```

Build a trace table for one known source chunk:

| Sequence | Operation | Bound/value | Why it occurs | Can it be skipped? |
|---:|---|---|---|---|
| 1 | random call | … | rarity modifier | no |
| 2 | random call | … | in-chunk X | if rarity fails |
| … | … | … | configured-feature branch | terrain-dependent |

Then compare the standalone implementation with official code call by call. A matching final height from one attempt does not prove the state after that attempt matches.

## Find every world-state dependency

Search for calls to and implementations around:

```text
Heightmap
getHeight / getBaseHeight
getBlockState
setBlock
BiomeManager
NoiseBasedChunkGenerator
RandomState
ChunkStatus
ProtoChunk
Aquifer
Carver
```

For each read, ask which generation stage supplies it. For each write, determine its possible cross-chunk reach and whether later attempts inspect it. This determines the local chunk set and replay order.

## Use small probes before building a scanner

High-value probes include:

- registry probe: feature key, step, index, modifier parameters;
- random trace: decoration seed and first N draws for one source chunk;
- biome column: raw biome source versus `BiomeManager` at several Y values;
- height probe: noise/base height versus generated heightmap versus final block scan;
- feature probe: source chunk, attempt, position, dimensions, success/failure;
- interference probe: isolated candidate versus ordered replay with neighbors.

A probe should terminate, print a compact deterministic record, and become disposable once its fact is encoded in a regression or document.

## Sources of information, in order of evidential strength

For a pinned-version implementation question, prefer:

1. observed behavior and runtime registry data from the pinned official artifact;
2. mapped/decompiled control flow from that same artifact;
3. Mojang data files and official metadata for that version;
4. reproducible generated-world inspection;
5. third-party libraries whose supported version and semantics are verified;
6. wikis, forum posts, videos, and memory as leads only.

Third-party seed libraries can be excellent, but verify their random family, biome algorithm, feature indices, and supported release. A library returning a plausible coordinate is not proof of 26.2 compatibility.

## Keep a discovery log

For each recovered fact, record:

```text
fact:
artifact/version:
class/resource key:
how observed:
regression or probe:
confidence and remaining caveat:
```

This turns reverse engineering into maintainable evidence and makes version upgrades a diffable exercise.


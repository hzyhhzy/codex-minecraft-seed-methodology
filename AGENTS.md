# Instructions for Codex and other coding agents

This repository is a methodology and evidence repository, not merely a collection of seed-search code.

Before changing or extending a filter, read these files in order:

1. `docs/codex/START_HERE.md`
2. `docs/codex/WORLDGEN_MODEL.md`
3. `docs/codex/TESTING_AND_EVIDENCE.md`
4. `docs/codex/PITFALLS.md`
5. the relevant example README

Operational rules:

- Never launch a Minecraft client or server unless the user explicitly asks. Loading official classes in a short-lived command-line JVM is not launching the game, but say which one you are doing.
- Pin the exact Minecraft version, official artifact URL, hashes, registry/data-pack assumptions, and Java version. Do not silently reuse rules from another release.
- Write the predicate before optimizing it: center, window, inclusive/exclusive edges, threshold operator, measurement formula, biome rule, and acceptable misses.
- Label every implementation by its fidelity. At minimum distinguish mathematical/RNG models, synthetic-terrain models, official-JAR local generation, and complete saved-world inspection.
- Never call a fast model “ground truth.” Never infer recall by validating only candidates produced by that same model.
- Treat feature order and cross-chunk writes as part of the model. A world seed and coordinate do not necessarily encode the chunk ticket/load history of an existing save.
- Add positive, negative, boundary, negative-coordinate, and interference regressions. Keep a known counterexample when it reveals a model limitation.
- Estimate false negatives with inputs selected independently of the shortcut being evaluated. Report the confusion counts and sampling distribution, not only percentages.
- Benchmark cold start separately from warm steady state. Keep sample selection outside the timed section and verify equal output across thread counts.
- Optimize the measured bottleneck. Apply Amdahl's law before proposing GPU work or a new prefilter.
- Keep Mojang binaries, extracted libraries, mappings, decompiled source, generated worlds, region files, and build output out of Git. Do not redistribute them.
- Put a new worked problem under `examples/<name>/` when it is stable enough to teach. Put exploratory probes under a clearly marked research directory and promote only the evidence worth preserving.
- Preserve user-owned files and unrelated changes. Do not use destructive cleanup commands on caches or generated worlds without resolving and confirming exact targets.

When reporting a result, use wording such as:

> “Relative to the Java 26.2 official-JAR local BIOMES→NOISE→SURFACE→CARVERS reference described here, on this independently selected sample…”

Do not shorten that to “vanilla exact” unless a complete generated-world comparison justifies it.


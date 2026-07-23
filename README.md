# Codex Methodology for Minecraft Seed Filters

> **[中文 / Chinese](README.zh-CN.md)**

## Give this repository directly to Codex

> **Open this folder with Codex and describe the Minecraft seed condition you
> want to investigate. Codex can use the research notes, code, counterexamples,
> and measurements here as a starting point.**

This repository is a research archive of three Minecraft Java Edition 26.2
seed-search projects carried out with Codex. It records what worked, what
failed, and how increasingly expensive approximations were checked against
stronger versions of the game logic.

> **This README was also written by Codex. The human “author” has not reviewed
> it closely; they only know that Codex got the work done.**

This is also partly the author's personal code backup. It is not a polished
end-user package or a beginner tutorial: some directories are research-shaped,
terminology is not perfectly uniform, and failed experiments are retained when
they teach something. Purely human readers may find it easier to ask Codex to
locate and explain the relevant material than to read the repository linearly.

## What has been achieved

### Highest natural terrain: 23 height-305 ice spikes

The largest project searched the entire usable world for exceptionally high
terrain carrying a maximum-height ice spike. At the outset, the author,
[@hzyhhzy](https://github.com/hzyhhzy), had virtually no background in
Minecraft terrain-noise algorithms. With Codex's help, a few brief but crucial
pointers from [@M33Galaxy](https://github.com/M33Galaxy), and ideas from
[MinecraftAtHome/COMMISSION](https://github.com/MinecraftAtHome/COMMISSION),
the project found its first **height-305** natural ice spike just 16 hours
after it began, measured from before any terrain research or code existed.
The first production search used a rented RTX 5090. During the next 24 hours,
the algorithm was further optimized, moved to two RTX 4090D GPUs, and expanded
the verified set to **23 distinct seeds** at the same height. Every published
result has its highest packed-ice block at technical coordinate `Y=304`;
because that block occupies Y=304 through Y=305, the result is described here
as **height 305**.

The final search used two RTX 4090D GPUs and evaluated about **8.70 billion**
raw seed inputs in the frozen ledgers. Its two-lane stage-time throughput was
about **187,000 raw seeds per second**. The filter deliberately allowed misses:
the objective was records found per hour, not an exhaustive proof about each
rejected seed.

The available theory and early comparison data put a complete height-305
result roughly **300–500 times** harder to find than height 304. Height 306
lies much farther out in the tail: even its necessary `base3d` gate is about
**30 trillion times** rarer than the height-305 gate in the most favorable
phase model. The model expects only on the order of tens of seeds in the
entire `2^64` space to clear that noise prerequisite, before climate, surface
snow, a 52-block spike, and exact placement are considered. Height 305 may
therefore already be the highest natural terrain that actually exists,
although this remains a strong probabilistic conclusion rather than an
exhaustive proof.

[Read the highest-natural-terrain case study](examples/highest-natural-terrain/README.md)

### Surface lava lakes near `(0,0)`

This case searches an approximately 128×128 area around the origin for surface
lava lakes. It reconstructs the placement decision, biome and terrain checks,
lake geometry, and a stronger local-generation reference.

On the development machine, a 16-worker CPU scan reached about
**2,800–3,000 seeds per second**, over the original target of 100 seeds per
second and about 9.4–10.4 times the single-worker speed. A CUDA experiment made
the placement RNG extremely fast but barely improved the full task, because
terrain generation—not the RNG test—was the real bottleneck.

[Read the lava-lake case study](examples/surface-lava-lake/README.md)

### Ice-spike height near supplied coordinates

This case asks whether a supplied seed and coordinate has an ice spike whose
body is at least 48 blocks high. It covers the 52-block theoretical maximum,
terrain-dependent RNG divergence, cross-chunk interference, replay order, and
independently sampled recall tests.

The standalone 16-worker model processed about **3,318 areas per second**, or
about **18,736 areas per second** when an earlier stage supplied the likely
source chunk. The stronger official-JAR local-window reference managed about
**0.94 areas per second**. That speed difference mattered: on an independently
selected local-reference sample, the fast model found only 14 of 27 positives,
or **51.9% recall**. The case is retained partly as a warning that impressive
throughput does not establish completeness.

The known 52-block example at seed `98765432158571307`, near
`(11866010,-15635664)`, was separately checked in a fully generated vanilla
world. Its snow base is at Y=252 and its highest packed-ice block is at Y=303.

[Read the ice-spike-height case study](examples/ice-spike-height/README.md)

## Scope and limitations

Only these three Java Edition 26.2 problems have been seriously investigated.
The repository does **not** establish a universal technique for arbitrary
structures, loot, mobs, caves, ores, final spawn selection, Bedrock Edition,
mods, data packs, other releases, or every possible complete-world generation
history. There is no guarantee that Codex can derive a correct or fast filter
for the next request.

The projects also use different evidence levels. A GPU approximation may be
useful for nominating candidates while being intentionally lossy. An
official-JAR local model is much stronger, but it is still not necessarily a
complete saved world with every structure, earlier feature, blending state,
and chunk-loading history. Performance and accuracy figures apply only to the
documented version, hardware, thresholds, input distribution, and reference
model.

The reusable value is therefore methodological rather than magical:
version-pinning, tracing generation rules, layering cheap and expensive tests,
carrying candidate metadata forward, measuring false negatives, preserving
counterexamples, and optimizing end-to-end throughput instead of isolated
microbenchmarks.

For technical material, start with [AGENTS.md](AGENTS.md) and
[Start Here](docs/codex/START_HERE.md). Build commands, exact algorithms,
benchmarks, formulas, and reproduction notes live inside the case studies and
the [Codex research documents](docs/codex/).

Repository-authored code and documentation are available under the
[MIT License](LICENSE). Minecraft binaries, generated worlds, caches, and
build products are excluded; see [NOTICE.md](NOTICE.md).

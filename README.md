# Codex Methodology for Minecraft Seed Filters

> **[中文 / Chinese](README.zh-CN.md)**

## Just give this repository to Codex

> **Open this folder with Codex and tell it what Minecraft seed condition you want to investigate. It can read the methodology, world-generation notes, testing rules, performance lessons, and worked examples in this repository before starting.**

> **This document was also written by Codex. The human “author” has not reviewed it closely; they only know that Codex got the job done.**

This repository teaches Codex how to research new Minecraft Java seed-filtering problems. It is not merely a finished lava-lake finder or ice-spike finder. Its main product is a reusable way to turn an unfamiliar world-generation question into a fast, testable, honestly described filter.

## What this repository does

It gives Codex a durable research framework for answering questions such as:

- Which seeds can produce a particular feature near a supplied point?
- Which parts can be rejected using only random-number or climate rules?
- When must real terrain and neighboring chunks be generated?
- How can a fast approximation be compared with a stronger reference without hiding missed matches?
- Will more CPU threads or a GPU improve the complete pipeline, rather than only an attractive microbenchmark?

The repository records how to recover version-specific generation rules, separate different levels of evidence, design layered filters, preserve useful candidate metadata, test false positives and false negatives, and report performance in a form that remains meaningful to the next researcher.

## What has been completed

Two substantially different Java Edition 26.2 investigations are included.

### Surface lava lakes near `(0,0)`

The first case searches an approximately 128×128 area around the origin for surface lava lakes. It reconstructs the placement decision, biome and terrain-dependent checks, lake geometry, and a stronger local generation reference.

On the development machine, a 16-worker CPU scan reached roughly **2,800–3,000 seeds per second**, comfortably exceeding the original target of 100 seeds per second. The thread-scaling experiment found roughly a 9.4–10.4× improvement over one worker.

A CUDA experiment made the placement random-number test extraordinarily fast, but that test was only about 0.057% of total CPU time. The useful conclusion was therefore not “use the GPU,” but “terrain generation is the real bottleneck; moving only RNG does not materially accelerate the search.”

[Read the lava-lake case study](examples/surface-lava-lake/README.md)

### Ice spikes at supplied coordinates

The second case asks whether an area around a supplied seed and coordinate contains an ice spike whose body is at least 48 blocks high. It covers height semantics, the theoretical 52-block maximum, terrain-dependent random-number divergence, cross-chunk interference, deterministic replay order, and independently sampled recall testing.

The fast standalone model processed about **3,318 areas per second** with 16 workers. When the likely source chunk was retained by an earlier stage, it reached about **18,736 areas per second**. A much stronger official-JAR local full-window reference was far slower, at about **0.94 areas per second**.

That speed difference comes with a measured accuracy cost. On 384 biome-selected windows that were chosen without consulting the fast tall-spike decision, the fast model found 14 of the 27 local-reference positives: **51.9% recall**. This result is kept prominently because it shows why a fast model must not be presented as a high-recall or final-world verifier.

The repository also preserves an unresolved evidence conflict: one coordinate produces a 52-block result in the official-JAR local model, while the observed complete world appeared to top out near Y=86. It is documented as a limitation of the local model, not advertised as a confirmed vanilla 52-block spike.

[Read the ice-spike case study](examples/ice-spike-height/README.md)

## What Codex learns from it

The repository gives another Codex session:

- an operating policy for version pinning, terminology, evidence, and user authorization;
- a practical model of Java world generation and feature placement;
- guidance for locating the relevant implementation and registry rules;
- a playbook for layered filters, window sizing, neighboring writes, and retained candidate information;
- detailed testing rules for regressions, confusion matrices, recall sampling, saved-world evidence, and benchmark fairness;
- performance guidance for batching, threading, cost models, Amdahl's law, and GPU decisions;
- two sets of readable source code and measurements showing both a successful fast filter and a fast filter with serious measured misses.

The main entry points for Codex are [AGENTS.md](AGENTS.md) and [Start Here](docs/codex/START_HERE.md). All mechanisms, implementation details, build instructions, experiment protocols, and reproduction commands live in the case studies and the [Codex research documents](docs/codex/).

Repository-authored code and documentation are available under the [MIT License](LICENSE). Minecraft binaries, generated worlds, caches, and build products are excluded; see [NOTICE.md](NOTICE.md) for provenance and artifact policy.

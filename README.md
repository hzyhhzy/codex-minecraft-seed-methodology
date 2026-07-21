# Codex Methodology for Minecraft Seed Filters

> **[中文 / Chinese](README.zh-CN.md)**

## Give this repository to Codex as a starting point

> **Open this folder with Codex and tell it what Minecraft seed condition you want to investigate. It can use the notes and examples here as starting context—but this repository is not a universal seed-solving system, and it does not guarantee that Codex can solve the new problem.**

> **This document was also written by Codex. The human “author” has not reviewed it closely; they only know that Codex got the job done.**

This repository records how Codex approached two Minecraft Java seed-filtering investigations. It preserves the useful parts of that work so a later Codex session does not have to begin entirely from memory. It is a research record and a collection of techniques, not a proven general solution for arbitrary seed conditions.

## Scope and limitations

At present, this repository has only been exercised on two Java Edition 26.2 examples:

- surface lava lakes in a fixed area around `(0,0)`;
- unusually tall ice spikes near supplied coordinates.

No other feature categories have been seriously tested. In particular, the repository has not established that the same approach works for structures and loot, mobs, caves or ore distributions, final spawn selection, Bedrock Edition, modded worlds, custom data packs, other Minecraft releases, or searches that require exact agreement with every possible complete-world generation history.

There is **no assurance that Codex can derive a correct or fast filter for a new request**. Some tasks may require much more reverse engineering, a large independent implementation of world generation, prohibitively slow full-world validation, or information that cannot be reconstructed from a seed and coordinates alone.

The included “official-JAR local” checkers are partial local models, not complete saved worlds. Their omissions can include structures, earlier features, blending, and real chunk-loading order. The code is version-specific, uses some private implementation details, and may break in another release. Performance and accuracy measurements apply only to the documented hardware, inputs, windows, thresholds, and reference models.

First and foremost, this repository is the author's personal archive of code and research; making it public also gives other Codex sessions some context to reuse. It is not organized as a beginner-friendly tutorial or a ready-to-use software package. Directory structure and terminology may be inconsistent, and duplicate notes, temporary tools, and failed approaches may remain on purpose. **If you are reading without Codex, going through the repository from beginning to end is probably not the best experience. A better approach is to let Codex inspect it and ask for the material relevant to a specific question.**

Even within the two studied examples, the result is mixed: the lava-lake filter met its throughput target under its stated model, while the fast ice-spike model missed roughly half of the positives in the measured local-reference sample.

## What the repository records

The documents and examples explore questions such as:

- Which seeds can produce a particular feature near a supplied point?
- Which parts can be rejected using only random-number or climate rules?
- When must real terrain and neighboring chunks be generated?
- How can a fast approximation be compared with a stronger reference without hiding missed matches?
- Will more CPU threads or a GPU improve the complete pipeline, rather than only an attractive microbenchmark?

They record one approach to recovering version-specific generation rules, separating levels of evidence, designing layered filters, preserving useful candidate metadata, testing false positives and false negatives, and reporting performance. These are suggestions backed by two case studies, not guarantees of generality.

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

## What another Codex can reuse

Subject to the limitations above, another Codex session can use:

- an operating policy for version pinning, terminology, evidence, and user authorization;
- a practical model of Java world generation and feature placement;
- guidance for locating the relevant implementation and registry rules;
- a playbook for layered filters, window sizing, neighboring writes, and retained candidate information;
- detailed testing rules for regressions, confusion matrices, recall sampling, saved-world evidence, and benchmark fairness;
- performance guidance for batching, threading, cost models, Amdahl's law, and GPU decisions;
- two sets of readable source code and measurements showing one filter that met its stated throughput target and another fast filter with serious measured misses.

The main entry points for Codex are [AGENTS.md](AGENTS.md) and [Start Here](docs/codex/START_HERE.md). All mechanisms, implementation details, build instructions, experiment protocols, and reproduction commands live in the case studies and the [Codex research documents](docs/codex/).

Repository-authored code and documentation are available under the [MIT License](LICENSE). Minecraft binaries, generated worlds, caches, and build products are excluded; see [NOTICE.md](NOTICE.md) for provenance and artifact policy.

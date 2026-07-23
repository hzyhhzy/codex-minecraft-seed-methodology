# Source snapshot

> **[中文](README.zh-CN.md)**

This directory preserves enough source to explain and extend the
highest-natural-terrain research. It is intentionally a source map, not a
claim that one command here reproduces the complete production campaign.

## Provenance boundary

The frozen result table and final front-door plan are exact retained evidence.
The remote freeze also recorded hashes for the deployed binaries and runner,
but the byte-identical frozen source archive was not available when this
public snapshot was assembled. In particular, the local H52 CUDA and
`TileH52OfficialVerifier` files had received readable post-freeze changes.

Therefore:

- [`../data/verified-topY304.csv`](../data/verified-topY304.csv) is the
  authoritative 23-result table;
- the plan at
  [`research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/deep-26-15-10-n10-250k-progressive13.plan`](research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/deep-26-15-10-n10-250k-progressive13.plan)
  is the exact final seed-front configuration;
- the CUDA and preliminary Java files are readable descendants of the
  production code, not asserted to be byte-identical to the frozen binaries;
- the environment-specific remote runner is not presented as a supported
  entry point.

This distinction matters for forensic reproduction but does not weaken the
listed positive results: those were preserved separately with their exact
verification states.

[`SHA256SUMS`](SHA256SUMS) fingerprints every non-document source file in this
snapshot so later edits can be distinguished from the archived state.

## Layout

```text
src/
  reference/java/mcseed/
    LocalChunkOfficialResultVerifier.java  terminal ordered replay driver
  research-snapshot/
    cuda/                                  base3d, gates, refine, H52 kernels
    experiments/
      cheap_phase_gate_20260722/           fixed phase model
      progressive_octave_gate_20260722/    progressive phase model
      front_26_15_n10_250k_20260723/       exact final plan and adapters
      base3d_staged_distribution_20260723/ tail-model scripts
      base3d_distribution_comparison.../   empirical plot-data builder
    scripts/                               original research build/verify tools
    src/main/java/mcseed/terrain/          official preliminary verifier
```

The terminal verifier reuses
[`LocalChunkSpikeVerifier.java`](../../ice-spike-height/src/reference/java/mcseed/LocalChunkSpikeVerifier.java)
and the shared official-JAR local pipeline rather than duplicating them.

## Artifact policy

No Minecraft JAR, Mojang library, generated world, compiled CUDA binary, or
build output is stored here. The included source has no third-party copyright
header and was written for this research. The unknown-license `old program.c`
received from another person is not included. The search design drew on ideas
from
[MinecraftAtHome/COMMISSION](https://github.com/MinecraftAtHome/COMMISSION),
but no source from that repository is copied here. The final pipeline did not
require the optional Cubiomes-derived climate proxy, so that file is omitted
as well.

See the repository [NOTICE](../../../NOTICE.md) and
[MIT License](../../../LICENSE).

# Retained data

> **[中文](README.zh-CN.md)**

- [`verified-topY304.csv`](verified-topY304.csv) contains the 23 exact positive
  results. `topY=304` is a block coordinate and is called height 305 in
  human-facing text.
- [`search-summary.json`](search-summary.json) records the audited search-volume
  and final stage-timing totals in a compact machine-readable form.
- [`base3d-dense-tail-summary.csv`](base3d-dense-tail-summary.csv) contains the
  reduced theoretical tail grid used in the height-306 estimate.
- [`base3d-distribution-comparison.json`](base3d-distribution-comparison.json)
  contains the binned empirical distribution behind the comparison figure.

The result rate is an observed yield from a changing, deliberately lossy
pipeline. It is not an unbiased probability for a uniformly random seed.
Theoretical tail values are model outputs with the uncertainty described in
[`../THEORY.md`](../THEORY.md).

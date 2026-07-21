# Performance engineering for seed filters

Throughput claims are part of the algorithm specification. A number without its input distribution and verification policy is not portable.

## Use a cost model

For a batched window search, a useful first approximation is:

```text
T_per_input ≈ T_fixed
            + k_area × scanned_area
            + P_fast_positive × T_reference_candidate
            + P_full_reference × T_reference_window
```

One-time startup contributes `T_startup / batch_size`. For official Java 26.2 registry initialization this can be seconds, so a process-per-row design can be hundreds of times slower than one warm JVM.

If the goal is to make area-dependent work about 90% of steady-state time, first measure `T_fixed` and `k_area`, then choose approximately:

```text
k_area × area ≈ 9 × T_fixed
```

This is a benchmark-design choice, not automatically the best production window. Larger windows also change match rates and therefore expensive survivor costs.

## Benchmark layers separately and together

Measure:

1. random/placement-only throughput;
2. biome/climate sampling;
3. terrain generation or height queries;
4. feature geometry/replay;
5. end-to-end original-input throughput, including all survivors;
6. cold startup and warm steady state separately.

Microbenchmarks identify bottlenecks. Only end-to-end measurements answer capacity questions.

Keep sample selection and known-answer construction outside timed regions. Warm the same methods that are measured. Run multiple rounds and report median or distribution, not a single lucky sample.

## Threads

For `N` workers, report:

```text
speedup(N)    = throughput(N) / throughput(1)
efficiency(N) = speedup(N) / N
```

Common scaling limits in world generation include:

- memory bandwidth and cache pressure from noise samplers;
- allocation and garbage collection;
- shared immutable objects whose internals are not actually contention-free;
- library-level synchronization;
- oversized working sets from many simultaneously generated chunks;
- CPU frequency reduction under all-core load;
- unrelated machine load.

In the lava example, 16 workers achieved roughly 9.4–10.4× the single-thread throughput, not 16×. In the strict ice local-reference benchmark, moving from 8 to 16 workers improved candidate throughput only about 1.6× while per-candidate latency increased under contention.

Use physical-core and SMT counts as hypotheses, then measure. More threads can reduce throughput or make tail latency unacceptable.

## Amdahl's law before GPU work

If a fraction `p` of time can be accelerated by a factor `S`, the theoretical total speedup is:

```text
1 / ((1 - p) + p / S)
```

The lava case measured placement RNG at about 0.057% of CPU end-to-end time. Even infinite acceleration of that piece caps overall speedup near 1.00057×. An RTX 4060 RNG kernel exceeding one billion seeds/s is impressive but irrelevant to the user-visible pipeline by itself.

A useful GPU design would need to keep enough dominant work on device, likely including large parts of:

- noise/density evaluation;
- biome/climate sampling;
- heightmap-relevant terrain state;
- aquifer/fluid logic;
- feature boundary or voxel sampling.

Then transfer only compact survivor records back to the CPU. Account for kernel launch, host/device transfer, batching latency, and the cost of maintaining a second version-sensitive worldgen implementation.

## Allocation and object lifetime

In Java hot paths:

- lazily create expensive terrain state only after RNG survives;
- reuse per-worker buffers and RNG objects where semantics allow;
- avoid a `Future` or collection allocation per seed;
- partition continuous seed ranges into coarse worker tasks;
- keep output sparse and merge worker-local lists deterministically;
- profile before replacing readable code with custom arrays.

Official objects may cache state or be unsafe to mutate concurrently. Share only after testing; otherwise construct one filter/context per worker and include that memory cost in scaling experiments.

## Match rates change threshold economics

Testing “exactly 52” and “at least 48” may cost nearly the same in the fast RNG scan because the same attempts must be decoded. Their end-to-end costs can differ greatly when every fast positive enters an expensive terrain reference.

For the ice-spike random model, one successful attempt has:

```text
P(height >= 48) = 7 / 6400
P(height == 52) = 1 / 28800
```

Thus height 52 is about 31.5 times rarer than the whole 48–52 range under that conditional model. A 52-only pipeline may be much faster overall because it calls the slow layer less often, not because the initial scan is cheaper. Its recall still requires separate evidence.

## Reporting template

Every durable benchmark should state:

```text
CPU/GPU and memory:
OS and Java/JVM:
Minecraft version and model layer:
input source/distribution:
predicate, window, threshold:
sample count and warmup:
worker count:
cold-start time:
steady wall time and inputs/s:
matches and stage survivor counts:
generated chunks / work units:
agreement with the 1-thread result:
known background load or caveats:
```

Prefer “original input rows/s” for pipeline comparisons. “Candidates/s” is useful only when the candidate definition and candidate rate are also given.


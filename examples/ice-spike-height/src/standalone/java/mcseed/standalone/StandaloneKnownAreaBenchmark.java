package mcseed.standalone;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.LongAdder;

import mcseed.standalone.StandaloneIceSpikeFilter.Result;
import mcseed.standalone.StandaloneIceSpikeFilter.SourceChunk;

/**
 * Throughput benchmark for lists whose coordinates are already known to be in
 * an ice-spikes biome. Sample selection is deliberately outside timed regions.
 */
public final class StandaloneKnownAreaBenchmark {
    private record Sample(long seed, List<SourceChunk> hints) {}

    private record Measurement(
            String mode,
            int rows,
            long elapsedNanos,
            long hitRows,
            long hits,
            long proposedSources,
            long replayedSources) {
        void print(int threads) {
            double seconds = elapsedNanos / 1.0e9;
            System.out.printf(
                    "mode=%s rows=%d threads=%d elapsed=%.6fs "
                            + "us/row=%.3f rows/s=%.1f hitRows=%d hits=%d "
                            + "proposedSources=%d replayedSources=%d%n",
                    mode, rows, threads, seconds,
                    rows == 0 ? 0.0 : elapsedNanos / 1.0e3 / rows,
                    rows == 0 ? 0.0 : rows / seconds,
                    hitRows, hits, proposedSources, replayedSources);
        }
    }

    private StandaloneKnownAreaBenchmark() {}

    public static void main(String[] args) throws Exception {
        int seedCount = args.length > 0 ? Integer.parseInt(args[0]) : 30_000;
        int threads = args.length > 1 ? Integer.parseInt(args[1]) : 16;
        int radius = args.length > 2 ? Integer.parseInt(args[2]) : 32;
        int minimumHeight = args.length > 3 ? Integer.parseInt(args[3]) : 48;
        int warmupRows = args.length > 4 ? Integer.parseInt(args[4]) : 2_000;
        if (seedCount <= 0 || threads <= 0 || radius <= 0
                || minimumHeight <= 0 || warmupRows < 0) {
            throw new IllegalArgumentException("arguments must be positive");
        }

        StandaloneIceSpikeFilter filter = new StandaloneIceSpikeFilter();
        List<Sample> all = new ArrayList<>(seedCount);
        List<Sample> rngPositive = new ArrayList<>();
        long selectionStarted = System.nanoTime();
        for (long seed = 0; seed < seedCount; seed++) {
            List<SourceChunk> proposed = filter.proposeSources(
                    seed, 0, 0, radius, minimumHeight);
            Sample sample = new Sample(seed, proposed);
            all.add(sample);
            if (!proposed.isEmpty()) rngPositive.add(sample);
        }
        long selectionNanos = System.nanoTime() - selectionStarted;

        int actualWarmup = Math.min(warmupRows, all.size());
        for (int i = 0; i < actualWarmup; i++) {
            Sample sample = all.get(i);
            filter.find(sample.seed(), 0, 0, radius, minimumHeight,
                    0, 0, List.of());
        }

        Measurement biome = measure(
                "biome-prior", filter, all, false,
                threads, radius, minimumHeight);
        Measurement rngBoolean = measure(
                "rng-prior-boolean", filter, rngPositive, false,
                threads, radius, minimumHeight);
        Measurement rngHints = measure(
                "rng-prior-source-hints", filter, rngPositive, true,
                threads, radius, minimumHeight);

        System.out.printf(
                "samples firstSeeds=[0,%d) rngPositive=%d positiveRate=%.4f%% "
                        + "selectionExcluded=%.3fms surface=flat-snow "
                        + "semantics=RNG-and-shared-write-core-only%n",
                seedCount, rngPositive.size(),
                rngPositive.size() * 100.0 / seedCount,
                selectionNanos / 1.0e6);
        biome.print(threads);
        rngBoolean.print(threads);
        rngHints.print(threads);
    }

    private static Measurement measure(
            String mode,
            StandaloneIceSpikeFilter filter,
            List<Sample> samples,
            boolean useHints,
            int threads,
            int radius,
            int minimumHeight) throws Exception {
        AtomicInteger next = new AtomicInteger();
        LongAdder hitRows = new LongAdder();
        LongAdder hits = new LongAdder();
        LongAdder proposedSources = new LongAdder();
        LongAdder replayedSources = new LongAdder();
        int workers = Math.min(threads, Math.max(1, samples.size()));
        ExecutorService pool = Executors.newFixedThreadPool(workers);
        List<Future<?>> futures = new ArrayList<>(workers);
        long started = System.nanoTime();
        for (int worker = 0; worker < workers; worker++) {
            futures.add(pool.submit(() -> {
                while (true) {
                    int index = next.getAndIncrement();
                    if (index >= samples.size()) return;
                    Sample sample = samples.get(index);
                    Result result = filter.find(
                            sample.seed(), 0, 0, radius, minimumHeight,
                            0, 0, useHints ? sample.hints() : List.of());
                    if (!result.hits().isEmpty()) hitRows.increment();
                    hits.add(result.hits().size());
                    proposedSources.add(result.proposedSources().size());
                    replayedSources.add(result.replayedSources());
                }
            }));
        }
        for (Future<?> future : futures) future.get();
        pool.shutdown();
        return new Measurement(
                mode, samples.size(), System.nanoTime() - started,
                hitRows.sum(), hits.sum(), proposedSources.sum(),
                replayedSources.sum());
    }
}

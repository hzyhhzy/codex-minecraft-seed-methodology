package mcseed;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.List;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicInteger;

import mcseed.ice.IceSpikeSeedFilter.Hit;
import mcseed.standalone.StandaloneIceSpikeFilter;
import net.minecraft.core.BlockPos;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.biome.BiomeManager;
import net.minecraft.world.level.biome.Biomes;
import net.minecraft.world.level.levelgen.RandomState;

/**
 * Recall/precision benchmark for the two standalone fixed-area fast paths.
 *
 * <p>Rows are selected only by a deterministic nine-point ice-spikes biome
 * rule. Tall-spike RNG is never consulted during sampling. The reference then
 * generates real local terrain and scans every source chunk intersecting the
 * +/-32 square through {@link LocalChunkSpikeVerifier#verifyArea}.</p>
 */
public final class IceSpikeRecallBenchmark {
    private static final int RADIUS = 32;
    private static final int MINIMUM_HEIGHT = 48;
    private static final int ENVIRONMENT_PROBE_RADIUS = 4;
    private static final int ENVIRONMENT_PROBE_SPACING_CHUNKS = 64;
    private static final int[] ENVIRONMENT_OFFSETS = {-24, 0, 24};

    private record Sample(long seed, int centerX, int centerZ) {}

    private record RowResult(
            Sample sample,
            boolean isolated48,
            boolean isolated52,
            boolean sharedFlat48,
            boolean sharedFlat52,
            boolean reference48,
            boolean reference52,
            int referenceHeight,
            long isolatedNanos,
            long sharedFlatNanos,
            long referenceNanos,
            int generatedChunks) {}

    private static final class Matrix {
        private int truePositive;
        private int falseNegative;
        private int falsePositive;
        private int trueNegative;

        private void add(boolean prediction, boolean reference) {
            if (prediction && reference) {
                truePositive++;
            } else if (!prediction && reference) {
                falseNegative++;
            } else if (prediction) {
                falsePositive++;
            } else {
                trueNegative++;
            }
        }

        private double recall() {
            int denominator = truePositive + falseNegative;
            return denominator == 0
                    ? Double.NaN
                    : (double) truePositive / denominator;
        }

        private double precision() {
            int denominator = truePositive + falsePositive;
            return denominator == 0
                    ? Double.NaN
                    : (double) truePositive / denominator;
        }
    }

    private IceSpikeRecallBenchmark() {}

    public static void main(String[] args) throws Exception {
        long firstSeed = args.length > 0 ? Long.parseLong(args[0]) : 0L;
        int seedCount = args.length > 1 ? Integer.parseInt(args[1]) : 30_000;
        int threads = args.length > 2 ? Integer.parseInt(args[2]) : 16;
        int maximumSamples = args.length > 3 ? Integer.parseInt(args[3]) : 128;
        boolean carvers = args.length <= 4 || Boolean.parseBoolean(args[4]);
        boolean dumpRows = args.length > 5 && Boolean.parseBoolean(args[5]);
        if (seedCount <= 0 || threads <= 0 || maximumSamples <= 0) {
            throw new IllegalArgumentException(
                    "seedCount, threads and maximumSamples must be positive");
        }

        long processStarted = System.nanoTime();
        StandaloneIceSpikeFilter standalone = new StandaloneIceSpikeFilter();
        try (LocalChunkPipeline pipeline = new LocalChunkPipeline()) {
            long initialized = System.nanoTime();
            List<Sample> available = generateSamples(
                    pipeline, firstSeed, seedCount, threads);
            List<Sample> samples = available.size() <= maximumSamples
                    ? available
                    : List.copyOf(available.subList(0, maximumSamples));
            long samplesReady = System.nanoTime();
            System.out.printf(
                    "sample-generation firstSeed=%d seedCount=%d threads=%d "
                            + "registry=%.3fs generation=%.3fs available=%d "
                            + "selected=%d excludedFromBenchmark=true%n",
                    firstSeed, seedCount, threads,
                    (initialized - processStarted) / 1.0e9,
                    (samplesReady - initialized) / 1.0e9,
                    available.size(), samples.size());
            if (samples.isEmpty()) {
                System.out.println("benchmark skipped=true reason=no-nine-point-samples");
                return;
            }

            RowResult[] rows = new RowResult[samples.size()];
            AtomicInteger next = new AtomicInteger();
            int workers = Math.min(threads, samples.size());
            ExecutorService pool = Executors.newFixedThreadPool(workers);
            List<Future<?>> futures = new ArrayList<>();
            long benchmarkStarted = System.nanoTime();
            for (int worker = 0; worker < workers; worker++) {
                futures.add(pool.submit(() -> {
                    while (true) {
                        int index = next.getAndIncrement();
                        if (index >= samples.size()) {
                            break;
                        }
                        rows[index] = measure(
                                samples.get(index), pipeline,
                                standalone, carvers);
                    }
                }));
            }
            pool.shutdown();
            for (Future<?> future : futures) {
                future.get();
            }
            double benchmarkSeconds =
                    (System.nanoTime() - benchmarkStarted) / 1.0e9;

            Matrix isolated48Matrix = new Matrix();
            Matrix shared48Matrix = new Matrix();
            Matrix isolated52Matrix = new Matrix();
            Matrix shared52Matrix = new Matrix();
            long[] isolatedTimes = new long[rows.length];
            long[] sharedTimes = new long[rows.length];
            long[] referenceTimes = new long[rows.length];
            long generatedChunks = 0;
            for (int i = 0; i < rows.length; i++) {
                RowResult row = rows[i];
                isolated48Matrix.add(row.isolated48(), row.reference48());
                shared48Matrix.add(row.sharedFlat48(), row.reference48());
                isolated52Matrix.add(row.isolated52(), row.reference52());
                shared52Matrix.add(row.sharedFlat52(), row.reference52());
                isolatedTimes[i] = row.isolatedNanos();
                sharedTimes[i] = row.sharedFlatNanos();
                referenceTimes[i] = row.referenceNanos();
                generatedChunks += row.generatedChunks();
                boolean disagrees = row.isolated48() != row.reference48()
                        || row.sharedFlat48() != row.reference48()
                        || row.isolated52() != row.reference52()
                        || row.sharedFlat52() != row.reference52();
                if (dumpRows || row.reference48() || disagrees) {
                    System.out.printf(
                            "row=%d seed=%d center=(%d,%d) isolated48=%s "
                                    + "isolated52=%s sharedFlat48=%s sharedFlat52=%s "
                                    + "reference48=%s reference52=%s referenceHeight=%d "
                                    + "isolated=%.4fms sharedFlat=%.4fms "
                                    + "reference=%.4fms chunks=%d%n",
                            i, row.sample().seed(),
                            row.sample().centerX(), row.sample().centerZ(),
                            row.isolated48(), row.isolated52(),
                            row.sharedFlat48(), row.sharedFlat52(),
                            row.reference48(), row.reference52(), row.referenceHeight(),
                            row.isolatedNanos() / 1.0e6,
                            row.sharedFlatNanos() / 1.0e6,
                            row.referenceNanos() / 1.0e6,
                            row.generatedChunks());
                }
            }

            System.out.printf(
                    "benchmark samples=%d threads=%d carvers=%s dumpRows=%s seconds=%.6f "
                            + "throughput=%.3f/s chunks=%d chunksPerRow=%.3f%n",
                    rows.length, workers, carvers, dumpRows, benchmarkSeconds,
                    rows.length / benchmarkSeconds, generatedChunks,
                    (double) generatedChunks / rows.length);
            printMatrix("isolated-proposeSources-height>=48", isolated48Matrix);
            printMatrix("shared-flat-findArea-height>=48", shared48Matrix);
            printMatrix("isolated-proposeSources-height==52", isolated52Matrix);
            printMatrix("shared-flat-findArea-height==52", shared52Matrix);
            printDistribution("isolated-proposeSources", isolatedTimes);
            printDistribution("shared-flat-findArea", sharedTimes);
            printDistribution("reference-full-area", referenceTimes);
        }
    }

    private static RowResult measure(
            Sample sample,
            LocalChunkPipeline pipeline,
            StandaloneIceSpikeFilter standalone,
            boolean carvers) {
        long isolatedStarted = System.nanoTime();
        boolean isolated48 = !standalone.proposeSources(
                sample.seed(), sample.centerX(), sample.centerZ(),
                RADIUS, MINIMUM_HEIGHT).isEmpty();
        boolean isolated52 = !standalone.proposeSources(
                sample.seed(), sample.centerX(), sample.centerZ(),
                RADIUS, 52).isEmpty();
        long isolatedFinished = System.nanoTime();

        int anchorChunkX = Math.floorDiv(sample.centerX(), 16);
        int anchorChunkZ = Math.floorDiv(sample.centerZ(), 16);
        long sharedStarted = System.nanoTime();
        boolean sharedFlat48 = !standalone.findArea(
                sample.seed(), sample.centerX(), sample.centerZ(),
                RADIUS, MINIMUM_HEIGHT,
                anchorChunkX, anchorChunkZ).hits().isEmpty();
        boolean sharedFlat52 = !standalone.findArea(
                sample.seed(), sample.centerX(), sample.centerZ(),
                RADIUS, 52,
                anchorChunkX, anchorChunkZ).hits().isEmpty();
        long sharedFinished = System.nanoTime();

        long referenceStarted = System.nanoTime();
        LocalChunkSpikeVerifier verifier =
                new LocalChunkSpikeVerifier(pipeline, sample.seed(), carvers);
        int minChunkX = Math.floorDiv(sample.centerX() - RADIUS, 16);
        int maxChunkX = Math.floorDiv(sample.centerX() + RADIUS - 1, 16);
        int minChunkZ = Math.floorDiv(sample.centerZ() - RADIUS, 16);
        int maxChunkZ = Math.floorDiv(sample.centerZ() + RADIUS - 1, 16);
        List<ChunkPos> candidateSources = new ArrayList<>();
        for (int chunkZ = minChunkZ; chunkZ <= maxChunkZ; chunkZ++) {
            for (int chunkX = minChunkX; chunkX <= maxChunkX; chunkX++) {
                candidateSources.add(new ChunkPos(chunkX, chunkZ));
            }
        }
        List<Hit> referenceHits = verifier.verifyChunksOrdered(
                candidateSources,
                anchorChunkX, anchorChunkZ,
                sample.centerX(), sample.centerZ(),
                RADIUS, MINIMUM_HEIGHT);
        long referenceFinished = System.nanoTime();
        int referenceHeight = referenceHits.stream()
                .mapToInt(Hit::height)
                .max()
                .orElse(0);
        return new RowResult(
                sample,
                isolated48, isolated52,
                sharedFlat48, sharedFlat52,
                !referenceHits.isEmpty(), referenceHeight == 52, referenceHeight,
                isolatedFinished - isolatedStarted,
                sharedFinished - sharedStarted,
                referenceFinished - referenceStarted,
                verifier.chunksGenerated());
    }

    private static List<Sample> generateSamples(
            LocalChunkPipeline pipeline,
            long firstSeed,
            int seedCount,
            int threads) throws Exception {
        ConcurrentLinkedQueue<Sample> selected = new ConcurrentLinkedQueue<>();
        AtomicInteger next = new AtomicInteger();
        int workers = Math.min(threads, seedCount);
        ExecutorService pool = Executors.newFixedThreadPool(workers);
        List<Future<?>> futures = new ArrayList<>();
        for (int worker = 0; worker < workers; worker++) {
            futures.add(pool.submit(() -> {
                while (true) {
                    int index = next.getAndIncrement();
                    if (index >= seedCount) {
                        break;
                    }
                    long seed = firstSeed + index;
                    RandomState state = pipeline.randomState(seed);
                    int[] center = findIceSpikesEnvironment(
                            pipeline, state, seed);
                    if (center != null) {
                        selected.add(new Sample(seed, center[0], center[1]));
                    }
                }
            }));
        }
        pool.shutdown();
        for (Future<?> future : futures) {
            future.get();
        }
        List<Sample> result = new ArrayList<>(selected);
        result.sort(Comparator.comparingLong(Sample::seed)
                .thenComparingInt(Sample::centerX)
                .thenComparingInt(Sample::centerZ));
        return List.copyOf(result);
    }

    private static int[] findIceSpikesEnvironment(
            LocalChunkPipeline pipeline,
            RandomState state,
            long seed) {
        BiomeManager biomeManager = pipeline.biomeManagerFor(seed, state);
        for (int radius = 0; radius <= ENVIRONMENT_PROBE_RADIUS; radius++) {
            for (int dz = -radius; dz <= radius; dz++) {
                for (int dx = -radius; dx <= radius; dx++) {
                    if (Math.max(Math.abs(dx), Math.abs(dz)) != radius) {
                        continue;
                    }
                    int chunkX = dx * ENVIRONMENT_PROBE_SPACING_CHUNKS;
                    int chunkZ = dz * ENVIRONMENT_PROBE_SPACING_CHUNKS;
                    int centerX = (chunkX << 4) + 8;
                    int centerZ = (chunkZ << 4) + 8;
                    if (isNinePointIceSpikesEnvironment(
                            biomeManager, centerX, centerZ)) {
                        return new int[] {centerX, centerZ};
                    }
                }
            }
        }
        return null;
    }

    private static boolean isNinePointIceSpikesEnvironment(
            BiomeManager biomeManager,
            int centerX,
            int centerZ) {
        for (int dz : ENVIRONMENT_OFFSETS) {
            for (int dx : ENVIRONMENT_OFFSETS) {
                if (!biomeManager.getBiome(
                        new BlockPos(centerX + dx, 64, centerZ + dz))
                        .is(Biomes.ICE_SPIKES)) {
                    return false;
                }
            }
        }
        return true;
    }

    private static void printMatrix(String label, Matrix matrix) {
        System.out.printf(
                "matrix=%s TP=%d FN=%d FP=%d TN=%d recall=%s precision=%s%n",
                label,
                matrix.truePositive, matrix.falseNegative,
                matrix.falsePositive, matrix.trueNegative,
                formatRatio(matrix.recall()),
                formatRatio(matrix.precision()));
    }

    private static String formatRatio(double value) {
        return Double.isNaN(value) ? "n/a" : "%.6f".formatted(value);
    }

    private static void printDistribution(String label, long[] values) {
        long[] sorted = values.clone();
        Arrays.sort(sorted);
        double sum = 0.0;
        for (long value : values) {
            sum += value;
        }
        System.out.printf(
                "timing=%s mean=%.4fms p50=%.4fms p95=%.4fms "
                        + "p99=%.4fms max=%.4fms%n",
                label,
                sum / values.length / 1.0e6,
                percentileMillis(sorted, 0.50),
                percentileMillis(sorted, 0.95),
                percentileMillis(sorted, 0.99),
                sorted[sorted.length - 1] / 1.0e6);
    }

    private static double percentileMillis(long[] sorted, double quantile) {
        int index = (int) Math.floor((sorted.length - 1) * quantile);
        return sorted[index] / 1.0e6;
    }
}

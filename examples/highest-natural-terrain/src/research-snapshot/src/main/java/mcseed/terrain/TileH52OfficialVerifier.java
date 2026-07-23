package mcseed.terrain;

import java.io.BufferedReader;
import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.io.PrintWriter;
import java.io.StringWriter;
import java.lang.reflect.Constructor;
import java.nio.charset.StandardCharsets;
import java.nio.file.AtomicMoveNotSupportedException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.PriorityQueue;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import net.minecraft.SharedConstants;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.core.HolderGetter;
import net.minecraft.core.HolderLookup;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.Bootstrap;
import net.minecraft.world.level.LevelHeightAccessor;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.biome.BiomeManager;
import net.minecraft.world.level.biome.Biomes;
import net.minecraft.world.level.biome.Climate;
import net.minecraft.world.level.biome.MultiNoiseBiomeSource;
import net.minecraft.world.level.dimension.LevelStem;
import net.minecraft.world.level.levelgen.DensityFunction;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.levelgen.NoiseBasedChunkGenerator;
import net.minecraft.world.level.levelgen.NoiseGeneratorSettings;
import net.minecraft.world.level.levelgen.RandomState;
import net.minecraft.world.level.levelgen.placement.PlacedFeature;
import net.minecraft.world.level.levelgen.presets.WorldPresets;

/**
 * Official Java-26.2 terrain/biome stage for
 * {@link Base3dTileH52Expander}'s CSV output.
 *
 * <p>This initializes Mojang's registry, density functions, biome source and
 * height sampler directly. It does not launch a Minecraft client or server and
 * does not create a saved world. Attempt 1 is validated against the exact
 * decoration RNG stream. Attempts 2/3 are optional heuristic rows because the
 * expander assumes each preceding placement stopped after its X/Z draws.</p>
 *
 * <p>A reported row is still {@code PRELIMINARY}: it proves an H=52 attempt-1
 * RNG branch, high terrain and an ice-spike feature biome at the official
 * placement height, but it does not replay the configured feature against
 * neighboring generated chunks. Record candidates must subsequently pass
 * {@code LocalChunkSpikeVerifier}.</p>
 */
public final class TileH52OfficialVerifier {
    private static final LevelHeightAccessor OVERWORLD =
            LevelHeightAccessor.create(-64, 384);
    private static final int MAX_TERRAIN_BASE_Y = 255;
    private static final byte[] COMPACT_H52_MAGIC =
            {'H', '5', '2', 'C', 'A', 'N', 'D', '1'};
    private static final int S248_TOP_K = 256;
    private static final double[] S248_HISTOGRAM_THRESHOLDS = {
        0.0, 0.1, 0.15, 0.2, 0.234375, 0.25, 0.275, 0.3, 0.32,
        0.3385416667, 0.36, 0.38, 0.40, 0.42, 0.45, 0.48, 0.50,
        0.525, 0.546875, 0.575, 0.60, 0.65, 0.70, 1.171875
    };

    private enum AttemptPolicy {
        FIRST_ONLY,
        INCLUDE_APPROXIMATE_LATER;

        static AttemptPolicy parse(String text) {
            return switch (text.toLowerCase(Locale.ROOT)) {
                case "first", "attempt1", "exact" -> FIRST_ONLY;
                case "all", "later", "approx" -> INCLUDE_APPROXIMATE_LATER;
                default -> throw new IllegalArgumentException(
                        "attempt policy must be first or all");
            };
        }
    }

    private record Candidate(
            long seed,
            int motherX,
            int motherZ,
            double motherBase3d,
            long tileX,
            long tileZ,
            int replicaX,
            int replicaZ,
            int chunkX,
            int chunkZ,
            int attempt,
            int failedPrefix,
            int x,
            int z,
            int distance) {}

    private record Shape(
            int x, int z, int lift, int coneHeight, int radius, int extra) {
        int height() {
            return lift + coneHeight + extra;
        }
    }

    private record Quart(int x, int y, int z) {}

    /** Seed-independent objects which are deliberately shared by batch mode. */
    private record BootstrapData(
            HolderLookup.Provider registries,
            NoiseBasedChunkGenerator generator,
            MultiNoiseBiomeSource biomeSource,
            PlacedFeature iceSpike,
            Constructor<?> noiseWiringConstructor) {}

    private record RuntimeData(
            NoiseBasedChunkGenerator generator,
            RandomState state,
            MultiNoiseBiomeSource biomeSource,
            Climate.Sampler sampler,
            BiomeManager biomeManager,
            PlacedFeature iceSpike,
            DensityFunction base3d,
            DensityFunction slopedCheese,
            FuzzyQuartMapper quartMapper) {}

    private record Result(
            Candidate candidate,
            double actualBase3d,
            double s248,
            int baseY) {
        int packedIceTopY() {
            return baseY + 51;
        }

        int topFaceY() {
            return packedIceTopY() + 1;
        }

        String tier() {
            if (baseY >= 253) return "BREAK_304_PLUS";
            if (baseY == 252) return "TIE_303";
            if (baseY == 251) return "TOP_302";
            if (baseY == 250) return "TOP_301";
            if (baseY == 249) return "TOP_300";
            return "BELOW_300";
        }

        String rngStatus() {
            return candidate.attempt() == 1
                    ? "EXACT_ATTEMPT1" : "APPROX_FAILED_PREFIX";
        }
    }

    private record S248Sample(Candidate candidate, double s248) {}

    private record BatchResult(
            long stagedBiome,
            long s248Pass,
            long heightCalls,
            long exactFeatureBiome,
            long base249,
            long base250,
            long base251,
            long base252,
            long base253Plus,
            Result best,
            List<Result> targets,
            long[] s248Histogram,
            List<S248Sample> s248Top) {}

    private record SeedSummary(
            long seed,
            Path input,
            String output,
            long selected,
            long stagedBiome,
            long s248Pass,
            long heightCalls,
            long exactFeatureBiome,
            long base249,
            long base250,
            long base251,
            long base252,
            long base253Plus,
            int targets,
            Result best,
            double seconds,
            long[] s248Histogram,
            List<S248Sample> s248Top) {}

    private record ManifestRow(long seed, Path input, Path output) {}

    private record MultiJob(
            Path manifest,
            Path outputDirectory,
            int minimumBaseY,
            int threads,
            AttemptPolicy policy,
            Path summary,
            Path completion,
            Path failure,
            Path log) {}

    private record MultiRunSummary(
            int jobs,
            int completed,
            int skipped,
            int failed,
            double seconds) {}

    private static final class FuzzyQuartMapper {
        private final long zoomSeed;

        FuzzyQuartMapper(long seed) {
            zoomSeed = BiomeManager.obfuscateSeed(seed);
        }

        Quart map(int x, int y, int z) {
            int shiftedX = x - 2;
            int shiftedY = y - 2;
            int shiftedZ = z - 2;
            int baseX = shiftedX >> 2;
            int baseY = shiftedY >> 2;
            int baseZ = shiftedZ >> 2;
            double fracX = (shiftedX & 3) / 4.0;
            double fracY = (shiftedY & 3) / 4.0;
            double fracZ = (shiftedZ & 3) / 4.0;
            int bestCorner = 0;
            double bestDistance = Double.POSITIVE_INFINITY;
            for (int corner = 0; corner < 8; corner++) {
                boolean lowX = (corner & 4) == 0;
                boolean lowY = (corner & 2) == 0;
                boolean lowZ = (corner & 1) == 0;
                int qx = lowX ? baseX : baseX + 1;
                int qy = lowY ? baseY : baseY + 1;
                int qz = lowZ ? baseZ : baseZ + 1;
                double dx = lowX ? fracX : fracX - 1.0;
                double dy = lowY ? fracY : fracY - 1.0;
                double dz = lowZ ? fracZ : fracZ - 1.0;
                double distance = fiddledDistance(
                        zoomSeed, qx, qy, qz, dx, dy, dz);
                if (distance < bestDistance) {
                    bestDistance = distance;
                    bestCorner = corner;
                }
            }
            return new Quart(
                    (bestCorner & 4) == 0 ? baseX : baseX + 1,
                    (bestCorner & 2) == 0 ? baseY : baseY + 1,
                    (bestCorner & 1) == 0 ? baseZ : baseZ + 1);
        }
    }

    private TileH52OfficialVerifier() {}

    private static ResourceKey<DensityFunction> densityKey(String path) {
        return ResourceKey.create(
                Registries.DENSITY_FUNCTION,
                Identifier.withDefaultNamespace(path));
    }

    private static BootstrapData bootstrap() throws Exception {
        SharedConstants.tryDetectVersion();
        Bootstrap.bootStrap();
        HolderLookup.Provider registries = VanillaRegistries.createLookup();
        LevelStem stem = WorldPresets.getNormalOverworld(registries);
        NoiseBasedChunkGenerator generator =
                (NoiseBasedChunkGenerator) stem.generator();
        MultiNoiseBiomeSource source =
                (MultiNoiseBiomeSource) generator.getBiomeSource();
        PlacedFeature iceSpike = registries.lookupOrThrow(Registries.PLACED_FEATURE)
                .getOrThrow(ResourceKey.create(
                        Registries.PLACED_FEATURE,
                        Identifier.withDefaultNamespace("ice_spike")))
                .value();
        Class<?> type = Class.forName(
                "net.minecraft.world.level.levelgen.RandomState$1NoiseWiringHelper");
        Constructor<?> constructor = type.getDeclaredConstructor(
                RandomState.class, long.class, boolean.class);
        constructor.setAccessible(true);
        return new BootstrapData(
                registries, generator, source, iceSpike, constructor);
    }

    private static RuntimeData load(long seed, BootstrapData bootstrap)
            throws Exception {
        RandomState state = RandomState.create(
                bootstrap.registries(), NoiseGeneratorSettings.OVERWORLD, seed);
        BiomeManager manager = new BiomeManager(
                (qx, qy, qz) -> bootstrap.biomeSource().getNoiseBiome(
                        qx, qy, qz, state.sampler()),
                BiomeManager.obfuscateSeed(seed));
        DensityFunction.Visitor visitor = (DensityFunction.Visitor)
                bootstrap.noiseWiringConstructor().newInstance(
                        state, seed, false);
        HolderGetter<DensityFunction> densities =
                bootstrap.registries().lookupOrThrow(Registries.DENSITY_FUNCTION);
        DensityFunction base3d = densities.getOrThrow(
                densityKey("overworld/base_3d_noise")).value().mapAll(visitor);
        DensityFunction cheese = densities.getOrThrow(
                densityKey("overworld/sloped_cheese")).value().mapAll(visitor);
        return new RuntimeData(
                bootstrap.generator(), state, bootstrap.biomeSource(),
                state.sampler(), manager, bootstrap.iceSpike(),
                base3d, cheese, new FuzzyQuartMapper(seed));
    }

    private static Map<String, Integer> header(String line) {
        String[] fields = line.split(",", -1);
        Map<String, Integer> result = new HashMap<>();
        for (int i = 0; i < fields.length; i++) result.put(fields[i].trim(), i);
        for (String required : List.of(
                "seed", "mother_x", "mother_z", "mother_base3d",
                "tile_x", "tile_z", "replica_x", "replica_z",
                "source_chunk_x", "source_chunk_z", "attempt",
                "failed_prefix", "feature_x", "feature_z", "distance")) {
            if (!result.containsKey(required)) {
                throw new IllegalArgumentException(
                        "missing CSV column: " + required);
            }
        }
        return result;
    }

    private static String field(
            String[] fields, Map<String, Integer> columns, String name) {
        int index = columns.get(name);
        if (index >= fields.length) {
            throw new IllegalArgumentException("short CSV row at column " + name);
        }
        return fields[index].trim();
    }

    private static List<Candidate> readCsvCandidates(
            Path path, long expectedSeed, AttemptPolicy policy) throws IOException {
        List<Candidate> result = new ArrayList<>();
        try (BufferedReader reader = Files.newBufferedReader(
                path, StandardCharsets.UTF_8)) {
            String first = reader.readLine();
            if (first == null) throw new IOException("empty candidate CSV");
            Map<String, Integer> columns = header(first);
            String line;
            long lineNumber = 1;
            while ((line = reader.readLine()) != null) {
                lineNumber++;
                if (line.isBlank()) continue;
                try {
                    String[] f = line.split(",", -1);
                    long seed = Long.parseLong(field(f, columns, "seed"));
                    if (seed != expectedSeed) {
                        throw new IllegalArgumentException(
                                "seed=" + seed + " expected=" + expectedSeed);
                    }
                    int attempt = Integer.parseInt(field(f, columns, "attempt"));
                    if (attempt < 1 || attempt > 3) {
                        throw new IllegalArgumentException("attempt=" + attempt);
                    }
                    if (policy == AttemptPolicy.FIRST_ONLY && attempt != 1) continue;
                    result.add(new Candidate(
                            seed,
                            Integer.parseInt(field(f, columns, "mother_x")),
                            Integer.parseInt(field(f, columns, "mother_z")),
                            Double.parseDouble(field(f, columns, "mother_base3d")),
                            Long.parseLong(field(f, columns, "tile_x")),
                            Long.parseLong(field(f, columns, "tile_z")),
                            Integer.parseInt(field(f, columns, "replica_x")),
                            Integer.parseInt(field(f, columns, "replica_z")),
                            Integer.parseInt(field(f, columns, "source_chunk_x")),
                            Integer.parseInt(field(f, columns, "source_chunk_z")),
                            attempt,
                            Integer.parseInt(field(f, columns, "failed_prefix")),
                            Integer.parseInt(field(f, columns, "feature_x")),
                            Integer.parseInt(field(f, columns, "feature_z")),
                            Integer.parseInt(field(f, columns, "distance"))));
                } catch (RuntimeException error) {
                    throw new IOException(
                            "invalid candidate CSV line " + lineNumber + ": "
                                    + error.getMessage(), error);
                }
            }
        }
        return result;
    }

    private static int readIntLe(DataInputStream input) throws IOException {
        return Integer.reverseBytes(input.readInt());
    }

    private static long readLongLe(DataInputStream input) throws IOException {
        return Long.reverseBytes(input.readLong());
    }

    private static boolean hasCompactMagic(Path path) throws IOException {
        if (Files.size(path) < COMPACT_H52_MAGIC.length) return false;
        try (InputStream input = new BufferedInputStream(
                Files.newInputStream(path))) {
            return Arrays.equals(input.readNBytes(COMPACT_H52_MAGIC.length),
                    COMPACT_H52_MAGIC);
        }
    }

    /** Reads the exact-attempt-1 H52CAND1 little-endian format. */
    private static List<Candidate> readCompactCandidates(
            Path path, long expectedSeed, AttemptPolicy policy)
            throws IOException {
        // policy is deliberately accepted for API symmetry. H52CAND1 stores
        // only exact attempt 1, which both policies include.
        if (policy == null) throw new IllegalArgumentException("null policy");
        long fileBytes = Files.size(path);
        try (DataInputStream input = new DataInputStream(
                new BufferedInputStream(Files.newInputStream(path)))) {
            byte[] magic = input.readNBytes(COMPACT_H52_MAGIC.length);
            if (!Arrays.equals(magic, COMPACT_H52_MAGIC)) {
                throw new IOException("invalid compact H52 magic");
            }
            int version = readIntLe(input);
            int headerBytes = readIntLe(input);
            int recordBytes = readIntLe(input);
            int flags = readIntLe(input);
            long seed = readLongLe(input);
            long count = readLongLe(input);
            if (version != 1) {
                throw new IOException("unsupported compact H52 version="
                        + version);
            }
            if (headerBytes < 40 || recordBytes < 52) {
                throw new IOException("invalid compact H52 sizes header="
                        + headerBytes + " record=" + recordBytes);
            }
            if ((flags & 1) == 0) {
                throw new IOException(
                        "compact H52 file is not exact attempt-1 data");
            }
            if (seed != expectedSeed) {
                throw new IOException("compact H52 seed=" + seed
                        + " expected=" + expectedSeed);
            }
            if (count < 0 || count > Integer.MAX_VALUE) {
                throw new IOException("compact H52 record count is too large: "
                        + Long.toUnsignedString(count));
            }
            long expectedBytes;
            try {
                expectedBytes = Math.addExact(headerBytes,
                        Math.multiplyExact(count, (long) recordBytes));
            } catch (ArithmeticException overflow) {
                throw new IOException("compact H52 size overflow", overflow);
            }
            if (fileBytes != expectedBytes) {
                throw new IOException("compact H52 file size=" + fileBytes
                        + " expected=" + expectedBytes);
            }
            input.skipNBytes(headerBytes - 40L);
            List<Candidate> result = new ArrayList<>((int) count);
            for (long index = 0; index < count; index++) {
                int motherX = readIntLe(input);
                int motherZ = readIntLe(input);
                double motherBase3d = Double.longBitsToDouble(
                        readLongLe(input));
                int tileX = readIntLe(input);
                int tileZ = readIntLe(input);
                int replicaX = readIntLe(input);
                int replicaZ = readIntLe(input);
                int chunkX = readIntLe(input);
                int chunkZ = readIntLe(input);
                int x = readIntLe(input);
                int z = readIntLe(input);
                int distance = readIntLe(input);
                input.skipNBytes(recordBytes - 52L);
                result.add(new Candidate(
                        seed, motherX, motherZ, motherBase3d,
                        tileX, tileZ, replicaX, replicaZ,
                        chunkX, chunkZ, 1, 0, x, z, distance));
            }
            return result;
        }
    }

    private static List<Candidate> readCandidates(
            Path path, long expectedSeed, AttemptPolicy policy)
            throws IOException {
        return hasCompactMagic(path)
                ? readCompactCandidates(path, expectedSeed, policy)
                : readCsvCandidates(path, expectedSeed, policy);
    }

    private static long lcgNext(long value, long addend) {
        value *= value * 6364136223846793005L + 1442695040888963407L;
        return value + addend;
    }

    private static double fiddle(long value) {
        return (Math.floorMod(value >> 24, 1024) / 1024.0 - 0.5) * 0.9;
    }

    private static double fiddledDistance(
            long seed, int x, int y, int z,
            double dx, double dy, double dz) {
        long value = seed;
        value = lcgNext(value, x);
        value = lcgNext(value, y);
        value = lcgNext(value, z);
        value = lcgNext(value, x);
        value = lcgNext(value, y);
        value = lcgNext(value, z);
        double ax = dx + fiddle(value);
        value = lcgNext(value, seed);
        double ay = dy + fiddle(value);
        value = lcgNext(value, seed);
        double az = dz + fiddle(value);
        return ax * ax + ay * ay + az * az;
    }

    private static DensityFunction.SinglePointContext context(Quart q) {
        return new DensityFunction.SinglePointContext(
                q.x() << 2, q.y() << 2, q.z() << 2);
    }

    /** Selective but exact reconstruction of the final fuzzy biome query. */
    private static boolean stagedIceSpikes(
            RuntimeData data, int x, int y, int z) {
        Quart quart = data.quartMapper().map(x, y, z);
        DensityFunction.SinglePointContext point = context(quart);
        double temperature = data.sampler().temperature().compute(point);
        if (temperature > -0.45) return false;
        double humidity = data.sampler().humidity().compute(point);
        if (humidity > -0.35) return false;
        Climate.TargetPoint target = Climate.target(
                (float) temperature,
                (float) humidity,
                (float) data.sampler().continentalness().compute(point),
                (float) data.sampler().erosion().compute(point),
                (float) data.sampler().depth().compute(point),
                (float) data.sampler().weirdness().compute(point));
        return data.biomeSource().getNoiseBiome(target).is(Biomes.ICE_SPIKES);
    }

    private static boolean stagedUnion(
            RuntimeData data, int x, int z, int minimumBaseY) {
        for (int firstAir = minimumBaseY + 1;
                firstAir <= MAX_TERRAIN_BASE_Y + 1; firstAir++) {
            if (stagedIceSpikes(data, x, firstAir, z)) return true;
        }
        return false;
    }

    private static double at(DensityFunction function, int x, int y, int z) {
        return function.compute(new DensityFunction.SinglePointContext(x, y, z));
    }

    private static double lerp(double t, double a, double b) {
        return a + t * (b - a);
    }

    /** Official wired sloped-cheese value, interpolated as the noise chunk does. */
    private static double cheeseAt248(DensityFunction cheese, int x, int z) {
        int x0 = Math.floorDiv(x, 4) * 4;
        int z0 = Math.floorDiv(z, 4) * 4;
        double fx = Math.floorMod(x, 4) / 4.0;
        double fz = Math.floorMod(z, 4) / 4.0;
        double v00 = at(cheese, x0, 248, z0);
        double v10 = at(cheese, x0 + 4, 248, z0);
        double v01 = at(cheese, x0, 248, z0 + 4);
        double v11 = at(cheese, x0 + 4, 248, z0 + 4);
        return lerp(fz, lerp(fx, v00, v10), lerp(fx, v01, v11));
    }

    private static double cheeseThresholdForBase(int baseY) {
        if (baseY < 248) return Double.NEGATIVE_INFINITY;
        if (baseY > 255) return Double.POSITIVE_INFINITY;
        double t = (baseY - 248) / 8.0;
        double requiredQ248 = 0.05 * t / (1.0 - t);
        return (requiredQ248 + 0.025) / 0.32;
    }

    private static void offerS248(
            PriorityQueue<S248Sample> top,
            Candidate candidate,
            double s248) {
        if (top.size() < S248_TOP_K) {
            top.add(new S248Sample(candidate, s248));
        } else if (s248 > top.peek().s248()) {
            top.poll();
            top.add(new S248Sample(candidate, s248));
        }
    }

    private static List<S248Sample> sortedS248Top(
            Iterable<S248Sample> samples) {
        PriorityQueue<S248Sample> top = new PriorityQueue<>(
                Comparator.comparingDouble(S248Sample::s248));
        for (S248Sample sample : samples) {
            offerS248(top, sample.candidate(), sample.s248());
        }
        List<S248Sample> result = new ArrayList<>(top);
        result.sort(Comparator.comparingDouble(S248Sample::s248).reversed()
                .thenComparingLong(sample -> sample.candidate().seed())
                .thenComparingInt(sample -> sample.candidate().chunkZ())
                .thenComparingInt(sample -> sample.candidate().chunkX()));
        return result;
    }

    private static Shape firstAttempt(
            long seed, long xMultiplier, long zMultiplier,
            int chunkX, int chunkZ) {
        int blockX = chunkX << 4;
        int blockZ = chunkZ << 4;
        long decorationSeed = ((long) blockX * xMultiplier
                + (long) blockZ * zMultiplier) ^ seed;
        FastXoroshiro random = new FastXoroshiro(decorationSeed + 40_000L);
        int x = blockX + random.nextInt(16);
        int z = blockZ + random.nextInt(16);
        int lift = random.nextInt(4);
        int coneHeight = 7 + random.nextInt(4);
        int radius = coneHeight / 4 + random.nextInt(2);
        int extra = 0;
        if (radius > 1 && random.nextInt(60) == 0) {
            extra = 10 + random.nextInt(30);
        }
        return new Shape(x, z, lift, coneHeight, radius, extra);
    }

    private static void validateExactAttempt1(
            List<Candidate> candidates, long seed,
            long xMultiplier, long zMultiplier) {
        for (Candidate candidate : candidates) {
            if (candidate.attempt() != 1) continue;
            Shape shape = firstAttempt(
                    seed, xMultiplier, zMultiplier,
                    candidate.chunkX(), candidate.chunkZ());
            if (shape.x() != candidate.x() || shape.z() != candidate.z()
                    || shape.height() != 52 || shape.lift() != 3
                    || shape.coneHeight() != 10 || shape.extra() != 39) {
                throw new AssertionError(
                        "attempt-1 CSV/RNG mismatch at source chunk ("
                                + candidate.chunkX() + "," + candidate.chunkZ()
                                + "): CSV pos=(" + candidate.x() + ","
                                + candidate.z() + ") RNG=" + shape);
            }
        }
    }

    private static BatchResult verifyRange(
            List<Candidate> candidates,
            int from,
            int to,
            int minimumBaseY,
            RuntimeData data) {
        long stagedBiome = 0;
        long s248Pass = 0;
        long heightCalls = 0;
        long exactFeatureBiome = 0;
        long base249 = 0;
        long base250 = 0;
        long base251 = 0;
        long base252 = 0;
        long base253Plus = 0;
        Result best = null;
        List<Result> targets = new ArrayList<>();
        long[] s248Histogram = new long[S248_HISTOGRAM_THRESHOLDS.length];
        PriorityQueue<S248Sample> s248Top = new PriorityQueue<>(
                Comparator.comparingDouble(S248Sample::s248));
        double sThreshold = cheeseThresholdForBase(minimumBaseY);
        for (int i = from; i < to; i++) {
            Candidate candidate = candidates.get(i);
            if (!stagedUnion(
                    data, candidate.x(), candidate.z(), minimumBaseY)) {
                continue;
            }
            stagedBiome++;
            double s248 = cheeseAt248(
                    data.slopedCheese(), candidate.x(), candidate.z());
            for (int threshold = 0;
                    threshold < S248_HISTOGRAM_THRESHOLDS.length;
                    threshold++) {
                if (s248 > S248_HISTOGRAM_THRESHOLDS[threshold]) {
                    s248Histogram[threshold]++;
                }
            }
            offerS248(s248Top, candidate, s248);
            if (!(s248 > sThreshold)) continue;
            s248Pass++;
            double actualBase3d = at(
                    data.base3d(), candidate.x(), 248, candidate.z());
            heightCalls++;
            int firstAir = data.generator().getBaseHeight(
                    candidate.x(), candidate.z(),
                    Heightmap.Types.MOTION_BLOCKING,
                    OVERWORLD, data.state());
            int baseY = firstAir - 1;
            Holder<Biome> biome = data.biomeManager().getBiome(
                    new BlockPos(candidate.x(), firstAir, candidate.z()));
            if (!data.generator().getBiomeGenerationSettings(biome)
                    .hasFeature(data.iceSpike())) {
                continue;
            }
            exactFeatureBiome++;
            Result result = new Result(candidate, actualBase3d, s248, baseY);
            if (best == null || result.baseY() > best.baseY()) best = result;
            if (baseY >= 249) base249++;
            if (baseY >= 250) base250++;
            if (baseY >= 251) base251++;
            if (baseY >= 252) base252++;
            if (baseY >= 253) base253Plus++;
            if (baseY >= minimumBaseY) targets.add(result);
        }
        return new BatchResult(
                stagedBiome, s248Pass, heightCalls, exactFeatureBiome,
                base249, base250, base251, base252, base253Plus, best, targets,
                s248Histogram, sortedS248Top(s248Top));
    }

    private static void writeResults(List<Result> results, String output)
            throws IOException {
        boolean stdout = output.equals("-");
        AtomicWriter action = writer -> {
            writer.println("seed,source_chunk_x,source_chunk_z,attempt,rng_status,"
                    + "feature_x,feature_z,base_y,packed_ice_top_y,top_face_y,tier,"
                    + "actual_base3d_y248,s248,mother_x,mother_z,mother_base3d,"
                    + "tile_x,tile_z,replica_x,replica_z,distance,status");
            for (Result result : results) {
                Candidate c = result.candidate();
                writer.printf(Locale.ROOT,
                        "%d,%d,%d,%d,%s,%d,%d,%d,%d,%d,%s,%.12f,%.12f,"
                                + "%d,%d,%.12f,%d,%d,%d,%d,%d,PRELIMINARY%n",
                        c.seed(), c.chunkX(), c.chunkZ(), c.attempt(),
                        result.rngStatus(), c.x(), c.z(), result.baseY(),
                        result.packedIceTopY(), result.topFaceY(), result.tier(),
                        result.actualBase3d(), result.s248(),
                        c.motherX(), c.motherZ(), c.motherBase3d(),
                        c.tileX(), c.tileZ(), c.replicaX(), c.replicaZ(),
                        c.distance());
            }
        };
        if (!stdout) {
            writeAtomically(Path.of(output), action);
            return;
        }
        PrintWriter writer = new PrintWriter(
                System.out, false, StandardCharsets.UTF_8);
        action.write(writer);
        writer.flush();
        if (writer.checkError()) {
            throw new IOException("failed writing standard output");
        }
    }

    private static void validateOptions(int minimumBaseY, int threads) {
        if (minimumBaseY < 248 || minimumBaseY > 255) {
            throw new IllegalArgumentException(
                    "minimumBaseY must be between 248 and 255");
        }
        if (threads < 1) {
            throw new IllegalArgumentException("threads must be positive");
        }
    }

    private static SeedSummary verifyOne(
            long seed,
            Path input,
            int minimumBaseY,
            AttemptPolicy attemptPolicy,
            String output,
            BootstrapData bootstrap,
            ExecutorService pool,
            int threads) throws Exception {
        long started = System.nanoTime();
        List<Candidate> candidates = readCandidates(
                input, seed, attemptPolicy);
        RuntimeData data = load(seed, bootstrap);
        FastXoroshiro multiplierRandom = new FastXoroshiro(seed);
        long xMultiplier = multiplierRandom.nextLong() | 1L;
        long zMultiplier = multiplierRandom.nextLong() | 1L;
        validateExactAttempt1(
                candidates, seed, xMultiplier, zMultiplier);

        List<Callable<BatchResult>> tasks = new ArrayList<>();
        int taskSize = (candidates.size() + threads - 1) / threads;
        for (int thread = 0; thread < threads; thread++) {
            int from = Math.min(candidates.size(), thread * taskSize);
            int to = Math.min(candidates.size(), from + taskSize);
            tasks.add(() -> verifyRange(
                    candidates, from, to, minimumBaseY, data));
        }

        long stagedBiome = 0;
        long s248Pass = 0;
        long heightCalls = 0;
        long exactFeatureBiome = 0;
        long base249 = 0;
        long base250 = 0;
        long base251 = 0;
        long base252 = 0;
        long base253Plus = 0;
        Result best = null;
        List<Result> results = new ArrayList<>();
        long[] s248Histogram = new long[S248_HISTOGRAM_THRESHOLDS.length];
        List<S248Sample> s248Top = new ArrayList<>();
        for (Future<BatchResult> future : pool.invokeAll(tasks)) {
            BatchResult batch = future.get();
            stagedBiome += batch.stagedBiome();
            s248Pass += batch.s248Pass();
            heightCalls += batch.heightCalls();
            exactFeatureBiome += batch.exactFeatureBiome();
            base249 += batch.base249();
            base250 += batch.base250();
            base251 += batch.base251();
            base252 += batch.base252();
            base253Plus += batch.base253Plus();
            if (batch.best() != null
                    && (best == null || batch.best().baseY() > best.baseY())) {
                best = batch.best();
            }
            results.addAll(batch.targets());
            for (int threshold = 0;
                    threshold < S248_HISTOGRAM_THRESHOLDS.length;
                    threshold++) {
                s248Histogram[threshold] += batch.s248Histogram()[threshold];
            }
            s248Top.addAll(batch.s248Top());
        }
        results.sort(Comparator.comparingInt(Result::baseY).reversed()
                .thenComparingInt(r -> r.candidate().chunkZ())
                .thenComparingInt(r -> r.candidate().chunkX())
                .thenComparingInt(r -> r.candidate().attempt()));
        writeResults(results, output);

        double seconds = (System.nanoTime() - started) / 1.0e9;
        if (best != null) {
            Candidate c = best.candidate();
            System.err.printf(Locale.ROOT,
                    "BEST_PRELIMINARY seed=%d sourceChunk=(%d,%d) attempt=%d "
                            + "rngStatus=%s pos=(%d,%d) baseY=%d "
                            + "packedIceTopY=%d topFaceY=%d tier=%s%n",
                    c.seed(), c.chunkX(), c.chunkZ(), c.attempt(),
                    best.rngStatus(), c.x(), c.z(), best.baseY(),
                    best.packedIceTopY(), best.topFaceY(), best.tier());
        }
        System.err.printf(Locale.ROOT,
                "input=%s seed=%d selected=%d attemptPolicy=%s minimumBaseY=%d "
                        + "threads=%d stagedIceSpikes=%d S248pass=%d "
                        + "heightCalls=%d exactFeatureBiome=%d "
                        + "baseY249plus=%d baseY250plus=%d baseY251plus=%d "
                        + "baseY252plus=%d baseY253plus=%d "
                        + "targets=%d bestBaseY=%s bestPackedIceTopY=%s "
                        + "seconds=%.3f selectedPerSecond=%.0f output=%s%n",
                input, seed, candidates.size(), attemptPolicy, minimumBaseY,
                threads, stagedBiome, s248Pass, heightCalls, exactFeatureBiome,
                base249, base250, base251, base252, base253Plus, results.size(),
                best == null ? "none" : Integer.toString(best.baseY()),
                best == null ? "none" : Integer.toString(best.packedIceTopY()),
                seconds, candidates.size() / Math.max(seconds, 1.0e-9), output);
        return new SeedSummary(
                seed, input, output, candidates.size(), stagedBiome, s248Pass,
                heightCalls, exactFeatureBiome, base249, base250, base251,
                base252, base253Plus, results.size(), best, seconds,
                s248Histogram, sortedS248Top(s248Top));
    }

    /** Minimal RFC-4180 reader; campaign manifests quote every field. */
    private static List<String> parseCsvLine(String line) {
        List<String> result = new ArrayList<>();
        StringBuilder field = new StringBuilder();
        boolean quoted = false;
        for (int i = 0; i < line.length(); i++) {
            char c = line.charAt(i);
            if (c == '"') {
                if (quoted && i + 1 < line.length() && line.charAt(i + 1) == '"') {
                    field.append('"');
                    i++;
                } else {
                    quoted = !quoted;
                }
            } else if (c == ',' && !quoted) {
                result.add(field.toString());
                field.setLength(0);
            } else {
                field.append(c);
            }
        }
        if (quoted) throw new IllegalArgumentException("unterminated quoted CSV field");
        result.add(field.toString());
        return result;
    }

    private static List<ManifestRow> readManifest(
            Path manifest, Path outputDirectory) throws IOException {
        List<ManifestRow> result = new ArrayList<>();
        Path manifestParent = manifest.toAbsolutePath().normalize().getParent();
        try (BufferedReader reader = Files.newBufferedReader(
                manifest, StandardCharsets.UTF_8)) {
            String first = reader.readLine();
            if (first == null) throw new IOException("empty batch manifest");
            List<String> names = parseCsvLine(first);
            Map<String, Integer> columns = new HashMap<>();
            for (int i = 0; i < names.size(); i++) {
                columns.put(names.get(i).trim().toLowerCase(Locale.ROOT), i);
            }
            Integer seedColumn = columns.get("seed");
            Integer inputColumn = columns.containsKey("input")
                    ? columns.get("input") : columns.get("h52_file");
            Integer outputColumn = columns.get("output");
            if (seedColumn == null || inputColumn == null) {
                throw new IOException(
                        "manifest needs seed and input (or campaign h52_file) columns");
            }
            String line;
            long lineNumber = 1;
            while ((line = reader.readLine()) != null) {
                lineNumber++;
                if (line.isBlank()) continue;
                try {
                    List<String> fields = parseCsvLine(line);
                    if (seedColumn >= fields.size() || inputColumn >= fields.size()) {
                        throw new IllegalArgumentException("short row");
                    }
                    long seed = Long.parseLong(fields.get(seedColumn).trim());
                    Path input = Path.of(fields.get(inputColumn).trim());
                    if (!input.isAbsolute()) input = manifestParent.resolve(input);
                    input = input.normalize();
                    Path output;
                    if (outputColumn != null && outputColumn < fields.size()
                            && !fields.get(outputColumn).isBlank()) {
                        output = Path.of(fields.get(outputColumn).trim());
                        if (!output.isAbsolute()) output = outputDirectory.resolve(output);
                    } else {
                        output = outputDirectory.resolve(
                                "seed-" + seed + "-official.csv");
                    }
                    result.add(new ManifestRow(seed, input, output.normalize()));
                } catch (RuntimeException error) {
                    throw new IOException(
                            "invalid manifest line " + lineNumber + ": "
                                    + error.getMessage(), error);
                }
            }
        }
        return result;
    }

    private static String csv(String value) {
        return '"' + value.replace("\"", "\"\"") + '"';
    }

    @FunctionalInterface
    private interface AtomicWriter {
        void write(PrintWriter writer) throws IOException;
    }

    private static void moveAtomically(Path temporary, Path destination)
            throws IOException {
        try {
            Files.move(temporary, destination,
                    StandardCopyOption.ATOMIC_MOVE,
                    StandardCopyOption.REPLACE_EXISTING);
        } catch (AtomicMoveNotSupportedException unsupported) {
            Files.move(temporary, destination,
                    StandardCopyOption.REPLACE_EXISTING);
        }
    }

    private static void writeAtomically(Path path, AtomicWriter action)
            throws IOException {
        Path absolute = path.toAbsolutePath().normalize();
        Path parent = absolute.getParent();
        if (parent != null) Files.createDirectories(parent);
        Path temporary = Files.createTempFile(
                parent, "." + absolute.getFileName() + ".", ".tmp");
        try {
            try (PrintWriter writer = new PrintWriter(Files.newBufferedWriter(
                    temporary, StandardCharsets.UTF_8))) {
                action.write(writer);
                if (writer.checkError()) {
                    throw new IOException("failed writing " + absolute);
                }
            }
            moveAtomically(temporary, absolute);
        } finally {
            Files.deleteIfExists(temporary);
        }
    }

    private static void writeAtomicText(Path path, String text)
            throws IOException {
        writeAtomically(path, writer -> writer.print(text));
    }

    private static void writeBatchSummary(
            Path path, List<SeedSummary> summaries) throws IOException {
        writeAtomically(path, writer -> {
            writer.println("seed,input,output,selected,staged_ice_spikes,s248_pass,"
                    + "height_calls,exact_feature_biome,base_y_249_plus,"
                    + "base_y_250_plus,base_y_251_plus,base_y_252_plus,"
                    + "base_y_253_plus,targets,best_base_y,best_packed_ice_top_y,"
                    + "best_feature_x,best_feature_z,best_source_chunk_x,"
                    + "best_source_chunk_z,best_attempt,best_rng_status,seconds");
            for (SeedSummary s : summaries) {
                Result best = s.best();
                Candidate c = best == null ? null : best.candidate();
                writer.printf(Locale.ROOT,
                        "%d,%s,%s,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,"
                                + "%s,%s,%s,%s,%s,%s,%s,%s,%.6f%n",
                        s.seed(), csv(s.input().toString()), csv(s.output()),
                        s.selected(), s.stagedBiome(), s.s248Pass(),
                        s.heightCalls(), s.exactFeatureBiome(), s.base249(),
                        s.base250(), s.base251(), s.base252(), s.base253Plus(),
                        s.targets(),
                        best == null ? "" : Integer.toString(best.baseY()),
                        best == null ? "" : Integer.toString(best.packedIceTopY()),
                        c == null ? "" : Integer.toString(c.x()),
                        c == null ? "" : Integer.toString(c.z()),
                        c == null ? "" : Integer.toString(c.chunkX()),
                        c == null ? "" : Integer.toString(c.chunkZ()),
                        c == null ? "" : Integer.toString(c.attempt()),
                        best == null ? "" : best.rngStatus(), s.seconds());
            }
        });
    }

    private static void writeS248Sidecars(
            Path outputDirectory, List<SeedSummary> summaries)
            throws IOException {
        long staged = 0;
        long[] histogram = new long[S248_HISTOGRAM_THRESHOLDS.length];
        List<S248Sample> samples = new ArrayList<>();
        for (SeedSummary summary : summaries) {
            staged += summary.stagedBiome();
            for (int threshold = 0;
                    threshold < S248_HISTOGRAM_THRESHOLDS.length;
                    threshold++) {
                histogram[threshold] += summary.s248Histogram()[threshold];
            }
            samples.addAll(summary.s248Top());
        }
        long stagedTotal = staged;
        writeAtomically(outputDirectory.resolve("s248-histogram.csv"), writer -> {
            writer.println("threshold,greater_than_count,staged_total,fraction");
            for (int i = 0; i < S248_HISTOGRAM_THRESHOLDS.length; i++) {
                writer.printf(Locale.ROOT, "%.10f,%d,%d,%.12g%n",
                        S248_HISTOGRAM_THRESHOLDS[i], histogram[i], stagedTotal,
                        stagedTotal == 0 ? 0.0 : histogram[i] / (double) stagedTotal);
            }
        });

        List<S248Sample> top = sortedS248Top(samples);
        writeAtomically(outputDirectory.resolve("s248-top.csv"), writer -> {
            writer.println("rank,seed,source_chunk_x,source_chunk_z,feature_x,"
                    + "feature_z,s248,mother_x,mother_z,mother_base3d,tile_x,"
                    + "tile_z,replica_x,replica_z,distance,attempt");
            for (int i = 0; i < top.size(); i++) {
                S248Sample sample = top.get(i);
                Candidate candidate = sample.candidate();
                writer.printf(Locale.ROOT,
                        "%d,%d,%d,%d,%d,%d,%.12f,%d,%d,%.12f,%d,%d,%d,%d,%d,%d%n",
                        i + 1, candidate.seed(), candidate.chunkX(),
                        candidate.chunkZ(), candidate.x(), candidate.z(),
                        sample.s248(), candidate.motherX(), candidate.motherZ(),
                        candidate.motherBase3d(), candidate.tileX(),
                        candidate.tileZ(), candidate.replicaX(),
                        candidate.replicaZ(), candidate.distance(),
                        candidate.attempt());
            }
        });
    }

    private static void runBatchPrepared(
            Path manifest,
            Path outputDirectory,
            int minimumBaseY,
            int threads,
            AttemptPolicy policy,
            Path summaryPath,
            BootstrapData bootstrap,
            ExecutorService pool) throws Exception {
        validateOptions(minimumBaseY, threads);
        Files.createDirectories(outputDirectory);
        if (summaryPath.getParent() != null) {
            Files.createDirectories(summaryPath.getParent());
        }
        List<ManifestRow> rows = readManifest(manifest, outputDirectory);
        List<SeedSummary> summaries = new ArrayList<>();
        long batchStarted = System.nanoTime();
        for (int i = 0; i < rows.size(); i++) {
            ManifestRow row = rows.get(i);
            if (row.output().getParent() != null) {
                Files.createDirectories(row.output().getParent());
            }
            System.err.printf(Locale.ROOT,
                    "BATCH seedIndex=%d/%d seed=%d input=%s output=%s%n",
                    i + 1, rows.size(), row.seed(), row.input(), row.output());
            summaries.add(verifyOne(
                    row.seed(), row.input(), minimumBaseY, policy,
                    row.output().toString(), bootstrap, pool, threads));
        }
        writeBatchSummary(summaryPath, summaries);
        writeS248Sidecars(outputDirectory, summaries);
        double seconds = (System.nanoTime() - batchStarted) / 1.0e9;
        long selected = summaries.stream().mapToLong(SeedSummary::selected).sum();
        long top300 = summaries.stream().mapToLong(SeedSummary::base249).sum();
        long top302 = summaries.stream().mapToLong(SeedSummary::base251).sum();
        long ties = summaries.stream().mapToLong(SeedSummary::base252).sum();
        long breaks = summaries.stream().mapToLong(SeedSummary::base253Plus).sum();
        System.err.printf(Locale.ROOT,
                "BATCH_DONE seeds=%d selected=%d topY300plus=%d "
                        + "topY302plus=%d topY303plus=%d topY304plus=%d "
                        + "seconds=%.3f seedsPerSecond=%.2f summary=%s%n",
                summaries.size(), selected, top300, top302, ties, breaks,
                seconds, summaries.size() / Math.max(seconds, 1.0e-9),
                summaryPath);
    }

    private static void runBatch(String[] args) throws Exception {
        if (args.length < 3 || args.length > 7) {
            throw new IllegalArgumentException(
                    "usage: batch <manifest.csv> <outputDirectory> "
                            + "[minimumBaseY=249] [threads=16] "
                            + "[attemptPolicy=first] [summary.csv=official-summary.csv]");
        }
        Path manifest = Path.of(args[1]).toAbsolutePath().normalize();
        Path outputDirectory = Path.of(args[2]).toAbsolutePath().normalize();
        int minimumBaseY = args.length > 3 ? Integer.parseInt(args[3]) : 249;
        int threads = args.length > 4 ? Integer.parseInt(args[4]) : 16;
        AttemptPolicy policy = args.length > 5
                ? AttemptPolicy.parse(args[5]) : AttemptPolicy.FIRST_ONLY;
        Path summaryPath = args.length > 6
                ? Path.of(args[6]).toAbsolutePath().normalize()
                : outputDirectory.resolve("official-summary.csv");
        validateOptions(minimumBaseY, threads);
        BootstrapData bootstrap = bootstrap();
        ExecutorService pool = Executors.newFixedThreadPool(threads);
        try {
            runBatchPrepared(manifest, outputDirectory, minimumBaseY, threads,
                    policy, summaryPath, bootstrap, pool);
        } finally {
            pool.shutdown();
        }
    }

    private static String optionalField(
            List<String> fields,
            Map<String, Integer> columns,
            String name,
            String fallback) {
        Integer column = columns.get(name);
        if (column == null || column >= fields.size()
                || fields.get(column).isBlank()) {
            return fallback;
        }
        return fields.get(column).trim();
    }

    private static Path resolvePath(Path base, String text) {
        Path path = Path.of(text);
        return (path.isAbsolute() ? path : base.resolve(path))
                .toAbsolutePath().normalize();
    }

    private static List<MultiJob> readMultiJobs(Path path) throws IOException {
        List<MultiJob> jobs = new ArrayList<>();
        Path parent = path.toAbsolutePath().normalize().getParent();
        try (BufferedReader reader = Files.newBufferedReader(
                path, StandardCharsets.UTF_8)) {
            String first = reader.readLine();
            if (first == null) throw new IOException("empty multi-job CSV");
            List<String> names = parseCsvLine(first);
            Map<String, Integer> columns = new HashMap<>();
            for (int i = 0; i < names.size(); i++) {
                columns.put(names.get(i).trim().toLowerCase(Locale.ROOT), i);
            }
            if (!columns.containsKey("manifest")
                    || !columns.containsKey("output_directory")) {
                throw new IOException(
                        "multi-job CSV needs manifest and output_directory columns");
            }
            String line;
            long lineNumber = 1;
            while ((line = reader.readLine()) != null) {
                lineNumber++;
                if (line.isBlank()) continue;
                try {
                    List<String> fields = parseCsvLine(line);
                    String manifestText = optionalField(
                            fields, columns, "manifest", "");
                    String outputText = optionalField(
                            fields, columns, "output_directory", "");
                    if (manifestText.isBlank() || outputText.isBlank()) {
                        throw new IllegalArgumentException(
                                "manifest/output_directory is blank");
                    }
                    Path manifest = resolvePath(parent, manifestText);
                    Path output = resolvePath(parent, outputText);
                    int minimumBaseY = Integer.parseInt(optionalField(
                            fields, columns, "minimum_base_y", "249"));
                    int threads = Integer.parseInt(optionalField(
                            fields, columns, "threads", "16"));
                    AttemptPolicy policy = AttemptPolicy.parse(optionalField(
                            fields, columns, "attempt_policy", "first"));
                    validateOptions(minimumBaseY, threads);
                    Path summary = resolvePath(output, optionalField(
                            fields, columns, "summary", "official-summary.csv"));
                    Path completion = resolvePath(output, optionalField(
                            fields, columns, "completion", ".official-java-complete"));
                    Path failure = resolvePath(output, optionalField(
                            fields, columns, "failure", ".official-java-failed"));
                    Path log = resolvePath(output, optionalField(
                            fields, columns, "log", "official-batch.log"));
                    jobs.add(new MultiJob(
                            manifest, output, minimumBaseY, threads, policy,
                            summary, completion, failure, log));
                } catch (RuntimeException error) {
                    throw new IOException(
                            "invalid multi-job line " + lineNumber + ": "
                                    + error.getMessage(), error);
                }
            }
        }
        return jobs;
    }

    private static String stackTrace(Throwable error) {
        StringWriter text = new StringWriter();
        error.printStackTrace(new PrintWriter(text));
        return text.toString();
    }

    private static MultiRunSummary runMultiPrepared(
            List<MultiJob> jobs,
            int poolThreads,
            BootstrapData bootstrap,
            ExecutorService pool,
            PrintStream processError) throws Exception {
        int requestedThreads = jobs.stream().mapToInt(MultiJob::threads)
                .max().orElse(1);
        if (requestedThreads > poolThreads) {
            throw new IllegalArgumentException(
                    "multi job requests " + requestedThreads
                            + " threads but persistent pool has " + poolThreads);
        }
        int completed = 0;
        int skipped = 0;
        int failed = 0;
        long multiStarted = System.nanoTime();
        for (int i = 0; i < jobs.size(); i++) {
            MultiJob job = jobs.get(i);
            if (Files.exists(job.completion())) {
                skipped++;
                processError.printf(Locale.ROOT,
                        "MULTI_JOB_SKIP index=%d/%d manifest=%s completion=%s%n",
                        i + 1, jobs.size(), job.manifest(), job.completion());
                continue;
            }
            Files.createDirectories(job.outputDirectory());
            if (job.log().getParent() != null) {
                Files.createDirectories(job.log().getParent());
            }
            Files.deleteIfExists(job.failure());
            long jobStarted = System.nanoTime();
            Exception failure = null;
            try (PrintStream jobLog = new PrintStream(
                    Files.newOutputStream(job.log(),
                            StandardOpenOption.CREATE,
                            StandardOpenOption.TRUNCATE_EXISTING,
                            StandardOpenOption.WRITE),
                    false, StandardCharsets.UTF_8)) {
                System.setErr(jobLog);
                try {
                    runBatchPrepared(
                            job.manifest(), job.outputDirectory(),
                            job.minimumBaseY(), job.threads(), job.policy(),
                            job.summary(), bootstrap, pool);
                } catch (Exception error) {
                    failure = error;
                    error.printStackTrace(jobLog);
                } finally {
                    jobLog.flush();
                    if (failure == null && jobLog.checkError()) {
                        failure = new IOException(
                                "failed writing job log " + job.log());
                    }
                    System.setErr(processError);
                }
            }
            double seconds = (System.nanoTime() - jobStarted) / 1.0e9;
            if (failure == null) {
                writeAtomicText(job.completion(), String.format(Locale.ROOT,
                        "status=official_java_complete%n"
                                + "manifest=%s%nsummary=%s%n"
                                + "minimum_base_y=%d%nthreads=%d%n"
                                + "attempt_policy=%s%nseconds=%.6f%n",
                        job.manifest(), job.summary(), job.minimumBaseY(),
                        job.threads(), job.policy(), seconds));
                completed++;
                processError.printf(Locale.ROOT,
                        "MULTI_JOB_DONE index=%d/%d seconds=%.3f "
                                + "manifest=%s completion=%s%n",
                        i + 1, jobs.size(), seconds,
                        job.manifest(), job.completion());
            } else {
                writeAtomicText(job.failure(), String.format(Locale.ROOT,
                        "status=official_java_failed%nmanifest=%s%n"
                                + "seconds=%.6f%nerror=%s%n%n%s",
                        job.manifest(), seconds,
                        failure.getClass().getName(), stackTrace(failure)));
                failed++;
                processError.printf(Locale.ROOT,
                        "MULTI_JOB_FAILED index=%d/%d seconds=%.3f "
                                + "manifest=%s failure=%s error=%s%n",
                        i + 1, jobs.size(), seconds, job.manifest(),
                        job.failure(), failure);
            }
        }
        double seconds = (System.nanoTime() - multiStarted) / 1.0e9;
        processError.printf(Locale.ROOT,
                "MULTI_DONE jobs=%d completed=%d skipped=%d failed=%d "
                        + "seconds=%.3f jobsPerSecond=%.3f%n",
                jobs.size(), completed, skipped, failed, seconds,
                jobs.size() / Math.max(seconds, 1.0e-9));
        if (failed != 0) {
            throw new IOException(failed + " multi-job campaign(s) failed");
        }
        return new MultiRunSummary(
                jobs.size(), completed, skipped, failed, seconds);
    }

    private static void runMulti(String[] args) throws Exception {
        if (args.length != 2) {
            throw new IllegalArgumentException("usage: multi <jobs.csv>");
        }
        Path jobsPath = Path.of(args[1]).toAbsolutePath().normalize();
        List<MultiJob> jobs = readMultiJobs(jobsPath);
        int maximumThreads = jobs.stream().mapToInt(MultiJob::threads)
                .max().orElse(1);
        BootstrapData bootstrap = bootstrap();
        ExecutorService pool = Executors.newFixedThreadPool(maximumThreads);
        PrintStream processError = System.err;
        try {
            runMultiPrepared(jobs, maximumThreads,
                    bootstrap, pool, processError);
        } finally {
            System.setErr(processError);
            pool.shutdown();
        }
    }

    private static void runMultiStream(String[] args) throws Exception {
        if (args.length != 2) {
            throw new IllegalArgumentException(
                    "usage: multi-stream <maximumThreads>");
        }
        int maximumThreads = Integer.parseInt(args[1]);
        if (maximumThreads < 1) {
            throw new IllegalArgumentException(
                    "maximumThreads must be positive");
        }
        BootstrapData bootstrap = bootstrap();
        ExecutorService pool = Executors.newFixedThreadPool(maximumThreads);
        PrintStream processError = System.err;
        PrintWriter protocol = new PrintWriter(
                System.out, true, StandardCharsets.UTF_8);
        Path workingDirectory = Path.of("").toAbsolutePath().normalize();
        int sequence = 0;
        protocol.printf(Locale.ROOT,
                "MULTI_STREAM_READY maximumThreads=%d%n", maximumThreads);
        try (BufferedReader input = new BufferedReader(new InputStreamReader(
                System.in, StandardCharsets.UTF_8))) {
            String line;
            while ((line = input.readLine()) != null) {
                if (line.isBlank() || line.startsWith("#")) continue;
                if (line.equals("QUIT")) {
                    protocol.printf(Locale.ROOT,
                            "MULTI_STREAM_BYE batches=%d%n", sequence);
                    return;
                }
                if (!line.startsWith("RUN\t")) {
                    throw new IllegalArgumentException(
                            "stream command must be RUN\\t<jobs.csv> or QUIT");
                }
                String pathText = line.substring(4);
                if (pathText.isBlank()) {
                    throw new IllegalArgumentException(
                            "stream jobs path is blank");
                }
                Path jobsPath = Path.of(pathText);
                if (!jobsPath.isAbsolute()) {
                    jobsPath = workingDirectory.resolve(jobsPath);
                }
                jobsPath = jobsPath.toAbsolutePath().normalize();
                List<MultiJob> jobs = readMultiJobs(jobsPath);
                sequence++;
                MultiRunSummary summary = runMultiPrepared(
                        jobs, maximumThreads,
                        bootstrap, pool, processError);
                protocol.printf(Locale.ROOT,
                        "MULTI_STREAM_DONE sequence=%d jobs=%d completed=%d "
                                + "skipped=%d seconds=%.6f path=%s%n",
                        sequence, summary.jobs(), summary.completed(),
                        summary.skipped(), summary.seconds(), jobsPath);
            }
            protocol.printf(Locale.ROOT,
                    "MULTI_STREAM_EOF batches=%d%n", sequence);
        } finally {
            System.setErr(processError);
            pool.shutdown();
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length > 0 && args[0].equalsIgnoreCase("batch")) {
            runBatch(args);
            return;
        }
        if (args.length > 0 && args[0].equalsIgnoreCase("multi")) {
            runMulti(args);
            return;
        }
        if (args.length > 0 && args[0].equalsIgnoreCase("multi-stream")) {
            runMultiStream(args);
            return;
        }
        if (args.length < 2 || args.length > 6) {
            throw new IllegalArgumentException(
                    "usage: <seed> <tile-h52.csv> [minimumBaseY=249] "
                            + "[threads=16] [attemptPolicy=first] "
                            + "[output.csv=-], or batch ..., multi ..., "
                            + "or multi-stream <maximumThreads>");
        }
        long seed = Long.parseLong(args[0]);
        Path input = Path.of(args[1]);
        int minimumBaseY = args.length > 2 ? Integer.parseInt(args[2]) : 249;
        int threads = args.length > 3 ? Integer.parseInt(args[3]) : 16;
        AttemptPolicy attemptPolicy = args.length > 4
                ? AttemptPolicy.parse(args[4]) : AttemptPolicy.FIRST_ONLY;
        String output = args.length > 5 ? args[5] : "-";
        validateOptions(minimumBaseY, threads);
        BootstrapData bootstrap = bootstrap();
        ExecutorService pool = Executors.newFixedThreadPool(threads);
        try {
            verifyOne(seed, input, minimumBaseY, attemptPolicy, output,
                    bootstrap, pool, threads);
        } finally {
            pool.shutdown();
        }
    }

    /** Allocation-free Java 26.2 Xoroshiro128++ implementation. */
    private static final class FastXoroshiro {
        private static final long SILVER_RATIO_64 = 7640891576956012809L;
        private static final long GOLDEN_RATIO_64 = -7046029254386353131L;
        private long lo;
        private long hi;

        FastXoroshiro(long seed) {
            setSeed(seed);
        }

        void setSeed(long seed) {
            long a = seed ^ SILVER_RATIO_64;
            lo = mixStafford13(a);
            hi = mixStafford13(a + GOLDEN_RATIO_64);
            if ((lo | hi) == 0L) {
                lo = GOLDEN_RATIO_64;
                hi = SILVER_RATIO_64;
            }
        }

        int nextInt(int bound) {
            if ((bound & (bound - 1)) == 0) {
                return (int) ((bound * (long) nextBits(31)) >> 31);
            }
            int bits;
            int value;
            do {
                bits = nextBits(31);
                value = bits % bound;
            } while (bits - value + (bound - 1) < 0);
            return value;
        }

        long nextLong() {
            int high = nextBits(32);
            int low = nextBits(32);
            return ((long) high << 32) + low;
        }

        private int nextBits(int bits) {
            return (int) (nextRawLong() >>> (64 - bits));
        }

        private long nextRawLong() {
            long a = lo;
            long b = hi;
            long result = Long.rotateLeft(a + b, 17) + a;
            b ^= a;
            lo = Long.rotateLeft(a, 49) ^ b ^ (b << 21);
            hi = Long.rotateLeft(b, 28);
            return result;
        }

        private static long mixStafford13(long value) {
            value = (value ^ (value >>> 30)) * -4658895280553007687L;
            value = (value ^ (value >>> 27)) * -7723592293110705685L;
            return value ^ (value >>> 31);
        }
    }
}

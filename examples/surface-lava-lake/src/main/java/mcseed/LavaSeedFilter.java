package mcseed;

import java.lang.reflect.Field;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.function.Supplier;

import net.minecraft.SharedConstants;
import net.minecraft.core.Holder;
import net.minecraft.core.HolderLookup;
import net.minecraft.core.QuartPos;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.Bootstrap;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.LevelHeightAccessor;
import net.minecraft.world.level.NoiseColumn;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.dimension.LevelStem;
import net.minecraft.world.level.levelgen.Aquifer;
import net.minecraft.world.level.levelgen.DensityFunctions;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.levelgen.NoiseBasedChunkGenerator;
import net.minecraft.world.level.levelgen.NoiseChunk;
import net.minecraft.world.level.levelgen.NoiseGeneratorSettings;
import net.minecraft.world.level.levelgen.NoiseSettings;
import net.minecraft.world.level.levelgen.RandomState;
import net.minecraft.world.level.levelgen.WorldgenRandom;
import net.minecraft.world.level.levelgen.XoroshiroRandomSource;
import net.minecraft.world.level.levelgen.blending.Blender;
import net.minecraft.world.level.levelgen.placement.PlacedFeature;
import net.minecraft.world.level.levelgen.presets.WorldPresets;

/**
 * Fast Java Edition 26.2 surface-lava-lake filter for the 8x8 chunks around (0,0).
 *
 * <p>The placement RNG and lake-shape test match vanilla 26.2. The terrain sampler
 * uses vanilla's noise terrain and aquifer, but deliberately omits structures,
 * legacy carvers, surface material replacement, and earlier placed features.
 * This makes it a high-accuracy second-stage filter, not yet a bit-for-bit final
 * verifier.</p>
 */
public final class LavaSeedFilter {
    private static final int MIN_CHUNK = -4;
    private static final int MAX_CHUNK = 3;
    private static final int LAKES_STEP = 1;
    private static final int SURFACE_LAKE_INDEX = 1;
    private static final LevelHeightAccessor OVERWORLD_HEIGHT =
            LevelHeightAccessor.create(-64, 384);

    private final HolderLookup.Provider registries;
    private final NoiseBasedChunkGenerator generator;
    private final NoiseGeneratorSettings settings;
    private final Aquifer.FluidPicker fluidPicker;
    private final DensityFunctions.BeardifierOrMarker beardifierMarker;
    private final PlacedFeature surfaceLake;
    private final BlockState lava;

    @SuppressWarnings("unchecked")
    public LavaSeedFilter() {
        SharedConstants.tryDetectVersion();
        Bootstrap.bootStrap();
        lava = Blocks.LAVA.defaultBlockState();

        registries = VanillaRegistries.createLookup();
        LevelStem overworld = WorldPresets.getNormalOverworld(registries);
        generator = (NoiseBasedChunkGenerator) overworld.generator();
        settings = generator.generatorSettings().value();
        surfaceLake = registries.lookupOrThrow(Registries.PLACED_FEATURE)
                .getOrThrow(ResourceKey.create(
                        Registries.PLACED_FEATURE,
                        Identifier.withDefaultNamespace("lake_lava_surface")))
                .value();

        try {
            Field field = NoiseBasedChunkGenerator.class.getDeclaredField("globalFluidPicker");
            field.setAccessible(true);
            Supplier<Aquifer.FluidPicker> supplier =
                    (Supplier<Aquifer.FluidPicker>) field.get(generator);
            fluidPicker = supplier.get();

            Class<?> markerClass = Class.forName(
                    "net.minecraft.world.level.levelgen.DensityFunctions$BeardifierMarker");
            Field instance = markerClass.getDeclaredField("INSTANCE");
            instance.setAccessible(true);
            beardifierMarker = (DensityFunctions.BeardifierOrMarker) instance.get(null);
        } catch (ReflectiveOperationException exception) {
            throw new IllegalStateException("Unsupported Minecraft 26.2 server JAR", exception);
        }
    }

    /** Returns true when the vanilla placement attempt and noise-terrain lake test pass. */
    public boolean test(long worldSeed) {
        WorldgenRandom random = new WorldgenRandom(new XoroshiroRandomSource(0L));
        RandomState randomState = null;

        for (int chunkZ = MIN_CHUNK; chunkZ <= MAX_CHUNK; chunkZ++) {
            for (int chunkX = MIN_CHUNK; chunkX <= MAX_CHUNK; chunkX++) {
                long decorationSeed = random.setDecorationSeed(
                        worldSeed, chunkX << 4, chunkZ << 4);
                random.setFeatureSeed(decorationSeed, SURFACE_LAKE_INDEX, LAKES_STEP);

                if (random.nextFloat() >= 1.0F / 200.0F) {
                    continue;
                }

                int originX = (chunkX << 4) + random.nextInt(16);
                int originZ = (chunkZ << 4) + random.nextInt(16);
                if (randomState == null) {
                    randomState = RandomState.create(
                            registries, NoiseGeneratorSettings.OVERWORLD, worldSeed);
                }

                int originY = generator.getBaseHeight(
                        originX,
                        originZ,
                        Heightmap.Types.WORLD_SURFACE_WG,
                        OVERWORLD_HEIGHT,
                        randomState);

                if (!biomeAllowsSurfaceLake(originX, originY, originZ, randomState)) {
                    continue;
                }
                if (lakeFitsNoiseTerrain(originX, originY, originZ, randomState, random)) {
                    return true;
                }
            }
        }
        return false;
    }

    private boolean biomeAllowsSurfaceLake(int x, int y, int z, RandomState randomState) {
        Holder<Biome> biome = generator.getBiomeSource().getNoiseBiome(
                QuartPos.fromBlock(x),
                QuartPos.fromBlock(y),
                QuartPos.fromBlock(z),
                randomState.sampler());
        return generator.getBiomeGenerationSettings(biome).hasFeature(surfaceLake);
    }

    private boolean lakeFitsNoiseTerrain(
            int originX,
            int originY,
            int originZ,
            RandomState randomState,
            RandomSource random) {
        if (originY <= OVERWORLD_HEIGHT.getMinY() + 4) {
            return false;
        }

        boolean[] lake = createLakeShape(random);
        int baseX = originX - 8;
        int baseY = originY - 4;
        int baseZ = originZ - 8;
        BlockState[] terrain = sampleNoiseBox(baseX, baseY, baseZ, randomState);

        for (int x = 0; x < 16; x++) {
            for (int z = 0; z < 16; z++) {
                for (int y = 0; y < 8; y++) {
                    if (!isBoundary(lake, x, z, y)) {
                        continue;
                    }
                    BlockState state = terrain[index(x, z, y)];
                    if (y >= 4) {
                        if (state.liquid()) {
                            return false;
                        }
                    } else if (!state.isSolid() && state != lava) {
                        return false;
                    }
                }
            }
        }
        return true;
    }

    private static boolean[] createLakeShape(RandomSource random) {
        boolean[] lake = new boolean[16 * 16 * 8];
        int blobs = random.nextInt(4) + 4;

        for (int blob = 0; blob < blobs; blob++) {
            double sizeX = random.nextDouble() * 6.0 + 3.0;
            double sizeY = random.nextDouble() * 4.0 + 2.0;
            double sizeZ = random.nextDouble() * 6.0 + 3.0;
            double centerX = random.nextDouble() * (16.0 - sizeX - 2.0) + 1.0 + sizeX / 2.0;
            double centerY = random.nextDouble() * (8.0 - sizeY - 4.0) + 2.0 + sizeY / 2.0;
            double centerZ = random.nextDouble() * (16.0 - sizeZ - 2.0) + 1.0 + sizeZ / 2.0;

            for (int x = 1; x < 15; x++) {
                for (int z = 1; z < 15; z++) {
                    for (int y = 1; y < 7; y++) {
                        double dx = (x - centerX) / (sizeX / 2.0);
                        double dy = (y - centerY) / (sizeY / 2.0);
                        double dz = (z - centerZ) / (sizeZ / 2.0);
                        if (dx * dx + dy * dy + dz * dz < 1.0) {
                            lake[index(x, z, y)] = true;
                        }
                    }
                }
            }
        }
        return lake;
    }

    private static boolean isBoundary(boolean[] lake, int x, int z, int y) {
        if (lake[index(x, z, y)]) {
            return false;
        }
        return (x < 15 && lake[index(x + 1, z, y)])
                || (x > 0 && lake[index(x - 1, z, y)])
                || (z < 15 && lake[index(x, z + 1, y)])
                || (z > 0 && lake[index(x, z - 1, y)])
                || (y < 7 && lake[index(x, z, y + 1)])
                || (y > 0 && lake[index(x, z, y - 1)]);
    }

    private BlockState[] sampleNoiseBox(
            int baseX, int baseY, int baseZ, RandomState randomState) {
        NoiseSettings noiseSettings = settings.noiseSettings();
        int cellWidth = noiseSettings.getCellWidth();
        int cellHeight = noiseSettings.getCellHeight();
        int startX = Math.floorDiv(baseX, cellWidth) * cellWidth;
        int startZ = Math.floorDiv(baseZ, cellWidth) * cellWidth;
        int xCells = Math.floorDiv(baseX + 15 - startX, cellWidth) + 1;
        int zCells = Math.floorDiv(baseZ + 15 - startZ, cellWidth) + 1;
        int cells = Math.max(xCells, zCells);

        ExposedNoiseChunk noise = new ExposedNoiseChunk(
                cells,
                randomState,
                startX,
                startZ,
                noiseSettings,
                settings,
                fluidPicker,
                beardifierMarker);
        BlockState[] result = new BlockState[16 * 16 * 8];
        int noiseMinCellY = Math.floorDiv(noiseSettings.minY(), cellHeight);
        int firstCellY = Math.floorDiv(baseY, cellHeight) - noiseMinCellY;
        int lastCellY = Math.floorDiv(baseY + 7, cellHeight) - noiseMinCellY;

        noise.initializeForFirstCellX();
        try {
            for (int cellX = 0; cellX < cells; cellX++) {
                noise.advanceCellX(cellX);
                for (int cellZ = 0; cellZ < cells; cellZ++) {
                    for (int cellY = lastCellY; cellY >= firstCellY; cellY--) {
                        noise.selectCellYZ(cellY, cellZ);
                        for (int inY = cellHeight - 1; inY >= 0; inY--) {
                            int y = (noiseMinCellY + cellY) * cellHeight + inY;
                            if (y < baseY || y > baseY + 7) {
                                continue;
                            }
                            noise.updateForY(y, (double) inY / cellHeight);
                            for (int inX = 0; inX < cellWidth; inX++) {
                                int x = startX + cellX * cellWidth + inX;
                                noise.updateForX(x, (double) inX / cellWidth);
                                for (int inZ = 0; inZ < cellWidth; inZ++) {
                                    int z = startZ + cellZ * cellWidth + inZ;
                                    noise.updateForZ(z, (double) inZ / cellWidth);
                                    if (x < baseX || x > baseX + 15
                                            || z < baseZ || z > baseZ + 15) {
                                        continue;
                                    }
                                    BlockState state = noise.sampleState();
                                    if (state == null) {
                                        state = settings.defaultBlock();
                                    }
                                    result[index(x - baseX, z - baseZ, y - baseY)] = state;
                                }
                            }
                        }
                    }
                }
                noise.swapSlices();
            }
        } finally {
            noise.stopInterpolation();
        }
        return result;
    }

    private static int index(int x, int z, int y) {
        return (x * 16 + z) * 8 + y;
    }

    private void verifyNoiseSampler(long seed) {
        RandomState randomState = RandomState.create(
                registries, NoiseGeneratorSettings.OVERWORLD, seed);
        int originX = 0;
        int originZ = 0;
        int originY = generator.getBaseHeight(
                originX,
                originZ,
                Heightmap.Types.WORLD_SURFACE_WG,
                OVERWORLD_HEIGHT,
                randomState);
        int baseX = originX - 8;
        int baseY = originY - 4;
        int baseZ = originZ - 8;
        BlockState[] actual = sampleNoiseBox(baseX, baseY, baseZ, randomState);
        int mismatches = 0;
        for (int x = 0; x < 16; x++) {
            for (int z = 0; z < 16; z++) {
                NoiseColumn expected = generator.getBaseColumn(
                        baseX + x, baseZ + z, OVERWORLD_HEIGHT, randomState);
                for (int y = 0; y < 8; y++) {
                    if (actual[index(x, z, y)] != expected.getBlock(baseY + y)) {
                        mismatches++;
                    }
                }
            }
        }
        if (mismatches != 0) {
            throw new AssertionError("Noise sampler mismatches: " + mismatches);
        }
        System.err.printf("noise sampler verified: seed=%d y=%d blocks=%d%n",
                seed, originY, actual.length);
    }

    public static void main(String[] args) {
        long firstSeed = args.length == 0 ? 0L : Long.parseLong(args[0]);
        int count = args.length < 2 ? 1_000 : Integer.parseInt(args[1]);
        boolean verifySampler = false;
        boolean quiet = false;
        int threads = 1;
        for (int i = 2; i < args.length; i++) {
            String option = args[i];
            switch (option) {
                case "--verify-sampler" -> verifySampler = true;
                case "--quiet" -> quiet = true;
                default -> {
                    if (option.startsWith("--threads=")) {
                        threads = Integer.parseInt(option.substring("--threads=".length()));
                    } else {
                        throw new IllegalArgumentException("Unknown option: " + option);
                    }
                }
            }
        }
        if (count <= 0) {
            throw new IllegalArgumentException("count must be positive");
        }
        if (threads <= 0) {
            throw new IllegalArgumentException("threads must be positive");
        }

        LavaSeedFilter filter = new LavaSeedFilter();
        if (verifySampler) {
            filter.verifyNoiseSampler(firstSeed);
            return;
        }

        long started = System.nanoTime();
        List<Long> matches = scanRange(filter, firstSeed, count, threads);
        double seconds = (System.nanoTime() - started) / 1_000_000_000.0;
        if (!quiet) {
            matches.forEach(System.out::println);
        }
        System.err.printf(
                "tested=%d matches=%d threads=%d seconds=%.3f rate=%.1f seeds/s%n",
                count, matches.size(), Math.min(threads, count), seconds, count / seconds);
    }

    /**
     * Splits one continuous seed interval into at most {@code threads} continuous
     * sub-ranges. Each worker owns exactly one range, so task scheduling overhead
     * is independent of the number of seeds. Futures are consumed in range order,
     * which also keeps the emitted matching seeds ordered.
     */
    static List<Long> scanRange(
            LavaSeedFilter filter, long firstSeed, int count, int threads) {
        int workerCount = Math.min(threads, count);
        if (workerCount == 1) {
            return scanSubRange(filter, firstSeed, count);
        }

        ExecutorService executor = Executors.newFixedThreadPool(workerCount);
        try {
            List<Future<List<Long>>> futures = new ArrayList<>(workerCount);
            int baseSize = count / workerCount;
            int remainder = count % workerCount;
            int offset = 0;
            for (int worker = 0; worker < workerCount; worker++) {
                int subCount = baseSize + (worker < remainder ? 1 : 0);
                long subFirstSeed = firstSeed + offset;
                futures.add(executor.submit(
                        () -> scanSubRange(filter, subFirstSeed, subCount)));
                offset += subCount;
            }

            List<Long> matches = new ArrayList<>();
            for (Future<List<Long>> future : futures) {
                matches.addAll(future.get());
            }
            return matches;
        } catch (InterruptedException exception) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("Seed scan interrupted", exception);
        } catch (ExecutionException exception) {
            Throwable cause = exception.getCause();
            if (cause instanceof RuntimeException runtimeException) {
                throw runtimeException;
            }
            if (cause instanceof Error error) {
                throw error;
            }
            throw new IllegalStateException("Seed scan worker failed", cause);
        } finally {
            executor.shutdownNow();
        }
    }

    private static List<Long> scanSubRange(
            LavaSeedFilter filter, long firstSeed, int count) {
        List<Long> matches = new ArrayList<>();
        for (int i = 0; i < count; i++) {
            long seed = firstSeed + i;
            if (filter.test(seed)) {
                matches.add(seed);
            }
        }
        return matches;
    }

    private static final class ExposedNoiseChunk extends NoiseChunk {
        ExposedNoiseChunk(
                int cells,
                RandomState randomState,
                int firstX,
                int firstZ,
                NoiseSettings noiseSettings,
                NoiseGeneratorSettings generatorSettings,
                Aquifer.FluidPicker fluidPicker,
                DensityFunctions.BeardifierOrMarker beardifierMarker) {
            super(
                    cells,
                    randomState,
                    firstX,
                    firstZ,
                    noiseSettings,
                    beardifierMarker,
                    generatorSettings,
                    fluidPicker,
                    Blender.empty());
        }

        BlockState sampleState() {
            return getInterpolatedState();
        }
    }
}

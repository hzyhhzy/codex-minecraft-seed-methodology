package mcseed.ice;

import java.util.HashMap;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import net.minecraft.SharedConstants;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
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
import net.minecraft.world.level.dimension.LevelStem;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.levelgen.NoiseBasedChunkGenerator;
import net.minecraft.world.level.levelgen.NoiseGeneratorSettings;
import net.minecraft.world.level.levelgen.RandomState;
import net.minecraft.world.level.levelgen.WorldgenRandom;
import net.minecraft.world.level.levelgen.XoroshiroRandomSource;
import net.minecraft.world.level.levelgen.placement.PlacedFeature;
import net.minecraft.world.level.levelgen.presets.WorldPresets;

/**
 * Fast Java Edition 26.2 filter for very tall ice spikes near a fixed point.
 *
 * <p>The decoration RNG, feature order, biome query, and noise height are
 * vanilla. To avoid generating chunks, the tiny block oracle models an
 * ice-spikes surface as snow over replaceable dirt over stone and records all
 * blocks written by earlier attempts. That preserves the terrain-dependent RNG
 * progression of the three attempts in the normal case, but structures,
 * carvers and unusual surface interruptions still require a final verifier.</p>
 */
public final class IceSpikeSeedFilter {
    private static final int FEATURE_STEP = 4;
    private static final int FEATURE_INDEX = 0;
    private static final int WORLD_MIN_Y = -64;
    private static final int WORLD_MAX_Y = 319;
    private static final LevelHeightAccessor OVERWORLD_HEIGHT =
            LevelHeightAccessor.create(WORLD_MIN_Y, 384);

    private final HolderLookup.Provider registries;
    private final NoiseBasedChunkGenerator generator;
    private final PlacedFeature iceSpike;

    public IceSpikeSeedFilter() {
        SharedConstants.tryDetectVersion();
        Bootstrap.bootStrap();
        registries = VanillaRegistries.createLookup();
        LevelStem overworld = WorldPresets.getNormalOverworld(registries);
        generator = (NoiseBasedChunkGenerator) overworld.generator();
        iceSpike = registries.lookupOrThrow(Registries.PLACED_FEATURE)
                .getOrThrow(ResourceKey.create(
                        Registries.PLACED_FEATURE,
                        Identifier.withDefaultNamespace("ice_spike")))
                .value();
    }

    /** Returns the first predicted spike whose visible main-body height reaches the minimum. */
    public Optional<Hit> find(
            long seed, int centerX, int centerZ, int radius, int minimumHeight) {
        RandomState randomState = RandomState.create(
                registries, NoiseGeneratorSettings.OVERWORLD, seed);
        List<Hit> hits = scan(
                seed, centerX, centerZ, radius, minimumHeight,
                randomState, true);
        return hits.isEmpty() ? Optional.empty() : Optional.of(hits.getFirst());
    }

    /** Returns every predicted tall spike, preserving source-chunk/attempt order. */
    public List<Hit> findAll(
            long seed, int centerX, int centerZ, int radius, int minimumHeight) {
        RandomState randomState = RandomState.create(
                registries, NoiseGeneratorSettings.OVERWORLD, seed);
        return scan(seed, centerX, centerZ, radius, minimumHeight, randomState, false);
    }

    /** Same scan while reusing the RandomState that located the spawn anchor. */
    public List<Hit> findAll(
            long seed,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight,
            RandomState randomState) {
        return scan(seed, centerX, centerZ, radius, minimumHeight, randomState, false);
    }

    private List<Hit> scan(
            long seed,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight,
            RandomState randomState,
            boolean stopAfterFirst) {
        BiomeManager biomeManager = new BiomeManager(
                (quartX, quartY, quartZ) -> generator.getBiomeSource().getNoiseBiome(
                        quartX, quartY, quartZ, randomState.sampler()),
                BiomeManager.obfuscateSeed(seed));
        if (!coarseIceSpikesGate(centerX, centerZ, radius, biomeManager)) {
            return List.of();
        }

        List<Hit> hits = new ArrayList<>();

        int minChunkX = Math.floorDiv(centerX - radius, 16);
        int maxChunkX = Math.floorDiv(centerX + radius - 1, 16);
        int minChunkZ = Math.floorDiv(centerZ - radius, 16);
        int maxChunkZ = Math.floorDiv(centerZ + radius - 1, 16);
        WorldgenRandom random = new WorldgenRandom(new XoroshiroRandomSource(0L));

        for (int chunkZ = minChunkZ; chunkZ <= maxChunkZ; chunkZ++) {
            for (int chunkX = minChunkX; chunkX <= maxChunkX; chunkX++) {
                SyntheticTerrain terrain = new SyntheticTerrain(randomState);
                long decorationSeed = random.setDecorationSeed(
                        seed, chunkX << 4, chunkZ << 4);
                random.setFeatureSeed(decorationSeed, FEATURE_INDEX, FEATURE_STEP);

                for (int attempt = 1; attempt <= 3; attempt++) {
                    int x = (chunkX << 4) + random.nextInt(16);
                    int z = (chunkZ << 4) + random.nextInt(16);
                    int placementY = terrain.height(x, z);
                    Holder<Biome> biome = biomeManager.getBiome(
                            new BlockPos(x, placementY, z));
                    if (!generator.getBiomeGenerationSettings(biome).hasFeature(iceSpike)) {
                        continue;
                    }

                    int baseY = placementY;
                    while (terrain.get(x, baseY, z) == Kind.AIR
                            && baseY > WORLD_MIN_Y + 2) {
                        baseY--;
                    }
                    if (terrain.get(x, baseY, z) != Kind.SNOW) {
                        continue;
                    }

                    int lift = random.nextInt(4);
                    int coneHeight = random.nextInt(4) + 7;
                    int coneRadius = coneHeight / 4 + random.nextInt(2);
                    int extra = 0;
                    if (coneRadius > 1 && random.nextInt(60) == 0) {
                        extra = 10 + random.nextInt(30);
                    }
                    int nominalHeight = lift + extra + coneHeight;
                    int topY = Math.min(
                            WORLD_MAX_Y, baseY + nominalHeight - 1);
                    int visibleHeight = topY - baseY + 1;
                    if (visibleHeight >= minimumHeight
                            && Math.abs(x - centerX) <= radius
                            && Math.abs(z - centerZ) <= radius) {
                        hits.add(new Hit(
                                seed, x, z, baseY, topY, visibleHeight,
                                chunkX, chunkZ, attempt));
                        if (stopAfterFirst) {
                            return hits;
                        }
                    }

                    int raisedOriginY = baseY + lift + extra;
                    simulateBodyAndRoots(
                            terrain, random, x, raisedOriginY, z,
                            coneHeight, coneRadius);
                }
            }
        }
        return hits;
    }

    /** A cheap region-level rejector; the exact biome is checked at every attempt. */
    private boolean coarseIceSpikesGate(
            int centerX, int centerZ, int radius, BiomeManager biomeManager) {
        int margin = radius + 8;
        int startX = Math.floorDiv(centerX - margin, 16) * 16 + 8;
        int endX = centerX + margin;
        int startZ = Math.floorDiv(centerZ - margin, 16) * 16 + 8;
        int endZ = centerZ + margin;
        for (int z = startZ; z <= endZ; z += 16) {
            for (int x = startX; x <= endX; x += 16) {
                if (biomeManager.getBiome(new BlockPos(x, 64, z))
                        .is(Biomes.ICE_SPIKES)) {
                    return true;
                }
            }
        }
        return false;
    }

    private static void simulateBodyAndRoots(
            SyntheticTerrain terrain,
            WorldgenRandom random,
            int originX,
            int originY,
            int originZ,
            int height,
            int radius) {
        for (int dy = 0; dy < height; dy++) {
            float radiusAtY = (1.0F - (float) dy / (float) height) * radius;
            int extent = (int) Math.ceil(radiusAtY);
            for (int dx = -extent; dx <= extent; dx++) {
                float fx = Math.abs(dx) - 0.25F;
                for (int dz = -extent; dz <= extent; dz++) {
                    float fz = Math.abs(dz) - 0.25F;
                    if ((dx != 0 || dz != 0)
                            && fx * fx + fz * fz > radiusAtY * radiusAtY) {
                        continue;
                    }
                    if ((dx == -extent || dx == extent
                            || dz == -extent || dz == extent)
                            && random.nextFloat() > 0.75F) {
                        continue;
                    }
                    putIfReplaceable(
                            terrain, originX + dx, originY + dy, originZ + dz);
                    if (dy != 0 && extent > 1) {
                        putIfReplaceable(
                                terrain, originX + dx, originY - dy, originZ + dz);
                    }
                }
            }
        }

        int rootRadius = Math.min(1, radius - 1);
        for (int dx = -rootRadius; dx <= rootRadius; dx++) {
            for (int dz = -rootRadius; dz <= rootRadius; dz++) {
                int y = originY - 1;
                int remaining = 50;
                if (Math.abs(dx) == 1 && Math.abs(dz) == 1) {
                    remaining = random.nextInt(5);
                }
                while (y > 50) {
                    Kind kind = terrain.get(originX + dx, y, originZ + dz);
                    if (kind != Kind.AIR && !kind.replaceable && kind != Kind.PACKED_ICE) {
                        break;
                    }
                    terrain.setPackedIce(originX + dx, y, originZ + dz);
                    y--;
                    remaining--;
                    if (remaining <= 0) {
                        y -= random.nextInt(5) + 1;
                        remaining = random.nextInt(5);
                    }
                }
            }
        }
    }

    private static void putIfReplaceable(
            SyntheticTerrain terrain, int x, int y, int z) {
        Kind kind = terrain.get(x, y, z);
        if (kind == Kind.AIR || kind.replaceable) {
            terrain.setPackedIce(x, y, z);
        }
    }

    public record Hit(
            long seed,
            int x,
            int z,
            int baseY,
            int topY,
            int height,
            int chunkX,
            int chunkZ,
            int attempt) {
        @Override
        public String toString() {
            return "%d %d %d baseY=%d topY=%d height=%d chunk=(%d,%d) attempt=%d"
                    .formatted(seed, x, z, baseY, topY, height,
                            chunkX, chunkZ, attempt);
        }
    }

    private enum Kind {
        AIR(false), SNOW(true), DIRT(true), STONE(false), PACKED_ICE(false);

        final boolean replaceable;

        Kind(boolean replaceable) {
            this.replaceable = replaceable;
        }
    }

    private final class SyntheticTerrain {
        private final RandomState randomState;
        private final Map<Long, Integer> baseHeights = new HashMap<>();
        private final Map<Long, Integer> writtenTops = new HashMap<>();
        private final Map<Long, Kind> writtenBlocks = new HashMap<>();

        private SyntheticTerrain(RandomState randomState) {
            this.randomState = randomState;
        }

        private int height(int x, int z) {
            long column = columnKey(x, z);
            int base = baseHeights.computeIfAbsent(column, ignored ->
                    generator.getBaseHeight(
                            x, z, Heightmap.Types.MOTION_BLOCKING,
                            OVERWORLD_HEIGHT, randomState));
            Integer written = writtenTops.get(column);
            return written == null ? base : Math.max(base, written + 1);
        }

        private Kind get(int x, int y, int z) {
            Kind written = writtenBlocks.get(blockKey(x, y, z));
            if (written != null) return written;
            int firstAir = heightWithoutWrites(x, z);
            if (y >= firstAir) return Kind.AIR;
            if (y == firstAir - 1) return Kind.SNOW;
            if (y >= firstAir - 4) return Kind.DIRT;
            return Kind.STONE;
        }

        private void setPackedIce(int x, int y, int z) {
            if (y < WORLD_MIN_Y || y > WORLD_MAX_Y) return;
            writtenBlocks.put(blockKey(x, y, z), Kind.PACKED_ICE);
            writtenTops.merge(columnKey(x, z), y, Math::max);
        }

        private int heightWithoutWrites(int x, int z) {
            long column = columnKey(x, z);
            return baseHeights.computeIfAbsent(column, ignored ->
                    generator.getBaseHeight(
                            x, z, Heightmap.Types.MOTION_BLOCKING,
                            OVERWORLD_HEIGHT, randomState));
        }
    }

    private static long columnKey(int x, int z) {
        return ((long) x << 32) ^ (z & 0xffffffffL);
    }

    private static long blockKey(int x, int y, int z) {
        return ((long) (x & 0x3ffffff) << 38)
                | ((long) (z & 0x3ffffff) << 12)
                | (y & 0xfffL);
    }

    public static void main(String[] args) {
        if (args.length < 2) {
            System.err.println(
                    "Usage: IceSpikeSeedFilter <firstSeed> <count> "
                            + "[centerX centerZ radius minimumHeight threads]");
            System.exit(2);
        }
        long firstSeed = Long.parseLong(args[0]);
        long count = Long.parseLong(args[1]);
        int centerX = args.length > 2 ? Integer.parseInt(args[2]) : 0;
        int centerZ = args.length > 3 ? Integer.parseInt(args[3]) : 0;
        int radius = args.length > 4 ? Integer.parseInt(args[4]) : 32;
        int minimumHeight = args.length > 5 ? Integer.parseInt(args[5]) : 48;
        int threads = args.length > 6 ? Integer.parseInt(args[6]) : 1;

        IceSpikeSeedFilter filter = new IceSpikeSeedFilter();
        long started = System.nanoTime();
        List<Hit> allHits = new ArrayList<>();
        if (threads <= 1) {
            for (long i = 0; i < count; i++) {
                filter.find(firstSeed + i, centerX, centerZ, radius, minimumHeight)
                        .ifPresent(allHits::add);
            }
        } else {
            ExecutorService pool = Executors.newFixedThreadPool(threads);
            List<Future<List<Hit>>> futures = new ArrayList<>();
            for (int worker = 0; worker < threads; worker++) {
                long from = count * worker / threads;
                long to = count * (worker + 1L) / threads;
                Callable<List<Hit>> task = () -> {
                    List<Hit> local = new ArrayList<>();
                    for (long i = from; i < to; i++) {
                        filter.find(firstSeed + i, centerX, centerZ, radius, minimumHeight)
                                .ifPresent(local::add);
                    }
                    return local;
                };
                futures.add(pool.submit(task));
            }
            pool.shutdown();
            try {
                for (Future<List<Hit>> future : futures) {
                    allHits.addAll(future.get());
                }
            } catch (Exception exception) {
                throw new RuntimeException("Parallel scan failed", exception);
            }
        }
        allHits.sort(Comparator.comparingLong(Hit::seed));
        allHits.forEach(System.out::println);
        double seconds = (System.nanoTime() - started) / 1.0e9;
        System.err.printf(
                "tested=%d hits=%d threads=%d seconds=%.6f ms/seed=%.4f seeds/s=%.1f%n",
                count, allHits.size(), threads, seconds,
                seconds * 1000.0 / count, count / seconds);
    }
}

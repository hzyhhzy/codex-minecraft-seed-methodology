package mcseed;

import java.util.HashMap;
import java.util.Map;

import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.biome.BiomeManager;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.ProtoChunk;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.levelgen.RandomState;
import net.minecraft.world.level.levelgen.WorldgenRandom;
import net.minecraft.world.level.levelgen.XoroshiroRandomSource;
import net.minecraft.world.level.levelgen.placement.PlacedFeature;

/**
 * Demonstrates a surface-lava-lake placement check on top of LocalChunkPipeline.
 *
 * <p>The placement RNG, heightmap, biome filter, shape and boundary validation
 * match 26.2. The inherited pipeline caveat remains: no structure beardifier,
 * no old-chunk blending, and no earlier placed features.</p>
 */
public final class LocalLakeVerifier {
    private static final int LAKES_STEP = 1;
    private static final int SURFACE_LAKE_INDEX = 1;
    private static final int MIN_Y = -64;

    private final LocalChunkPipeline pipeline;
    private final PlacedFeature surfaceLake;

    public LocalLakeVerifier(LocalChunkPipeline pipeline) {
        this.pipeline = pipeline;
        surfaceLake = pipeline.registries().lookupOrThrow(Registries.PLACED_FEATURE)
                .getOrThrow(ResourceKey.create(
                        Registries.PLACED_FEATURE,
                        Identifier.withDefaultNamespace("lake_lava_surface")))
                .value();
    }

    public Result test(long worldSeed, int minChunk, int maxChunk) {
        RandomState randomState = pipeline.randomState(worldSeed);
        BiomeManager biomeManager = pipeline.biomeManagerFor(worldSeed, randomState);
        WorldgenRandom random = new WorldgenRandom(new XoroshiroRandomSource(0L));
        Map<Long, ProtoChunk> chunks = new HashMap<>();
        int rarityHits = 0;
        int biomeHits = 0;

        for (int chunkZ = minChunk; chunkZ <= maxChunk; chunkZ++) {
            for (int chunkX = minChunk; chunkX <= maxChunk; chunkX++) {
                long decorationSeed = random.setDecorationSeed(
                        worldSeed, chunkX << 4, chunkZ << 4);
                random.setFeatureSeed(
                        decorationSeed, SURFACE_LAKE_INDEX, LAKES_STEP);
                if (random.nextFloat() >= 1.0F / 200.0F) {
                    continue;
                }
                rarityHits++;

                int originX = (chunkX << 4) + random.nextInt(16);
                int originZ = (chunkZ << 4) + random.nextInt(16);
                ProtoChunk originChunk = chunk(
                        worldSeed, randomState, chunks, chunkX, chunkZ);
                int originY = originChunk.getHeight(
                        Heightmap.Types.WORLD_SURFACE_WG,
                        originX,
                        originZ) + 1;
                BlockPos origin = new BlockPos(originX, originY, originZ);
                Holder<Biome> biome = biomeManager.getBiome(origin);
                if (!pipeline.generator().getBiomeGenerationSettings(biome)
                        .hasFeature(surfaceLake)) {
                    continue;
                }
                biomeHits++;

                if (lakeFits(
                        worldSeed,
                        randomState,
                        chunks,
                        originX,
                        originY,
                        originZ,
                        random)) {
                    return new Result(
                            true,
                            rarityHits,
                            biomeHits,
                            chunks.size(),
                            origin);
                }
            }
        }
        return new Result(false, rarityHits, biomeHits, chunks.size(), null);
    }

    private boolean lakeFits(
            long worldSeed,
            RandomState randomState,
            Map<Long, ProtoChunk> chunks,
            int originX,
            int originY,
            int originZ,
            RandomSource random) {
        if (originY <= MIN_Y + 4) {
            return false;
        }
        boolean[] lake = createLakeShape(random);
        int baseX = originX - 8;
        int baseY = originY - 4;
        int baseZ = originZ - 8;
        BlockState lava = Blocks.LAVA.defaultBlockState();
        BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();

        for (int x = 0; x < 16; x++) {
            for (int z = 0; z < 16; z++) {
                for (int y = 0; y < 8; y++) {
                    if (!isBoundary(lake, x, z, y)) {
                        continue;
                    }
                    int blockX = baseX + x;
                    int blockY = baseY + y;
                    int blockZ = baseZ + z;
                    ProtoChunk chunk = chunk(
                            worldSeed,
                            randomState,
                            chunks,
                            Math.floorDiv(blockX, 16),
                            Math.floorDiv(blockZ, 16));
                    BlockState state = chunk.getBlockState(
                            pos.set(blockX, blockY, blockZ));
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

    private ProtoChunk chunk(
            long worldSeed,
            RandomState randomState,
            Map<Long, ProtoChunk> chunks,
            int chunkX,
            int chunkZ) {
        long key = ChunkPos.pack(chunkX, chunkZ);
        return chunks.computeIfAbsent(
                key,
                ignored -> pipeline.generate(
                        worldSeed, randomState, chunkX, chunkZ));
    }

    private static boolean[] createLakeShape(RandomSource random) {
        boolean[] lake = new boolean[16 * 16 * 8];
        int blobs = random.nextInt(4) + 4;
        for (int blob = 0; blob < blobs; blob++) {
            double sizeX = random.nextDouble() * 6.0 + 3.0;
            double sizeY = random.nextDouble() * 4.0 + 2.0;
            double sizeZ = random.nextDouble() * 6.0 + 3.0;
            double centerX = random.nextDouble()
                    * (16.0 - sizeX - 2.0) + 1.0 + sizeX / 2.0;
            double centerY = random.nextDouble()
                    * (8.0 - sizeY - 4.0) + 2.0 + sizeY / 2.0;
            double centerZ = random.nextDouble()
                    * (16.0 - sizeZ - 2.0) + 1.0 + sizeZ / 2.0;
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

    private static int index(int x, int z, int y) {
        return (x * 16 + z) * 8 + y;
    }

    public record Result(
            boolean matches,
            int rarityHits,
            int biomeHits,
            int generatedChunks,
            BlockPos origin) {}

    public static void main(String[] args) throws Exception {
        long firstSeed = args.length > 0 ? Long.parseLong(args[0]) : 51L;
        int count = args.length > 1 ? Integer.parseInt(args[1]) : 1;
        int minChunk = args.length > 2 ? Integer.parseInt(args[2]) : -4;
        int maxChunk = args.length > 3 ? Integer.parseInt(args[3]) : 3;
        try (LocalChunkPipeline pipeline = new LocalChunkPipeline()) {
            LocalLakeVerifier verifier = new LocalLakeVerifier(pipeline);
            long started = System.nanoTime();
            int matches = 0;
            for (int i = 0; i < count; i++) {
                long seed = firstSeed + i;
                Result result = verifier.test(seed, minChunk, maxChunk);
                if (result.matches()) {
                    matches++;
                    System.out.printf("seed=%d %s%n", seed, result);
                }
            }
            double seconds = (System.nanoTime() - started) / 1_000_000_000.0;
            System.err.printf(
                    "tested=%d matches=%d seconds=%.3f rate=%.2f seeds/s%n",
                    count,
                    matches,
                    seconds,
                    count / seconds);
        }
    }
}

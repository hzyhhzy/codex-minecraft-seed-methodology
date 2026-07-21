package mcseed;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;

import mcseed.ice.IceSpikeSeedFilter.Hit;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.tags.BlockTags;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.biome.BiomeManager;
import net.minecraft.world.level.biome.Biomes;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.ProtoChunk;
import net.minecraft.world.level.levelgen.RandomState;
import net.minecraft.world.level.levelgen.WorldgenRandom;
import net.minecraft.world.level.levelgen.XoroshiroRandomSource;
import net.minecraft.world.level.levelgen.placement.PlacedFeature;

/**
 * High-fidelity verifier for one candidate origin chunk.
 *
 * <p>It generates real vanilla BIOMES/NOISE/SURFACE/CARVERS chunks lazily and
 * then executes the three ice-spike attempts in order on those blocks. It omits
 * structures and earlier placed features, so a full saved-world check remains
 * the last resort for pathological cases.</p>
 */
public final class LocalChunkSpikeVerifier {
    private static final int WORLD_MIN_Y = -64;
    private static final int WORLD_MAX_Y = 319;

    private final LocalChunkPipeline pipeline;
    private final long seed;
    private final boolean includeCarvers;
    private final RandomState randomState;
    private final BiomeManager biomeManager;
    private final PlacedFeature iceSpike;
    private final Map<Long, ProtoChunk> chunks = new HashMap<>();
    private final Map<Long, List<Hit>> decoratedSourceHits = new HashMap<>();

    LocalChunkSpikeVerifier(LocalChunkPipeline pipeline, long seed) {
        this(pipeline, seed, false);
    }

    LocalChunkSpikeVerifier(
            LocalChunkPipeline pipeline, long seed, boolean includeCarvers) {
        this.pipeline = pipeline;
        this.seed = seed;
        this.includeCarvers = includeCarvers;
        randomState = pipeline.randomState(seed);
        biomeManager = pipeline.biomeManagerFor(seed, randomState);
        iceSpike = pipeline.registries().lookupOrThrow(Registries.PLACED_FEATURE)
                .getOrThrow(ResourceKey.create(
                        Registries.PLACED_FEATURE,
                        Identifier.withDefaultNamespace("ice_spike")))
                .value();
    }

    Optional<Hit> verifyChunk(
            int chunkX, int chunkZ, int centerX, int centerZ,
            int radius, int minimumHeight) {
        Hit bestHit = null;
        for (Hit hit : decorateSourceChunk(chunkX, chunkZ)) {
            if (hit.height() >= minimumHeight
                    && Math.abs(hit.x() - centerX) <= radius
                    && Math.abs(hit.z() - centerZ) <= radius
                    && (bestHit == null || hit.height() > bestHit.height())) {
                bestHit = hit;
            }
        }
        return Optional.ofNullable(bestHit);
    }

    /**
     * Verifies candidate source chunks after replaying their direct predecessor
     * source chunks on one shared terrain image.
     *
     * <p>Fresh worlds schedule FEATURES roughly from the loading anchor outwards.
     * The exact order can depend on ticket insertion, so this deliberately states
     * its model: Chebyshev distance from the supplied anchor, then chunk X and Z.
     * For each candidate only sources in its direct 3x3 neighborhood that sort
     * before it are replayed, plus the candidate itself. Multiple candidates use
     * the union of those predecessor sets, while results retain candidate input
     * order. This captures direct cross-source writes without paying for later
     * neighbors; it does not compute a transitive predecessor closure.
     *
     * A complete saved-world check remains the final authority for a reported
     * candidate.</p>
     */
    List<Hit> verifyChunksOrdered(
            List<ChunkPos> candidates,
            int loadAnchorChunkX,
            int loadAnchorChunkZ,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight) {
        if (candidates.isEmpty()) {
            return List.of();
        }

        Comparator<ChunkPos> sourceOrder = Comparator
                .comparingInt((ChunkPos pos) -> Math.max(
                        Math.abs(pos.x() - loadAnchorChunkX),
                        Math.abs(pos.z() - loadAnchorChunkZ)))
                .thenComparingInt(ChunkPos::x)
                .thenComparingInt(ChunkPos::z);
        Map<Long, ChunkPos> candidateByKey = new HashMap<>();
        Map<Long, ChunkPos> replayByKey = new HashMap<>();
        for (ChunkPos candidate : candidates) {
            candidateByKey.put(chunkKey(candidate.x(), candidate.z()), candidate);
            for (int dz = -1; dz <= 1; dz++) {
                for (int dx = -1; dx <= 1; dx++) {
                    ChunkPos source = new ChunkPos(
                            candidate.x() + dx, candidate.z() + dz);
                    if (source.equals(candidate)
                            || sourceOrder.compare(source, candidate) < 0) {
                        replayByKey.put(
                                chunkKey(source.x(), source.z()), source);
                    }
                }
            }
        }

        List<ChunkPos> replayOrder = new ArrayList<>(replayByKey.values());
        replayOrder.sort(sourceOrder);
        for (ChunkPos source : replayOrder) {
            decorateSourceChunk(source.x(), source.z());
        }

        List<Hit> result = new ArrayList<>();
        Set<Long> emitted = new HashSet<>();
        for (ChunkPos candidate : candidates) {
            long key = chunkKey(candidate.x(), candidate.z());
            if (!candidateByKey.containsKey(key) || !emitted.add(key)) {
                continue;
            }
            verifyChunk(
                    candidate.x(), candidate.z(), centerX, centerZ,
                    radius, minimumHeight).ifPresent(result::add);
        }
        return result;
    }

    Optional<Hit> verifyChunkOrdered(
            int chunkX,
            int chunkZ,
            int loadAnchorChunkX,
            int loadAnchorChunkZ,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight) {
        List<Hit> hits = verifyChunksOrdered(
                List.of(new ChunkPos(chunkX, chunkZ)),
                loadAnchorChunkX, loadAnchorChunkZ,
                centerX, centerZ, radius, minimumHeight);
        return hits.isEmpty() ? Optional.empty() : Optional.of(hits.getFirst());
    }

    private List<Hit> decorateSourceChunk(int chunkX, int chunkZ) {
        long sourceKey = chunkKey(chunkX, chunkZ);
        List<Hit> cached = decoratedSourceHits.get(sourceKey);
        if (cached != null) {
            return cached;
        }

        List<Hit> sourceHits = new ArrayList<>();
        decoratedSourceHits.put(sourceKey, sourceHits);
        chunk(chunkX, chunkZ);
        WorldgenRandom random = new WorldgenRandom(new XoroshiroRandomSource(0L));
        long decorationSeed = random.setDecorationSeed(
                seed, chunkX << 4, chunkZ << 4);
        random.setFeatureSeed(decorationSeed, 0, 4);

        for (int attempt = 1; attempt <= 3; attempt++) {
            int x = (chunkX << 4) + random.nextInt(16);
            int z = (chunkZ << 4) + random.nextInt(16);
            int placementY = motionBlockingHeight(x, z);
            // BiomeFilter calls WorldGenLevel.getBiome(), which goes through
            // BiomeManager's seed-dependent quart-position perturbation.
            Holder<Biome> biome = biomeManager.getBiome(
                    new BlockPos(x, placementY, z));
            if (!pipeline.generator().getBiomeGenerationSettings(biome).hasFeature(iceSpike)) {
                continue;
            }

            int baseY = placementY;
            while (state(x, baseY, z).isAir() && baseY > WORLD_MIN_Y + 2) {
                baseY--;
            }
            if (!state(x, baseY, z).is(Blocks.SNOW_BLOCK)) {
                continue;
            }

            int lift = random.nextInt(4);
            int coneHeight = random.nextInt(4) + 7;
            int coneRadius = coneHeight / 4 + random.nextInt(2);
            int extra = 0;
            if (coneRadius > 1 && random.nextInt(60) == 0) {
                extra = 10 + random.nextInt(30);
            }
            int topY = Math.min(
                    WORLD_MAX_Y, baseY + lift + extra + coneHeight - 1);
            int height = topY - baseY + 1;
            sourceHits.add(new Hit(
                    seed, x, z, baseY, topY, height,
                    chunkX, chunkZ, attempt));
            simulate(random, x, baseY + lift + extra, z, coneHeight, coneRadius);
        }
        return sourceHits;
    }

    int chunksGenerated() {
        return chunks.size();
    }

    /** Successful attempts in source order; intended for deterministic diagnostics. */
    List<Hit> successfulAttempts(int chunkX, int chunkZ) {
        return List.copyOf(decorateSourceChunk(chunkX, chunkZ));
    }

    boolean coarseIceSpikesGate(int centerX, int centerZ, int radius) {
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

    Optional<Hit> verifyArea(
            int centerX, int centerZ, int radius, int minimumHeight) {
        if (!coarseIceSpikesGate(centerX, centerZ, radius)) {
            return Optional.empty();
        }
        int minChunkX = Math.floorDiv(centerX - radius, 16);
        int maxChunkX = Math.floorDiv(centerX + radius - 1, 16);
        int minChunkZ = Math.floorDiv(centerZ - radius, 16);
        int maxChunkZ = Math.floorDiv(centerZ + radius - 1, 16);
        List<ChunkPos> candidates = new ArrayList<>();
        for (int chunkZ = minChunkZ; chunkZ <= maxChunkZ; chunkZ++) {
            for (int chunkX = minChunkX; chunkX <= maxChunkX; chunkX++) {
                candidates.add(new ChunkPos(chunkX, chunkZ));
            }
        }
        List<Hit> hits = verifyChunksOrdered(
                candidates,
                Math.floorDiv(centerX, 16), Math.floorDiv(centerZ, 16),
                centerX, centerZ, radius, minimumHeight);
        Hit best = null;
        for (Hit hit : hits) {
            if (best == null || hit.height() > best.height()) {
                best = hit;
            }
        }
        return Optional.ofNullable(best);
    }

    private void simulate(
            WorldgenRandom random, int originX, int originY, int originZ,
            int height, int radius) {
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
                    replace(originX + dx, originY + dy, originZ + dz);
                    if (dy != 0 && extent > 1) {
                        replace(originX + dx, originY - dy, originZ + dz);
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
                    BlockState state = state(originX + dx, y, originZ + dz);
                    if (!state.isAir()
                            && !state.is(BlockTags.ICE_SPIKE_REPLACEABLE)
                            && !state.is(Blocks.PACKED_ICE)) {
                        break;
                    }
                    setPackedIce(originX + dx, y, originZ + dz);
                    y--;
                    if (--remaining <= 0) {
                        y -= random.nextInt(5) + 1;
                        remaining = random.nextInt(5);
                    }
                }
            }
        }
    }

    private void replace(int x, int y, int z) {
        BlockState state = state(x, y, z);
        if (state.isAir() || state.is(BlockTags.ICE_SPIKE_REPLACEABLE)) {
            setPackedIce(x, y, z);
        }
    }

    private int motionBlockingHeight(int x, int z) {
        // Exact Heightmap.Types.MOTION_BLOCKING predicate. Scanning rather
        // than caching also observes packed ice written by earlier attempts.
        for (int y = WORLD_MAX_Y; y >= WORLD_MIN_Y; y--) {
            BlockState block = state(x, y, z);
            if (block.blocksMotion() || !block.getFluidState().isEmpty()) {
                return y + 1;
            }
        }
        return WORLD_MIN_Y;
    }

    private BlockState state(int x, int y, int z) {
        if (y < WORLD_MIN_Y || y > WORLD_MAX_Y) {
            return Blocks.AIR.defaultBlockState();
        }
        return chunk(Math.floorDiv(x, 16), Math.floorDiv(z, 16))
                .getBlockState(new BlockPos(x, y, z));
    }

    private void setPackedIce(int x, int y, int z) {
        if (y < WORLD_MIN_Y || y > WORLD_MAX_Y) return;
        chunk(Math.floorDiv(x, 16), Math.floorDiv(z, 16)).setBlockState(
                new BlockPos(x, y, z), Blocks.PACKED_ICE.defaultBlockState(), 2);
    }

    private ProtoChunk chunk(int chunkX, int chunkZ) {
        long key = chunkKey(chunkX, chunkZ);
        return chunks.computeIfAbsent(key, ignored -> includeCarvers
                ? pipeline.generate(seed, randomState, chunkX, chunkZ)
                : pipeline.generateSurface(seed, randomState, chunkX, chunkZ));
    }

    private static long chunkKey(int chunkX, int chunkZ) {
        return ((long) chunkX << 32) ^ (chunkZ & 0xffffffffL);
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 3) {
            throw new IllegalArgumentException(
                    "usage: <seed> <candidateChunkX> <candidateChunkZ> "
                            + "[centerX centerZ radius minimumHeight "
                            + "[loadAnchorChunkX loadAnchorChunkZ]]");
        }
        long seed = Long.parseLong(args[0]);
        int chunkX = Integer.parseInt(args[1]);
        int chunkZ = Integer.parseInt(args[2]);
        int centerX = args.length > 3 ? Integer.parseInt(args[3]) : 0;
        int centerZ = args.length > 4 ? Integer.parseInt(args[4]) : 0;
        int radius = args.length > 5 ? Integer.parseInt(args[5]) : 32;
        int minimumHeight = args.length > 6 ? Integer.parseInt(args[6]) : 48;

        try (LocalChunkPipeline pipeline = new LocalChunkPipeline()) {
            long start = System.nanoTime();
            LocalChunkSpikeVerifier verifier =
                    new LocalChunkSpikeVerifier(pipeline, seed, true);
            Optional<Hit> hit;
            if (args.length > 8) {
                int loadAnchorChunkX = Integer.parseInt(args[7]);
                int loadAnchorChunkZ = Integer.parseInt(args[8]);
                hit = verifier.verifyChunkOrdered(
                        chunkX, chunkZ,
                        loadAnchorChunkX, loadAnchorChunkZ,
                        centerX, centerZ, radius, minimumHeight);
            } else {
                hit = verifier.verifyChunk(
                        chunkX, chunkZ,
                        centerX, centerZ, radius, minimumHeight);
            }
            double seconds = (System.nanoTime() - start) / 1e9;
            System.out.printf("verified=%s chunksGenerated=%d seconds=%.3f%n",
                    hit.map(Hit::toString).orElse("none"),
                    verifier.chunks.size(), seconds);
        }
    }
}

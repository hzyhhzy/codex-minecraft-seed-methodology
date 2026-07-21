package mcseed.standalone;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Minecraft Java 26.2 ice-spike RNG and direct-neighbor replay without any
 * Minecraft classes or data files on the runtime class path.
 *
 * <p>The caller promises that the queried area is an ice-spikes environment.
 * Natural terrain is deliberately represented by an injectable surface oracle;
 * the default is ordinary flat snow at Y=64. Consequently X/Z, attempt order,
 * nominal height and packed-ice interference are useful filter results, while
 * exact base/top Y still requires a real 26.2 terrain oracle.</p>
 */
public final class StandaloneIceSpikeFilter {
    public static final int DEFAULT_RADIUS = 32;
    public static final int DEFAULT_MINIMUM_HEIGHT = 48;
    private static final int FEATURE_STEP = 4;
    private static final int FEATURE_INDEX = 0;
    private static final int WORLD_MIN_Y = -64;
    private static final int WORLD_MAX_Y = 319;
    private static final int AREA_REPLAY_HALO = 1;

    /** Supplies natural blocks before ice-spike decoration. */
    public interface SurfaceOracle {
        int firstAirY(int x, int z);

        NaturalBlock naturalBlock(int x, int y, int z);
    }

    /** The only natural-block distinctions used by the spike feature. */
    public enum NaturalBlock {
        AIR,
        SNOW,
        REPLACEABLE,
        SOLID
    }

    /** Ordinary ice-spikes snow over three replaceable soil layers. */
    public static final class FlatSnowOracle implements SurfaceOracle {
        private final int snowY;

        public FlatSnowOracle(int snowY) {
            this.snowY = snowY;
        }

        @Override
        public int firstAirY(int x, int z) {
            return snowY + 1;
        }

        @Override
        public NaturalBlock naturalBlock(int x, int y, int z) {
            if (y > snowY) return NaturalBlock.AIR;
            if (y == snowY) return NaturalBlock.SNOW;
            if (y >= snowY - 3) return NaturalBlock.REPLACEABLE;
            return NaturalBlock.SOLID;
        }
    }

    public record SourceChunk(int x, int z) {}

    public record Hit(
            long seed,
            int x,
            int z,
            int modelBaseY,
            int modelTopY,
            int height,
            int chunkX,
            int chunkZ,
            int attempt) {
        public String compact() {
            return ("%d %d %d height=%d modelBaseY=%d modelTopY=%d "
                            + "chunk=(%d,%d) attempt=%d")
                    .formatted(seed, x, z, height, modelBaseY, modelTopY,
                            chunkX, chunkZ, attempt);
        }
    }

    /**
     * @param proposedSources in area mode, qualifying sources discovered by
     *     shared replay; in hinted mode, the deduplicated supplied hints
     */
    public record Result(
            List<SourceChunk> proposedSources,
            List<Hit> hits,
            int replayedSources) {}

    private final SurfaceOracle surface;

    public StandaloneIceSpikeFilter() {
        this(new FlatSnowOracle(64));
    }

    public StandaloneIceSpikeFilter(SurfaceOracle surface) {
        this.surface = surface;
    }

    /**
     * Finds candidates in a loose five-by-five source-chunk window. The origin
     * chunk is the default deterministic loading anchor because seed + query
     * coordinates alone do not encode the world's actual chunk-loading history.
     */
    public Result find(long seed, int centerX, int centerZ) {
        return findArea(
                seed, centerX, centerZ,
                DEFAULT_RADIUS, DEFAULT_MINIMUM_HEIGHT,
                0, 0);
    }

    /**
     * @param hintedSources optional area-specific RNG prior; when non-empty the
     *     hinted 3x3-neighborhood mode is used; otherwise the whole area and a
     *     one-source-chunk halo are replayed on shared terrain
     */
    public Result find(
            long seed,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight,
            int loadAnchorChunkX,
            int loadAnchorChunkZ,
            List<SourceChunk> hintedSources) {
        return hintedSources.isEmpty()
                ? findArea(
                        seed, centerX, centerZ, radius, minimumHeight,
                        loadAnchorChunkX, loadAnchorChunkZ)
                : findHinted(
                        seed, centerX, centerZ, radius, minimumHeight,
                        loadAnchorChunkX, loadAnchorChunkZ, hintedSources);
    }

    /**
     * Area mode: replays the complete source window plus a one-chunk halo in
     * anchor order on one shared sparse terrain image. For the default radius
     * this is a 5x5 focus window and a 7x7 replay window.
     */
    public Result findArea(
            long seed,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight,
            int loadAnchorChunkX,
            int loadAnchorChunkZ) {
        int centerChunkX = Math.floorDiv(centerX, 16);
        int centerChunkZ = Math.floorDiv(centerZ, 16);
        int chunkRadius = Math.max(1, (radius + 15) / 16);
        int replayRadius = chunkRadius + AREA_REPLAY_HALO;
        List<SourceChunk> replay = new ArrayList<>(
                (2 * replayRadius + 1) * (2 * replayRadius + 1));
        for (int dz = -replayRadius; dz <= replayRadius; dz++) {
            for (int dx = -replayRadius; dx <= replayRadius; dx++) {
                replay.add(new SourceChunk(
                        centerChunkX + dx, centerChunkZ + dz));
            }
        }
        return replayAndFilter(
                seed, centerX, centerZ, radius, minimumHeight,
                loadAnchorChunkX, loadAnchorChunkZ,
                List.of(), replay, true);
    }

    /**
     * Hinted mode: replays the union of each supplied source's direct 3x3
     * neighborhood. This is intended for a prior that already supplies source
     * chunks rather than just a boolean match.
     */
    public Result findHinted(
            long seed,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight,
            int loadAnchorChunkX,
            int loadAnchorChunkZ,
            List<SourceChunk> hintedSources) {
        List<SourceChunk> proposed = deduplicate(hintedSources);
        if (proposed.isEmpty()) {
            throw new IllegalArgumentException(
                    "hinted mode requires at least one source chunk");
        }

        Map<Long, SourceChunk> replayByKey = new HashMap<>();
        for (SourceChunk candidate : proposed) {
            for (int dz = -1; dz <= 1; dz++) {
                for (int dx = -1; dx <= 1; dx++) {
                    SourceChunk source = new SourceChunk(
                            candidate.x() + dx, candidate.z() + dz);
                    replayByKey.put(chunkKey(source.x(), source.z()), source);
                }
            }
        }
        List<SourceChunk> replay = new ArrayList<>(replayByKey.values());
        return replayAndFilter(
                seed, centerX, centerZ, radius, minimumHeight,
                loadAnchorChunkX, loadAnchorChunkZ,
                proposed, replay, false);
    }

    private Result replayAndFilter(
            long seed,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight,
            int loadAnchorChunkX,
            int loadAnchorChunkZ,
            List<SourceChunk> proposed,
            List<SourceChunk> replay,
            boolean discoverProposedSources) {
        replay.sort(sourceComparator(loadAnchorChunkX, loadAnchorChunkZ));

        SparseTerrain terrain = new SparseTerrain(surface);
        List<Hit> replayHits = new ArrayList<>();
        for (SourceChunk source : replay) {
            decorateSource(seed, source.x(), source.z(), terrain, replayHits);
        }

        Map<String, Hit> uniqueHits = new LinkedHashMap<>();
        for (Hit hit : replayHits) {
            if (hit.height() < minimumHeight
                    || Math.abs(hit.x() - centerX) > radius
                    || Math.abs(hit.z() - centerZ) > radius) {
                continue;
            }
            String key = hit.chunkX() + ":" + hit.chunkZ() + ":" + hit.attempt();
            uniqueHits.putIfAbsent(key, hit);
        }
        List<Hit> hits = new ArrayList<>(uniqueHits.values());
        hits.sort(Comparator.comparingInt(Hit::x)
                .thenComparingInt(Hit::z)
                .thenComparingInt(Hit::attempt));
        List<SourceChunk> reportedSources = discoverProposedSources
                ? sourcesFromHits(hits)
                : proposed;
        return new Result(
                List.copyOf(reportedSources), List.copyOf(hits), replay.size());
    }

    /** Isolated first pass: cheap proposal only, never the final decision. */
    public List<SourceChunk> proposeSources(
            long seed,
            int centerX,
            int centerZ,
            int radius,
            int minimumHeight) {
        int centerChunkX = Math.floorDiv(centerX, 16);
        int centerChunkZ = Math.floorDiv(centerZ, 16);
        int chunkRadius = Math.max(1, (radius + 15) / 16);
        List<SourceChunk> proposed = new ArrayList<>();
        for (int dz = -chunkRadius; dz <= chunkRadius; dz++) {
            for (int dx = -chunkRadius; dx <= chunkRadius; dx++) {
                int chunkX = centerChunkX + dx;
                int chunkZ = centerChunkZ + dz;
                SparseTerrain isolated = new SparseTerrain(surface);
                List<Hit> hits = new ArrayList<>(1);
                decorateSource(seed, chunkX, chunkZ, isolated, hits);
                boolean tallInWindow = false;
                for (Hit hit : hits) {
                    if (hit.height() >= minimumHeight
                            && Math.abs(hit.x() - centerX) <= radius
                            && Math.abs(hit.z() - centerZ) <= radius) {
                        tallInWindow = true;
                        break;
                    }
                }
                if (tallInWindow) {
                    proposed.add(new SourceChunk(chunkX, chunkZ));
                }
            }
        }
        return proposed;
    }

    /** Exposes the flat-oracle source trace for regression and upstream hints. */
    public List<Hit> simulateIsolatedSource(long seed, int chunkX, int chunkZ) {
        SparseTerrain isolated = new SparseTerrain(surface);
        List<Hit> hits = new ArrayList<>(3);
        decorateSource(seed, chunkX, chunkZ, isolated, hits);
        return List.copyOf(hits);
    }

    private void decorateSource(
            long seed,
            int chunkX,
            int chunkZ,
            SparseTerrain terrain,
            List<Hit> hits) {
        WorldgenXoroshiro random = new WorldgenXoroshiro(0L);
        long decorationSeed = random.setDecorationSeed(
                seed, chunkX << 4, chunkZ << 4);
        random.setFeatureSeed(decorationSeed, FEATURE_INDEX, FEATURE_STEP);

        for (int attempt = 1; attempt <= 3; attempt++) {
            int x = (chunkX << 4) + random.nextInt(16);
            int z = (chunkZ << 4) + random.nextInt(16);
            int baseY = terrain.firstAirY(x, z);
            while (terrain.block(x, baseY, z) == BlockKind.AIR
                    && baseY > WORLD_MIN_Y + 2) {
                baseY--;
            }
            if (terrain.block(x, baseY, z) != BlockKind.SNOW) {
                continue;
            }

            int lift = random.nextInt(4);
            int coneHeight = random.nextInt(4) + 7;
            int coneRadius = coneHeight / 4 + random.nextInt(2);
            int extra = 0;
            if (coneRadius > 1 && random.nextInt(60) == 0) {
                extra = 10 + random.nextInt(30);
            }
            int modelTopY = Math.min(
                    WORLD_MAX_Y, baseY + lift + extra + coneHeight - 1);
            int height = modelTopY - baseY + 1;
            hits.add(new Hit(
                    seed, x, z, baseY, modelTopY, height,
                    chunkX, chunkZ, attempt));
            simulate(
                    terrain, random,
                    x, baseY + lift + extra, z,
                    coneHeight, coneRadius);
        }
    }

    private static void simulate(
            SparseTerrain terrain,
            WorldgenXoroshiro random,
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
                    BlockKind kind = terrain.block(originX + dx, y, originZ + dz);
                    if (kind != BlockKind.AIR
                            && kind != BlockKind.REPLACEABLE
                            && kind != BlockKind.PACKED_ICE) {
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
            SparseTerrain terrain, int x, int y, int z) {
        BlockKind kind = terrain.block(x, y, z);
        if (kind == BlockKind.AIR || kind == BlockKind.REPLACEABLE) {
            terrain.setPackedIce(x, y, z);
        }
    }

    private static Comparator<SourceChunk> sourceComparator(
            int anchorChunkX, int anchorChunkZ) {
        return Comparator
                .comparingInt((SourceChunk source) -> Math.max(
                        Math.abs(source.x() - anchorChunkX),
                        Math.abs(source.z() - anchorChunkZ)))
                .thenComparingInt(SourceChunk::x)
                .thenComparingInt(SourceChunk::z);
    }

    private static List<SourceChunk> deduplicate(List<SourceChunk> sources) {
        Map<Long, SourceChunk> unique = new LinkedHashMap<>();
        for (SourceChunk source : sources) {
            unique.put(chunkKey(source.x(), source.z()), source);
        }
        return List.copyOf(unique.values());
    }

    private static List<SourceChunk> sourcesFromHits(List<Hit> hits) {
        Map<Long, SourceChunk> unique = new LinkedHashMap<>();
        for (Hit hit : hits) {
            SourceChunk source = new SourceChunk(hit.chunkX(), hit.chunkZ());
            unique.put(chunkKey(source.x(), source.z()), source);
        }
        return List.copyOf(unique.values());
    }

    private enum BlockKind {
        AIR,
        SNOW,
        REPLACEABLE,
        SOLID,
        PACKED_ICE
    }

    private static final class SparseTerrain {
        private final SurfaceOracle surface;
        private final Set<Long> packedIce = new HashSet<>();
        private final Map<Long, Integer> writtenTops = new HashMap<>();

        private SparseTerrain(SurfaceOracle surface) {
            this.surface = surface;
        }

        int firstAirY(int x, int z) {
            int natural = surface.firstAirY(x, z);
            Integer written = writtenTops.get(columnKey(x, z));
            return written == null ? natural : Math.max(natural, written + 1);
        }

        BlockKind block(int x, int y, int z) {
            if (packedIce.contains(blockKey(x, y, z))) {
                return BlockKind.PACKED_ICE;
            }
            return switch (surface.naturalBlock(x, y, z)) {
                case AIR -> BlockKind.AIR;
                case SNOW -> BlockKind.SNOW;
                case REPLACEABLE -> BlockKind.REPLACEABLE;
                case SOLID -> BlockKind.SOLID;
            };
        }

        void setPackedIce(int x, int y, int z) {
            if (y < WORLD_MIN_Y || y > WORLD_MAX_Y) return;
            packedIce.add(blockKey(x, y, z));
            writtenTops.merge(columnKey(x, z), y, Math::max);
        }
    }

    /** WorldgenRandom backed by the 26.2 Xoroshiro128++ source. */
    public static final class WorldgenXoroshiro {
        private static final long SILVER_RATIO_64 = 7640891576956012809L;
        private static final long GOLDEN_RATIO_64 = -7046029254386353131L;
        private long seedLo;
        private long seedHi;

        public WorldgenXoroshiro(long seed) {
            setSeed(seed);
        }

        public void setSeed(long seed) {
            long unmixedLo = seed ^ SILVER_RATIO_64;
            long unmixedHi = unmixedLo + GOLDEN_RATIO_64;
            seedLo = mixStafford13(unmixedLo);
            seedHi = mixStafford13(unmixedHi);
            if ((seedLo | seedHi) == 0L) {
                seedLo = GOLDEN_RATIO_64;
                seedHi = SILVER_RATIO_64;
            }
        }

        public long setDecorationSeed(long worldSeed, int blockX, int blockZ) {
            setSeed(worldSeed);
            long xMultiplier = nextLong() | 1L;
            long zMultiplier = nextLong() | 1L;
            long decorationSeed =
                    (long) blockX * xMultiplier
                            + (long) blockZ * zMultiplier
                            ^ worldSeed;
            setSeed(decorationSeed);
            return decorationSeed;
        }

        public void setFeatureSeed(long decorationSeed, int featureIndex, int step) {
            setSeed(decorationSeed + featureIndex + 10000L * step);
        }

        public int nextInt(int bound) {
            if (bound <= 0) {
                throw new IllegalArgumentException("bound must be positive");
            }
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

        public float nextFloat() {
            return nextBits(24) * 5.9604645E-8F;
        }

        private long nextLong() {
            int high = nextBits(32);
            int low = nextBits(32);
            return ((long) high << 32) + low;
        }

        private int nextBits(int bits) {
            return (int) (nextRawLong() >>> (64 - bits));
        }

        private long nextRawLong() {
            long lo = seedLo;
            long hi = seedHi;
            long result = Long.rotateLeft(lo + hi, 17) + lo;
            hi ^= lo;
            seedLo = Long.rotateLeft(lo, 49) ^ hi ^ (hi << 21);
            seedHi = Long.rotateLeft(hi, 28);
            return result;
        }

        private static long mixStafford13(long value) {
            value = (value ^ (value >>> 30)) * -4658895280553007687L;
            value = (value ^ (value >>> 27)) * -7723592293110705685L;
            return value ^ (value >>> 31);
        }
    }

    private static long chunkKey(int x, int z) {
        return ((long) x << 32) ^ (z & 0xffffffffL);
    }

    private static long columnKey(int x, int z) {
        return ((long) x << 32) ^ (z & 0xffffffffL);
    }

    private static long blockKey(int x, int y, int z) {
        return ((long) (x & 0x3ffffff) << 38)
                | ((long) (z & 0x3ffffff) << 12)
                | (y & 0xfffL);
    }
}

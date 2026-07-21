package mcseed;

import net.minecraft.world.level.levelgen.WorldgenRandom;
import net.minecraft.world.level.levelgen.XoroshiroRandomSource;

/** Measures only the exact 26.2 placement-RNG stage, without terrain generation. */
public final class RngPrefilterBenchmark {
    private RngPrefilterBenchmark() {}

    public static void main(String[] args) {
        long firstSeed = args.length == 0 ? 0L : Long.parseLong(args[0]);
        int count = args.length < 2 ? 1_000_000 : Integer.parseInt(args[1]);
        long candidates = 0;

        long started = System.nanoTime();
        for (int i = 0; i < count; i++) {
            long seed = firstSeed + i;
            WorldgenRandom random = new WorldgenRandom(new XoroshiroRandomSource(0L));
            for (int chunkZ = -4; chunkZ <= 3; chunkZ++) {
                for (int chunkX = -4; chunkX <= 3; chunkX++) {
                    long decorationSeed = random.setDecorationSeed(
                            seed, chunkX << 4, chunkZ << 4);
                    random.setFeatureSeed(decorationSeed, 1, 1);
                    if (random.nextFloat() < 1.0F / 200.0F) {
                        candidates++;
                    }
                }
            }
        }
        double seconds = (System.nanoTime() - started) / 1_000_000_000.0;
        System.out.printf(
                "tested=%d candidates=%d seconds=%.3f rate=%.1f seeds/s%n",
                count, candidates, seconds, count / seconds);
    }
}

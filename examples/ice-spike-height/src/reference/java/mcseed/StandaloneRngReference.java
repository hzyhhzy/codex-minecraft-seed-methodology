package mcseed;

import mcseed.standalone.StandaloneIceSpikeFilter.WorldgenXoroshiro;
import net.minecraft.world.level.levelgen.WorldgenRandom;
import net.minecraft.world.level.levelgen.XoroshiroRandomSource;

/** Confirms the no-JAR decoration RNG against the official 26.2 classes. */
public final class StandaloneRngReference {
    private StandaloneRngReference() {}

    public static void main(String[] args) {
        check(3829L, -6, -3);
        check(3829L, -5, -3);
        check(98765432158571307L, 741625, -977229);
        check(Long.MIN_VALUE, 1_234_567, -765_432);
        System.out.println("STANDALONE_RNG_REFERENCE_OK");
    }

    private static void check(long seed, int chunkX, int chunkZ) {
        WorldgenRandom official =
                new WorldgenRandom(new XoroshiroRandomSource(0L));
        WorldgenXoroshiro standalone = new WorldgenXoroshiro(0L);
        long officialDecoration = official.setDecorationSeed(
                seed, chunkX << 4, chunkZ << 4);
        long standaloneDecoration = standalone.setDecorationSeed(
                seed, chunkX << 4, chunkZ << 4);
        requireEqual(officialDecoration, standaloneDecoration, "decoration seed");
        official.setFeatureSeed(officialDecoration, 0, 4);
        standalone.setFeatureSeed(standaloneDecoration, 0, 4);

        int[] bounds = {16, 16, 4, 4, 2, 60, 30, 5, 5, 3, 17, 64};
        for (int round = 0; round < 32; round++) {
            for (int bound : bounds) {
                requireEqual(
                        official.nextInt(bound), standalone.nextInt(bound),
                        "nextInt(" + bound + ") round=" + round);
            }
            requireEqual(
                    Float.floatToRawIntBits(official.nextFloat()),
                    Float.floatToRawIntBits(standalone.nextFloat()),
                    "nextFloat round=" + round);
        }
    }

    private static void requireEqual(long expected, long actual, String label) {
        if (expected != actual) {
            throw new AssertionError(
                    label + " expected=" + expected + " actual=" + actual);
        }
    }
}

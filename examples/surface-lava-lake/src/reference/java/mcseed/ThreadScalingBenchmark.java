package mcseed;

import java.util.Arrays;
import java.util.List;

/**
 * Same-JVM scaling benchmark for the fast candidate filter.
 *
 * <p>It warms the shared filter first, scans exactly the same seed interval at
 * every thread count, verifies the full ordered result list, and reports the
 * median of three differently ordered rounds.</p>
 */
public final class ThreadScalingBenchmark {
    private static final int[] THREAD_COUNTS = {1, 2, 4, 8, 16};
    private static final int[][] ROUND_ORDERS = {
        {1, 2, 4, 8, 16},
        {16, 8, 4, 2, 1},
        {4, 16, 2, 8, 1}
    };

    private ThreadScalingBenchmark() {}

    public static void main(String[] args) {
        int count = args.length == 0 ? 3_000 : Integer.parseInt(args[0]);
        int warmupCount = args.length < 2 ? 1_000 : Integer.parseInt(args[1]);
        if (count <= 0 || warmupCount <= 0) {
            throw new IllegalArgumentException("counts must be positive");
        }

        LavaSeedFilter filter = new LavaSeedFilter();
        System.err.printf("warming up: seeds=%d threads=16%n", warmupCount);
        LavaSeedFilter.scanRange(filter, 1_000_000L, warmupCount, 16);
        LavaSeedFilter.scanRange(filter, 2_000_000L, warmupCount, 1);

        double[][] rates = new double[THREAD_COUNTS.length][ROUND_ORDERS.length];
        List<Long> expected = null;
        for (int round = 0; round < ROUND_ORDERS.length; round++) {
            for (int threads : ROUND_ORDERS[round]) {
                System.gc();
                long started = System.nanoTime();
                List<Long> matches = LavaSeedFilter.scanRange(
                        filter, 0L, count, threads);
                double seconds = (System.nanoTime() - started) / 1_000_000_000.0;

                if (expected == null) {
                    expected = List.copyOf(matches);
                } else if (!matches.equals(expected)) {
                    throw new AssertionError(
                            "result mismatch at threads=" + threads
                            + ": expected=" + expected.size()
                            + " actual=" + matches.size());
                }

                double rate = count / seconds;
                rates[indexOf(threads)][round] = rate;
                System.out.printf(
                        "round=%d threads=%d matches=%d seconds=%.3f rate=%.1f%n",
                        round + 1, threads, matches.size(), seconds, rate);
            }
        }

        double singleThreadRate = median(rates[0]);
        System.out.println("summary:");
        for (int i = 0; i < THREAD_COUNTS.length; i++) {
            int threads = THREAD_COUNTS[i];
            double rate = median(rates[i]);
            double speedup = rate / singleThreadRate;
            System.out.printf(
                    "threads=%d median_rate=%.1f speedup=%.2fx efficiency=%.1f%%%n",
                    threads, rate, speedup, speedup / threads * 100.0);
        }
    }

    private static int indexOf(int threads) {
        for (int i = 0; i < THREAD_COUNTS.length; i++) {
            if (THREAD_COUNTS[i] == threads) {
                return i;
            }
        }
        throw new IllegalArgumentException("unsupported thread count: " + threads);
    }

    private static double median(double[] values) {
        double[] sorted = values.clone();
        Arrays.sort(sorted);
        return sorted[sorted.length / 2];
    }
}

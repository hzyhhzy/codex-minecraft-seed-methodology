package mcseed.standalone;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.StringTokenizer;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import mcseed.standalone.StandaloneIceSpikeFilter.Hit;
import mcseed.standalone.StandaloneIceSpikeFilter.Result;
import mcseed.standalone.StandaloneIceSpikeFilter.SourceChunk;

/** Batch CLI for rows of: seed centerX centerZ [candidateChunkX candidateChunkZ]... */
public final class KnownAreaBatch {
    private record Input(
            int row,
            long seed,
            int centerX,
            int centerZ,
            List<SourceChunk> hints) {}

    private record RowResult(Input input, Result result, long nanos) {}

    private KnownAreaBatch() {}

    public static void main(String[] args) throws Exception {
        String inputPath = "-";
        String prior = "biome";
        String anchor = "center";
        int threads = Math.max(1, Runtime.getRuntime().availableProcessors());
        int radius = StandaloneIceSpikeFilter.DEFAULT_RADIUS;
        int minimumHeight = StandaloneIceSpikeFilter.DEFAULT_MINIMUM_HEIGHT;
        boolean emitMisses = false;
        for (String arg : args) {
            if (arg.startsWith("--input=")) {
                inputPath = arg.substring("--input=".length());
            } else if (arg.startsWith("--prior=")) {
                prior = arg.substring("--prior=".length()).toLowerCase(Locale.ROOT);
            } else if (arg.startsWith("--threads=")) {
                threads = Integer.parseInt(arg.substring("--threads=".length()));
            } else if (arg.startsWith("--radius=")) {
                radius = Integer.parseInt(arg.substring("--radius=".length()));
            } else if (arg.startsWith("--min-height=")) {
                minimumHeight = Integer.parseInt(
                        arg.substring("--min-height=".length()));
            } else if (arg.startsWith("--anchor=")) {
                anchor = arg.substring("--anchor=".length()).toLowerCase(Locale.ROOT);
            } else if (arg.equals("--emit-misses")) {
                emitMisses = true;
            } else if (arg.equals("--help")) {
                usage();
                return;
            } else {
                throw new IllegalArgumentException("unknown option: " + arg);
            }
        }
        if (!prior.equals("biome") && !prior.equals("rng")) {
            throw new IllegalArgumentException("--prior must be biome or rng");
        }
        if (!anchor.equals("origin") && !anchor.equals("center")) {
            throw new IllegalArgumentException("--anchor must be origin or center");
        }
        if (threads <= 0 || radius <= 0 || minimumHeight <= 0) {
            throw new IllegalArgumentException(
                    "threads, radius and minimum height must be positive");
        }

        long processStart = System.nanoTime();
        List<Input> inputs = readInputs(inputPath);
        long afterRead = System.nanoTime();
        StandaloneIceSpikeFilter filter = new StandaloneIceSpikeFilter();
        ExecutorService pool = Executors.newFixedThreadPool(
                Math.min(threads, Math.max(1, inputs.size())));
        List<Future<RowResult>> futures = new ArrayList<>(inputs.size());
        final String configuredPrior = prior;
        final String configuredAnchor = anchor;
        final int configuredRadius = radius;
        final int configuredMinimumHeight = minimumHeight;
        for (Input input : inputs) {
            futures.add(pool.submit(() -> {
                int anchorChunkX = configuredAnchor.equals("center")
                        ? Math.floorDiv(input.centerX(), 16) : 0;
                int anchorChunkZ = configuredAnchor.equals("center")
                        ? Math.floorDiv(input.centerZ(), 16) : 0;
                // A boolean RNG prior without source metadata still has to locate
                // the source; pairs appended to the row make this path O(1).
                List<SourceChunk> hints = configuredPrior.equals("rng")
                        ? input.hints() : List.of();
                long started = System.nanoTime();
                Result result = filter.find(
                        input.seed(), input.centerX(), input.centerZ(),
                        configuredRadius, configuredMinimumHeight,
                        anchorChunkX, anchorChunkZ, hints);
                return new RowResult(input, result, System.nanoTime() - started);
            }));
        }
        pool.shutdown();

        int hitRows = 0;
        int totalHits = 0;
        int proposedSources = 0;
        int replayedSources = 0;
        long summedRowNanos = 0;
        for (Future<RowResult> future : futures) {
            RowResult row = future.get();
            Input input = row.input();
            Result result = row.result();
            summedRowNanos += row.nanos();
            proposedSources += result.proposedSources().size();
            replayedSources += result.replayedSources();
            if (result.hits().isEmpty()) {
                if (emitMisses) {
                    System.out.printf(
                            "NO_HIT row=%d seed=%d center=(%d,%d) "
                                    + "proposed=%d replayed=%d%n",
                            input.row(), input.seed(), input.centerX(), input.centerZ(),
                            result.proposedSources().size(), result.replayedSources());
                }
                continue;
            }
            hitRows++;
            for (Hit hit : result.hits()) {
                totalHits++;
                System.out.printf(
                        "HIT row=%d seed=%d center=(%d,%d) "
                                + "spike=(%d,%d) height=%d "
                                + "modelBaseY=%d modelTopY=%d "
                                + "source=(%d,%d) attempt=%d%n",
                        input.row(), input.seed(), input.centerX(), input.centerZ(),
                        hit.x(), hit.z(), hit.height(),
                        hit.modelBaseY(), hit.modelTopY(),
                        hit.chunkX(), hit.chunkZ(), hit.attempt());
            }
        }
        long finished = System.nanoTime();
        double scanSeconds = (finished - afterRead) / 1.0e9;
        System.err.printf(
                "rows=%d hitRows=%d hits=%d proposedSources=%d "
                        + "replayedSources=%d prior=%s anchor=%s "
                        + "radius=%d minHeight=%d threads=%d "
                        + "read=%.3fms scan=%.3fms total=%.3fms "
                        + "wallMs/row=%.6f meanWorkerMs/row=%.6f rows/s=%.1f%n",
                inputs.size(), hitRows, totalHits, proposedSources,
                replayedSources, prior, anchor, radius, minimumHeight, threads,
                (afterRead - processStart) / 1.0e6,
                scanSeconds * 1000.0,
                (finished - processStart) / 1.0e6,
                inputs.isEmpty() ? 0.0 : scanSeconds * 1000.0 / inputs.size(),
                inputs.isEmpty() ? 0.0 : summedRowNanos / 1.0e6 / inputs.size(),
                inputs.isEmpty() ? 0.0 : inputs.size() / scanSeconds);
    }

    private static List<Input> readInputs(String inputPath) throws IOException {
        try (BufferedReader reader = inputPath.equals("-")
                ? new BufferedReader(new InputStreamReader(
                        System.in, StandardCharsets.UTF_8))
                : Files.newBufferedReader(Path.of(inputPath), StandardCharsets.UTF_8)) {
            List<Input> result = new ArrayList<>();
            String line;
            int physicalLine = 0;
            while ((line = reader.readLine()) != null) {
                physicalLine++;
                String trimmed = line.strip();
                if (trimmed.isEmpty() || trimmed.startsWith("#")) continue;
                int comment = trimmed.indexOf('#');
                if (comment >= 0) trimmed = trimmed.substring(0, comment).strip();
                StringTokenizer tokens = new StringTokenizer(trimmed);
                List<String> fields = new ArrayList<>();
                while (tokens.hasMoreTokens()) fields.add(tokens.nextToken());
                if (fields.size() < 3 || (fields.size() - 3) % 2 != 0) {
                    throw new IllegalArgumentException(
                            "line " + physicalLine
                                    + ": expected seed x z followed by chunk pairs");
                }
                long seed = Long.parseLong(fields.get(0));
                int centerX = Integer.parseInt(fields.get(1));
                int centerZ = Integer.parseInt(fields.get(2));
                List<SourceChunk> hints = new ArrayList<>();
                for (int i = 3; i < fields.size(); i += 2) {
                    hints.add(new SourceChunk(
                            Integer.parseInt(fields.get(i)),
                            Integer.parseInt(fields.get(i + 1))));
                }
                result.add(new Input(
                        result.size() + 1, seed, centerX, centerZ,
                        List.copyOf(hints)));
            }
            return result;
        }
    }

    private static void usage() {
        System.out.println(
                "KnownAreaBatch --input=<file|-> --prior=<biome|rng> "
                        + "[--threads=16] [--radius=32] [--min-height=48] "
                        + "[--anchor=origin|center] [--emit-misses]\n"
                        + "rows: seed centerX centerZ "
                        + "[candidateChunkX candidateChunkZ]...");
    }
}

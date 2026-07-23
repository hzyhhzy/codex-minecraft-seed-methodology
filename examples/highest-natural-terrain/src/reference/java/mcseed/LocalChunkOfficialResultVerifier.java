package mcseed;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.stream.Stream;

import mcseed.ice.IceSpikeSeedFilter.Hit;

/**
 * High-fidelity terminal verification for every official preliminary CSV row
 * in one campaign result directory.
 */
public final class LocalChunkOfficialResultVerifier {
    private LocalChunkOfficialResultVerifier() {}

    private record Candidate(
            long seed,
            int sourceChunkX,
            int sourceChunkZ,
            int attempt,
            int featureX,
            int featureZ,
            int expectedBaseY,
            int expectedTopY,
            Path sourceFile) {}

    private static Map<String, Integer> header(String line) {
        String[] fields = line.split(",", -1);
        Map<String, Integer> result = new HashMap<>();
        for (int i = 0; i < fields.length; i++) result.put(fields[i], i);
        return result;
    }

    private static int field(Map<String, Integer> header, String name) {
        Integer index = header.get(name);
        if (index == null) throw new IllegalArgumentException("missing column " + name);
        return index;
    }

    private static List<Candidate> read(Path directory, int minimumBaseY) throws Exception {
        List<Candidate> result = new ArrayList<>();
        try (Stream<Path> files = Files.list(directory)) {
            for (Path file : files.filter(Files::isRegularFile)
                    .filter(path -> path.getFileName().toString().endsWith("-official.csv"))
                    .sorted()
                    .toList()) {
                try (BufferedReader reader = Files.newBufferedReader(
                        file, StandardCharsets.UTF_8)) {
                    String first = reader.readLine();
                    if (first == null) continue;
                    Map<String, Integer> h = header(first);
                    int seed = field(h, "seed");
                    int chunkX = field(h, "source_chunk_x");
                    int chunkZ = field(h, "source_chunk_z");
                    int attempt = field(h, "attempt");
                    int featureX = field(h, "feature_x");
                    int featureZ = field(h, "feature_z");
                    int baseY = field(h, "base_y");
                    int topY = field(h, "packed_ice_top_y");
                    String line;
                    while ((line = reader.readLine()) != null) {
                        if (line.isBlank()) continue;
                        String[] f = line.split(",", -1);
                        int expectedBaseY = Integer.parseInt(f[baseY]);
                        if (expectedBaseY < minimumBaseY) continue;
                        result.add(new Candidate(
                                Long.parseLong(f[seed]),
                                Integer.parseInt(f[chunkX]),
                                Integer.parseInt(f[chunkZ]),
                                Integer.parseInt(f[attempt]),
                                Integer.parseInt(f[featureX]),
                                Integer.parseInt(f[featureZ]),
                                expectedBaseY,
                                Integer.parseInt(f[topY]),
                                file));
                    }
                }
            }
        }
        result.sort(Comparator.comparingInt(Candidate::expectedBaseY).reversed()
                .thenComparingLong(Candidate::seed)
                .thenComparingInt(Candidate::featureX)
                .thenComparingInt(Candidate::featureZ));
        return result;
    }

    private record Totals(int candidates, int verified) {}

    private static Totals verifyDirectory(
            LocalChunkPipeline pipeline,
            Path directory,
            Path output,
            int minimumBaseY) throws Exception {
        List<Candidate> candidates = read(directory, minimumBaseY);
        if (output.getParent() != null) Files.createDirectories(output.getParent());

        int verified = 0;
        long started = System.nanoTime();
        try (BufferedWriter writer = Files.newBufferedWriter(
                     output, StandardCharsets.UTF_8)) {
            writer.write("seed,source_chunk_x,source_chunk_z,attempt,feature_x,feature_z,"
                    + "expected_base_y,expected_top_y,actual_base_y,actual_top_y,actual_height,"
                    + "actual_attempt,chunks_generated,seconds,status,source_file\n");
            for (Candidate candidate : candidates) {
                long candidateStarted = System.nanoTime();
                LocalChunkSpikeVerifier verifier =
                        new LocalChunkSpikeVerifier(pipeline, candidate.seed(), true);
                Optional<Hit> hit = verifier.verifyChunkOrdered(
                        candidate.sourceChunkX(), candidate.sourceChunkZ(),
                        candidate.sourceChunkX(), candidate.sourceChunkZ(),
                        candidate.featureX(), candidate.featureZ(), 0, 52);
                boolean exact = hit.isPresent()
                        && hit.get().x() == candidate.featureX()
                        && hit.get().z() == candidate.featureZ()
                        && hit.get().baseY() == candidate.expectedBaseY()
                        && hit.get().topY() == candidate.expectedTopY()
                        && hit.get().attempt() == candidate.attempt();
                if (exact) verified++;
                double seconds = (System.nanoTime() - candidateStarted) / 1.0e9;
                Hit actual = hit.orElse(null);
                writer.write(candidate.seed() + "," + candidate.sourceChunkX() + ","
                        + candidate.sourceChunkZ() + "," + candidate.attempt() + ","
                        + candidate.featureX() + "," + candidate.featureZ() + ","
                        + candidate.expectedBaseY() + "," + candidate.expectedTopY() + ","
                        + (actual == null ? "" : actual.baseY()) + ","
                        + (actual == null ? "" : actual.topY()) + ","
                        + (actual == null ? "" : actual.height()) + ","
                        + (actual == null ? "" : actual.attempt()) + ","
                        + verifier.chunksGenerated() + ","
                        + "%.6f".formatted(seconds) + ","
                        + (exact ? "VERIFIED_EXACT" : "REJECTED") + ","
                        + candidate.sourceFile().getFileName() + "\n");
                writer.flush();
                System.out.printf(
                        "terminal seed=%d feature=(%d,%d) expected=(%d,%d,a%d) "
                                + "actual=%s chunks=%d seconds=%.3f status=%s%n",
                        candidate.seed(), candidate.featureX(), candidate.featureZ(),
                        candidate.expectedBaseY(), candidate.expectedTopY(), candidate.attempt(),
                        actual == null ? "none" : "(%d,%d,a%d)".formatted(
                                actual.baseY(), actual.topY(), actual.attempt()),
                        verifier.chunksGenerated(), seconds,
                        exact ? "VERIFIED_EXACT" : "REJECTED");
            }
        }
        double seconds = (System.nanoTime() - started) / 1.0e9;
        System.out.printf(
                "TERMINAL_DONE directory=%s minimumBaseY=%d candidates=%d "
                        + "verified=%d rejected=%d seconds=%.3f output=%s%n",
                directory, minimumBaseY, candidates.size(), verified,
                candidates.size() - verified, seconds, output);
        return new Totals(candidates.size(), verified);
    }

    public static void main(String[] args) throws Exception {
        if (args.length >= 3 && args[0].equalsIgnoreCase("batch")) {
            int minimumBaseY = Integer.parseInt(args[1]);
            int candidates = 0;
            int verified = 0;
            long started = System.nanoTime();
            try (LocalChunkPipeline pipeline = new LocalChunkPipeline()) {
                for (int i = 2; i < args.length; i++) {
                    Path directory = Path.of(args[i]).toAbsolutePath().normalize();
                    Totals totals = verifyDirectory(
                            pipeline, directory,
                            directory.resolve("localchunk-results.csv"), minimumBaseY);
                    candidates += totals.candidates();
                    verified += totals.verified();
                }
            }
            System.out.printf(
                    "TERMINAL_BATCH_DONE directories=%d minimumBaseY=%d candidates=%d "
                            + "verified=%d rejected=%d seconds=%.3f%n",
                    args.length - 2, minimumBaseY, candidates, verified,
                    candidates - verified, (System.nanoTime() - started) / 1.0e9);
            return;
        }
        if (args.length < 2 || args.length > 3) {
            throw new IllegalArgumentException(
                    "usage: <official-result-directory> <output.csv> [minimumBaseY=252] "
                            + "or batch <minimumBaseY> <result-directory>...");
        }
        Path directory = Path.of(args[0]).toAbsolutePath().normalize();
        Path output = Path.of(args[1]).toAbsolutePath().normalize();
        int minimumBaseY = args.length > 2 ? Integer.parseInt(args[2]) : 252;
        try (LocalChunkPipeline pipeline = new LocalChunkPipeline()) {
            verifyDirectory(pipeline, directory, output, minimumBaseY);
        }
    }
}

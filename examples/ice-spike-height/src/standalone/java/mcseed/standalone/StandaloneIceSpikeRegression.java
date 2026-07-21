package mcseed.standalone;

import java.util.List;

import mcseed.standalone.StandaloneIceSpikeFilter.Hit;
import mcseed.standalone.StandaloneIceSpikeFilter.Result;
import mcseed.standalone.StandaloneIceSpikeFilter.SourceChunk;

/**
 * No-Minecraft-JAR regressions for deterministic ice-spike RNG and shared
 * direct-neighbor replay.
 *
 * <p>The known height-52 case below checks only the RNG-derived position,
 * nominal height, source chunk and attempt. Its model Y values come from the
 * synthetic flat-snow oracle and are not claims about official terrain.</p>
 *
 * <p>The real-terrain seed-3829 false-positive is deliberately not asserted in
 * this suite. Its rejection depends on Java 26.2 terrain and remains covered by
 * the JAR-backed {@code mcseed.IceSpikeRegression}.</p>
 */
public final class StandaloneIceSpikeRegression {
    private static final long KNOWN_HEIGHT_52_SEED = 98765432158571307L;
    private static final int KNOWN_HEIGHT_52_X = 11866010;
    private static final int KNOWN_HEIGHT_52_Z = -15635664;
    private static final SourceChunk KNOWN_HEIGHT_52_SOURCE =
            new SourceChunk(741625, -977229);

    /*
     * Synthetic flat-snow fixture. The diagonal source is the only source
     * replayed before the candidate under this anchor. Its attempt 2 cone
     * covers the candidate's center, so shared replay must suppress it.
     */
    private static final long SYNTHETIC_BLOCKER_SEED = 1571L;
    private static final SourceChunk SYNTHETIC_CANDIDATE_SOURCE =
            new SourceChunk(0, 0);
    private static final SourceChunk SYNTHETIC_BLOCKER_SOURCE =
            new SourceChunk(1, 1);

    private StandaloneIceSpikeRegression() {}

    public static void main(String[] args) {
        StandaloneIceSpikeFilter flatSnow = new StandaloneIceSpikeFilter(
                new StandaloneIceSpikeFilter.FlatSnowOracle(64));

        Hit known52 = requireHit(
                flatSnow.simulateIsolatedSource(
                        KNOWN_HEIGHT_52_SEED,
                        KNOWN_HEIGHT_52_SOURCE.x(),
                        KNOWN_HEIGHT_52_SOURCE.z()),
                KNOWN_HEIGHT_52_X,
                KNOWN_HEIGHT_52_Z,
                52,
                KNOWN_HEIGHT_52_SOURCE,
                1,
                "known height-52 RNG trace");

        Result knownReplay = flatSnow.findArea(
                KNOWN_HEIGHT_52_SEED,
                KNOWN_HEIGHT_52_X,
                KNOWN_HEIGHT_52_Z,
                32,
                52,
                KNOWN_HEIGHT_52_SOURCE.x(),
                KNOWN_HEIGHT_52_SOURCE.z());
        requireSameHit(knownReplay.hits(), known52,
                "known height-52 RNG hit after shared replay");
        if (!knownReplay.proposedSources().contains(KNOWN_HEIGHT_52_SOURCE)) {
            throw new AssertionError(
                    "area replay did not report known source: " + knownReplay);
        }
        if (knownReplay.replayedSources() != 49) {
            throw new AssertionError(
                    "expected 5x5 area plus one-chunk halo (7x7), got "
                            + knownReplay.replayedSources() + " sources");
        }

        Hit syntheticTarget = requireHit(
                flatSnow.simulateIsolatedSource(
                        SYNTHETIC_BLOCKER_SEED,
                        SYNTHETIC_CANDIDATE_SOURCE.x(),
                        SYNTHETIC_CANDIDATE_SOURCE.z()),
                14,
                15,
                9,
                SYNTHETIC_CANDIDATE_SOURCE,
                2,
                "synthetic isolated target");
        Hit syntheticBlocker = requireHit(
                flatSnow.simulateIsolatedSource(
                        SYNTHETIC_BLOCKER_SEED,
                        SYNTHETIC_BLOCKER_SOURCE.x(),
                        SYNTHETIC_BLOCKER_SOURCE.z()),
                17,
                16,
                9,
                SYNTHETIC_BLOCKER_SOURCE,
                2,
                "synthetic neighboring blocker");

        Result candidateFirstReplay = flatSnow.findHinted(
                SYNTHETIC_BLOCKER_SEED,
                syntheticTarget.x(),
                syntheticTarget.z(),
                0,
                syntheticTarget.height(),
                SYNTHETIC_CANDIDATE_SOURCE.x(),
                SYNTHETIC_CANDIDATE_SOURCE.z(),
                List.of(SYNTHETIC_CANDIDATE_SOURCE));
        requireSameHit(
                candidateFirstReplay.hits(), syntheticTarget,
                "synthetic target in candidate-first control replay");

        Result blockedReplay = flatSnow.findHinted(
                SYNTHETIC_BLOCKER_SEED,
                syntheticTarget.x(),
                syntheticTarget.z(),
                0,
                syntheticTarget.height(),
                SYNTHETIC_BLOCKER_SOURCE.x(),
                SYNTHETIC_BLOCKER_SOURCE.z(),
                List.of(SYNTHETIC_CANDIDATE_SOURCE));
        if (containsSameHit(blockedReplay.hits(), syntheticTarget)) {
            throw new AssertionError(
                    "synthetic target survived neighboring blocker: "
                            + blockedReplay);
        }
        if (blockedReplay.replayedSources() != 9) {
            throw new AssertionError(
                    "expected direct 3x3 replay, got "
                            + blockedReplay.replayedSources() + " sources");
        }

        System.out.printf(
                "STANDALONE_REGRESSION_OK knownRng52=%s "
                        + "areaReplayed=%d "
                        + "syntheticTarget=%s syntheticBlocker=%s "
                        + "candidateFirstHits=%s blockedHits=%s replayed=%d "
                        + "realTerrain3829=JAR_BACKED%n",
                known52.compact(),
                knownReplay.replayedSources(),
                syntheticTarget.compact(),
                syntheticBlocker.compact(),
                candidateFirstReplay.hits(),
                blockedReplay.hits(),
                blockedReplay.replayedSources());
    }

    private static Hit requireHit(
            List<Hit> hits,
            int x,
            int z,
            int height,
            SourceChunk source,
            int attempt,
            String label) {
        return hits.stream()
                .filter(hit -> hit.x() == x
                        && hit.z() == z
                        && hit.height() == height
                        && hit.chunkX() == source.x()
                        && hit.chunkZ() == source.z()
                        && hit.attempt() == attempt)
                .findFirst()
                .orElseThrow(() -> new AssertionError(
                        label + " missing from " + hits));
    }

    private static void requireSameHit(
            List<Hit> hits, Hit expected, String label) {
        if (!containsSameHit(hits, expected)) {
            throw new AssertionError(label + " missing from " + hits);
        }
    }

    private static boolean containsSameHit(List<Hit> hits, Hit expected) {
        return hits.stream().anyMatch(hit ->
                hit.x() == expected.x()
                        && hit.z() == expected.z()
                        && hit.height() == expected.height()
                        && hit.chunkX() == expected.chunkX()
                        && hit.chunkZ() == expected.chunkZ()
                        && hit.attempt() == expected.attempt());
    }
}

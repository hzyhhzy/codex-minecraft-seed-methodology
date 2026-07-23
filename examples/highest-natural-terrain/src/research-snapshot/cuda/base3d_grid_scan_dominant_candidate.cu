// Production-compatible, independently deployable dominant-octave candidate.
//
// The current base3d_grid_scan.cu is embedded unchanged and remains available
// as the oracle/fallback for non-production modes.  This file substitutes
// strict threshold-aware kernels only for world/tile scans, seed propensity,
// and tile-refine / tile-refine-batch.

#define main base3d_grid_scan_baseline_main
#include "base3d_grid_scan.cu"
#undef main

#include "base3d_dominant_threshold.cuh"
#ifdef DOMINANT_LOSSY_STAGE1_CUTOFF
#include "base3d_single_pair_threshold.cuh"
#endif

namespace dominant_candidate {

using dominant_threshold::REJECTED;
using dominant_threshold::evaluate;

#ifdef DOMINANT_LOSSY_STAGE1_CUTOFF
__device__ __forceinline__ bool evaluateCoarse(
        const TerrainState& state,
        int32_t blockX, int32_t blockY, int32_t blockZ,
        double threshold,
        float* output) {
    // Reuse the retaining single-pair evaluator, but choose its two remainder
    // terms so its first checkpoint is algebraically equivalent to
    // max(partialLower1, partialUpper1) > the configured cutoff.  The later
    // stage-four and full-value checks remain unchanged.  This is explicitly
    // lossy and is used only by the coarse tile scan, never by strict refine.
    constexpr double cutoff = DOMINANT_LOSSY_STAGE1_CUTOFF;
    const double syntheticRemainder = threshold - cutoff
            - single_pair_threshold::FP_ENVELOPE_MARGIN;
    const single_pair_threshold::Stage1Remainder remainder{
            syntheticRemainder, syntheticRemainder};
    return single_pair_threshold::evaluate(
            state, remainder, blockX, blockY, blockZ, threshold, output);
}
#else
__device__ __forceinline__ bool evaluateCoarse(
        const TerrainState& state,
        int32_t blockX, int32_t blockY, int32_t blockZ,
        double threshold,
        float* output) {
    return evaluate(state, blockX, blockY, blockZ, threshold, output);
}
#endif

// Tile scanning and key refinement have no shared-memory reduction and can
// use a block size independent of the fixed 128-thread propensity kernel.
// Keep 128 as the production default; offline builds can override this with
// -DDOMINANT_SCAN_THREADS=64/256 for architecture-specific A/B tests.
#ifndef DOMINANT_SCAN_THREADS
#define DOMINANT_SCAN_THREADS 128
#endif
constexpr int SCAN_THREADS = DOMINANT_SCAN_THREADS;
static_assert(SCAN_THREADS > 0 && SCAN_THREADS <= 1024,
              "invalid tile scan block size");

__global__ void scanKernelDominant(
        const TerrainState* state,
        int64_t firstCoordinate,
        uint64_t coordinateCount,
        int32_t step,
        uint64_t startIndex,
        uint64_t count,
        double threshold,
        Candidate* output,
        uint64_t outputCapacity,
        unsigned long long* hitCount) {
    const uint64_t local =
            uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    if (local >= count) return;
    const uint64_t index = startIndex + local;
    const uint64_t ix = index % coordinateCount;
    const uint64_t iz = index / coordinateCount;
    const int32_t x = int32_t(firstCoordinate + int64_t(ix) * step);
    const int32_t z = int32_t(firstCoordinate + int64_t(iz) * step);
    float value = REJECTED;
    if (!evaluateCoarse(*state, x, 248, z, threshold, &value)) return;
    if (double(value) > threshold) {
        const uint64_t slot = atomicAdd(hitCount, 1ULL);
        if (slot < outputCapacity) {
            output[slot] = Candidate{index, x, z, double(value)};
        }
    }
}

__global__ void evaluateRefineKeysKernelDominant(
        const TerrainState* state,
        const uint64_t* keys,
        uint64_t count,
        double threshold,
        Candidate* output,
        unsigned long long* hitCount) {
    const uint64_t index =
            uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    if (index >= count) return;
    const uint64_t key = keys[index];
    const int32_t x = int32_t(uint32_t(key >> 32));
    const int32_t z = int32_t(uint32_t(key));
    float value = REJECTED;
    if (!evaluate(*state, x, 248, z, threshold, &value)) return;
    if (double(value) > threshold) {
        const uint64_t slot = atomicAdd(hitCount, 1ULL);
        output[slot] = Candidate{key, x, z, double(value)};
    }
}

__global__ void seedPropensityKernelDominant(
        int64_t startSeed,
        uint64_t seedOffset,
        const int32_t* xs,
        const int32_t* zs,
        uint32_t pointCount,
        SeedPropensityResult* output) {
    __shared__ TerrainState state;
    __shared__ uint32_t reductions07[THREADS];
    __shared__ uint32_t reductions08[THREADS];
    __shared__ uint32_t reductions09[THREADS];
    __shared__ float reductionsMaximum[THREADS];

    const uint32_t lane = threadIdx.x;
    const uint64_t globalIndex = seedOffset + uint64_t(blockIdx.x);
    const int64_t seed = int64_t(uint64_t(startSeed) + globalIndex);
    if (lane == 0) initializeTerrainStateInPlace(state, seed);
    __syncthreads();

    uint32_t over07 = 0;
    uint32_t over08 = 0;
    uint32_t over09 = 0;
    float maximum = REJECTED;
    for (uint32_t index = lane; index < pointCount; index += blockDim.x) {
        float value = REJECTED;
        evaluate(state, xs[index], 248, zs[index], 0.7, &value);
        over07 += value > 0.7F;
        over08 += value > 0.8F;
        over09 += value > 0.9F;
        maximum = fmaxf(maximum, value);
    }
    reductions07[lane] = over07;
    reductions08[lane] = over08;
    reductions09[lane] = over09;
    reductionsMaximum[lane] = maximum;
    __syncthreads();
    for (uint32_t stride = THREADS / 2; stride != 0; stride >>= 1) {
        if (lane < stride) {
            reductions07[lane] += reductions07[lane + stride];
            reductions08[lane] += reductions08[lane + stride];
            reductions09[lane] += reductions09[lane + stride];
            reductionsMaximum[lane] = fmaxf(
                    reductionsMaximum[lane],
                    reductionsMaximum[lane + stride]);
        }
        __syncthreads();
    }
    if (lane == 0) {
        output[blockIdx.x] = SeedPropensityResult{
                seed, reductions07[0], reductions08[0], reductions09[0],
                reductionsMaximum[0]};
    }
}

void runScanGridDominant(
        int64_t seed, int32_t step, int64_t first, uint64_t span,
        uint64_t total, const char* geometry,
        uint64_t startIndex,
        uint64_t requestedCount, double threshold,
        uint64_t outputCapacity, const std::string& outputPath) {
    if (startIndex >= total) {
        std::fprintf(stderr, "startIndex is outside the %llu-point grid\n",
                     static_cast<unsigned long long>(total));
        std::exit(2);
    }
    const uint64_t count = std::min(requestedCount, total - startIndex);
    TerrainState host = initializeTerrainState(seed);
    TerrainState* deviceState = nullptr;
    Candidate* deviceOutput = nullptr;
    unsigned long long* deviceHits = nullptr;
    checkCuda(cudaMalloc(&deviceState, sizeof(host)), "cudaMalloc state");
    checkCuda(cudaMalloc(&deviceOutput, outputCapacity * sizeof(Candidate)),
              "cudaMalloc candidates");
    checkCuda(cudaMalloc(&deviceHits, sizeof(unsigned long long)),
              "cudaMalloc hit count");
    checkCuda(cudaMemcpy(deviceState, &host, sizeof(host),
                         cudaMemcpyHostToDevice), "copy state");
    checkCuda(cudaMemset(deviceHits, 0, sizeof(unsigned long long)),
              "zero hit count");

    const uint64_t blocks64 = (count + SCAN_THREADS - 1) / SCAN_THREADS;
    if (blocks64 > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr, "count too large for one launch; split it\n");
        std::exit(2);
    }
    checkCuda(cudaDeviceSynchronize(), "pre-scan synchronize");
    const auto started = std::chrono::steady_clock::now();
    scanKernelDominant<<<unsigned(blocks64), SCAN_THREADS>>>(
            deviceState, first, span, step, startIndex, count,
            threshold, deviceOutput, outputCapacity, deviceHits);
    checkCuda(cudaGetLastError(), "scan launch");
    checkCuda(cudaDeviceSynchronize(), "scan synchronize");
    const double seconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started).count();

    unsigned long long hits = 0;
    checkCuda(cudaMemcpy(&hits, deviceHits, sizeof(hits),
                         cudaMemcpyDeviceToHost), "copy hit count");
    const uint64_t saved = std::min<uint64_t>(hits, outputCapacity);
    std::vector<Candidate> candidates(saved);
    if (saved) {
        checkCuda(cudaMemcpy(candidates.data(), deviceOutput,
                             saved * sizeof(Candidate),
                             cudaMemcpyDeviceToHost), "copy candidates");
    }
    if (!outputPath.empty()) {
        std::ofstream out(outputPath, std::ios::binary);
        out.write(reinterpret_cast<const char*>(candidates.data()),
                  std::streamsize(candidates.size() * sizeof(Candidate)));
        if (!out) {
            std::fprintf(stderr, "failed writing %s\n", outputPath.c_str());
            std::exit(4);
        }
    }
    double best = -std::numeric_limits<double>::infinity();
    Candidate bestCandidate{};
    for (const Candidate& candidate : candidates) {
        if (candidate.base3d > best) {
            best = candidate.base3d;
            bestCandidate = candidate;
        }
    }
    std::printf(
            "geometry=%s seed=%lld step=%d first=%lld span=%llu total=%llu start=%llu count=%llu threshold=%.6f seconds=%.6f rate=%.0f_points/s hits=%llu saved=%llu",
            geometry, static_cast<long long>(seed), step,
            static_cast<long long>(first),
            static_cast<unsigned long long>(span),
            static_cast<unsigned long long>(total),
            static_cast<unsigned long long>(startIndex),
            static_cast<unsigned long long>(count), threshold, seconds,
            double(count) / seconds, hits,
            static_cast<unsigned long long>(saved));
    if (saved) {
        std::printf(" best=%.12f@(%d,%d)",
                    best, bestCandidate.x, bestCandidate.z);
    }
    if (!outputPath.empty()) std::printf(" output=%s", outputPath.c_str());
    std::printf("\n");
    if (hits > outputCapacity) {
        std::fprintf(stderr,
                "warning: candidate output truncated (%llu > %llu)\n",
                hits, static_cast<unsigned long long>(outputCapacity));
    }
    cudaFree(deviceHits);
    cudaFree(deviceOutput);
    cudaFree(deviceState);
}

void runScanDominant(
        int64_t seed, int32_t step, uint64_t startIndex,
        uint64_t requestedCount, double threshold,
        uint64_t outputCapacity, const std::string& outputPath) {
    int64_t first = 0;
    uint64_t span = 0;
    uint64_t total = 0;
    printGeometry(step, first, span, total);
    runScanGridDominant(seed, step, first, span, total, "world", startIndex,
                        requestedCount, threshold, outputCapacity, outputPath);
}

void runTileScanDominant(
        int64_t seed, int32_t step, double threshold,
        uint64_t outputCapacity, const std::string& outputPath) {
    constexpr double COMMON_PERIOD_BLOCKS =
            5.0 * 256.0 * 32768.0 * 4.0 / 684.412;
    const int64_t first = ceilToStep(
            int64_t(std::ceil(-COMMON_PERIOD_BLOCKS * 0.5)), step);
    const int64_t last = floorToStep(
            int64_t(std::floor(COMMON_PERIOD_BLOCKS * 0.5)), step);
    const uint64_t span = uint64_t((last - first) / step + 1);
    const uint64_t total = span * span;
    std::printf("tilePeriodBlocks=%.12f\n", COMMON_PERIOD_BLOCKS);
    runScanGridDominant(seed, step, first, span, total,
                        "base3d-common-tile", 0, total, threshold,
                        outputCapacity, outputPath);
}

void runTileRefineWithWorkspaceDominant(
        TileRefineWorkspace& workspace,
        int64_t seed,
        int32_t coarseStep,
        double coarseThreshold,
        int32_t refineRadius,
        int32_t refineStep,
        double strictThreshold,
        uint64_t topK,
        uint64_t coarseCapacity,
        const std::string& outputPath) {
    constexpr double COMMON_PERIOD_BLOCKS =
            5.0 * 256.0 * 32768.0 * 4.0 / 684.412;
    const int64_t first = ceilToStep(
            int64_t(std::ceil(-COMMON_PERIOD_BLOCKS * 0.5)), coarseStep);
    const int64_t last = floorToStep(
            int64_t(std::floor(COMMON_PERIOD_BLOCKS * 0.5)), coarseStep);
    const uint64_t span = uint64_t((last - first) / coarseStep + 1);
    const uint64_t coarseTotal = span * span;
    const uint32_t refineSide =
            uint32_t((2 * int64_t(refineRadius)) / refineStep + 1);
    const uint64_t pointsPerCoarse = uint64_t(refineSide) * refineSide;

    TerrainState hostState = initializeTerrainState(seed);
    workspace.ensureCoarse(coarseCapacity);
    checkCuda(cudaMemcpy(workspace.deviceState, &hostState, sizeof(hostState),
                         cudaMemcpyHostToDevice), "copy state");
    checkCuda(cudaMemset(workspace.deviceHits, 0,
                         sizeof(unsigned long long)),
              "zero coarse hit count");

    const auto totalStarted = std::chrono::steady_clock::now();
    const auto coarseStarted = totalStarted;
    const uint64_t coarseBlocks64 =
            (coarseTotal + SCAN_THREADS - 1) / SCAN_THREADS;
    if (coarseBlocks64 > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr, "coarse grid is too large for one launch\n");
        std::exit(2);
    }
    scanKernelDominant<<<unsigned(coarseBlocks64), SCAN_THREADS>>>(
            workspace.deviceState, first, span, coarseStep, 0, coarseTotal,
            coarseThreshold, workspace.deviceCoarse, coarseCapacity,
            workspace.deviceHits);
    checkCuda(cudaGetLastError(), "coarse scan launch");
    checkCuda(cudaDeviceSynchronize(), "coarse scan synchronize");
    const double coarseSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - coarseStarted).count();

    unsigned long long coarseHitsRaw = 0;
    checkCuda(cudaMemcpy(&coarseHitsRaw, workspace.deviceHits,
                         sizeof(coarseHitsRaw), cudaMemcpyDeviceToHost),
              "copy coarse hit count");
    const uint64_t coarseHits = uint64_t(coarseHitsRaw);
    if (coarseHits > coarseCapacity) {
        std::fprintf(stderr,
                "coarse candidate buffer overflow (%llu > %llu); refusing "
                "a lossy refinement, increase coarseCapacity\n",
                static_cast<unsigned long long>(coarseHits),
                static_cast<unsigned long long>(coarseCapacity));
        std::exit(5);
    }
    if (coarseHits == 0) {
        if (!outputPath.empty()) {
            std::ofstream empty(outputPath, std::ios::binary);
            if (!empty) {
                std::fprintf(stderr, "failed writing %s\n",
                             outputPath.c_str());
                std::exit(4);
            }
        }
        std::printf(
                "geometry=base3d-common-tile-refine seed=%lld "
                "coarseStep=%d coarseThreshold=%.6f coarsePoints=%llu "
                "coarseHits=0 coarseSeconds=%.6f refinedUnique=0 "
                "strictHits=0 totalSeconds=%.6f\n",
                static_cast<long long>(seed), coarseStep, coarseThreshold,
                static_cast<unsigned long long>(coarseTotal), coarseSeconds,
                std::chrono::duration<double>(
                        std::chrono::steady_clock::now() - totalStarted)
                        .count());
        return;
    }
    if (pointsPerCoarse != 0 &&
            coarseHits > std::numeric_limits<uint64_t>::max()
                    / pointsPerCoarse) {
        std::fprintf(stderr, "refinement point count overflow\n");
        std::exit(2);
    }
    const uint64_t generatedCount = coarseHits * pointsPerCoarse;
    if (generatedCount > uint64_t(std::numeric_limits<size_t>::max()
                                  / sizeof(uint64_t))) {
        std::fprintf(stderr, "refinement allocation is too large\n");
        std::exit(2);
    }

    const auto dedupStarted = std::chrono::steady_clock::now();
    workspace.ensureKeys(generatedCount);
    const uint64_t generateBlocks64 =
            (generatedCount + SCAN_THREADS - 1) / SCAN_THREADS;
    if (generateBlocks64 > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr,
                "generated refinement grid is too large for one launch\n");
        std::exit(2);
    }
    generateRefineKeysKernel<<<unsigned(generateBlocks64), SCAN_THREADS>>>(
            workspace.deviceCoarse, coarseHits, refineRadius, refineStep,
            refineSide, workspace.deviceKeys);
    checkCuda(cudaGetLastError(), "generate refinement keys launch");
    thrust::device_ptr<uint64_t> keyBegin(workspace.deviceKeys);
    thrust::device_ptr<uint64_t> keyEnd = keyBegin + generatedCount;
#ifdef DOMINANT_SKIP_KEY_DEDUP
    // When patches are disjoint (or only share their boundary), evaluating
    // the tiny number of duplicate boundary keys is cheaper than a global
    // radix sort.  Strict duplicate candidates are removed on the host below.
    const bool skipKeyDedup = int64_t(refineRadius) * 2 <= coarseStep;
#else
    const bool skipKeyDedup = false;
#endif
    if (!skipKeyDedup) {
        thrust::sort(keyBegin, keyEnd);
        keyEnd = thrust::unique(keyBegin, keyEnd);
    }
    const uint64_t uniqueCount = skipKeyDedup
            ? generatedCount : uint64_t(keyEnd - keyBegin);
    checkCuda(cudaDeviceSynchronize(), "refinement key dedup synchronize");
    const double dedupSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - dedupStarted).count();

    const auto refineStarted = std::chrono::steady_clock::now();
    workspace.ensureRefined(uniqueCount);
    checkCuda(cudaMemset(workspace.deviceHits, 0,
                         sizeof(unsigned long long)),
              "zero strict hit count");
    const uint64_t refineBlocks64 =
            (uniqueCount + SCAN_THREADS - 1) / SCAN_THREADS;
    if (refineBlocks64 > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr,
                "unique refinement grid is too large for one launch\n");
        std::exit(2);
    }
    evaluateRefineKeysKernelDominant<<<unsigned(refineBlocks64), SCAN_THREADS>>>(
            workspace.deviceState, workspace.deviceKeys, uniqueCount,
            strictThreshold, workspace.deviceRefined,
            workspace.deviceHits);
    checkCuda(cudaGetLastError(), "refinement evaluation launch");
    checkCuda(cudaDeviceSynchronize(), "refinement evaluation synchronize");
    const double refineSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - refineStarted).count();

    unsigned long long strictHitsRaw = 0;
    checkCuda(cudaMemcpy(&strictHitsRaw, workspace.deviceHits,
                         sizeof(strictHitsRaw), cudaMemcpyDeviceToHost),
              "copy strict hit count");
    const uint64_t strictHits = uint64_t(strictHitsRaw);
    std::vector<Candidate> candidates(static_cast<size_t>(strictHits));
    if (strictHits != 0) {
        checkCuda(cudaMemcpy(candidates.data(), workspace.deviceRefined,
                             size_t(strictHits) * sizeof(Candidate),
                             cudaMemcpyDeviceToHost),
                  "copy refined candidates");
    }
    const auto rankStarted = std::chrono::steady_clock::now();
#ifdef DOMINANT_SKIP_KEY_DEDUP
    if (skipKeyDedup && candidates.size() > 1) {
        const auto byKey = [](const Candidate& a, const Candidate& b) {
            return a.linearIndex < b.linearIndex;
        };
        std::sort(candidates.begin(), candidates.end(), byKey);
        candidates.erase(std::unique(
                candidates.begin(), candidates.end(),
                [](const Candidate& a, const Candidate& b) {
                    return a.linearIndex == b.linearIndex;
                }), candidates.end());
    }
#endif
    const auto better = [](const Candidate& a, const Candidate& b) {
        if (a.base3d != b.base3d) return a.base3d > b.base3d;
        if (a.x != b.x) return a.x < b.x;
        return a.z < b.z;
    };
    if (topK != 0 && candidates.size() > topK) {
        std::nth_element(candidates.begin(),
                         candidates.begin() + size_t(topK),
                         candidates.end(), better);
        candidates.resize(size_t(topK));
    }
    std::sort(candidates.begin(), candidates.end(), better);
    const double rankSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - rankStarted).count();
    if (!outputPath.empty()) {
        std::ofstream out(outputPath, std::ios::binary);
        out.write(reinterpret_cast<const char*>(candidates.data()),
                  std::streamsize(candidates.size() * sizeof(Candidate)));
        if (!out) {
            std::fprintf(stderr, "failed writing %s\n", outputPath.c_str());
            std::exit(4);
        }
    }
    const double totalSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - totalStarted).count();
    std::printf(
            "geometry=base3d-common-tile-refine seed=%lld "
            "period=%.12f coarseStep=%d coarseThreshold=%.6f "
            "coarsePoints=%llu coarseHits=%llu coarseSeconds=%.6f "
            "radius=%d refineStep=%d generated=%llu unique=%llu keyDedup=%s "
            "dedupSeconds=%.6f strictThreshold=%.6f strictHits=%llu "
            "refineSeconds=%.6f topK=%llu saved=%llu rankSeconds=%.6f "
            "totalSeconds=%.6f",
            static_cast<long long>(seed), COMMON_PERIOD_BLOCKS,
            coarseStep, coarseThreshold,
            static_cast<unsigned long long>(coarseTotal),
            static_cast<unsigned long long>(coarseHits), coarseSeconds,
            refineRadius, refineStep,
            static_cast<unsigned long long>(generatedCount),
            static_cast<unsigned long long>(uniqueCount),
            skipKeyDedup ? "host-strict-only" : "device-all-keys",
            dedupSeconds,
            strictThreshold, static_cast<unsigned long long>(strictHits),
            refineSeconds, static_cast<unsigned long long>(topK),
            static_cast<unsigned long long>(candidates.size()), rankSeconds,
            totalSeconds);
    if (!candidates.empty()) {
        const Candidate& best = candidates.front();
        std::printf(" best=%.12f@(%d,%d)",
                    best.base3d, best.x, best.z);
    }
    if (!outputPath.empty()) std::printf(" output=%s", outputPath.c_str());
    std::printf("\n");
}

void runTileRefineDominant(
        int64_t seed,
        int32_t coarseStep,
        double coarseThreshold,
        int32_t refineRadius,
        int32_t refineStep,
        double strictThreshold,
        uint64_t topK,
        uint64_t coarseCapacity,
        const std::string& outputPath) {
    TileRefineWorkspace workspace;
    runTileRefineWithWorkspaceDominant(
            workspace, seed, coarseStep, coarseThreshold, refineRadius,
            refineStep, strictThreshold, topK, coarseCapacity, outputPath);
}

void runTileRefineBatchDominant(
        const std::string& manifestPath,
        int32_t coarseStep,
        double coarseThreshold,
        int32_t refineRadius,
        int32_t refineStep,
        double strictThreshold,
        uint64_t topK,
        uint64_t coarseCapacity) {
    const std::vector<TileRefineBatchJob> jobs =
            readTileRefineManifest(manifestPath);
    const auto batchStarted = std::chrono::steady_clock::now();
    TileRefineWorkspace workspace;
    for (size_t index = 0; index < jobs.size(); ++index) {
        const TileRefineBatchJob& job = jobs[index];
        std::printf("batchJob=%llu/%llu ",
                    static_cast<unsigned long long>(index + 1),
                    static_cast<unsigned long long>(jobs.size()));
        runTileRefineWithWorkspaceDominant(
                workspace, job.seed, coarseStep, coarseThreshold,
                refineRadius, refineStep, strictThreshold, topK,
                coarseCapacity, job.outputPath);
        std::fflush(stdout);
    }
    checkCuda(cudaDeviceSynchronize(), "batch final synchronize");
    const double seconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - batchStarted).count();
    std::printf(
            "batchComplete jobs=%llu seconds=%.6f rate=%.6f_seeds/s "
            "averageMs=%.3f manifest=%s\n",
            static_cast<unsigned long long>(jobs.size()), seconds,
            double(jobs.size()) / seconds,
            1000.0 * seconds / double(jobs.size()), manifestPath.c_str());
}

void runSeedPropensityDominant(
        int64_t startSeed,
        uint64_t count,
        uint32_t pointCount,
        uint32_t n08Minimum,
        uint64_t maximumSelected,
        const std::string& outputPath,
        uint32_t seedBatch) {
    if (count > uint64_t(std::numeric_limits<size_t>::max()
                         / sizeof(SeedPropensityResult))) {
        std::fprintf(stderr, "seed result allocation is too large\n");
        std::exit(2);
    }
    std::vector<int32_t> xs;
    std::vector<int32_t> zs;
    makePropensityPoints(pointCount, xs, zs);
    const auto wallStarted = std::chrono::steady_clock::now();

    int32_t* deviceX = nullptr;
    int32_t* deviceZ = nullptr;
    SeedPropensityResult* deviceResults = nullptr;
    checkCuda(cudaMalloc(&deviceX, xs.size() * sizeof(int32_t)),
              "cudaMalloc propensity X");
    checkCuda(cudaMalloc(&deviceZ, zs.size() * sizeof(int32_t)),
              "cudaMalloc propensity Z");
    checkCuda(cudaMalloc(&deviceResults,
                         size_t(count) * sizeof(SeedPropensityResult)),
              "cudaMalloc propensity results");
    checkCuda(cudaMemcpy(deviceX, xs.data(), xs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy propensity X");
    checkCuda(cudaMemcpy(deviceZ, zs.data(), zs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy propensity Z");

    cudaEvent_t gpuStart = nullptr;
    cudaEvent_t gpuStop = nullptr;
    checkCuda(cudaEventCreate(&gpuStart), "create propensity start event");
    checkCuda(cudaEventCreate(&gpuStop), "create propensity stop event");
    checkCuda(cudaEventRecord(gpuStart), "record propensity start");
    for (uint64_t offset = 0; offset < count; offset += seedBatch) {
        const uint32_t current = uint32_t(std::min<uint64_t>(
                seedBatch, count - offset));
        seedPropensityKernelDominant<<<current, THREADS>>>(
                startSeed, offset, deviceX, deviceZ, pointCount,
                deviceResults + offset);
        checkCuda(cudaGetLastError(), "seed propensity launch");
    }
    checkCuda(cudaEventRecord(gpuStop), "record propensity stop");
    checkCuda(cudaEventSynchronize(gpuStop), "wait for seed propensity");
    float gpuMilliseconds = 0.0F;
    checkCuda(cudaEventElapsedTime(&gpuMilliseconds, gpuStart, gpuStop),
              "measure seed propensity");

    std::vector<SeedPropensityResult> results(static_cast<size_t>(count));
    checkCuda(cudaMemcpy(results.data(), deviceResults,
                         results.size() * sizeof(SeedPropensityResult),
                         cudaMemcpyDeviceToHost),
              "copy seed propensity results");
    cudaEventDestroy(gpuStop);
    cudaEventDestroy(gpuStart);
    cudaFree(deviceResults);
    cudaFree(deviceZ);
    cudaFree(deviceX);

    std::vector<SeedPropensityResult> selected;
    for (const SeedPropensityResult& result : results) {
        if (result.over08 >= n08Minimum) selected.push_back(result);
    }
    const auto better = [](const SeedPropensityResult& a,
                           const SeedPropensityResult& b) {
        if (a.over08 != b.over08) return a.over08 > b.over08;
        if (a.over09 != b.over09) return a.over09 > b.over09;
        if (a.maximum != b.maximum) return a.maximum > b.maximum;
        return a.seed < b.seed;
    };
    std::sort(selected.begin(), selected.end(), better);
    const uint64_t thresholdHits = uint64_t(selected.size());
    if (maximumSelected != 0 && selected.size() > maximumSelected) {
        selected.resize(size_t(maximumSelected));
    }

    FILE* output = stdout;
    if (!outputPath.empty() && outputPath != "-") {
        output = std::fopen(outputPath.c_str(), "wb");
        if (!output) {
            std::fprintf(stderr, "failed opening %s\n", outputPath.c_str());
            std::exit(4);
        }
    }
    std::fprintf(output, "rank,seed,points,n07,n08,n09,max,elapsed_ms\n");
    for (size_t index = 0; index < selected.size(); ++index) {
        const SeedPropensityResult& result = selected[index];
        std::fprintf(output, "%llu,%lld,%u,%u,%u,%u,%.9f,0.000\n",
                static_cast<unsigned long long>(index + 1),
                static_cast<long long>(result.seed), pointCount,
                result.over07, result.over08, result.over09,
                double(result.maximum));
    }
    if (output != stdout) {
        if (std::fclose(output) != 0) {
            std::fprintf(stderr, "failed closing %s\n", outputPath.c_str());
            std::exit(4);
        }
    } else {
        std::fflush(stdout);
    }
    const double wallSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - wallStarted).count();
    std::fprintf(stderr,
            "seedPropensity startSeed=%lld count=%llu points=%u "
            "n08Min=%u selectedByThreshold=%llu written=%llu "
            "seedBatch=%u fastFP32=1 gpu_ms=%.3f wall_s=%.6f "
            "rate=%.1f_seeds/s output=%s\n",
            static_cast<long long>(startSeed),
            static_cast<unsigned long long>(count), pointCount, n08Minimum,
            static_cast<unsigned long long>(thresholdHits),
            static_cast<unsigned long long>(selected.size()), seedBatch,
            gpuMilliseconds, wallSeconds,
            double(count) / wallSeconds, outputPath.c_str());
}

}  // namespace dominant_candidate

int main(int argc, char** argv) {
    using namespace dominant_candidate;
    if (argc >= 2 && std::string(argv[1]) == "tile") {
        if (argc < 3 || argc > 7) {
            std::fprintf(stderr,
                    "usage: tile <seed> [step=64] [threshold=0.9] [capacity=1000000] [output.bin]\n");
            return 2;
        }
        const int64_t seed = parseSigned(argv[2]);
        const int32_t step = argc > 3
                ? int32_t(parseSigned(argv[3])) : 64;
        const double threshold = argc > 4
                ? std::strtod(argv[4], nullptr) : 0.9;
        const uint64_t capacity = argc > 5
                ? parseUnsigned(argv[5]) : 1'000'000;
        const std::string output = argc > 6 ? argv[6] : std::string();
        if (step <= 0 || capacity == 0) {
            std::fprintf(stderr, "step and capacity must be positive\n");
            return 2;
        }
        runTileScanDominant(seed, step, threshold, capacity, output);
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "seed-propensity") {
        if (argc < 4 || argc > 9) {
            std::fprintf(stderr,
                    "usage: seed-propensity <startSeed> <count> "
                    "[points=10000] [n08Min=10] [maxSelected=0] "
                    "[output.csv=-] [seedBatch=2048]\n");
            return 2;
        }
        const int64_t startSeed = parseSigned(argv[2]);
        const uint64_t count = parseUnsigned(argv[3]);
        const uint64_t pointsRaw = argc > 4
                ? parseUnsigned(argv[4]) : 10'000;
        const uint64_t n08Raw = argc > 5 ? parseUnsigned(argv[5]) : 10;
        const uint64_t maximumSelected = argc > 6
                ? parseUnsigned(argv[6]) : 0;
        const std::string output = argc > 7 ? argv[7] : std::string("-");
        const uint64_t seedBatchRaw = argc > 8
                ? parseUnsigned(argv[8]) : 2'048;
        if (count == 0 || pointsRaw == 0
                || pointsRaw > std::numeric_limits<uint32_t>::max()
                || n08Raw > std::numeric_limits<uint32_t>::max()
                || seedBatchRaw == 0
                || seedBatchRaw > uint64_t(std::numeric_limits<int>::max())) {
            std::fprintf(stderr,
                    "count, points and seedBatch must be positive and fit "
                    "their CUDA launch limits\n");
            return 2;
        }
        runSeedPropensityDominant(
                startSeed, count, uint32_t(pointsRaw), uint32_t(n08Raw),
                maximumSelected, output, uint32_t(seedBatchRaw));
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "tile-refine") {
        if (argc < 3 || argc > 11) {
            std::fprintf(stderr,
                    "usage: tile-refine <seed> [coarseStep=32] "
                    "[coarseThreshold=0.9] [radius=32] [refineStep=4] "
                    "[strictThreshold=1.0] [topK=0] "
                    "[coarseCapacity=1000000] [output.bin]\n");
            return 2;
        }
        const int64_t seed = parseSigned(argv[2]);
        const int32_t coarseStep = argc > 3
                ? int32_t(parseSigned(argv[3])) : 32;
        const double coarseThreshold = argc > 4
                ? std::strtod(argv[4], nullptr) : 0.9;
        const int32_t radius = argc > 5
                ? int32_t(parseSigned(argv[5])) : 32;
        const int32_t refineStep = argc > 6
                ? int32_t(parseSigned(argv[6])) : 4;
        const double strictThreshold = argc > 7
                ? std::strtod(argv[7], nullptr) : 1.0;
        const uint64_t topK = argc > 8 ? parseUnsigned(argv[8]) : 0;
        const uint64_t coarseCapacity = argc > 9
                ? parseUnsigned(argv[9]) : 1'000'000;
        const std::string output = argc > 10 ? argv[10] : std::string();
        if (coarseStep <= 0 || refineStep <= 0 || radius < 0
                || radius % refineStep != 0 || coarseCapacity == 0) {
            std::fprintf(stderr,
                    "steps and capacity must be positive; radius must be "
                    "nonnegative and divisible by refineStep\n");
            return 2;
        }
        runTileRefineDominant(seed, coarseStep, coarseThreshold, radius,
                              refineStep, strictThreshold, topK,
                              coarseCapacity, output);
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "tile-refine-batch") {
        if (argc < 3 || argc > 10) {
            std::fprintf(stderr,
                    "usage: tile-refine-batch <manifest.txt> "
                    "[coarseStep=32] [coarseThreshold=0.9] [radius=32] "
                    "[refineStep=4] [strictThreshold=1.0] [topK=0] "
                    "[coarseCapacity=1000000]\n"
                    "manifest: one '<seed> [output.bin]' job per line; "
                    "blank lines and # comments are ignored; '-' discards "
                    "the candidate output\n");
            return 2;
        }
        const std::string manifest = argv[2];
        const int32_t coarseStep = argc > 3
                ? int32_t(parseSigned(argv[3])) : 32;
        const double coarseThreshold = argc > 4
                ? std::strtod(argv[4], nullptr) : 0.9;
        const int32_t radius = argc > 5
                ? int32_t(parseSigned(argv[5])) : 32;
        const int32_t refineStep = argc > 6
                ? int32_t(parseSigned(argv[6])) : 4;
        const double strictThreshold = argc > 7
                ? std::strtod(argv[7], nullptr) : 1.0;
        const uint64_t topK = argc > 8 ? parseUnsigned(argv[8]) : 0;
        const uint64_t coarseCapacity = argc > 9
                ? parseUnsigned(argv[9]) : 1'000'000;
        if (coarseStep <= 0 || refineStep <= 0 || radius < 0
                || radius % refineStep != 0 || coarseCapacity == 0) {
            std::fprintf(stderr,
                    "steps and capacity must be positive; radius must be "
                    "nonnegative and divisible by refineStep\n");
            return 2;
        }
        runTileRefineBatchDominant(
                manifest, coarseStep, coarseThreshold, radius, refineStep,
                strictThreshold, topK, coarseCapacity);
        return 0;
    }
    // Probe and mother-profile modes are intentionally unchanged fallbacks.
    if (argc >= 2 && (std::string(argv[1]) == "probe"
            || std::string(argv[1]) == "mother-profile"
            || std::string(argv[1]) == "mother-profile-batch")) {
        return base3d_grid_scan_baseline_main(argc, argv);
    }
    if (argc < 3) {
        std::fprintf(stderr,
                "usage: <seed> <count> [step=64] [startIndex=0] [threshold=0.9] [capacity=1000000] [output.bin]\n");
        return 2;
    }
    const int64_t seed = parseSigned(argv[1]);
    const uint64_t count = parseUnsigned(argv[2]);
    const int32_t step = argc > 3 ? int32_t(parseSigned(argv[3])) : 64;
    const uint64_t start = argc > 4 ? parseUnsigned(argv[4]) : 0;
    const double threshold = argc > 5 ? std::strtod(argv[5], nullptr) : 0.9;
    const uint64_t capacity = argc > 6 ? parseUnsigned(argv[6]) : 1'000'000;
    const std::string output = argc > 7 ? argv[7] : std::string();
    if (step <= 0 || count == 0 || capacity == 0) {
        std::fprintf(stderr, "step, count and capacity must be positive\n");
        return 2;
    }
    runScanDominant(seed, step, start, count, threshold, capacity, output);
    return 0;
}

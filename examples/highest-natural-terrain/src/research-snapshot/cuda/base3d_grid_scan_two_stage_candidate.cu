// Offline lossy two-stage seed-propensity prototype.
//
// Stage 1 scores every seed on a prefix of the production point set and keeps
// a deliberately broad shortlist. Stage 2 recomputes the complete production
// point set only for that shortlist, then emits the ordinary final top rows.
// Other modes fall back to the reviewed strict dominant-octave candidate.

#include "../build/cuda/base3d_grid_scan_dominant_candidate_renamed.generated.cu"

namespace two_stage_propensity {

using dominant_threshold::REJECTED;
using dominant_threshold::evaluate;

__global__ void seedPropensityListKernelDominant(
        const int64_t* seeds,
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
    const int64_t seed = seeds[globalIndex];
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

// The production negative epoch must enumerate startSeed, startSeed-1, ...
// rather than merely putting a negative label on an ascending range.  Keep the
// original ascending kernel untouched for byte-for-byte regression coverage;
// this kernel is used only when the host explicitly requests direction -1.
__global__ void seedPropensityDescendingKernelDominant(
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
    const int64_t seed = startSeed - int64_t(globalIndex);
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

bool betterPropensity(
        const SeedPropensityResult& a, const SeedPropensityResult& b) {
    if (a.over08 != b.over08) return a.over08 > b.over08;
    if (a.over09 != b.over09) return a.over09 > b.over09;
    if (a.maximum != b.maximum) return a.maximum > b.maximum;
    return a.seed < b.seed;
}

void writePropensityRows(
        const std::vector<SeedPropensityResult>& selected,
        uint32_t pointCount,
        const std::string& outputPath) {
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
}

void runTwoStagePropensity(
        int64_t startSeed,
        uint64_t count,
        uint32_t stage1Points,
        uint64_t stage1Keep,
        uint32_t finalPoints,
        uint32_t n08Minimum,
        uint64_t maximumSelected,
        const std::string& outputPath,
        uint32_t seedBatch,
        int seedDirection = 1) {
    if (count == 0 || stage1Points >= finalPoints || stage1Keep == 0
            || stage1Keep > count || maximumSelected > stage1Keep
            || (seedDirection != 1 && seedDirection != -1)) {
        std::fprintf(stderr,
                "require stage1Points < finalPoints, 0 < stage1Keep <= count, "
                "final top <= stage1Keep, and seed direction +/-1\n");
        std::exit(2);
    }
    if (count > uint64_t(std::numeric_limits<size_t>::max()
                         / sizeof(SeedPropensityResult))) {
        std::fprintf(stderr, "seed result allocation is too large\n");
        std::exit(2);
    }
    if (count - 1 > uint64_t(std::numeric_limits<int64_t>::max())) {
        std::fprintf(stderr, "directed seed span exceeds signed 64-bit range\n");
        std::exit(2);
    }
    const int64_t seedSpan = int64_t(count - 1);
    if ((seedDirection == 1
                && startSeed > std::numeric_limits<int64_t>::max() - seedSpan)
            || (seedDirection == -1
                && startSeed < std::numeric_limits<int64_t>::min() + seedSpan)) {
        std::fprintf(stderr, "directed seed range overflows signed 64-bit\n");
        std::exit(2);
    }
    const int64_t endSeed = seedDirection == 1
            ? startSeed + seedSpan : startSeed - seedSpan;

    std::vector<int32_t> xs;
    std::vector<int32_t> zs;
    makePropensityPoints(finalPoints, xs, zs);
    const auto wallStarted = std::chrono::steady_clock::now();

    int32_t* deviceX = nullptr;
    int32_t* deviceZ = nullptr;
    SeedPropensityResult* deviceStage1 = nullptr;
    checkCuda(cudaMalloc(&deviceX, xs.size() * sizeof(int32_t)),
              "cudaMalloc two-stage X");
    checkCuda(cudaMalloc(&deviceZ, zs.size() * sizeof(int32_t)),
              "cudaMalloc two-stage Z");
    checkCuda(cudaMalloc(&deviceStage1,
                         size_t(count) * sizeof(SeedPropensityResult)),
              "cudaMalloc stage1 results");
    checkCuda(cudaMemcpy(deviceX, xs.data(), xs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy two-stage X");
    checkCuda(cudaMemcpy(deviceZ, zs.data(), zs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy two-stage Z");

    cudaEvent_t stage1Start = nullptr;
    cudaEvent_t stage1Stop = nullptr;
    checkCuda(cudaEventCreate(&stage1Start), "create stage1 start event");
    checkCuda(cudaEventCreate(&stage1Stop), "create stage1 stop event");
    checkCuda(cudaEventRecord(stage1Start), "record stage1 start");
    for (uint64_t offset = 0; offset < count; offset += seedBatch) {
        const uint32_t current = uint32_t(std::min<uint64_t>(
                seedBatch, count - offset));
        if (seedDirection == 1) {
            dominant_candidate::seedPropensityKernelDominant<<<current, THREADS>>>(
                    startSeed, offset, deviceX, deviceZ, stage1Points,
                    deviceStage1 + offset);
        } else {
            seedPropensityDescendingKernelDominant<<<current, THREADS>>>(
                    startSeed, offset, deviceX, deviceZ, stage1Points,
                    deviceStage1 + offset);
        }
        checkCuda(cudaGetLastError(), "two-stage stage1 launch");
    }
    checkCuda(cudaEventRecord(stage1Stop), "record stage1 stop");
    checkCuda(cudaEventSynchronize(stage1Stop), "wait for stage1");
    float stage1Milliseconds = 0.0F;
    checkCuda(cudaEventElapsedTime(
            &stage1Milliseconds, stage1Start, stage1Stop),
            "measure stage1");

    std::vector<SeedPropensityResult> stage1(static_cast<size_t>(count));
    checkCuda(cudaMemcpy(stage1.data(), deviceStage1,
                         stage1.size() * sizeof(SeedPropensityResult),
                         cudaMemcpyDeviceToHost), "copy stage1 results");
    cudaFree(deviceStage1);
    cudaEventDestroy(stage1Stop);
    cudaEventDestroy(stage1Start);

    // This is intentionally checked before sorting.  The CUDA result slot is
    // the raw-seed offset, so exact equality proves that a negative campaign
    // really enumerated start,start-1,... and did not merely use a negative
    // campaign label around the legacy ascending kernel.
    for (uint64_t index = 0; index < count; ++index) {
        const int64_t expected = seedDirection == 1
                ? startSeed + int64_t(index)
                : startSeed - int64_t(index);
        const int64_t actual = stage1[size_t(index)].seed;
        if (actual != expected) {
            std::fprintf(stderr,
                    "seed mapping mismatch index=%llu expected=%lld actual=%lld\n",
                    static_cast<unsigned long long>(index),
                    static_cast<long long>(expected),
                    static_cast<long long>(actual));
            std::exit(5);
        }
    }
    std::fprintf(stderr,
            "seedMappingValidated=1 startSeed=%lld endSeed=%lld "
            "seedDirection=%d count=%llu\n",
            static_cast<long long>(startSeed), static_cast<long long>(endSeed),
            seedDirection, static_cast<unsigned long long>(count));
    std::sort(stage1.begin(), stage1.end(), betterPropensity);
    stage1.resize(size_t(stage1Keep));

    std::vector<int64_t> stage2Seeds;
    stage2Seeds.reserve(stage1.size());
    for (const SeedPropensityResult& row : stage1) {
        stage2Seeds.push_back(row.seed);
    }
    int64_t* deviceSeeds = nullptr;
    SeedPropensityResult* deviceStage2 = nullptr;
    checkCuda(cudaMalloc(&deviceSeeds,
                         stage2Seeds.size() * sizeof(int64_t)),
              "cudaMalloc stage2 seeds");
    checkCuda(cudaMalloc(&deviceStage2,
                         stage2Seeds.size() * sizeof(SeedPropensityResult)),
              "cudaMalloc stage2 results");
    checkCuda(cudaMemcpy(deviceSeeds, stage2Seeds.data(),
                         stage2Seeds.size() * sizeof(int64_t),
                         cudaMemcpyHostToDevice), "copy stage2 seeds");

    cudaEvent_t stage2Start = nullptr;
    cudaEvent_t stage2Stop = nullptr;
    checkCuda(cudaEventCreate(&stage2Start), "create stage2 start event");
    checkCuda(cudaEventCreate(&stage2Stop), "create stage2 stop event");
    checkCuda(cudaEventRecord(stage2Start), "record stage2 start");
    for (uint64_t offset = 0; offset < stage2Seeds.size();
            offset += seedBatch) {
        const uint32_t current = uint32_t(std::min<uint64_t>(
                seedBatch, stage2Seeds.size() - offset));
        seedPropensityListKernelDominant<<<current, THREADS>>>(
                deviceSeeds, offset, deviceX, deviceZ, finalPoints,
                deviceStage2 + offset);
        checkCuda(cudaGetLastError(), "two-stage stage2 launch");
    }
    checkCuda(cudaEventRecord(stage2Stop), "record stage2 stop");
    checkCuda(cudaEventSynchronize(stage2Stop), "wait for stage2");
    float stage2Milliseconds = 0.0F;
    checkCuda(cudaEventElapsedTime(
            &stage2Milliseconds, stage2Start, stage2Stop),
            "measure stage2");

    std::vector<SeedPropensityResult> stage2(stage2Seeds.size());
    checkCuda(cudaMemcpy(stage2.data(), deviceStage2,
                         stage2.size() * sizeof(SeedPropensityResult),
                         cudaMemcpyDeviceToHost), "copy stage2 results");
    cudaEventDestroy(stage2Stop);
    cudaEventDestroy(stage2Start);
    cudaFree(deviceStage2);
    cudaFree(deviceSeeds);
    cudaFree(deviceZ);
    cudaFree(deviceX);

    std::vector<SeedPropensityResult> selected;
    selected.reserve(stage2.size());
    for (const SeedPropensityResult& result : stage2) {
        if (result.over08 >= n08Minimum) selected.push_back(result);
    }
    std::sort(selected.begin(), selected.end(), betterPropensity);
    const uint64_t thresholdHits = uint64_t(selected.size());
    std::vector<uint64_t> n08Histogram(size_t(finalPoints) + 1, 0);
    for (const SeedPropensityResult& result : stage2) {
        if (result.over08 <= finalPoints) ++n08Histogram[result.over08];
    }
    const uint64_t cutoffRank = maximumSelected == 0
            ? uint64_t(selected.size())
            : std::min<uint64_t>(maximumSelected, selected.size());
    const bool hasCutoff = cutoffRank != 0;
    const SeedPropensityResult cutoff = hasCutoff
            ? selected[size_t(cutoffRank - 1)]
            : SeedPropensityResult{0, 0, 0, 0, REJECTED};
    if (maximumSelected != 0 && selected.size() > maximumSelected) {
        selected.resize(size_t(maximumSelected));
    }
    writePropensityRows(selected, finalPoints, outputPath);

    std::fprintf(stderr,
            "stage2N08Histogram startSeed=%lld endSeed=%lld seedDirection=%d bins=",
            static_cast<long long>(startSeed), static_cast<long long>(endSeed),
            seedDirection);
    bool firstBin = true;
    for (size_t index = 0; index < n08Histogram.size(); ++index) {
        if (n08Histogram[index] == 0) continue;
        std::fprintf(stderr, "%s%llu:%llu", firstBin ? "" : ";",
                static_cast<unsigned long long>(index),
                static_cast<unsigned long long>(n08Histogram[index]));
        firstBin = false;
    }
    std::fprintf(stderr, "\n");

    const double wallSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - wallStarted).count();
    std::fprintf(stderr,
            "twoStagePropensity startSeed=%lld endSeed=%lld seedDirection=%d "
            "count=%llu stage1Points=%u "
            "stage1Keep=%llu finalPoints=%u n08Min=%u "
            "selectedByThreshold=%llu written=%llu seedBatch=%u "
            "cutoffRank=%llu cutoffSeed=%lld cutoffN08=%u cutoffN09=%u "
            "cutoffMax=%.9f "
            "stage1_gpu_ms=%.3f stage2_gpu_ms=%.3f total_gpu_ms=%.3f "
            "wall_s=%.6f rate=%.1f_seeds/s output=%s\n",
            static_cast<long long>(startSeed),
            static_cast<long long>(endSeed), seedDirection,
            static_cast<unsigned long long>(count), stage1Points,
            static_cast<unsigned long long>(stage1Keep), finalPoints,
            n08Minimum, static_cast<unsigned long long>(thresholdHits),
            static_cast<unsigned long long>(selected.size()), seedBatch,
            static_cast<unsigned long long>(cutoffRank),
            static_cast<long long>(cutoff.seed), cutoff.over08, cutoff.over09,
            double(cutoff.maximum),
            stage1Milliseconds, stage2Milliseconds,
            stage1Milliseconds + stage2Milliseconds, wallSeconds,
            double(count) / wallSeconds, outputPath.c_str());
}

}  // namespace two_stage_propensity

#ifndef BASE3D_TWO_STAGE_NO_MAIN
int main(int argc, char** argv) {
    if (argc >= 2 && std::string(argv[1]) == "seed-propensity-two-stage") {
        if (argc < 4 || argc > 11) {
            std::fprintf(stderr,
                    "usage: seed-propensity-two-stage <startSeed> <count> "
                    "[stage1Points=2500] [stage1Keep=5000] "
                    "[finalPoints=10000] [n08Min=10] [topN=100] "
                    "[output.csv=-] [seedBatch=2048]\n");
            return 2;
        }
        const int64_t startSeed = parseSigned(argv[2]);
        const uint64_t count = parseUnsigned(argv[3]);
        const uint64_t stage1PointsRaw = argc > 4
                ? parseUnsigned(argv[4]) : 2500;
        const uint64_t stage1Keep = argc > 5
                ? parseUnsigned(argv[5]) : 5000;
        const uint64_t finalPointsRaw = argc > 6
                ? parseUnsigned(argv[6]) : 10000;
        const uint64_t n08Raw = argc > 7 ? parseUnsigned(argv[7]) : 10;
        const uint64_t topN = argc > 8 ? parseUnsigned(argv[8]) : 100;
        const std::string output = argc > 9 ? argv[9] : std::string("-");
        const uint64_t seedBatchRaw = argc > 10
                ? parseUnsigned(argv[10]) : 2048;
        if (count == 0 || stage1PointsRaw == 0 || finalPointsRaw == 0
                || stage1PointsRaw > std::numeric_limits<uint32_t>::max()
                || finalPointsRaw > std::numeric_limits<uint32_t>::max()
                || n08Raw > std::numeric_limits<uint32_t>::max()
                || seedBatchRaw == 0
                || seedBatchRaw > uint64_t(std::numeric_limits<int>::max())) {
            std::fprintf(stderr, "invalid two-stage launch dimensions\n");
            return 2;
        }
        two_stage_propensity::runTwoStagePropensity(
                startSeed, count, uint32_t(stage1PointsRaw), stage1Keep,
                uint32_t(finalPointsRaw), uint32_t(n08Raw), topN, output,
                uint32_t(seedBatchRaw));
        return 0;
    }
    return base3d_dominant_candidate_main(argc, argv);
}
#endif

// Offline candidate: cheap seed-level dominant-phase gate, then the existing
// dominant-octave two-stage propensity evaluator.
//
// The gate deliberately runs before TerrainState construction.  It derives
// only the Y-origin phases of lower/upper -15 and -14 with four precomputed
// xoroshiro GF(2) jumps, performs four tiny LUT reads, and atomically compacts
// survivors.  No Perlin permutation table is built for rejected seeds.

#define BASE3D_TWO_STAGE_NO_MAIN
#include "base3d_grid_scan_two_stage_candidate.cu"

#include <array>
#include <iomanip>
#include <numeric>

#include "../experiments/cheap_phase_gate_20260722/add32-lut-300m-train.cuh"

namespace phase_seed_gate {

constexpr int GATE_FEATURES = 4;
constexpr int GATE_BINS = 32;
constexpr int GATE_THREADS = 256;
constexpr int PERLIN_DRAWS_WITHOUT_REJECTION = 259;

// lower[0], upper[0], lower[1], upper[1] in construction-stream order.
constexpr int GATE_ORDINALS[GATE_FEATURES] = {15, 31, 14, 30};
constexpr double GATE_PHASE_ADDS[GATE_FEATURES] = {
    31.0 * 684.412 * 0x1.0p-15,
    31.0 * 684.412 * 0x1.0p-15,
    31.0 * 684.412 * 0x1.0p-14,
    31.0 * 684.412 * 0x1.0p-14,
};

struct LinearState {
    uint64_t lo;
    uint64_t hi;
};

struct GateModel {
    float intercept = 0.0F;
    std::array<float, GATE_FEATURES * GATE_BINS> weights{};
};

LinearState hostTransition(LinearState input) {
    const uint64_t oldLo = input.lo;
    const uint64_t mixedHi = input.hi ^ oldLo;
    return LinearState{
        rotl64(oldLo, 49) ^ mixedHi ^ (mixedHi << 21),
        rotl64(mixedHi, 28),
    };
}

using LinearTransform = std::array<LinearState, 128>;

LinearTransform identityTransform() {
    LinearTransform result{};
    for (int bit = 0; bit < 64; ++bit) result[bit].lo = UINT64_C(1) << bit;
    for (int bit = 64; bit < 128; ++bit) {
        result[bit].hi = UINT64_C(1) << (bit - 64);
    }
    return result;
}

LinearTransform transitionTransform() {
    LinearTransform result{};
    for (int bit = 0; bit < 128; ++bit) {
        const LinearState basis = bit < 64
                ? LinearState{UINT64_C(1) << bit, 0}
                : LinearState{0, UINT64_C(1) << (bit - 64)};
        result[bit] = hostTransition(basis);
    }
    return result;
}

LinearState applyHostTransform(
        const LinearTransform& transform, LinearState input) {
    LinearState result{0, 0};
    uint64_t bits = input.lo;
    while (bits != 0) {
        int bit = 0;
        uint64_t probe = bits;
        while ((probe & 1U) == 0) {
            ++bit;
            probe >>= 1;
        }
        result.lo ^= transform[bit].lo;
        result.hi ^= transform[bit].hi;
        bits &= bits - 1;
    }
    bits = input.hi;
    while (bits != 0) {
        int bit = 0;
        uint64_t probe = bits;
        while ((probe & 1U) == 0) {
            ++bit;
            probe >>= 1;
        }
        bit += 64;
        result.lo ^= transform[bit].lo;
        result.hi ^= transform[bit].hi;
        bits &= bits - 1;
    }
    return result;
}

LinearTransform composeAfter(
        const LinearTransform& after, const LinearTransform& before) {
    LinearTransform result{};
    for (int bit = 0; bit < 128; ++bit) {
        result[bit] = applyHostTransform(after, before[bit]);
    }
    return result;
}

LinearTransform powerTransform(uint64_t steps) {
    LinearTransform result = identityTransform();
    LinearTransform power = transitionTransform();
    while (steps != 0) {
        if ((steps & 1) != 0) result = composeAfter(power, result);
        power = composeAfter(power, power);
        steps >>= 1;
    }
    return result;
}

std::vector<LinearState> buildGateJumps() {
    std::vector<LinearState> result;
    result.reserve(GATE_FEATURES * 128);
    for (int feature = 0; feature < GATE_FEATURES; ++feature) {
        // +1 lands on the Y-origin draw after the X-origin draw.
        const uint64_t steps = uint64_t(GATE_ORDINALS[feature])
                * PERLIN_DRAWS_WITHOUT_REJECTION + 1;
        const LinearTransform transform = powerTransform(steps);
        result.insert(result.end(), transform.begin(), transform.end());
    }
    return result;
}

GateModel readGateModel(const std::string& path) {
    if (path == "builtin-add32") {
        GateModel model;
        model.intercept = cheap_phase_gate_add32::kIntercept;
        for (int feature = 0; feature < GATE_FEATURES; ++feature) {
            for (int bin = 0; bin < GATE_BINS; ++bin) {
                model.weights[feature * GATE_BINS + bin] =
                        cheap_phase_gate_add32::kWeight[feature][bin];
            }
        }
        return model;
    }
    std::ifstream input(path);
    if (!input) {
        std::fprintf(stderr, "failed opening gate model %s\n", path.c_str());
        std::exit(4);
    }
    std::string magic;
    int features = 0;
    int bins = 0;
    GateModel model;
    input >> magic >> features >> bins >> model.intercept;
    if (!input || magic != "PHASE_GATE_V1" || features != GATE_FEATURES
            || bins != GATE_BINS) {
        std::fprintf(stderr,
                "invalid gate model header in %s; expected "
                "PHASE_GATE_V1 4 32 <intercept>\n", path.c_str());
        std::exit(4);
    }
    for (float& weight : model.weights) input >> weight;
    std::string residue;
    if (!input || (input >> residue)) {
        std::fprintf(stderr,
                "gate model %s must contain exactly 128 weights\n",
                path.c_str());
        std::exit(4);
    }
    return model;
}

__device__ __forceinline__ LinearState applyDeviceTransform(
        const LinearState* transform, LinearState input) {
    LinearState result{0, 0};
#pragma unroll 1
    for (int bit = 0; bit < 64; ++bit) {
        const uint64_t mask = UINT64_C(0) - ((input.lo >> bit) & 1U);
        result.lo ^= transform[bit].lo & mask;
        result.hi ^= transform[bit].hi & mask;
    }
#pragma unroll 1
    for (int bit = 0; bit < 64; ++bit) {
        const uint64_t mask = UINT64_C(0) - ((input.hi >> bit) & 1U);
        result.lo ^= transform[64 + bit].lo & mask;
        result.hi ^= transform[64 + bit].hi & mask;
    }
    return result;
}

__device__ __forceinline__ uint64_t xoroshiroOutput(LinearState state) {
    return rotl64(state.lo + state.hi, 17) + state.lo;
}

__device__ __forceinline__ LinearState terrainLinearState(int64_t seed) {
    Xoroshiro128pp root{uint64_t(seed)};
    const uint64_t positionalLo = root.nextRaw();
    const uint64_t positionalHi = root.nextRaw();
    return LinearState{
        positionalLo ^ TERRAIN_HASH_LO,
        positionalHi ^ TERRAIN_HASH_HI,
    };
}

__device__ __forceinline__ int phaseBin(
        LinearState terrain,
        const LinearState* transform,
        double phaseAdd) {
    const LinearState skipped = applyDeviceTransform(transform, terrain);
    const uint64_t value = xoroshiroOutput(skipped);
    const double origin = double(value >> 11) * 0x1.0p-53 * 256.0;
    const double combined = origin + phaseAdd;
    const double phase = combined - floor(combined);
    const int bin = int(phase * GATE_BINS);
    return bin < GATE_BINS ? bin : GATE_BINS - 1;
}

__device__ __forceinline__ double devicePhaseAdd(int feature) {
    return feature < 2
            ? 31.0 * 684.412 * 0x1.0p-15
            : 31.0 * 684.412 * 0x1.0p-14;
}

__global__ void phaseGateKernel(
        int64_t startSeed,
        uint64_t count,
        int seedDirection,
        const LinearState* jumps,
        const float* weights,
        float intercept,
        float threshold,
        int64_t* survivors,
        unsigned long long* survivorCount) {
    const uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    if (index >= count) return;
    const int64_t seed = seedDirection == 1
            ? int64_t(uint64_t(startSeed) + index)
            : startSeed - int64_t(index);
    const LinearState terrain = terrainLinearState(seed);
    float score = intercept;
#pragma unroll
    for (int feature = 0; feature < GATE_FEATURES; ++feature) {
        const int bin = phaseBin(
                terrain, jumps + feature * 128, devicePhaseAdd(feature));
        score += weights[feature * GATE_BINS + bin];
    }
    if (score < threshold) return;
    const uint64_t slot = atomicAdd(survivorCount, 1ULL);
    survivors[slot] = seed;
}

void validateDirectedRange(int64_t startSeed, uint64_t count, int direction) {
    if (count == 0 || (direction != 1 && direction != -1)
            || count - 1 > uint64_t(std::numeric_limits<int64_t>::max())) {
        std::fprintf(stderr, "invalid directed phase-gate seed range\n");
        std::exit(2);
    }
    const int64_t span = int64_t(count - 1);
    if ((direction == 1
                && startSeed > std::numeric_limits<int64_t>::max() - span)
            || (direction == -1
                && startSeed < std::numeric_limits<int64_t>::min() + span)) {
        std::fprintf(stderr, "directed phase-gate seed range overflows int64\n");
        std::exit(2);
    }
}

void runPhaseTwoStage(
        int64_t startSeed,
        uint64_t count,
        uint32_t stage1Points,
        uint64_t stage1Keep,
        uint32_t finalPoints,
        uint32_t n08Minimum,
        uint64_t topN,
        float gateThreshold,
        const std::string& modelPath,
        const std::string& outputPath,
        uint32_t seedBatch,
        int seedDirection) {
    validateDirectedRange(startSeed, count, seedDirection);
    if (stage1Points == 0 || stage1Points >= finalPoints || stage1Keep == 0
            || topN == 0 || topN > stage1Keep) {
        std::fprintf(stderr, "invalid phase-gated two-stage dimensions\n");
        std::exit(2);
    }
    const auto wallStarted = std::chrono::steady_clock::now();
    const GateModel model = readGateModel(modelPath);
    const std::vector<LinearState> jumps = buildGateJumps();

    std::vector<int32_t> xs;
    std::vector<int32_t> zs;
    makePropensityPoints(finalPoints, xs, zs);

    int32_t* deviceX = nullptr;
    int32_t* deviceZ = nullptr;
    LinearState* deviceJumps = nullptr;
    float* deviceWeights = nullptr;
    int64_t* deviceSurvivors = nullptr;
    unsigned long long* deviceSurvivorCount = nullptr;
    checkCuda(cudaMalloc(&deviceX, xs.size() * sizeof(int32_t)),
              "cudaMalloc phase X");
    checkCuda(cudaMalloc(&deviceZ, zs.size() * sizeof(int32_t)),
              "cudaMalloc phase Z");
    checkCuda(cudaMalloc(&deviceJumps, jumps.size() * sizeof(LinearState)),
              "cudaMalloc phase jumps");
    checkCuda(cudaMalloc(&deviceWeights,
                         model.weights.size() * sizeof(float)),
              "cudaMalloc phase weights");
    checkCuda(cudaMalloc(&deviceSurvivors, count * sizeof(int64_t)),
              "cudaMalloc phase survivors");
    checkCuda(cudaMalloc(&deviceSurvivorCount,
                         sizeof(unsigned long long)),
              "cudaMalloc phase survivor count");
    checkCuda(cudaMemcpy(deviceX, xs.data(), xs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy phase X");
    checkCuda(cudaMemcpy(deviceZ, zs.data(), zs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy phase Z");
    checkCuda(cudaMemcpy(deviceJumps, jumps.data(),
                         jumps.size() * sizeof(LinearState),
                         cudaMemcpyHostToDevice), "copy phase jumps");
    checkCuda(cudaMemcpy(deviceWeights, model.weights.data(),
                         model.weights.size() * sizeof(float),
                         cudaMemcpyHostToDevice), "copy phase weights");
    checkCuda(cudaMemset(deviceSurvivorCount, 0,
                         sizeof(unsigned long long)),
              "clear phase survivor count");

    cudaEvent_t gateStart = nullptr;
    cudaEvent_t gateStop = nullptr;
    checkCuda(cudaEventCreate(&gateStart), "create phase gate start");
    checkCuda(cudaEventCreate(&gateStop), "create phase gate stop");
    checkCuda(cudaEventRecord(gateStart), "record phase gate start");
    const uint64_t gateBlocks = (count + GATE_THREADS - 1) / GATE_THREADS;
    phaseGateKernel<<<uint32_t(gateBlocks), GATE_THREADS>>>(
            startSeed, count, seedDirection, deviceJumps, deviceWeights,
            model.intercept, gateThreshold, deviceSurvivors,
            deviceSurvivorCount);
    checkCuda(cudaGetLastError(), "phase gate launch");
    checkCuda(cudaEventRecord(gateStop), "record phase gate stop");
    checkCuda(cudaEventSynchronize(gateStop), "wait for phase gate");
    float gateMilliseconds = 0.0F;
    checkCuda(cudaEventElapsedTime(
            &gateMilliseconds, gateStart, gateStop), "measure phase gate");
    unsigned long long survivorCountRaw = 0;
    checkCuda(cudaMemcpy(&survivorCountRaw, deviceSurvivorCount,
                         sizeof(survivorCountRaw), cudaMemcpyDeviceToHost),
              "copy phase survivor count");
    const uint64_t survivorCount = uint64_t(survivorCountRaw);
    if (survivorCount < topN || survivorCount > count) {
        std::fprintf(stderr,
                "phase gate survivor count %llu cannot supply top %llu\n",
                static_cast<unsigned long long>(survivorCount),
                static_cast<unsigned long long>(topN));
        std::exit(5);
    }

    SeedPropensityResult* deviceStage1 = nullptr;
    checkCuda(cudaMalloc(&deviceStage1,
                         survivorCount * sizeof(SeedPropensityResult)),
              "cudaMalloc phase stage1");
    cudaEvent_t stage1Start = nullptr;
    cudaEvent_t stage1Stop = nullptr;
    checkCuda(cudaEventCreate(&stage1Start), "create phase stage1 start");
    checkCuda(cudaEventCreate(&stage1Stop), "create phase stage1 stop");
    checkCuda(cudaEventRecord(stage1Start), "record phase stage1 start");
    for (uint64_t offset = 0; offset < survivorCount; offset += seedBatch) {
        const uint32_t current = uint32_t(std::min<uint64_t>(
                seedBatch, survivorCount - offset));
        two_stage_propensity::seedPropensityListKernelDominant
                <<<current, THREADS>>>(
                    deviceSurvivors, offset, deviceX, deviceZ,
                    stage1Points, deviceStage1 + offset);
        checkCuda(cudaGetLastError(), "phase stage1 launch");
    }
    checkCuda(cudaEventRecord(stage1Stop), "record phase stage1 stop");
    checkCuda(cudaEventSynchronize(stage1Stop), "wait for phase stage1");
    float stage1Milliseconds = 0.0F;
    checkCuda(cudaEventElapsedTime(
            &stage1Milliseconds, stage1Start, stage1Stop),
            "measure phase stage1");

    std::vector<SeedPropensityResult> stage1(
            static_cast<size_t>(survivorCount));
    checkCuda(cudaMemcpy(stage1.data(), deviceStage1,
                         stage1.size() * sizeof(SeedPropensityResult),
                         cudaMemcpyDeviceToHost), "copy phase stage1");
    std::sort(stage1.begin(), stage1.end(),
              two_stage_propensity::betterPropensity);
    const uint64_t stage2Count = std::min<uint64_t>(stage1Keep, survivorCount);
    stage1.resize(size_t(stage2Count));
    std::vector<int64_t> stage2Seeds;
    stage2Seeds.reserve(stage1.size());
    for (const SeedPropensityResult& row : stage1) {
        stage2Seeds.push_back(row.seed);
    }
    checkCuda(cudaMemcpy(deviceSurvivors, stage2Seeds.data(),
                         stage2Seeds.size() * sizeof(int64_t),
                         cudaMemcpyHostToDevice), "copy phase stage2 seeds");

    SeedPropensityResult* deviceStage2 = nullptr;
    checkCuda(cudaMalloc(&deviceStage2,
                         stage2Count * sizeof(SeedPropensityResult)),
              "cudaMalloc phase stage2");
    cudaEvent_t stage2Start = nullptr;
    cudaEvent_t stage2Stop = nullptr;
    checkCuda(cudaEventCreate(&stage2Start), "create phase stage2 start");
    checkCuda(cudaEventCreate(&stage2Stop), "create phase stage2 stop");
    checkCuda(cudaEventRecord(stage2Start), "record phase stage2 start");
    for (uint64_t offset = 0; offset < stage2Count; offset += seedBatch) {
        const uint32_t current = uint32_t(std::min<uint64_t>(
                seedBatch, stage2Count - offset));
        two_stage_propensity::seedPropensityListKernelDominant
                <<<current, THREADS>>>(
                    deviceSurvivors, offset, deviceX, deviceZ,
                    finalPoints, deviceStage2 + offset);
        checkCuda(cudaGetLastError(), "phase stage2 launch");
    }
    checkCuda(cudaEventRecord(stage2Stop), "record phase stage2 stop");
    checkCuda(cudaEventSynchronize(stage2Stop), "wait for phase stage2");
    float stage2Milliseconds = 0.0F;
    checkCuda(cudaEventElapsedTime(
            &stage2Milliseconds, stage2Start, stage2Stop),
            "measure phase stage2");

    std::vector<SeedPropensityResult> selected(
            static_cast<size_t>(stage2Count));
    checkCuda(cudaMemcpy(selected.data(), deviceStage2,
                         selected.size() * sizeof(SeedPropensityResult),
                         cudaMemcpyDeviceToHost), "copy phase stage2");
    selected.erase(std::remove_if(
            selected.begin(), selected.end(),
            [n08Minimum](const SeedPropensityResult& row) {
                return row.over08 < n08Minimum;
            }), selected.end());
    std::sort(selected.begin(), selected.end(),
              two_stage_propensity::betterPropensity);
    const uint64_t thresholdHits = uint64_t(selected.size());
    if (selected.size() > topN) selected.resize(size_t(topN));
    two_stage_propensity::writePropensityRows(
            selected, finalPoints, outputPath);

    cudaEventDestroy(stage2Stop);
    cudaEventDestroy(stage2Start);
    cudaEventDestroy(stage1Stop);
    cudaEventDestroy(stage1Start);
    cudaEventDestroy(gateStop);
    cudaEventDestroy(gateStart);
    cudaFree(deviceStage2);
    cudaFree(deviceStage1);
    cudaFree(deviceSurvivorCount);
    cudaFree(deviceSurvivors);
    cudaFree(deviceWeights);
    cudaFree(deviceJumps);
    cudaFree(deviceZ);
    cudaFree(deviceX);

    const int64_t endSeed = seedDirection == 1
            ? startSeed + int64_t(count - 1)
            : startSeed - int64_t(count - 1);
    const double wallSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - wallStarted).count();
    std::fprintf(stderr,
            "phaseTwoStage startSeed=%lld endSeed=%lld seedDirection=%d "
            "count=%llu gateThreshold=%.9g gateSurvivors=%llu "
            "gateRetention=%.9f stage1Points=%u stage1Keep=%llu "
            "stage2Count=%llu finalPoints=%u n08Min=%u "
            "selectedByThreshold=%llu written=%llu "
            "gate_gpu_ms=%.3f stage1_gpu_ms=%.3f stage2_gpu_ms=%.3f "
            "total_gpu_ms=%.3f wall_s=%.6f rate=%.1f_seeds/s "
            "model=%s output=%s\n",
            static_cast<long long>(startSeed), static_cast<long long>(endSeed),
            seedDirection, static_cast<unsigned long long>(count),
            double(gateThreshold),
            static_cast<unsigned long long>(survivorCount),
            double(survivorCount) / double(count), stage1Points,
            static_cast<unsigned long long>(stage1Keep),
            static_cast<unsigned long long>(stage2Count), finalPoints,
            n08Minimum, static_cast<unsigned long long>(thresholdHits),
            static_cast<unsigned long long>(selected.size()),
            gateMilliseconds, stage1Milliseconds, stage2Milliseconds,
            gateMilliseconds + stage1Milliseconds + stage2Milliseconds,
            wallSeconds, double(count) / wallSeconds,
            modelPath.c_str(), outputPath.c_str());
}

}  // namespace phase_seed_gate

#ifndef BASE3D_PHASE_GATE_NO_MAIN
int main(int argc, char** argv) {
    if (argc != 15 || std::string(argv[1]) != "seed-propensity-phase-two-stage") {
        std::fprintf(stderr,
                "usage: seed-propensity-phase-two-stage <startSeed> <count> "
                "<stage1Points> <stage1Keep> <finalPoints> <n08Min> <topN> "
                "<gateThreshold> <model.txt> <output.csv> <seedBatch> "
                "<seedDirection> <reserved=0>\n");
        return 2;
    }
    const int64_t startSeed = parseSigned(argv[2]);
    const uint64_t count = parseUnsigned(argv[3]);
    const uint64_t stage1Points = parseUnsigned(argv[4]);
    const uint64_t stage1Keep = parseUnsigned(argv[5]);
    const uint64_t finalPoints = parseUnsigned(argv[6]);
    const uint64_t n08Minimum = parseUnsigned(argv[7]);
    const uint64_t topN = parseUnsigned(argv[8]);
    char* end = nullptr;
    const float gateThreshold = std::strtof(argv[9], &end);
    if (!end || *end != '\0' || !std::isfinite(gateThreshold)
            || parseUnsigned(argv[14]) != 0
            || stage1Points > std::numeric_limits<uint32_t>::max()
            || finalPoints > std::numeric_limits<uint32_t>::max()
            || n08Minimum > std::numeric_limits<uint32_t>::max()
            || parseUnsigned(argv[12]) > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr, "invalid phase-gate numeric argument\n");
        return 2;
    }
    const int direction = int(parseSigned(argv[13]));
    phase_seed_gate::runPhaseTwoStage(
            startSeed, count, uint32_t(stage1Points), stage1Keep,
            uint32_t(finalPoints), uint32_t(n08Minimum), topN,
            gateThreshold, argv[10], argv[11], uint32_t(parseUnsigned(argv[12])),
            direction);
    return 0;
}
#endif

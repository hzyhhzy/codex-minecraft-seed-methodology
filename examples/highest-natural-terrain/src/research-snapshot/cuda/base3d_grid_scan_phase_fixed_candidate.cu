// Offline candidate for continuous fixed-threshold seed screening.
//
// A four-phase gate, or the staged -15/-14/-13 six-phase gate, first compacts
// a directed 1M/10M raw-seed tile.  Every survivor is then scored on the
// requested 5k/10k spatial point set.  Results are accepted by one explicit
// lexicographic cutoff and are never ranked or truncated.  The output
// cardinality is therefore allowed to vary per tile.

#define BASE3D_PHASE_GATE_NO_MAIN
#include "base3d_grid_scan_phase_gate_candidate.cu"

#define PROGRESSIVE_PHASE_GATE_NO_MAIN
#include "progressive_phase_gate_stream.cu"

#include <map>
#include <stdexcept>
#include <tuple>
#include <unordered_set>

namespace phase_fixed_stream {

constexpr int PHASE_FEATURES = 4;
constexpr int PERLIN_DRAWS = 259;

struct U128 {
    uint64_t lo;
    uint64_t hi;
};

struct FourJumpMasks {
    U128 mask[PHASE_FEATURES];
};

__device__ __constant__ float DEVICE_PHASE_INTERCEPT;
__device__ __constant__ float DEVICE_PHASE_WEIGHT[PHASE_FEATURES][32];

__host__ __device__ __forceinline__ U128 transition(U128 input) {
    const uint64_t mixedHi = input.hi ^ input.lo;
    return U128{
        rotl64(input.lo, 49) ^ mixedHi ^ (mixedHi << 21),
        rotl64(mixedHi, 28),
    };
}

__host__ __device__ __forceinline__ uint64_t rngOutput(U128 input) {
    return rotl64(input.lo + input.hi, 17) + input.lo;
}

__host__ __device__ __forceinline__ U128 xor128(U128 a, U128 b) {
    return U128{a.lo ^ b.lo, a.hi ^ b.hi};
}

__host__ __device__ __forceinline__ bool bit128(U128 x, int bit) {
    return bit < 64 ? ((x.lo >> bit) & 1) != 0
                    : ((x.hi >> (bit - 64)) & 1) != 0;
}

U128 unit128(int bit) {
    return bit < 64 ? U128{uint64_t(1) << bit, 0}
                    : U128{0, uint64_t(1) << (bit - 64)};
}

U128 advance(U128 state, int steps) {
    while (steps-- > 0) state = transition(state);
    return state;
}

U128 terrainState(int64_t seed) {
    Xoroshiro128pp root{uint64_t(seed)};
    const uint64_t positionalLo = root.nextRaw();
    const uint64_t positionalHi = root.nextRaw();
    return U128{positionalLo ^ TERRAIN_HASH_LO,
                positionalHi ^ TERRAIN_HASH_HI};
}

// Express a large xoroshiro jump as a polynomial of degree <128 in the state
// transition.  Four target jumps can then share one 128-transition walk in a
// GPU thread instead of applying four independent 128x128 basis transforms.
U128 jumpPolynomial(int steps) {
    std::array<U128, 128> pivotVector{};
    std::array<U128, 128> pivotCoefficient{};
    std::array<bool, 128> present{};
    U128 vector{1, 0};
    for (int column = 0; column < 128; ++column) {
        U128 reduced = vector;
        U128 coefficient = unit128(column);
        bool installed = false;
        for (int bit = 0; bit < 128; ++bit) {
            if (!bit128(reduced, bit)) continue;
            if (present[bit]) {
                reduced = xor128(reduced, pivotVector[bit]);
                coefficient = xor128(
                        coefficient, pivotCoefficient[bit]);
            } else {
                present[bit] = true;
                pivotVector[bit] = reduced;
                pivotCoefficient[bit] = coefficient;
                installed = true;
                break;
            }
        }
        if (!installed) {
            throw std::runtime_error("xoroshiro transition is not cyclic");
        }
        vector = transition(vector);
    }
    U128 target = advance(U128{1, 0}, steps);
    U128 answer{0, 0};
    for (int bit = 0; bit < 128; ++bit) {
        if (!bit128(target, bit)) continue;
        if (!present[bit]) {
            throw std::runtime_error("xoroshiro transition is singular");
        }
        target = xor128(target, pivotVector[bit]);
        answer = xor128(answer, pivotCoefficient[bit]);
    }
    if ((target.lo | target.hi) != 0) {
        throw std::runtime_error("xoroshiro jump solve failed");
    }
    return answer;
}

U128 applyPolynomial(U128 input, U128 polynomial) {
    U128 result{0, 0};
    for (int bit = 0; bit < 128; ++bit) {
        if (bit128(polynomial, bit)) result = xor128(result, input);
        input = transition(input);
    }
    return result;
}

FourJumpMasks makeJumpMasks() {
    constexpr int skips[PHASE_FEATURES] = {
        15 * PERLIN_DRAWS + 1,
        31 * PERLIN_DRAWS + 1,
        14 * PERLIN_DRAWS + 1,
        30 * PERLIN_DRAWS + 1,
    };
    FourJumpMasks result{};
    for (int feature = 0; feature < PHASE_FEATURES; ++feature) {
        result.mask[feature] = jumpPolynomial(skips[feature]);
    }
    for (int seed = 0; seed < 8; ++seed) {
        const U128 state = terrainState(seed * 7919 + 17);
        for (int feature = 0; feature < PHASE_FEATURES; ++feature) {
            const U128 expected = advance(state, skips[feature]);
            const U128 actual = applyPolynomial(
                    state, result.mask[feature]);
            if (expected.lo != actual.lo || expected.hi != actual.hi) {
                throw std::runtime_error("xoroshiro jump self-test failed");
            }
        }
    }
    return result;
}

__device__ __forceinline__ void jumpFour(
        U128 state, const FourJumpMasks& jumps,
        U128 (&output)[PHASE_FEATURES]) {
#pragma unroll
    for (int feature = 0; feature < PHASE_FEATURES; ++feature) {
        output[feature] = U128{0, 0};
    }
#pragma unroll 1
    for (int bit = 0; bit < 128; ++bit) {
#pragma unroll
        for (int feature = 0; feature < PHASE_FEATURES; ++feature) {
            if (bit128(jumps.mask[feature], bit)) {
                output[feature].lo ^= state.lo;
                output[feature].hi ^= state.hi;
            }
        }
        state = transition(state);
    }
}

__device__ __forceinline__ U128 deviceTerrainState(int64_t seed) {
    Xoroshiro128pp root{uint64_t(seed)};
    const uint64_t positionalLo = root.nextRaw();
    const uint64_t positionalHi = root.nextRaw();
    return U128{positionalLo ^ TERRAIN_HASH_LO,
                positionalHi ^ TERRAIN_HASH_HI};
}

__global__ void phaseFixedGateKernel(
        int64_t startSeed,
        uint64_t count,
        int seedDirection,
        FourJumpMasks jumps,
        float threshold,
        int64_t* survivors,
        uint32_t* survivorCount) {
    const uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    if (index >= count) return;
    const int64_t seed = seedDirection == 1
            ? int64_t(uint64_t(startSeed) + index)
            : startSeed - int64_t(index);
    U128 states[PHASE_FEATURES];
    jumpFour(deviceTerrainState(seed), jumps, states);
    float score = DEVICE_PHASE_INTERCEPT;
#pragma unroll
    for (int feature = 0; feature < PHASE_FEATURES; ++feature) {
        const double originY = double(rngOutput(states[feature]) >> 11)
                * 0x1.0p-53 * 256.0;
        const double phaseAdd = feature < 2
                ? 31.0 * 684.412 * 0x1.0p-15
                : 31.0 * 684.412 * 0x1.0p-14;
        const double shifted = originY + phaseAdd;
        const double phase = shifted - floor(shifted);
        int bin = int(phase * 32.0);
        if (bin < 0) bin = 0;
        if (bin > 31) bin = 31;
        score += DEVICE_PHASE_WEIGHT[feature][bin];
    }
    if (score >= threshold) {
        const uint32_t slot = atomicAdd(survivorCount, uint32_t(1));
        survivors[slot] = seed;
    }
}

struct LexicographicCutoff {
    uint32_t over08;
    uint32_t over09;
    float maximum;
};

bool accepted(
        const SeedPropensityResult& row,
        const LexicographicCutoff& cutoff) {
    if (row.over08 != cutoff.over08) return row.over08 > cutoff.over08;
    if (row.over09 != cutoff.over09) return row.over09 > cutoff.over09;
    return row.maximum >= cutoff.maximum;
}

uint64_t directedOffset(
        int64_t startSeed, int64_t seed, int seedDirection) {
    // Unsigned subtraction intentionally provides exact two's-complement
    // distance even for ranges crossing zero or touching Long.MIN/MAX.
    return seedDirection == 1
            ? uint64_t(seed) - uint64_t(startSeed)
            : uint64_t(startSeed) - uint64_t(seed);
}

FILE* openOutput(const std::string& path) {
    if (path.empty() || path == "-") return stdout;
    FILE* output = std::fopen(path.c_str(), "wb");
    if (!output) {
        std::fprintf(stderr, "failed opening %s\n", path.c_str());
        std::exit(4);
    }
    return output;
}

void closeOutput(FILE* output, const std::string& path) {
    if (output == stdout) {
        std::fflush(stdout);
    } else if (std::fclose(output) != 0) {
        std::fprintf(stderr, "failed closing %s\n", path.c_str());
        std::exit(4);
    }
}

void writeHits(
        const std::vector<SeedPropensityResult>& rows,
        int64_t startSeed,
        uint64_t rawCount,
        int seedDirection,
        uint32_t pointCount,
        const LexicographicCutoff& cutoff,
        const std::string& path) {
    FILE* output = openOutput(path);
    std::fprintf(output, "raw_offset,seed,points,n07,n08,n09,max\n");
    std::unordered_set<int64_t> seen;
    seen.reserve(rows.size());
    for (const SeedPropensityResult& row : rows) {
        const uint64_t offset = directedOffset(
                startSeed, row.seed, seedDirection);
        if (offset >= rawCount || !seen.insert(row.seed).second
                || !accepted(row, cutoff)) {
            std::fprintf(stderr,
                    "invalid or duplicate fixed-threshold result seed=%lld "
                    "offset=%llu\n",
                    static_cast<long long>(row.seed),
                    static_cast<unsigned long long>(offset));
            std::exit(5);
        }
        std::fprintf(output, "%llu,%lld,%u,%u,%u,%u,%.9f\n",
                static_cast<unsigned long long>(offset),
                static_cast<long long>(row.seed), pointCount, row.over07,
                row.over08, row.over09, double(row.maximum));
    }
    closeOutput(output, path);
}

void writeHistogram(
        const std::vector<SeedPropensityResult>& rows,
        const std::string& path) {
    // Joint bins preserve enough information to retune the complete
    // (n08,n09,max) cutoff offline.  max is floored to 0.001-wide buckets.
    std::map<std::tuple<uint32_t, uint32_t, int32_t>, uint64_t> bins;
    for (const SeedPropensityResult& row : rows) {
        int32_t maximumMilli = std::numeric_limits<int32_t>::min();
        if (row.maximum != dominant_threshold::REJECTED) {
            const double scaled = std::floor(double(row.maximum) * 1000.0);
            if (scaled < double(std::numeric_limits<int32_t>::min())
                    || scaled > double(std::numeric_limits<int32_t>::max())) {
                std::fprintf(stderr, "non-finite histogram maximum\n");
                std::exit(5);
            }
            maximumMilli = int32_t(scaled);
        }
        ++bins[std::make_tuple(row.over08, row.over09, maximumMilli)];
    }
    FILE* output = openOutput(path);
    std::fprintf(output, "n08,n09,max_floor_milli,count\n");
    for (const auto& entry : bins) {
        std::fprintf(output, "%u,%u,%d,%llu\n",
                std::get<0>(entry.first), std::get<1>(entry.first),
                std::get<2>(entry.first),
                static_cast<unsigned long long>(entry.second));
    }
    closeOutput(output, path);
}

void run(
        int64_t startSeed,
        uint64_t count,
        uint32_t pointCount,
        LexicographicCutoff cutoff,
        float gateThreshold,
        const std::string& modelPath,
        const std::string& outputPath,
        const std::string& histogramPath,
        uint32_t seedBatch,
        int seedDirection) {
    phase_seed_gate::validateDirectedRange(startSeed, count, seedDirection);
    const bool progressiveGate = modelPath == "builtin-progressive6";
    if (pointCount == 0 || seedBatch == 0
            || count > uint64_t(std::numeric_limits<uint32_t>::max())
            || seedBatch > uint32_t(std::numeric_limits<int>::max())
            || cutoff.over08 > pointCount || cutoff.over09 > pointCount
            || !std::isfinite(cutoff.maximum)
            || !std::isfinite(gateThreshold)
            || (progressiveGate
                && std::fabs(gateThreshold
                    - progressive_phase_add32::kThreshold13) > 1.0e-6F)
            || outputPath == histogramPath) {
        std::fprintf(stderr, "invalid fixed-threshold dimensions or paths\n");
        std::exit(2);
    }
    const auto wallStarted = std::chrono::steady_clock::now();
    phase_seed_gate::GateModel model{};
    FourJumpMasks jumpMasks{};
    progressive_phase_stream::SixJumpMasks progressiveJumpMasks{};
    if (progressiveGate) {
        progressiveJumpMasks = progressive_phase_stream::makeMasks();
    } else {
        model = phase_seed_gate::readGateModel(modelPath);
        jumpMasks = makeJumpMasks();
    }

    std::vector<int32_t> xs;
    std::vector<int32_t> zs;
    makePropensityPoints(pointCount, xs, zs);

    int32_t* deviceX = nullptr;
    int32_t* deviceZ = nullptr;
    int64_t* deviceSurvivors = nullptr;
    uint32_t* deviceSurvivorCount = nullptr;
    progressive_phase_stream::StageRecord* deviceProgressive15 = nullptr;
    progressive_phase_stream::StageRecord* deviceProgressive14 = nullptr;
    unsigned long long* deviceProgressiveCounts = nullptr;
    checkCuda(cudaMalloc(&deviceX, xs.size() * sizeof(int32_t)),
              "cudaMalloc fixed X");
    checkCuda(cudaMalloc(&deviceZ, zs.size() * sizeof(int32_t)),
              "cudaMalloc fixed Z");
    checkCuda(cudaMalloc(&deviceSurvivors, count * sizeof(int64_t)),
              "cudaMalloc fixed phase survivors");
    if (progressiveGate) {
        checkCuda(cudaMalloc(&deviceProgressive15,
                             count * sizeof(*deviceProgressive15)),
                  "cudaMalloc progressive stage15");
        checkCuda(cudaMalloc(&deviceProgressive14,
                             count * sizeof(*deviceProgressive14)),
                  "cudaMalloc progressive stage14");
        checkCuda(cudaMalloc(&deviceProgressiveCounts,
                             3 * sizeof(unsigned long long)),
                  "cudaMalloc progressive counts");
    } else {
        checkCuda(cudaMalloc(&deviceSurvivorCount,
                             sizeof(uint32_t)),
                  "cudaMalloc fixed survivor count");
    }
    checkCuda(cudaMemcpy(deviceX, xs.data(), xs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy fixed X");
    checkCuda(cudaMemcpy(deviceZ, zs.data(), zs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy fixed Z");
    if (progressiveGate) {
        checkCuda(cudaMemcpyToSymbol(
                         progressive_phase_stream::DEVICE_WEIGHT15,
                         progressive_phase_add32::kWeight15,
                         sizeof(progressive_phase_add32::kWeight15)),
                  "copy progressive stage15 weights");
        checkCuda(cudaMemcpyToSymbol(
                         progressive_phase_stream::DEVICE_WEIGHT14,
                         progressive_phase_add32::kWeight14,
                         sizeof(progressive_phase_add32::kWeight14)),
                  "copy progressive stage14 weights");
        checkCuda(cudaMemcpyToSymbol(
                         progressive_phase_stream::DEVICE_WEIGHT13,
                         progressive_phase_add32::kWeight13,
                         sizeof(progressive_phase_add32::kWeight13)),
                  "copy progressive stage13 weights");
        checkCuda(cudaMemset(deviceProgressiveCounts, 0,
                             3 * sizeof(unsigned long long)),
                  "clear progressive counts");
    } else {
        checkCuda(cudaMemcpyToSymbol(
                             DEVICE_PHASE_INTERCEPT, &model.intercept,
                             sizeof(model.intercept)),
                  "copy fixed phase intercept");
        checkCuda(cudaMemcpyToSymbol(
                             DEVICE_PHASE_WEIGHT, model.weights.data(),
                             model.weights.size() * sizeof(float)),
                  "copy fixed phase weights");
        checkCuda(cudaMemset(deviceSurvivorCount, 0,
                             sizeof(uint32_t)),
                  "clear fixed survivor count");
    }

    cudaEvent_t gateStart = nullptr;
    cudaEvent_t gateStop = nullptr;
    checkCuda(cudaEventCreate(&gateStart), "create fixed gate start");
    checkCuda(cudaEventCreate(&gateStop), "create fixed gate stop");
    checkCuda(cudaEventRecord(gateStart), "record fixed gate start");
    const uint64_t gateBlocks =
            (count + phase_seed_gate::GATE_THREADS - 1)
            / phase_seed_gate::GATE_THREADS;
    if (gateBlocks > std::numeric_limits<uint32_t>::max()) {
        std::fprintf(stderr, "fixed phase gate grid is too large\n");
        std::exit(2);
    }
    if (progressiveGate) {
        cudaDeviceProp properties{};
        checkCuda(cudaGetDeviceProperties(&properties, 0),
                  "get progressive device properties");
        const uint64_t persistentBlocks =
                uint64_t(properties.multiProcessorCount) * 12;
        const uint32_t blocks = uint32_t(std::min(
                gateBlocks, persistentBlocks));
        progressive_phase_stream::stage15Kernel
                <<<blocks, progressive_phase_stream::THREADS>>>(
                    startSeed, 0, count, seedDirection,
                    progressiveJumpMasks.pair[0], deviceProgressive15,
                    deviceProgressiveCounts + 0);
        checkCuda(cudaGetLastError(), "progressive stage15 launch");
        progressive_phase_stream::stage14Kernel
                <<<blocks, progressive_phase_stream::THREADS>>>(
                    deviceProgressive15, deviceProgressiveCounts + 0,
                    progressiveJumpMasks.pair[1], deviceProgressive14,
                    deviceProgressiveCounts + 1);
        checkCuda(cudaGetLastError(), "progressive stage14 launch");
        progressive_phase_stream::stage13Kernel
                <<<blocks, progressive_phase_stream::THREADS>>>(
                    deviceProgressive14, deviceProgressiveCounts + 1,
                    progressiveJumpMasks.pair[2], deviceSurvivors,
                    deviceProgressiveCounts + 2);
        checkCuda(cudaGetLastError(), "progressive stage13 launch");
    } else {
        phaseFixedGateKernel
                <<<uint32_t(gateBlocks), phase_seed_gate::GATE_THREADS>>>(
                    startSeed, count, seedDirection, jumpMasks, gateThreshold,
                    deviceSurvivors, deviceSurvivorCount);
        checkCuda(cudaGetLastError(), "fixed phase gate launch");
    }
    checkCuda(cudaEventRecord(gateStop), "record fixed gate stop");
    checkCuda(cudaEventSynchronize(gateStop), "wait for fixed phase gate");
    float gateMilliseconds = 0.0F;
    checkCuda(cudaEventElapsedTime(
            &gateMilliseconds, gateStart, gateStop),
            "measure fixed phase gate");

    uint64_t progressiveStage15 = 0;
    uint64_t progressiveStage14 = 0;
    uint64_t survivorCount = 0;
    if (progressiveGate) {
        unsigned long long hostCounts[3]{};
        checkCuda(cudaMemcpy(hostCounts, deviceProgressiveCounts,
                             sizeof(hostCounts), cudaMemcpyDeviceToHost),
                  "copy progressive counts");
        progressiveStage15 = uint64_t(hostCounts[0]);
        progressiveStage14 = uint64_t(hostCounts[1]);
        survivorCount = uint64_t(hostCounts[2]);
        if (progressiveStage15 > count
                || progressiveStage14 > progressiveStage15
                || survivorCount > progressiveStage14) {
            std::fprintf(stderr,
                    "progressive phase gate count invariant failed\n");
            std::exit(5);
        }
    } else {
        uint32_t survivorCountRaw = 0;
        checkCuda(cudaMemcpy(&survivorCountRaw, deviceSurvivorCount,
                             sizeof(survivorCountRaw), cudaMemcpyDeviceToHost),
                  "copy fixed survivor count");
        survivorCount = uint64_t(survivorCountRaw);
    }
    if (survivorCount > count) {
        std::fprintf(stderr, "fixed phase gate survivor count overflow\n");
        std::exit(5);
    }

    SeedPropensityResult* deviceResults = nullptr;
    cudaEvent_t scoreStart = nullptr;
    cudaEvent_t scoreStop = nullptr;
    float scoreMilliseconds = 0.0F;
    std::vector<SeedPropensityResult> scored;
    if (survivorCount != 0) {
        checkCuda(cudaMalloc(&deviceResults,
                             survivorCount * sizeof(SeedPropensityResult)),
                  "cudaMalloc fixed score results");
        checkCuda(cudaEventCreate(&scoreStart), "create fixed score start");
        checkCuda(cudaEventCreate(&scoreStop), "create fixed score stop");
        checkCuda(cudaEventRecord(scoreStart), "record fixed score start");
        for (uint64_t offset = 0; offset < survivorCount;
                offset += seedBatch) {
            const uint32_t current = uint32_t(std::min<uint64_t>(
                    seedBatch, survivorCount - offset));
            two_stage_propensity::seedPropensityListKernelDominant
                    <<<current, THREADS>>>(
                        deviceSurvivors, offset, deviceX, deviceZ,
                        pointCount, deviceResults + offset);
            checkCuda(cudaGetLastError(), "fixed score launch");
        }
        checkCuda(cudaEventRecord(scoreStop), "record fixed score stop");
        checkCuda(cudaEventSynchronize(scoreStop), "wait for fixed score");
        checkCuda(cudaEventElapsedTime(
                &scoreMilliseconds, scoreStart, scoreStop),
                "measure fixed score");
        scored.resize(size_t(survivorCount));
        checkCuda(cudaMemcpy(scored.data(), deviceResults,
                             scored.size() * sizeof(SeedPropensityResult),
                             cudaMemcpyDeviceToHost),
                  "copy fixed score results");
    }

    std::vector<SeedPropensityResult> hits;
    hits.reserve(scored.size());
    for (const SeedPropensityResult& row : scored) {
        if (accepted(row, cutoff)) hits.push_back(row);
    }
    // Deliberately no sort and no top-N truncation.
    writeHits(hits, startSeed, count, seedDirection, pointCount, cutoff,
              outputPath);
    writeHistogram(scored, histogramPath);

    if (scoreStop) cudaEventDestroy(scoreStop);
    if (scoreStart) cudaEventDestroy(scoreStart);
    cudaEventDestroy(gateStop);
    cudaEventDestroy(gateStart);
    if (deviceResults) cudaFree(deviceResults);
    if (deviceProgressiveCounts) cudaFree(deviceProgressiveCounts);
    if (deviceProgressive14) cudaFree(deviceProgressive14);
    if (deviceProgressive15) cudaFree(deviceProgressive15);
    if (deviceSurvivorCount) cudaFree(deviceSurvivorCount);
    cudaFree(deviceSurvivors);
    cudaFree(deviceZ);
    cudaFree(deviceX);

    const int64_t endSeed = seedDirection == 1
            ? startSeed + int64_t(count - 1)
            : startSeed - int64_t(count - 1);
    const double wallSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - wallStarted).count();
    std::fprintf(stderr,
            "phaseFixed startSeed=%lld endSeed=%lld seedDirection=%d "
            "count=%llu gateKind=%s gateThreshold=%.9g "
            "gateStage15=%llu gateStage14=%llu gateSurvivors=%llu "
            "gateRetention=%.9f points=%u cutoffN08=%u cutoffN09=%u "
            "cutoffMax=%.9g hits=%llu gate_gpu_ms=%.3f score_gpu_ms=%.3f "
            "total_gpu_ms=%.3f wall_s=%.6f rate=%.1f_seeds/s "
            "model=%s output=%s histogram=%s noTopN=1\n",
            static_cast<long long>(startSeed), static_cast<long long>(endSeed),
            seedDirection, static_cast<unsigned long long>(count),
            progressiveGate ? "progressive6" : "four-phase",
            double(gateThreshold),
            static_cast<unsigned long long>(progressiveStage15),
            static_cast<unsigned long long>(progressiveStage14),
            static_cast<unsigned long long>(survivorCount),
            double(survivorCount) / double(count), pointCount, cutoff.over08,
            cutoff.over09, double(cutoff.maximum),
            static_cast<unsigned long long>(hits.size()), gateMilliseconds,
            scoreMilliseconds, gateMilliseconds + scoreMilliseconds,
            wallSeconds, double(count) / wallSeconds, modelPath.c_str(),
            outputPath.c_str(), histogramPath.c_str());
}

}  // namespace phase_fixed_stream

#ifndef BASE3D_PHASE_FIXED_NO_MAIN
int main(int argc, char** argv) {
    if (argc != 14
            || std::string(argv[1]) != "seed-propensity-phase-fixed") {
        std::fprintf(stderr,
                "usage: seed-propensity-phase-fixed <startSeed> <count> "
                "<points> <cutoffN08> <cutoffN09> <cutoffMax> "
                "<gateThreshold> "
                "<model.txt|builtin-add32|builtin-progressive6> <hits.csv> "
                "<histogram.csv> <seedBatch> <seedDirection>\n");
        return 2;
    }
    const int64_t startSeed = parseSigned(argv[2]);
    const uint64_t count = parseUnsigned(argv[3]);
    const uint64_t pointCount = parseUnsigned(argv[4]);
    const uint64_t cutoffN08 = parseUnsigned(argv[5]);
    const uint64_t cutoffN09 = parseUnsigned(argv[6]);
    char* cutoffEnd = nullptr;
    const float cutoffMaximum = std::strtof(argv[7], &cutoffEnd);
    char* gateEnd = nullptr;
    const float gateThreshold = std::strtof(argv[8], &gateEnd);
    const uint64_t seedBatch = parseUnsigned(argv[12]);
    const int64_t seedDirection = parseSigned(argv[13]);
    if (!cutoffEnd || *cutoffEnd != '\0' || !gateEnd || *gateEnd != '\0'
            || pointCount > std::numeric_limits<uint32_t>::max()
            || cutoffN08 > std::numeric_limits<uint32_t>::max()
            || cutoffN09 > std::numeric_limits<uint32_t>::max()
            || seedBatch > uint64_t(std::numeric_limits<uint32_t>::max())
            || seedDirection < std::numeric_limits<int>::min()
            || seedDirection > std::numeric_limits<int>::max()) {
        std::fprintf(stderr, "invalid phase-fixed numeric argument\n");
        return 2;
    }
    phase_fixed_stream::run(
            startSeed, count, uint32_t(pointCount),
            phase_fixed_stream::LexicographicCutoff{
                    uint32_t(cutoffN08), uint32_t(cutoffN09),
                    cutoffMaximum},
            gateThreshold, argv[9], argv[10], argv[11],
            uint32_t(seedBatch), int(seedDirection));
    return 0;
}
#endif

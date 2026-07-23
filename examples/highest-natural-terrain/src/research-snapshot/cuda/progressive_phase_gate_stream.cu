// Offline streaming candidate for a fixed-threshold, pre-Perlin seed gate.
//
// Pipeline (all thresholds are absolute; there is no batch top-N):
//   lower/upper -15 phase LUT -> compact
//   lower/upper -14 phase LUT -> compact
//   lower/upper -13 phase LUT -> compact -> sparse seed stream
//
// Each stage shares one 128-transition xoroshiro walk between its two jumps.
// The next kernel consumes the previous device counter directly, so no host
// round trip or 100k ranking boundary exists between stages.  Host chunks are
// only bounded-memory tiles and may be 1M/10M seeds.

#include <cuda_runtime.h>

#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <stdexcept>
#include <string>
#include <vector>

#include "../experiments/progressive_octave_gate_20260722/progressive-add32-n08ge20.cuh"

namespace progressive_phase_stream {

constexpr uint64_t TERRAIN_HASH_LO = UINT64_C(0x1ee555222ef96f14);
constexpr uint64_t TERRAIN_HASH_HI = UINT64_C(0xe2bedfdbebe43d33);
constexpr int PERLIN_DRAWS = 259;
constexpr int THREADS = 256;
constexpr int STAGES = 3;

struct U128 {
    uint64_t lo;
    uint64_t hi;
};

struct PairJumpMasks {
    U128 mask[2];
};

// Six Y-origin jumps in lower0,upper0,lower1,upper1,lower2,upper2 order.
struct SixJumpMasks {
    PairJumpMasks pair[STAGES];
};

struct StageRecord {
    int64_t seed;
    uint8_t bins[4];
    uint8_t padding[4];
};

static_assert(sizeof(StageRecord) == 16, "unexpected compact-stage record");

__device__ __constant__ float DEVICE_WEIGHT15[2][32];
__device__ __constant__ float DEVICE_WEIGHT14[4][32];
__device__ __constant__ float DEVICE_WEIGHT13[6][32];

__host__ __device__ __forceinline__ uint64_t rotl64(uint64_t x, int n) {
    return (x << n) | (x >> (64 - n));
}

__host__ __device__ __forceinline__ uint64_t stafford13(uint64_t value) {
    value = (value ^ (value >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    value = (value ^ (value >> 27)) * UINT64_C(0x94d049bb133111eb);
    return value ^ (value >> 31);
}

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
    return bit < 64 ? ((x.lo >> bit) & 1U) != 0
                    : ((x.hi >> (bit - 64)) & 1U) != 0;
}

U128 unit128(int bit) {
    return bit < 64 ? U128{UINT64_C(1) << bit, 0}
                    : U128{0, UINT64_C(1) << (bit - 64)};
}

U128 advance(U128 state, int steps) {
    while (steps-- > 0) state = transition(state);
    return state;
}

U128 terrainState(int64_t signedSeed) {
    const uint64_t seed = uint64_t(signedSeed);
    const uint64_t a = seed ^ UINT64_C(0x6a09e667f3bcc909);
    U128 root{
        stafford13(a),
        stafford13(a + UINT64_C(0x9e3779b97f4a7c15)),
    };
    const uint64_t positionalLo = rngOutput(root);
    root = transition(root);
    const uint64_t positionalHi = rngOutput(root);
    return U128{positionalLo ^ TERRAIN_HASH_LO,
                positionalHi ^ TERRAIN_HASH_HI};
}

U128 jumpPolynomial(int steps) {
    std::array<U128, 128> pivotVector{};
    std::array<U128, 128> pivotCoeff{};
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
                coefficient = xor128(coefficient, pivotCoeff[bit]);
            } else {
                present[bit] = true;
                pivotVector[bit] = reduced;
                pivotCoeff[bit] = coefficient;
                installed = true;
                break;
            }
        }
        if (!installed) throw std::runtime_error("transition basis is not cyclic");
        vector = transition(vector);
    }
    U128 target = advance(U128{1, 0}, steps);
    U128 answer{0, 0};
    for (int bit = 0; bit < 128; ++bit) {
        if (!bit128(target, bit)) continue;
        if (!present[bit]) throw std::runtime_error("singular transition basis");
        target = xor128(target, pivotVector[bit]);
        answer = xor128(answer, pivotCoeff[bit]);
    }
    if ((target.lo | target.hi) != 0) {
        throw std::runtime_error("jump polynomial solve failed");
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

SixJumpMasks makeMasks() {
    // Legacy creation order is lower[15]..lower[0], upper[15]..upper[0].
    constexpr int ordinals[6] = {15, 31, 14, 30, 13, 29};
    SixJumpMasks result{};
    for (int feature = 0; feature < 6; ++feature) {
        result.pair[feature / 2].mask[feature % 2] =
                jumpPolynomial(ordinals[feature] * PERLIN_DRAWS + 1);
    }
    // Host self-test covers all six polynomials, signed seeds, and exact step
    // counts before the first CUDA launch.
    constexpr int64_t seeds[] = {
        0, 17, 7919, -1, -7919, 81786104, 402922133, 532837685,
    };
    for (int64_t seed : seeds) {
        const U128 state = terrainState(seed);
        for (int feature = 0; feature < 6; ++feature) {
            const int steps = ordinals[feature] * PERLIN_DRAWS + 1;
            const U128 expected = advance(state, steps);
            const U128 actual = applyPolynomial(
                    state, result.pair[feature / 2].mask[feature % 2]);
            if (expected.lo != actual.lo || expected.hi != actual.hi) {
                throw std::runtime_error("six-jump polynomial self-test failed");
            }
        }
    }
    return result;
}

__device__ __forceinline__ void jumpPair(
        U128 state, PairJumpMasks jumps, U128 (&output)[2]) {
    output[0] = U128{0, 0};
    output[1] = U128{0, 0};
    #pragma unroll 1
    for (int bit = 0; bit < 128; ++bit) {
        if (bit128(jumps.mask[0], bit)) {
            output[0].lo ^= state.lo;
            output[0].hi ^= state.hi;
        }
        if (bit128(jumps.mask[1], bit)) {
            output[1].lo ^= state.lo;
            output[1].hi ^= state.hi;
        }
        state = transition(state);
    }
}

__device__ __forceinline__ U128 deviceTerrainState(int64_t signedSeed) {
    const uint64_t seed = uint64_t(signedSeed);
    const uint64_t a = seed ^ UINT64_C(0x6a09e667f3bcc909);
    U128 root{
        stafford13(a),
        stafford13(a + UINT64_C(0x9e3779b97f4a7c15)),
    };
    const uint64_t positionalLo = rngOutput(root);
    root = transition(root);
    const uint64_t positionalHi = rngOutput(root);
    return U128{positionalLo ^ TERRAIN_HASH_LO,
                positionalHi ^ TERRAIN_HASH_HI};
}

__device__ __forceinline__ int phaseBin(U128 state, int feature) {
    const double originY = double(rngOutput(state) >> 11)
            * 0x1.0p-53 * 256.0;
    // Keep the additions in double, matching the training feature extractor.
    const double scale = feature < 2 ? 0x1.0p-15
            : (feature < 4 ? 0x1.0p-14 : 0x1.0p-13);
    const double shifted = originY + 31.0 * 684.412 * scale;
    const double phase = shifted - floor(shifted);
    int bin = int(phase * 32.0);
    if (bin < 0) bin = 0;
    if (bin > 31) bin = 31;
    return bin;
}

__host__ __device__ __forceinline__ int64_t directedSeed(
        int64_t startSeed, uint64_t logicalIndex, int direction) {
    return direction > 0
            ? int64_t(uint64_t(startSeed) + logicalIndex)
            : startSeed - int64_t(logicalIndex);
}

template<typename Record>
__device__ __forceinline__ void warpCompact(
        bool pass, Record record, Record* output,
        unsigned long long* outputCount) {
    const unsigned active = __activemask();
    const unsigned passing = __ballot_sync(active, pass);
    if (passing == 0) return;
    const int lane = int(threadIdx.x & 31);
    const int leader = __ffs(passing) - 1;
    unsigned long long base = 0;
    if (lane == leader) {
        base = atomicAdd(outputCount,
                         static_cast<unsigned long long>(__popc(passing)));
    }
    base = __shfl_sync(active, base, leader);
    if (pass) {
        const unsigned before = passing & ((UINT32_C(1) << lane) - 1U);
        output[base + __popc(before)] = record;
    }
}

__global__ void stage15Kernel(
        int64_t startSeed, uint64_t baseOffset, uint64_t count, int direction,
        PairJumpMasks jumps, StageRecord* output,
        unsigned long long* outputCount) {
    const uint64_t stride = uint64_t(gridDim.x) * blockDim.x;
    for (uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
         index < count; index += stride) {
        const int64_t seed = directedSeed(startSeed, baseOffset + index, direction);
        U128 states[2];
        jumpPair(deviceTerrainState(seed), jumps, states);
        StageRecord record{};
        record.seed = seed;
        record.bins[0] = uint8_t(phaseBin(states[0], 0));
        record.bins[1] = uint8_t(phaseBin(states[1], 1));
        float score = progressive_phase_add32::kIntercept15
                + DEVICE_WEIGHT15[0][record.bins[0]]
                + DEVICE_WEIGHT15[1][record.bins[1]];
        warpCompact(score >= progressive_phase_add32::kThreshold15,
                    record, output, outputCount);
    }
}

__global__ void stage14Kernel(
        const StageRecord* input, const unsigned long long* inputCount,
        PairJumpMasks jumps, StageRecord* output,
        unsigned long long* outputCount) {
    __shared__ unsigned long long sharedCount;
    if (threadIdx.x == 0) sharedCount = *inputCount;
    __syncthreads();
    const uint64_t count = sharedCount;
    const uint64_t stride = uint64_t(gridDim.x) * blockDim.x;
    for (uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
         index < count; index += stride) {
        StageRecord record = input[index];
        U128 states[2];
        jumpPair(deviceTerrainState(record.seed), jumps, states);
        record.bins[2] = uint8_t(phaseBin(states[0], 2));
        record.bins[3] = uint8_t(phaseBin(states[1], 3));
        float score = progressive_phase_add32::kIntercept14;
        #pragma unroll
        for (int feature = 0; feature < 4; ++feature) {
            score += DEVICE_WEIGHT14[feature][record.bins[feature]];
        }
        warpCompact(score >= progressive_phase_add32::kThreshold14,
                    record, output, outputCount);
    }
}

__global__ void stage13Kernel(
        const StageRecord* input, const unsigned long long* inputCount,
        PairJumpMasks jumps, int64_t* output,
        unsigned long long* outputCount) {
    __shared__ unsigned long long sharedCount;
    if (threadIdx.x == 0) sharedCount = *inputCount;
    __syncthreads();
    const uint64_t count = sharedCount;
    const uint64_t stride = uint64_t(gridDim.x) * blockDim.x;
    for (uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
         index < count; index += stride) {
        const StageRecord record = input[index];
        U128 states[2];
        jumpPair(deviceTerrainState(record.seed), jumps, states);
        const int bin4 = phaseBin(states[0], 4);
        const int bin5 = phaseBin(states[1], 5);
        float score = progressive_phase_add32::kIntercept13;
        #pragma unroll
        for (int feature = 0; feature < 4; ++feature) {
            score += DEVICE_WEIGHT13[feature][record.bins[feature]];
        }
        score += DEVICE_WEIGHT13[4][bin4] + DEVICE_WEIGHT13[5][bin5];
        const bool pass = score >= progressive_phase_add32::kThreshold13;
        // Final record is just the seed; downstream scoring recomputes any
        // diagnostics it needs.
        warpCompact(pass, record.seed, output, outputCount);
    }
}

void check(cudaError_t error, const char* what) {
    if (error != cudaSuccess) {
        std::fprintf(stderr, "%s: %s\n", what, cudaGetErrorString(error));
        std::exit(2);
    }
}

void validateRange(int64_t start, uint64_t count, int direction) {
    if (count == 0 || (direction != 1 && direction != -1)
            || count - 1 > uint64_t(std::numeric_limits<int64_t>::max())) {
        throw std::runtime_error("invalid directed seed range");
    }
    const int64_t span = int64_t(count - 1);
    if ((direction > 0
             && start > std::numeric_limits<int64_t>::max() - span)
            || (direction < 0
             && start < std::numeric_limits<int64_t>::min() + span)) {
        throw std::runtime_error("directed seed range overflows int64");
    }
}

uint64_t parseUnsigned(const char* text) {
    char* end = nullptr;
    const unsigned long long value = std::strtoull(text, &end, 10);
    if (!end || *end != '\0') throw std::runtime_error("invalid unsigned integer");
    return uint64_t(value);
}

int64_t parseSigned(const char* text) {
    char* end = nullptr;
    const long long value = std::strtoll(text, &end, 10);
    if (!end || *end != '\0') throw std::runtime_error("invalid signed integer");
    return int64_t(value);
}

}  // namespace progressive_phase_stream

#ifndef PROGRESSIVE_PHASE_GATE_NO_MAIN
int main(int argc, char** argv) {
    using namespace progressive_phase_stream;
    if (argc != 7) {
        std::fprintf(stderr,
                "usage: progressive_phase_gate_stream <startSeed> <count> "
                "<direction=1|-1> <memoryChunkSeeds> <output.csv|none>\n");
        return 2;
    }
    try {
        const int64_t startSeed = parseSigned(argv[1]);
        const uint64_t totalCount = parseUnsigned(argv[2]);
        const int direction = int(parseSigned(argv[3]));
        const uint64_t chunkCapacity = parseUnsigned(argv[4]);
        const std::string outputPath = argv[5];
        // argv[6] is a reserved version field.  Keeping it explicit prevents
        // accidental invocation with an older argument layout.
        if (parseUnsigned(argv[6]) != 0 || chunkCapacity == 0) {
            throw std::runtime_error("reserved must be 0 and chunk must be positive");
        }
        validateRange(startSeed, totalCount, direction);
        const SixJumpMasks jumps = makeMasks();

        check(cudaMemcpyToSymbol(
                      DEVICE_WEIGHT15, progressive_phase_add32::kWeight15,
                      sizeof(progressive_phase_add32::kWeight15)),
              "copy stage15 weights");
        check(cudaMemcpyToSymbol(
                      DEVICE_WEIGHT14, progressive_phase_add32::kWeight14,
                      sizeof(progressive_phase_add32::kWeight14)),
              "copy stage14 weights");
        check(cudaMemcpyToSymbol(
                      DEVICE_WEIGHT13, progressive_phase_add32::kWeight13,
                      sizeof(progressive_phase_add32::kWeight13)),
              "copy stage13 weights");

        cudaDeviceProp properties{};
        check(cudaGetDeviceProperties(&properties, 0), "get device properties");
        const uint64_t allocationCount = std::min(chunkCapacity, totalCount);
        StageRecord* queue15 = nullptr;
        StageRecord* queue14 = nullptr;
        int64_t* queue13 = nullptr;
        unsigned long long* counts = nullptr;
        check(cudaMalloc(&queue15, allocationCount * sizeof(StageRecord)),
              "allocate stage15 queue");
        check(cudaMalloc(&queue14, allocationCount * sizeof(StageRecord)),
              "allocate stage14 queue");
        check(cudaMalloc(&queue13, allocationCount * sizeof(int64_t)),
              "allocate stage13 queue");
        check(cudaMalloc(&counts, STAGES * sizeof(unsigned long long)),
              "allocate stage counts");

        FILE* output = nullptr;
        if (outputPath != "none") {
            output = outputPath == "-" ? stdout : std::fopen(outputPath.c_str(), "wb");
            if (!output) throw std::runtime_error("cannot open output file");
            std::fprintf(output, "seed\n");
        }

        cudaEvent_t start15{}, stop15{}, stop14{}, stop13{};
        check(cudaEventCreate(&start15), "create event start15");
        check(cudaEventCreate(&stop15), "create event stop15");
        check(cudaEventCreate(&stop14), "create event stop14");
        check(cudaEventCreate(&stop13), "create event stop13");
        double gpu15 = 0.0;
        double gpu14 = 0.0;
        double gpu13 = 0.0;
        uint64_t total15 = 0;
        uint64_t total14 = 0;
        uint64_t total13 = 0;
        std::vector<int64_t> hostSeeds;
        hostSeeds.reserve(size_t(allocationCount / 80 + 1024));
        const auto wallStart = std::chrono::steady_clock::now();

        for (uint64_t offset = 0; offset < totalCount; offset += allocationCount) {
            const uint64_t current = std::min(allocationCount, totalCount - offset);
            check(cudaMemset(counts, 0, STAGES * sizeof(unsigned long long)),
                  "clear stage counts");
            const uint64_t naturalBlocks = (current + THREADS - 1) / THREADS;
            const uint64_t persistentBlocks = uint64_t(properties.multiProcessorCount) * 12;
            const unsigned blocks = unsigned(std::min(naturalBlocks, persistentBlocks));
            check(cudaEventRecord(start15), "record stage15 start");
            stage15Kernel<<<blocks, THREADS>>>(
                    startSeed, offset, current, direction, jumps.pair[0],
                    queue15, counts + 0);
            check(cudaGetLastError(), "launch stage15");
            check(cudaEventRecord(stop15), "record stage15 stop");
            stage14Kernel<<<blocks, THREADS>>>(
                    queue15, counts + 0, jumps.pair[1], queue14, counts + 1);
            check(cudaGetLastError(), "launch stage14");
            check(cudaEventRecord(stop14), "record stage14 stop");
            stage13Kernel<<<blocks, THREADS>>>(
                    queue14, counts + 1, jumps.pair[2], queue13, counts + 2);
            check(cudaGetLastError(), "launch stage13");
            check(cudaEventRecord(stop13), "record stage13 stop");
            check(cudaEventSynchronize(stop13), "wait for progressive gate");

            float elapsed15 = 0.0F;
            float elapsed14 = 0.0F;
            float elapsed13 = 0.0F;
            check(cudaEventElapsedTime(&elapsed15, start15, stop15),
                  "measure stage15");
            check(cudaEventElapsedTime(&elapsed14, stop15, stop14),
                  "measure stage14");
            check(cudaEventElapsedTime(&elapsed13, stop14, stop13),
                  "measure stage13");
            gpu15 += elapsed15;
            gpu14 += elapsed14;
            gpu13 += elapsed13;

            unsigned long long hostCounts[STAGES]{};
            check(cudaMemcpy(hostCounts, counts, sizeof(hostCounts),
                             cudaMemcpyDeviceToHost), "copy stage counts");
            if (hostCounts[0] > current || hostCounts[1] > hostCounts[0]
                    || hostCounts[2] > hostCounts[1]) {
                throw std::runtime_error("device compaction count invariant failed");
            }
            total15 += uint64_t(hostCounts[0]);
            total14 += uint64_t(hostCounts[1]);
            total13 += uint64_t(hostCounts[2]);
            if (output && hostCounts[2] != 0) {
                hostSeeds.resize(size_t(hostCounts[2]));
                check(cudaMemcpy(hostSeeds.data(), queue13,
                                 hostSeeds.size() * sizeof(int64_t),
                                 cudaMemcpyDeviceToHost), "copy final seeds");
                for (int64_t seed : hostSeeds) {
                    std::fprintf(output, "%lld\n", static_cast<long long>(seed));
                }
            }
        }
        if (output && output != stdout) {
            if (std::fclose(output) != 0) {
                throw std::runtime_error("failed closing output");
            }
        } else if (output) {
            std::fflush(output);
        }
        const double wallSeconds = std::chrono::duration<double>(
                std::chrono::steady_clock::now() - wallStart).count();
        const int64_t endSeed = directedSeed(startSeed, totalCount - 1, direction);
        std::fprintf(stderr,
                "progressivePhaseStream start=%lld end=%lld direction=%d "
                "raw=%llu memoryChunk=%llu stage15=%llu(%.9f) "
                "stage14=%llu(%.9f) stage13=%llu(%.9f) "
                "gpu15_ms=%.6f gpu14_ms=%.6f gpu13_ms=%.6f "
                "gpu_total_ms=%.6f wall_s=%.6f raw_seeds_per_s=%.3f "
                "output=%s\n",
                static_cast<long long>(startSeed), static_cast<long long>(endSeed),
                direction, static_cast<unsigned long long>(totalCount),
                static_cast<unsigned long long>(allocationCount),
                static_cast<unsigned long long>(total15),
                double(total15) / double(totalCount),
                static_cast<unsigned long long>(total14),
                double(total14) / double(totalCount),
                static_cast<unsigned long long>(total13),
                double(total13) / double(totalCount),
                gpu15, gpu14, gpu13, gpu15 + gpu14 + gpu13,
                wallSeconds, double(totalCount) / wallSeconds,
                outputPath.c_str());

        cudaEventDestroy(stop13);
        cudaEventDestroy(stop14);
        cudaEventDestroy(stop15);
        cudaEventDestroy(start15);
        cudaFree(counts);
        cudaFree(queue13);
        cudaFree(queue14);
        cudaFree(queue15);
        return 0;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        return 2;
    }
}
#endif

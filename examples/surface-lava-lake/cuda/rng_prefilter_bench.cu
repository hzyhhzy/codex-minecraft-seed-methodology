#include <cuda_runtime.h>

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>

// Microbenchmark for only the exact Java 26.2 placement-RNG prefilter.
// It intentionally does not generate heightmaps, biomes, or terrain.
#define HD __host__ __device__ __forceinline__

HD uint64_t rotl64(uint64_t x, int k) {
    return (x << k) | (x >> (64 - k));
}

HD uint64_t stafford13(uint64_t z) {
    z = (z ^ (z >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)) * UINT64_C(0x94d049bb133111eb);
    return z ^ (z >> 31);
}

struct Xoro {
    uint64_t lo;
    uint64_t hi;

    HD explicit Xoro(uint64_t seed) {
        uint64_t u = seed ^ UINT64_C(0x6a09e667f3bcc909);
        lo = stafford13(u);
        hi = stafford13(u + UINT64_C(0x9e3779b97f4a7c15));
    }

    HD uint64_t next() {
        uint64_t result = rotl64(lo + hi, 17) + lo;
        uint64_t t = hi ^ lo;
        lo = rotl64(lo, 49) ^ t ^ (t << 21);
        hi = rotl64(t, 28);
        return result;
    }
};

HD uint64_t worldgenNextLong(Xoro& random) {
    uint64_t high = uint64_t(uint32_t(random.next() >> 32)) << 32;
    int64_t lowSigned = int64_t(int32_t(random.next() >> 32));
    return high + uint64_t(lowSigned);
}

HD bool passesPlacement(uint64_t seed) {
    Xoro base(seed);
    uint64_t a = worldgenNextLong(base) | 1;
    uint64_t b = worldgenNextLong(base) | 1;

    for (int chunkZ = -4; chunkZ <= 3; ++chunkZ) {
        for (int chunkX = -4; chunkX <= 3; ++chunkX) {
            uint64_t blockX = uint64_t(int64_t(chunkX * 16));
            uint64_t blockZ = uint64_t(int64_t(chunkZ * 16));
            uint64_t decoration = (blockX * a + blockZ * b) ^ seed;
            Xoro feature(decoration + 10001);
            // Vanilla nextFloat() < 1.0F / 200.0F, expressed exactly in
            // terms of the 24 random mantissa bits.
            if ((feature.next() >> 40) <= 83886) {
                return true;
            }
        }
    }
    return false;
}

__global__ void placementKernel(
        uint64_t first, uint64_t count, unsigned long long* hits) {
    uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    if (index < count && passesPlacement(first + index)) {
        atomicAdd(hits, 1ULL);
    }
}

static void check(cudaError_t error, const char* action) {
    if (error != cudaSuccess) {
        std::fprintf(stderr, "%s: %s\n", action, cudaGetErrorString(error));
        std::exit(1);
    }
}

int main(int argc, char** argv) {
    uint64_t count = argc > 1
            ? std::strtoull(argv[1], nullptr, 10)
            : (UINT64_C(1) << 24);
    unsigned long long* deviceHits = nullptr;
    check(cudaMalloc(&deviceHits, sizeof(*deviceHits)), "cudaMalloc");
    check(cudaMemset(deviceHits, 0, sizeof(*deviceHits)), "cudaMemset");

    constexpr int threads = 256;
    int blocks = int((count + threads - 1) / threads);
    placementKernel<<<blocks, threads>>>(0, count, deviceHits);
    check(cudaDeviceSynchronize(), "warmup");
    check(cudaMemset(deviceHits, 0, sizeof(*deviceHits)), "cudaMemset");

    cudaEvent_t start;
    cudaEvent_t stop;
    check(cudaEventCreate(&start), "event create");
    check(cudaEventCreate(&stop), "event create");
    check(cudaEventRecord(start), "event start");
    placementKernel<<<blocks, threads>>>(0, count, deviceHits);
    check(cudaEventRecord(stop), "event stop");
    check(cudaEventSynchronize(stop), "event sync");

    float gpuMilliseconds = 0;
    check(cudaEventElapsedTime(&gpuMilliseconds, start, stop), "event elapsed");
    unsigned long long gpuHits = 0;
    check(cudaMemcpy(
            &gpuHits,
            deviceHits,
            sizeof(gpuHits),
            cudaMemcpyDeviceToHost), "copy hits");

    uint64_t cpuCount = count < 1'000'000 ? count : 1'000'000;
    uint64_t cpuHits = 0;
    auto cpuStart = std::chrono::steady_clock::now();
    for (uint64_t i = 0; i < cpuCount; ++i) {
        cpuHits += passesPlacement(i);
    }
    double cpuSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - cpuStart).count();

    std::printf("GPU n=%llu hits=%llu ms=%.3f rate=%.3f Mseed/s\n",
            (unsigned long long) count,
            gpuHits,
            gpuMilliseconds,
            double(count) / gpuMilliseconds / 1000.0);
    std::printf("CPU n=%llu hits=%llu seconds=%.6f rate=%.3f Mseed/s\n",
            (unsigned long long) cpuCount,
            (unsigned long long) cpuHits,
            cpuSeconds,
            double(cpuCount) / cpuSeconds / 1e6);

    cudaFree(deviceHits);
    cudaEventDestroy(start);
    cudaEventDestroy(stop);
    return 0;
}

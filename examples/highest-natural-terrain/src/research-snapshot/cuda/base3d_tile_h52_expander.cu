#include <cuda_runtime.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <sstream>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

// CUDA version of Base3dTileH52Expander's exact attempt-1 branch.
//
// The CPU performs the small, deterministic pieces: reading the 24-byte
// base3d candidate stream, greedy Chebyshev NMS, construction of the common
// period copies, and final duplicate resolution.  The GPU expands every
// retained mother's X/Z copy product and tests all nearby source chunks with
// the exact Java 26.2 Xoroshiro H52 gate.  It uses no Minecraft classes/JAR.

#define HD __host__ __device__ __forceinline__

namespace {

constexpr int32_t MIN_BLOCK = -29'999'968;
constexpr int32_t MAX_BLOCK = 29'999'968;
constexpr int32_t MIN_CHUNK = -1'874'998;
constexpr int32_t MAX_CHUNK = 1'874'998;
constexpr uint64_t FEATURE_SALT = 40'000;
constexpr double COMMON_PERIOD_CELLS =
        5.0 * 256.0 * 32768.0 / 684.412;
constexpr double COMMON_PERIOD_BLOCKS = COMMON_PERIOD_CELLS * 4.0;
constexpr uint32_t THREADS = 256;

struct Candidate {
    uint64_t index;
    int32_t x;
    int32_t z;
    double base3d;
};
static_assert(sizeof(Candidate) == 24,
              "base3d candidate records must remain 24 bytes");

struct AxisCopy {
    int32_t tile;
    int32_t block;
};
static_assert(sizeof(AxisCopy) == 8, "axis copy layout changed");

struct PreparedMother {
    Candidate candidate;
    uint32_t xOffset;
    uint32_t zOffset;
    uint32_t xCount;
    uint32_t zCount;
    uint64_t replicas;
    uint64_t sourceChunks;
};

struct RawHit {
    int32_t mother;
    int32_t chunkX;
    int32_t chunkZ;
    int32_t replicaX;
    int32_t replicaZ;
    int32_t tileX;
    int32_t tileZ;
    int32_t attempt;
};
static_assert(sizeof(RawHit) == 32, "raw hit layout changed");

struct Attempt {
    bool h52;
    int32_t x;
    int32_t z;
};

struct Survivor {
    RawHit raw;
    Candidate mother;
    int32_t x;
    int32_t z;
};

HD uint64_t rotl64(uint64_t value, int bits) {
    return (value << bits) | (value >> (64 - bits));
}

HD uint64_t stafford13(uint64_t value) {
    value = (value ^ (value >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    value = (value ^ (value >> 27)) * UINT64_C(0x94d049bb133111eb);
    return value ^ (value >> 31);
}

struct Xoroshiro128pp {
    uint64_t lo;
    uint64_t hi;

    HD explicit Xoroshiro128pp(uint64_t seed) {
        const uint64_t unmixedLo = seed ^ UINT64_C(0x6a09e667f3bcc909);
        lo = stafford13(unmixedLo);
        hi = stafford13(unmixedLo + UINT64_C(0x9e3779b97f4a7c15));
        if ((lo | hi) == 0) {
            lo = UINT64_C(0x9e3779b97f4a7c15);
            hi = UINT64_C(0x6a09e667f3bcc909);
        }
    }

    HD uint64_t nextRaw() {
        const uint64_t oldLo = lo;
        uint64_t oldHi = hi;
        const uint64_t result = rotl64(oldLo + oldHi, 17) + oldLo;
        oldHi ^= oldLo;
        lo = rotl64(oldLo, 49) ^ oldHi ^ (oldHi << 21);
        hi = rotl64(oldHi, 28);
        return result;
    }
};

HD uint64_t worldgenNextLong(Xoroshiro128pp& random) {
    const uint64_t high = uint64_t(uint32_t(random.nextRaw() >> 32)) << 32;
    const int64_t low = int64_t(int32_t(random.nextRaw() >> 32));
    return high + uint64_t(low);
}

HD uint32_t nextBits31(Xoroshiro128pp& random) {
    return uint32_t(random.nextRaw() >> 33);
}

HD uint32_t nextIntBounded(Xoroshiro128pp& random, uint32_t bound) {
    while (true) {
        const uint32_t bits = nextBits31(random);
        const uint32_t value = bits % bound;
        if (bits - value + (bound - 1) <= UINT32_C(0x7fffffff)) {
            return value;
        }
    }
}

HD Attempt failedPrefixAttempt(
        uint64_t worldSeed,
        uint64_t xMultiplier,
        uint64_t zMultiplier,
        int32_t chunkX,
        int32_t chunkZ,
        int32_t wantedAttempt) {
    const int32_t blockX = chunkX * 16;
    const int32_t blockZ = chunkZ * 16;
    const uint64_t decorationSeed =
            (uint64_t(int64_t(blockX)) * xMultiplier
             + uint64_t(int64_t(blockZ)) * zMultiplier) ^ worldSeed;
    Xoroshiro128pp path(decorationSeed + FEATURE_SALT);

    // Failed-prefix semantics intentionally match the standalone Java
    // expander: preceding attempts consume only their X/Z placement draws.
    // Shape draws occur on a copy of the path state and therefore do not
    // advance the next placement attempt.  Attempt 1 is exact; later attempts
    // are exact only if every preceding feature rejected before shape RNG.
    int32_t x = 0;
    int32_t z = 0;
    for (int32_t attempt = 1; attempt <= wantedAttempt; ++attempt) {
        // Java's power-of-two nextInt(16): top four raw bits.
        x = blockX + int32_t(path.nextRaw() >> 60);
        z = blockZ + int32_t(path.nextRaw() >> 60);
    }
    Xoroshiro128pp shape = path;
    if ((shape.nextRaw() >> 62) != 3) return Attempt{false, x, z};
    if ((shape.nextRaw() >> 62) != 3) return Attempt{false, x, z};
    shape.nextRaw(); // radius nextInt(2), both radius outcomes are eligible.
    if (nextIntBounded(shape, 60) != 0) return Attempt{false, x, z};
    if (nextIntBounded(shape, 30) != 29) return Attempt{false, x, z};
    return Attempt{true, x, z};
}

HD Attempt firstAttempt(
        uint64_t worldSeed,
        uint64_t xMultiplier,
        uint64_t zMultiplier,
        int32_t chunkX,
        int32_t chunkZ) {
    return failedPrefixAttempt(
            worldSeed, xMultiplier, zMultiplier, chunkX, chunkZ, 1);
}

HD int32_t floorDiv16(int32_t value) {
    const int32_t quotient = value / 16;
    const int32_t remainder = value % 16;
    return quotient - int32_t(remainder < 0);
}

__global__ void expandMotherKernel(
        uint64_t worldSeed,
        uint64_t xMultiplier,
        uint64_t zMultiplier,
        const AxisCopy* xCopies,
        uint32_t xCount,
        const AxisCopy* zCopies,
        uint32_t zCount,
        int32_t motherIndex,
        int32_t hotspotRadius,
        int32_t minimumAttempt,
        int32_t maximumAttempt,
        RawHit* output,
        uint64_t outputCapacity,
        unsigned long long* hitCount) {
    const uint64_t replicaIndex =
            uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    const uint64_t replicaCount = uint64_t(xCount) * zCount;
    if (replicaIndex >= replicaCount) return;

    const uint32_t xi = uint32_t(replicaIndex % xCount);
    const uint32_t zi = uint32_t(replicaIndex / xCount);
    const AxisCopy xc = xCopies[xi];
    const AxisCopy zc = zCopies[zi];
    const int32_t minChunkX = max(
            MIN_CHUNK, floorDiv16(xc.block - hotspotRadius));
    const int32_t maxChunkX = min(
            MAX_CHUNK, floorDiv16(xc.block + hotspotRadius));
    const int32_t minChunkZ = max(
            MIN_CHUNK, floorDiv16(zc.block - hotspotRadius));
    const int32_t maxChunkZ = min(
            MAX_CHUNK, floorDiv16(zc.block + hotspotRadius));

    for (int32_t chunkZ = minChunkZ; chunkZ <= maxChunkZ; chunkZ++) {
        for (int32_t chunkX = minChunkX; chunkX <= maxChunkX; chunkX++) {
            for (int32_t attemptNumber = minimumAttempt;
                    attemptNumber <= maximumAttempt; ++attemptNumber) {
                const Attempt attempt = failedPrefixAttempt(
                        worldSeed, xMultiplier, zMultiplier,
                        chunkX, chunkZ, attemptNumber);
                if (!attempt.h52
                        || attempt.x < MIN_BLOCK || attempt.x > MAX_BLOCK
                        || attempt.z < MIN_BLOCK || attempt.z > MAX_BLOCK) {
                    continue;
                }
                const uint64_t slot = atomicAdd(hitCount, 1ULL);
                if (slot < outputCapacity) {
                    output[slot] = RawHit{
                            motherIndex, chunkX, chunkZ,
                            xc.block, zc.block, xc.tile, zc.tile,
                            attemptNumber};
                }
            }
        }
    }
}

void checkCuda(cudaError_t error, const char* action) {
    if (error != cudaSuccess) {
        std::fprintf(stderr, "%s: %s\n", action, cudaGetErrorString(error));
        std::exit(1);
    }
}

struct H52Workspace {
    bool initialized = false;
    cudaDeviceProp properties{};
    AxisCopy* deviceX = nullptr;
    AxisCopy* deviceZ = nullptr;
    RawHit* deviceOutput = nullptr;
    unsigned long long* deviceHits = nullptr;
    uint64_t xCapacity = 0;
    uint64_t zCapacity = 0;
    uint64_t outputCapacity = 0;
    cudaEvent_t gpuStart = nullptr;
    cudaEvent_t gpuStop = nullptr;

    ~H52Workspace() {
        if (gpuStop) cudaEventDestroy(gpuStop);
        if (gpuStart) cudaEventDestroy(gpuStart);
        if (deviceHits) cudaFree(deviceHits);
        if (deviceOutput) cudaFree(deviceOutput);
        if (deviceZ) cudaFree(deviceZ);
        if (deviceX) cudaFree(deviceX);
    }

    H52Workspace(const H52Workspace&) = delete;
    H52Workspace& operator=(const H52Workspace&) = delete;
    H52Workspace() = default;

    void initialize() {
        if (initialized) return;
        int device = 0;
        checkCuda(cudaGetDevice(&device), "cudaGetDevice");
        checkCuda(cudaGetDeviceProperties(&properties, device),
                  "cudaGetDeviceProperties");
        checkCuda(cudaMalloc(&deviceHits, sizeof(*deviceHits)),
                  "cudaMalloc hit counter");
        checkCuda(cudaEventCreate(&gpuStart), "create GPU event");
        checkCuda(cudaEventCreate(&gpuStop), "create GPU event");
        initialized = true;
    }

    void ensureX(uint64_t required) {
        if (required <= xCapacity) return;
        if (deviceX) {
            checkCuda(cudaFree(deviceX), "cudaFree old X copies");
            deviceX = nullptr;
        }
        checkCuda(cudaMalloc(&deviceX, size_t(required) * sizeof(AxisCopy)),
                  "cudaMalloc X copies");
        xCapacity = required;
    }

    void ensureZ(uint64_t required) {
        if (required <= zCapacity) return;
        if (deviceZ) {
            checkCuda(cudaFree(deviceZ), "cudaFree old Z copies");
            deviceZ = nullptr;
        }
        checkCuda(cudaMalloc(&deviceZ, size_t(required) * sizeof(AxisCopy)),
                  "cudaMalloc Z copies");
        zCapacity = required;
    }

    void ensureOutput(uint64_t required) {
        if (required <= outputCapacity) return;
        if (deviceOutput) {
            checkCuda(cudaFree(deviceOutput), "cudaFree old output");
            deviceOutput = nullptr;
        }
        checkCuda(cudaMalloc(&deviceOutput,
                             size_t(required) * sizeof(RawHit)),
                  "cudaMalloc output");
        outputCapacity = required;
    }
};

[[noreturn]] void failUsage(const char* executable) {
    std::fprintf(stderr,
            "Usage:\n"
            "  %s selftest\n"
            "  %s <seed> <candidates.bin> [clusterRadius=128] "
            "[hotspotRadius=128] [maxMothers=0] [output.csv=-] "
            "[capacity=auto]\n"
            "  %s batch <manifest.txt> [clusterRadius=128] "
            "[hotspotRadius=128] [maxMothers=0] [capacity=auto]\n"
            "Batch manifest: one '<seed> <candidates.bin> "
            "[output.csv=-]' job per line. Blank lines and # comments are "
            "ignored.\n",
            executable, executable, executable);
    std::exit(2);
}

int64_t parseI64(const char* text, const char* name) {
    char* end = nullptr;
    const long long value = std::strtoll(text, &end, 10);
    if (end == text || *end != '\0') {
        std::fprintf(stderr, "Invalid %s: %s\n", name, text);
        std::exit(2);
    }
    return int64_t(value);
}

uint64_t parseU64(const char* text, const char* name) {
    if (text[0] == '-') {
        std::fprintf(stderr, "Invalid %s: %s\n", name, text);
        std::exit(2);
    }
    char* end = nullptr;
    const unsigned long long value = std::strtoull(text, &end, 10);
    if (end == text || *end != '\0') {
        std::fprintf(stderr, "Invalid %s: %s\n", name, text);
        std::exit(2);
    }
    return uint64_t(value);
}

int32_t parseNonnegativeInt(const char* text, const char* name) {
    const int64_t value = parseI64(text, name);
    if (value < 0 || value > std::numeric_limits<int32_t>::max()) {
        std::fprintf(stderr, "%s must be a nonnegative int32\n", name);
        std::exit(2);
    }
    return int32_t(value);
}

int32_t floorDiv(int32_t value, int32_t divisor) {
    int32_t quotient = value / divisor;
    const int32_t remainder = value % divisor;
    if (remainder < 0) quotient--;
    return quotient;
}

int32_t floorMod(int32_t value, int32_t divisor) {
    const int32_t remainder = value % divisor;
    return remainder < 0 ? remainder + divisor : remainder;
}

uint64_t coordinateKey(int32_t x, int32_t z) {
    return uint64_t(uint32_t(x)) << 32 | uint32_t(z);
}

std::vector<Candidate> readCandidates(const std::string& path) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    if (!input) {
        std::fprintf(stderr, "Cannot open candidate input: %s\n", path.c_str());
        std::exit(1);
    }
    const std::streamoff bytes = input.tellg();
    if (bytes < 0 || bytes % std::streamoff(sizeof(Candidate)) != 0) {
        std::fprintf(stderr,
                "Candidate file size is not divisible by 24: %lld\n",
                static_cast<long long>(bytes));
        std::exit(1);
    }
    input.seekg(0);
    std::vector<Candidate> result(
            size_t(bytes / std::streamoff(sizeof(Candidate))));
    if (!result.empty()) {
        input.read(reinterpret_cast<char*>(result.data()), bytes);
        if (!input) {
            std::fprintf(stderr, "Failed reading candidate input\n");
            std::exit(1);
        }
    }
    return result;
}

std::vector<Candidate> localMaxima(
        std::vector<Candidate> sorted,
        int32_t radius,
        uint64_t maximum) {
    const auto betterCandidate = [](const Candidate& a,
                                    const Candidate& b) {
        if (a.base3d != b.base3d) return a.base3d > b.base3d;
        if (a.x != b.x) return a.x < b.x;
        if (a.z != b.z) return a.z < b.z;
        return a.index < b.index;
    };
    if (!std::is_sorted(sorted.begin(), sorted.end(), betterCandidate)) {
        std::sort(sorted.begin(), sorted.end(), betterCandidate);
    }
    const int32_t bucketSize = std::max<int32_t>(1, radius + 1);
    std::unordered_map<uint64_t, std::vector<size_t>> buckets;
    std::vector<Candidate> kept;
    kept.reserve(sorted.size());
    for (const Candidate& candidate : sorted) {
        const int32_t bx = floorDiv(candidate.x, bucketSize);
        const int32_t bz = floorDiv(candidate.z, bucketSize);
        bool suppressed = false;
        for (int32_t dz = -1; dz <= 1 && !suppressed; dz++) {
            for (int32_t dx = -1; dx <= 1 && !suppressed; dx++) {
                const auto found = buckets.find(coordinateKey(bx + dx, bz + dz));
                if (found == buckets.end()) continue;
                for (size_t keptIndex : found->second) {
                    const Candidate& other = kept[keptIndex];
                    if (std::llabs(int64_t(candidate.x) - other.x) <= radius
                            && std::llabs(int64_t(candidate.z) - other.z)
                                    <= radius) {
                        suppressed = true;
                        break;
                    }
                }
            }
        }
        if (suppressed) continue;
        const size_t keptIndex = kept.size();
        kept.push_back(candidate);
        buckets[coordinateKey(bx, bz)].push_back(keptIndex);
        if (maximum != 0 && kept.size() >= maximum) break;
    }
    return kept;
}

std::vector<AxisCopy> axisCopies(int32_t baseBlock) {
    const int64_t baseCell = floorDiv(baseBlock, 4);
    const int32_t remainder = floorMod(baseBlock, 4);
    const int64_t firstTile = int64_t(std::ceil(
            (MIN_BLOCK - double(baseBlock)) / COMMON_PERIOD_BLOCKS)) - 2;
    const int64_t lastTile = int64_t(std::floor(
            (MAX_BLOCK - double(baseBlock)) / COMMON_PERIOD_BLOCKS)) + 2;
    std::vector<AxisCopy> result;
    result.reserve(size_t(lastTile - firstTile + 1));
    for (int64_t tile = firstTile; tile <= lastTile; tile++) {
        // Java Math.round(double) is floor(value + 0.5), including negatives.
        const int64_t copiedCell = int64_t(std::floor(
                baseCell + tile * COMMON_PERIOD_CELLS + 0.5));
        const int64_t copiedBlock = copiedCell * 4 + remainder;
        if (copiedBlock >= MIN_BLOCK && copiedBlock <= MAX_BLOCK) {
            if (tile < std::numeric_limits<int32_t>::min()
                    || tile > std::numeric_limits<int32_t>::max()) {
                std::fprintf(stderr, "Internal tile index overflow\n");
                std::exit(1);
            }
            result.push_back(AxisCopy{int32_t(tile), int32_t(copiedBlock)});
        }
    }
    return result;
}

uint32_t chunksOnAxis(int32_t block, int32_t radius) {
    const int32_t low = std::max(MIN_CHUNK, floorDiv(block - radius, 16));
    const int32_t high = std::min(MAX_CHUNK, floorDiv(block + radius, 16));
    return uint32_t(high - low + 1);
}

std::vector<PreparedMother> prepare(
        const std::vector<Candidate>& retained,
        int32_t hotspotRadius,
        std::vector<AxisCopy>& xCopies,
        std::vector<AxisCopy>& zCopies,
        uint64_t& totalReplicas,
        uint64_t& totalChunks) {
    std::vector<PreparedMother> mothers;
    mothers.reserve(retained.size());
    totalReplicas = 0;
    totalChunks = 0;
    for (const Candidate& candidate : retained) {
        std::vector<AxisCopy> x = axisCopies(candidate.x);
        std::vector<AxisCopy> z = axisCopies(candidate.z);
        if (xCopies.size() + x.size() > std::numeric_limits<uint32_t>::max()
                || zCopies.size() + z.size()
                        > std::numeric_limits<uint32_t>::max()) {
            std::fprintf(stderr, "Too many axis copies for one invocation\n");
            std::exit(1);
        }
        const uint32_t xOffset = uint32_t(xCopies.size());
        const uint32_t zOffset = uint32_t(zCopies.size());
        uint64_t xChunkSum = 0;
        uint64_t zChunkSum = 0;
        for (const AxisCopy& copy : x) {
            xChunkSum += chunksOnAxis(copy.block, hotspotRadius);
        }
        for (const AxisCopy& copy : z) {
            zChunkSum += chunksOnAxis(copy.block, hotspotRadius);
        }
        const uint64_t replicas = uint64_t(x.size()) * z.size();
        const uint64_t chunks = xChunkSum * zChunkSum;
        mothers.push_back(PreparedMother{
                candidate, xOffset, zOffset,
                uint32_t(x.size()), uint32_t(z.size()), replicas, chunks});
        xCopies.insert(xCopies.end(), x.begin(), x.end());
        zCopies.insert(zCopies.end(), z.begin(), z.end());
        totalReplicas += replicas;
        totalChunks += chunks;
    }
    return mothers;
}

std::pair<uint64_t, uint64_t> decorationConstants(uint64_t seed) {
    Xoroshiro128pp random(seed);
    return {worldgenNextLong(random) | 1, worldgenNextLong(random) | 1};
}

int64_t distance(const Survivor& survivor) {
    return std::max(
            std::llabs(int64_t(survivor.x) - survivor.raw.replicaX),
            std::llabs(int64_t(survivor.z) - survivor.raw.replicaZ));
}

bool better(const Survivor& a, const Survivor& b) {
    const int64_t da = distance(a);
    const int64_t db = distance(b);
    if (da != db) return da < db;
    if (a.mother.base3d != b.mother.base3d) {
        return a.mother.base3d > b.mother.base3d;
    }
    if (a.mother.x != b.mother.x) return a.mother.x < b.mother.x;
    if (a.mother.z != b.mother.z) return a.mother.z < b.mother.z;
    if (a.raw.replicaX != b.raw.replicaX) {
        return a.raw.replicaX < b.raw.replicaX;
    }
    return a.raw.replicaZ <= b.raw.replicaZ;
}

std::vector<Survivor> deduplicate(
        uint64_t seed,
        uint64_t xMultiplier,
        uint64_t zMultiplier,
        const std::vector<PreparedMother>& mothers,
        const std::vector<RawHit>& raw) {
    std::unordered_map<uint64_t, Survivor> unique;
    unique.reserve(raw.size());
    for (const RawHit& hit : raw) {
        if (hit.mother < 0 || size_t(hit.mother) >= mothers.size()) {
            std::fprintf(stderr, "GPU returned invalid mother index\n");
            std::exit(1);
        }
        const Attempt attempt = firstAttempt(
                seed, xMultiplier, zMultiplier, hit.chunkX, hit.chunkZ);
        if (!attempt.h52) {
            std::fprintf(stderr, "GPU/host H52 disagreement at (%d,%d)\n",
                    hit.chunkX, hit.chunkZ);
            std::exit(1);
        }
        Survivor candidate{hit, mothers[size_t(hit.mother)].candidate,
                           attempt.x, attempt.z};
        const uint64_t key = coordinateKey(hit.chunkX, hit.chunkZ);
        const auto found = unique.find(key);
        if (found == unique.end()) {
            unique.emplace(key, candidate);
        } else if (better(candidate, found->second)) {
            found->second = candidate;
        }
    }
    std::vector<Survivor> result;
    result.reserve(unique.size());
    for (const auto& entry : unique) result.push_back(entry.second);
    std::sort(result.begin(), result.end(), [](const Survivor& a,
                                               const Survivor& b) {
        if (a.raw.chunkZ != b.raw.chunkZ) return a.raw.chunkZ < b.raw.chunkZ;
        return a.raw.chunkX < b.raw.chunkX;
    });
    return result;
}

void writeCsv(
        const std::string& path,
        int64_t signedSeed,
        const std::vector<Survivor>& survivors) {
    std::ostream* stream = &std::cout;
    std::ofstream file;
    if (path != "-") {
        file.open(path, std::ios::out | std::ios::trunc);
        if (!file) {
            std::fprintf(stderr, "Cannot open output: %s\n", path.c_str());
            std::exit(1);
        }
        stream = &file;
    }
    std::ostream& out = *stream;
    out << "seed,mother_x,mother_z,mother_base3d,tile_x,tile_z,"
           "replica_x,replica_z,source_chunk_x,source_chunk_z,"
           "attempt,failed_prefix,feature_x,feature_z,distance\n";
    out << std::fixed << std::setprecision(12);
    for (const Survivor& hit : survivors) {
        out << signedSeed << ','
            << hit.mother.x << ',' << hit.mother.z << ','
            << hit.mother.base3d << ','
            << hit.raw.tileX << ',' << hit.raw.tileZ << ','
            << hit.raw.replicaX << ',' << hit.raw.replicaZ << ','
            << hit.raw.chunkX << ',' << hit.raw.chunkZ << ",1,0,"
            << hit.x << ',' << hit.z << ',' << distance(hit) << '\n';
    }
    if (!out) {
        std::fprintf(stderr, "Failed writing output\n");
        std::exit(1);
    }
}

bool endsWith(const std::string& value, const char* suffix) {
    const size_t suffixLength = std::strlen(suffix);
    return value.size() >= suffixLength
            && value.compare(value.size() - suffixLength,
                             suffixLength, suffix) == 0;
}

void writeExact(FILE* output, const void* data, size_t bytes) {
    if (bytes != 0 && std::fwrite(data, 1, bytes, output) != bytes) {
        std::fprintf(stderr, "Failed writing compact H52 output\n");
        std::exit(1);
    }
}

void writeU32Le(FILE* output, uint32_t value) {
    const uint8_t bytes[4] = {
            uint8_t(value), uint8_t(value >> 8),
            uint8_t(value >> 16), uint8_t(value >> 24)};
    writeExact(output, bytes, sizeof(bytes));
}

void writeU64Le(FILE* output, uint64_t value) {
    const uint8_t bytes[8] = {
            uint8_t(value), uint8_t(value >> 8),
            uint8_t(value >> 16), uint8_t(value >> 24),
            uint8_t(value >> 32), uint8_t(value >> 40),
            uint8_t(value >> 48), uint8_t(value >> 56)};
    writeExact(output, bytes, sizeof(bytes));
}

void writeCompactBinary(
        const std::string& requestedPath,
        int64_t signedSeed,
        const std::vector<Survivor>& survivors) {
    constexpr char MAGIC[8] = {'H', '5', '2', 'C', 'A', 'N', 'D', '1'};
    constexpr uint32_t VERSION = 1;
    constexpr uint32_t HEADER_BYTES = 40;
    constexpr uint32_t RECORD_BYTES = 52;
    constexpr uint32_t FLAGS_EXACT_ATTEMPT1 = 1;

    std::string path = requestedPath;
    constexpr const char* PREFIX = "binary:";
    if (path.rfind(PREFIX, 0) == 0) path.erase(0, std::strlen(PREFIX));
    if (path.empty()) {
        std::fprintf(stderr, "Compact H52 output path is empty\n");
        std::exit(1);
    }
    FILE* output = stdout;
    if (path != "-") {
        output = std::fopen(path.c_str(), "wb");
        if (!output) {
            std::fprintf(stderr, "Cannot open compact output: %s\n",
                         path.c_str());
            std::exit(1);
        }
    } else {
#ifdef _WIN32
        if (_setmode(_fileno(stdout), _O_BINARY) == -1) {
            std::fprintf(stderr, "Cannot set stdout to binary mode\n");
            std::exit(1);
        }
#endif
    }

    writeExact(output, MAGIC, sizeof(MAGIC));
    writeU32Le(output, VERSION);
    writeU32Le(output, HEADER_BYTES);
    writeU32Le(output, RECORD_BYTES);
    writeU32Le(output, FLAGS_EXACT_ATTEMPT1);
    writeU64Le(output, uint64_t(signedSeed));
    writeU64Le(output, uint64_t(survivors.size()));
    for (const Survivor& hit : survivors) {
        const int64_t d = distance(hit);
        if (d < std::numeric_limits<int32_t>::min()
                || d > std::numeric_limits<int32_t>::max()) {
            std::fprintf(stderr, "Compact H52 distance overflow\n");
            std::exit(1);
        }
        uint64_t base3dBits = 0;
        std::memcpy(&base3dBits, &hit.mother.base3d, sizeof(base3dBits));
        writeU32Le(output, uint32_t(hit.mother.x));
        writeU32Le(output, uint32_t(hit.mother.z));
        writeU64Le(output, base3dBits);
        writeU32Le(output, uint32_t(hit.raw.tileX));
        writeU32Le(output, uint32_t(hit.raw.tileZ));
        writeU32Le(output, uint32_t(hit.raw.replicaX));
        writeU32Le(output, uint32_t(hit.raw.replicaZ));
        writeU32Le(output, uint32_t(hit.raw.chunkX));
        writeU32Le(output, uint32_t(hit.raw.chunkZ));
        writeU32Le(output, uint32_t(hit.x));
        writeU32Le(output, uint32_t(hit.z));
        writeU32Le(output, uint32_t(int32_t(d)));
    }
    if (output != stdout) {
        if (std::fclose(output) != 0) {
            std::fprintf(stderr, "Failed closing compact output: %s\n",
                         path.c_str());
            std::exit(1);
        }
    } else if (std::fflush(output) != 0) {
        std::fprintf(stderr, "Failed flushing compact H52 stdout\n");
        std::exit(1);
    }
}

void writeSurvivors(
        const std::string& path,
        int64_t signedSeed,
        const std::vector<Survivor>& survivors) {
    if (path.rfind("binary:", 0) == 0 || endsWith(path, ".h52bin")) {
        writeCompactBinary(path, signedSeed, survivors);
    } else {
        writeCsv(path, signedSeed, survivors);
    }
}

void selftest(bool verbose) {
    constexpr uint64_t seed = UINT64_C(98765432158571307);
    const auto constants = decorationConstants(seed);
    const Attempt known = firstAttempt(
            seed, constants.first, constants.second, 741625, -977229);
    if (!known.h52 || known.x != 11866010 || known.z != -15635664) {
        std::fprintf(stderr, "Known-B attempt-1 RNG regression failed\n");
        std::exit(1);
    }
    const std::vector<AxisCopy> copies = axisCopies(11866010);
    bool hasZero = false;
    for (const AxisCopy& copy : copies) {
        if (copy.tile == 0 && copy.block == 11866010) hasZero = true;
    }
    if (!hasZero) {
        std::fprintf(stderr, "Tile-zero period regression failed\n");
        std::exit(1);
    }
    if (verbose) {
        std::printf("OK: B attempt1 RNG and tile-zero period mapping\n");
    }
}

void runH52Job(
        H52Workspace& workspace,
        int64_t signedSeed,
        const std::string& inputPath,
        int32_t clusterRadius,
        int32_t hotspotRadius,
        uint64_t maximumMothers,
        const std::string& outputPath,
        uint64_t requestedCapacity) {
    const uint64_t seed = uint64_t(signedSeed);
    const auto wallStart = std::chrono::steady_clock::now();
    std::vector<Candidate> input = readCandidates(inputPath);
    const uint64_t inputRecords = input.size();
    const std::vector<Candidate> retained = localMaxima(
            std::move(input), clusterRadius, maximumMothers);
    std::vector<AxisCopy> xCopies;
    std::vector<AxisCopy> zCopies;
    xCopies.reserve(retained.size() * 245);
    zCopies.reserve(retained.size() * 245);
    uint64_t totalReplicas = 0;
    uint64_t totalChunks = 0;
    const std::vector<PreparedMother> mothers = prepare(
            retained, hotspotRadius, xCopies, zCopies,
            totalReplicas, totalChunks);
    const auto preparedAt = std::chrono::steady_clock::now();

    std::fprintf(stderr,
            "input=%s records=%llu retainedLocalMaxima=%llu "
            "clusterRadius=%d hotspotRadius=%d maxMothers=%llu attempts=1 "
            "periodCells=%.12f periodBlocks=%.12f\n",
            inputPath.c_str(),
            static_cast<unsigned long long>(inputRecords),
            static_cast<unsigned long long>(retained.size()),
            clusterRadius, hotspotRadius,
            static_cast<unsigned long long>(maximumMothers),
            COMMON_PERIOD_CELLS, COMMON_PERIOD_BLOCKS);

    if (mothers.empty()) {
        writeSurvivors(outputPath, signedSeed, {});
        std::fprintf(stderr, "replicaHotspots=0 sourceChunksTested=0 rawH52=0 "
                "uniqueH52=0 gpu_ms=0 wall_s=0 output=%s\n",
                outputPath.c_str());
        return;
    }

    const uint64_t automaticCapacity = std::min(
            totalChunks,
            std::max<uint64_t>(65'536, totalChunks / 3'600 + 65'536));
    const uint64_t outputCapacity = requestedCapacity == 0
            ? automaticCapacity : requestedCapacity;
    if (outputCapacity == 0
            || outputCapacity > std::numeric_limits<size_t>::max()
                    / sizeof(RawHit)
            || xCopies.size() > std::numeric_limits<size_t>::max()
                    / sizeof(AxisCopy)
            || zCopies.size() > std::numeric_limits<size_t>::max()
                    / sizeof(AxisCopy)) {
        std::fprintf(stderr, "Invalid device buffer size\n");
        std::exit(2);
    }

    workspace.initialize();
    workspace.ensureX(uint64_t(xCopies.size()));
    workspace.ensureZ(uint64_t(zCopies.size()));
    workspace.ensureOutput(outputCapacity);
    checkCuda(cudaMemcpy(workspace.deviceX, xCopies.data(),
                         xCopies.size() * sizeof(AxisCopy),
                         cudaMemcpyHostToDevice), "copy X copies");
    checkCuda(cudaMemcpy(workspace.deviceZ, zCopies.data(),
                         zCopies.size() * sizeof(AxisCopy),
                         cudaMemcpyHostToDevice), "copy Z copies");
    checkCuda(cudaMemset(workspace.deviceHits, 0,
                         sizeof(*workspace.deviceHits)),
              "reset hit counter");

    const auto constants = decorationConstants(seed);
    checkCuda(cudaEventRecord(workspace.gpuStart), "record GPU start");
    for (size_t i = 0; i < mothers.size(); i++) {
        const PreparedMother& mother = mothers[i];
        const uint64_t blocks = (mother.replicas + THREADS - 1) / THREADS;
        if (blocks > std::numeric_limits<uint32_t>::max()) {
            std::fprintf(stderr, "One mother has too many replicas\n");
            std::exit(1);
        }
        expandMotherKernel<<<uint32_t(blocks), THREADS>>>(
                seed, constants.first, constants.second,
                workspace.deviceX + mother.xOffset, mother.xCount,
                workspace.deviceZ + mother.zOffset, mother.zCount,
                int32_t(i), hotspotRadius, 1, 1,
                workspace.deviceOutput, outputCapacity,
                workspace.deviceHits);
        checkCuda(cudaGetLastError(), "expand kernel launch");
    }
    checkCuda(cudaEventRecord(workspace.gpuStop), "record GPU stop");
    checkCuda(cudaEventSynchronize(workspace.gpuStop), "wait for GPU");
    float gpuMilliseconds = 0;
    checkCuda(cudaEventElapsedTime(
                      &gpuMilliseconds, workspace.gpuStart,
                      workspace.gpuStop),
              "measure GPU time");

    unsigned long long rawCount = 0;
    checkCuda(cudaMemcpy(&rawCount, workspace.deviceHits, sizeof(rawCount),
                         cudaMemcpyDeviceToHost), "copy hit count");
    if (rawCount > outputCapacity) {
        std::fprintf(stderr,
                "Output overflow: rawH52=%llu capacity=%llu; rerun with a "
                "larger final capacity argument\n",
                rawCount,
                static_cast<unsigned long long>(outputCapacity));
        std::exit(1);
    }
    std::vector<RawHit> raw(static_cast<size_t>(rawCount), RawHit{});
    if (!raw.empty()) {
        checkCuda(cudaMemcpy(raw.data(), workspace.deviceOutput,
                             raw.size() * sizeof(RawHit),
                             cudaMemcpyDeviceToHost), "copy raw hits");
    }

    const std::vector<Survivor> survivors = deduplicate(
            seed, constants.first, constants.second, mothers, raw);
    writeSurvivors(outputPath, signedSeed, survivors);
    const auto wallStop = std::chrono::steady_clock::now();
    const double prepareSeconds = std::chrono::duration<double>(
            preparedAt - wallStart).count();
    const double wallSeconds = std::chrono::duration<double>(
            wallStop - wallStart).count();
    const double gpuSeconds = gpuMilliseconds / 1000.0;
    std::fprintf(stderr,
            "gpu=%s replicaHotspots=%llu sourceChunksTested=%llu "
            "rawH52=%llu uniqueH52=%llu prepare_s=%.6f gpu_ms=%.3f "
            "gpuRate=%.3f Gchunk/s wall_s=%.6f output=%s\n",
            workspace.properties.name,
            static_cast<unsigned long long>(totalReplicas),
            static_cast<unsigned long long>(totalChunks),
            rawCount,
            static_cast<unsigned long long>(survivors.size()),
            prepareSeconds, gpuMilliseconds,
            totalChunks / std::max(gpuSeconds, 1.0e-12) / 1.0e9,
            wallSeconds, outputPath.c_str());
}

struct H52BatchJob {
    int64_t seed;
    std::string inputPath;
    std::string outputPath;
};

std::string trimWhitespace(const std::string& text) {
    const size_t first = text.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return std::string();
    const size_t last = text.find_last_not_of(" \t\r\n");
    return text.substr(first, last - first + 1);
}

std::vector<H52BatchJob> readBatchManifest(const std::string& path) {
    std::ifstream input(path);
    if (!input) {
        std::fprintf(stderr, "Cannot open batch manifest: %s\n", path.c_str());
        std::exit(1);
    }
    std::vector<H52BatchJob> jobs;
    std::string line;
    uint64_t lineNumber = 0;
    while (std::getline(input, line)) {
        ++lineNumber;
        line = trimWhitespace(line);
        if (line.empty() || line[0] == '#') continue;
        std::istringstream parser(line);
        std::string seedText;
        std::string candidatePath;
        parser >> seedText >> candidatePath;
        if (seedText.empty() || candidatePath.empty()) {
            std::fprintf(stderr,
                    "Invalid batch manifest row %llu in %s\n",
                    static_cast<unsigned long long>(lineNumber), path.c_str());
            std::exit(2);
        }
        std::string outputPath;
        std::getline(parser, outputPath);
        outputPath = trimWhitespace(outputPath);
        if (outputPath.empty()) outputPath = "-";
        jobs.push_back(H52BatchJob{
                parseI64(seedText.c_str(), "manifest seed"),
                std::move(candidatePath), std::move(outputPath)});
    }
    if (!input.eof()) {
        std::fprintf(stderr, "Failed reading batch manifest: %s\n",
                     path.c_str());
        std::exit(1);
    }
    if (jobs.empty()) {
        std::fprintf(stderr, "Batch manifest has no jobs: %s\n", path.c_str());
        std::exit(2);
    }
    return jobs;
}

void runH52Batch(
        const std::string& manifestPath,
        int32_t clusterRadius,
        int32_t hotspotRadius,
        uint64_t maximumMothers,
        uint64_t requestedCapacity) {
    const std::vector<H52BatchJob> jobs = readBatchManifest(manifestPath);
    const auto batchStart = std::chrono::steady_clock::now();
    H52Workspace workspace;
    for (size_t index = 0; index < jobs.size(); ++index) {
        const H52BatchJob& job = jobs[index];
        std::fprintf(stderr, "batchJob=%llu/%llu seed=%lld\n",
                static_cast<unsigned long long>(index + 1),
                static_cast<unsigned long long>(jobs.size()),
                static_cast<long long>(job.seed));
        runH52Job(workspace, job.seed, job.inputPath,
                  clusterRadius, hotspotRadius, maximumMothers,
                  job.outputPath, requestedCapacity);
        std::fflush(stderr);
    }
    if (workspace.initialized) {
        checkCuda(cudaDeviceSynchronize(), "batch final synchronize");
    }
    const double seconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - batchStart).count();
    std::fprintf(stderr,
            "batchComplete jobs=%llu seconds=%.6f rate=%.6f_seeds/s "
            "averageMs=%.3f manifest=%s\n",
            static_cast<unsigned long long>(jobs.size()), seconds,
            double(jobs.size()) / seconds,
            1000.0 * seconds / double(jobs.size()), manifestPath.c_str());
}

} // namespace

int main(int argc, char** argv) {
    if (argc == 2 && std::strcmp(argv[1], "selftest") == 0) {
        selftest(true);
        return 0;
    }
    if (argc >= 2 && std::strcmp(argv[1], "batch") == 0) {
        if (argc < 3 || argc > 7) failUsage(argv[0]);
        const std::string manifestPath = argv[2];
        const int32_t clusterRadius = argc > 3
                ? parseNonnegativeInt(argv[3], "cluster radius") : 128;
        const int32_t hotspotRadius = argc > 4
                ? parseNonnegativeInt(argv[4], "hotspot radius") : 128;
        const uint64_t maximumMothers = argc > 5
                ? parseU64(argv[5], "maximum mothers") : 0;
        const uint64_t requestedCapacity = argc > 6
                ? parseU64(argv[6], "capacity") : 0;
        if (clusterRadius == std::numeric_limits<int32_t>::max()
                || hotspotRadius > 1'000'000) {
            std::fprintf(stderr, "Radius is unreasonably large\n");
            return 2;
        }
        selftest(false);
        runH52Batch(manifestPath, clusterRadius, hotspotRadius,
                    maximumMothers, requestedCapacity);
        return 0;
    }
    if (argc < 3 || argc > 8) failUsage(argv[0]);

    const int64_t signedSeed = parseI64(argv[1], "seed");
    const std::string inputPath = argv[2];
    const int32_t clusterRadius = argc > 3
            ? parseNonnegativeInt(argv[3], "cluster radius") : 128;
    const int32_t hotspotRadius = argc > 4
            ? parseNonnegativeInt(argv[4], "hotspot radius") : 128;
    const uint64_t maximumMothers = argc > 5
            ? parseU64(argv[5], "maximum mothers") : 0;
    const std::string outputPath = argc > 6 ? argv[6] : "-";
    const uint64_t requestedCapacity = argc > 7
            ? parseU64(argv[7], "capacity") : 0;
    if (clusterRadius == std::numeric_limits<int32_t>::max()
            || hotspotRadius > 1'000'000) {
        std::fprintf(stderr, "Radius is unreasonably large\n");
        return 2;
    }

    selftest(false);
    H52Workspace workspace;
    runH52Job(workspace, signedSeed, inputPath,
              clusterRadius, hotspotRadius, maximumMothers,
              outputPath, requestedCapacity);
    return 0;
}

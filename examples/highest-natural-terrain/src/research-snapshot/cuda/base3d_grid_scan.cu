#include <cuda_runtime.h>

#include <thrust/device_ptr.h>
#include <thrust/sort.h>
#include <thrust/unique.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <limits>
#include <sstream>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

// Fixed-world, across-position sampler for Java 1.18+ old_blended_noise
// (overworld/base_3d_noise).  The expensive Perlin tables are built once for
// one world seed and reused by every CUDA thread.  It is a hotspot finder, not
// a final terrain-height oracle.

#define HD __host__ __device__ __forceinline__

namespace {

constexpr int32_t MIN_BLOCK = -29'999'968;
constexpr int32_t MAX_BLOCK =  29'999'968;
constexpr uint64_t TERRAIN_HASH_LO = UINT64_C(0x1ee555222ef96f14);
constexpr uint64_t TERRAIN_HASH_HI = UINT64_C(0xe2bedfdbebe43d33);
constexpr uint64_t PROPENSITY_POINT_SALT =
        UINT64_C(0x8cb92ba72f3d8dd7);
constexpr int32_t PROPENSITY_BORDER_CELL = 7'499'996;
constexpr double PRECISION_WRAP = 33'554'432.0;
constexpr int THREADS = 128;

struct Perlin {
    double originX;
    double originY;
    double originZ;
    uint8_t permutations[256];
};

struct TerrainState {
    // Array indices match Mojang's OctavePerlinNoiseSampler internal array.
    Perlin lower[16];
    Perlin upper[16];
    Perlin interpolation[8];
};

struct Candidate {
    uint64_t linearIndex;
    int32_t x;
    int32_t z;
    double base3d;
};

struct ProbeResult {
    double base3d;
    float fastBase3d;
};

struct SeedPropensityResult {
    int64_t seed;
    uint32_t over07;
    uint32_t over08;
    uint32_t over09;
    float maximum;
};

// Version-1 records produced by base3d_tile_h52_expander.  This layout is
// intentionally kept local to the optional native high-Y gate below: existing
// base3d scan/refine modes do not depend on the H52 format.
#pragma pack(push, 1)
struct H52CompactHeader {
    char magic[8];
    uint32_t version;
    uint32_t headerBytes;
    uint32_t recordBytes;
    uint32_t flags;
    uint64_t seedBits;
    uint64_t count;
};

struct H52CompactRecord {
    int32_t motherX;
    int32_t motherZ;
    double motherBase3d;
    int32_t tileX;
    int32_t tileZ;
    int32_t replicaX;
    int32_t replicaZ;
    int32_t chunkX;
    int32_t chunkZ;
    int32_t featureX;
    int32_t featureZ;
    int32_t distance;
};
#pragma pack(pop)

struct H52Base3dScore {
    float maxCorner;
    float bilinear;
};

static_assert(sizeof(H52CompactHeader) == 40,
              "H52CAND1 header layout changed");
static_assert(sizeof(H52CompactRecord) == 52,
              "H52CAND1 record layout changed");
static_assert(sizeof(H52Base3dScore) == 8,
              "H52 base3d score layout changed");
static_assert(sizeof(SeedPropensityResult) == 24,
              "seed propensity result layout changed");

static_assert(sizeof(Candidate) == 24,
              "Candidate binary records must remain 24 bytes");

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
        const uint64_t a = seed ^ UINT64_C(0x6a09e667f3bcc909);
        lo = stafford13(a);
        hi = stafford13(a + UINT64_C(0x9e3779b97f4a7c15));
        repairZero();
    }

    HD Xoroshiro128pp(uint64_t rawLo, uint64_t rawHi)
            : lo(rawLo), hi(rawHi) {
        repairZero();
    }

    HD void repairZero() {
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

    HD double nextDouble() {
        return double(nextRaw() >> 11) * 0x1.0p-53;
    }

    HD uint32_t nextInt(uint32_t bound) {
        while (true) {
            const uint64_t product =
                    uint64_t(uint32_t(nextRaw())) * uint64_t(bound);
            const uint32_t low = uint32_t(product);
            if (low >= bound || low >= uint32_t(-bound) % bound) {
                return uint32_t(product >> 32);
            }
        }
    }
};

HD void initializePerlin(Perlin& out, Xoroshiro128pp& random) {
    out.originX = random.nextDouble() * 256.0;
    out.originY = random.nextDouble() * 256.0;
    out.originZ = random.nextDouble() * 256.0;
    for (int i = 0; i < 256; ++i) {
        out.permutations[i] = uint8_t(i);
    }
    for (int i = 0; i < 256; ++i) {
        const int j = int(random.nextInt(uint32_t(256 - i)));
        const uint8_t temporary = out.permutations[i];
        out.permutations[i] = out.permutations[i + j];
        out.permutations[i + j] = temporary;
    }
}

template<int N>
HD void initializeLegacyOctaves(
        Perlin (&out)[N], Xoroshiro128pp& random) {
    // For the continuous ranges [-N+1, 0], Mojang creates index N-1 first,
    // then walks backwards to index zero.
    for (int index = N - 1; index >= 0; --index) {
        initializePerlin(out[index], random);
    }
}

HD void initializeTerrainStateInPlace(
        TerrainState& state, int64_t signedSeed) {
    Xoroshiro128pp root{uint64_t(signedSeed)};
    const uint64_t positionalLo = root.nextRaw();
    const uint64_t positionalHi = root.nextRaw();
    Xoroshiro128pp positional(positionalLo, positionalHi);
    Xoroshiro128pp terrain(
            positional.lo ^ TERRAIN_HASH_LO,
            positional.hi ^ TERRAIN_HASH_HI);
    initializeLegacyOctaves(state.lower, terrain);
    initializeLegacyOctaves(state.upper, terrain);
    initializeLegacyOctaves(state.interpolation, terrain);
}

TerrainState initializeTerrainState(int64_t signedSeed) {
    TerrainState state{};
    initializeTerrainStateInPlace(state, signedSeed);
    return state;
}

HD double fade(double value) {
    return value * value * value
            * (value * (value * 6.0 - 15.0) + 10.0);
}

HD double lerp(double t, double a, double b) {
    return a + t * (b - a);
}

HD double gradientDot(int gradient, double x, double y, double z) {
    // Exact 16-entry table used by ImprovedNoise/PerlinNoiseSampler, written
    // as a switch so the host and device paths share one implementation.
    switch (gradient & 15) {
        case 0:  return  x + y;
        case 1:  return -x + y;
        case 2:  return  x - y;
        case 3:  return -x - y;
        case 4:  return  x + z;
        case 5:  return -x + z;
        case 6:  return  x - z;
        case 7:  return -x - z;
        case 8:  return  y + z;
        case 9:  return -y + z;
        case 10: return  y - z;
        case 11: return -y - z;
        case 12: return  x + y;
        case 13: return -y + z;
        case 14: return -x + y;
        default: return -y - z;
    }
}

__device__ __forceinline__ float gradientDotFast(
        int gradient, float x, float y, float z) {
    switch (gradient & 15) {
        case 0:  return  x + y;
        case 1:  return -x + y;
        case 2:  return  x - y;
        case 3:  return -x - y;
        case 4:  return  x + z;
        case 5:  return -x + z;
        case 6:  return  x - z;
        case 7:  return -x - z;
        case 8:  return  y + z;
        case 9:  return -y + z;
        case 10: return  y - z;
        case 11: return -y - z;
        case 12: return  x + y;
        case 13: return -y + z;
        case 14: return -x + y;
        default: return -y - z;
    }
}

HD int permutation(const Perlin& noise, int64_t index) {
    return int(noise.permutations[uint8_t(index)]);
}

HD double perlinSample(
        const Perlin& noise,
        double x, double y, double z,
        double yScale, double yMax) {
    const double px = x + noise.originX;
    const double py = y + noise.originY;
    const double pz = z + noise.originZ;
    const int64_t sectionX = int64_t(floor(px));
    const int64_t sectionY = int64_t(floor(py));
    const int64_t sectionZ = int64_t(floor(pz));
    const double localX = px - double(sectionX);
    const double localY0 = py - double(sectionY);
    const double localZ = pz - double(sectionZ);
    double yOffset = 0.0;
    if (yScale != 0.0) {
        const double limited =
                yMax >= 0.0 && yMax < localY0 ? yMax : localY0;
        yOffset = floor(limited / yScale + double(1.0e-7f)) * yScale;
    }
    const double localY = localY0 - yOffset;

    const int gx0 = permutation(noise, sectionX);
    const int gx1 = permutation(noise, sectionX + 1);
    const int g00 = permutation(noise, gx0 + sectionY);
    const int g01 = permutation(noise, gx0 + sectionY + 1);
    const int g10 = permutation(noise, gx1 + sectionY);
    const int g11 = permutation(noise, gx1 + sectionY + 1);

    const double a = gradientDot(
            permutation(noise, g00 + sectionZ),
            localX, localY, localZ);
    const double b = gradientDot(
            permutation(noise, g10 + sectionZ),
            localX - 1.0, localY, localZ);
    const double c = gradientDot(
            permutation(noise, g01 + sectionZ),
            localX, localY - 1.0, localZ);
    const double d = gradientDot(
            permutation(noise, g11 + sectionZ),
            localX - 1.0, localY - 1.0, localZ);
    const double e = gradientDot(
            permutation(noise, g00 + sectionZ + 1),
            localX, localY, localZ - 1.0);
    const double f = gradientDot(
            permutation(noise, g10 + sectionZ + 1),
            localX - 1.0, localY, localZ - 1.0);
    const double g = gradientDot(
            permutation(noise, g01 + sectionZ + 1),
            localX, localY - 1.0, localZ - 1.0);
    const double h = gradientDot(
            permutation(noise, g11 + sectionZ + 1),
            localX - 1.0, localY - 1.0, localZ - 1.0);
    const double fx = fade(localX);
    const double fy = fade(localY0);
    const double fz = fade(localZ);
    return lerp(fz,
            lerp(fy, lerp(fx, a, b), lerp(fx, c, d)),
            lerp(fy, lerp(fx, e, f), lerp(fx, g, h)));
}

// Preserve double precision only while reducing huge world coordinates to a
// lattice cell.  The gradient interpolation itself uses FP32, which is much
// faster on consumer GeForce cards and is sufficient for a permissive hotspot
// prefilter with a safety margin.
__device__ __forceinline__ float perlinSampleFast(
        const Perlin& noise,
        double x, double y, double z,
        double yScale, double yMax) {
    const double px = x + noise.originX;
    const double py = y + noise.originY;
    const double pz = z + noise.originZ;
    const int64_t sectionX = int64_t(floor(px));
    const int64_t sectionY = int64_t(floor(py));
    const int64_t sectionZ = int64_t(floor(pz));
    const double localXDouble = px - double(sectionX);
    const double localY0Double = py - double(sectionY);
    const double localZDouble = pz - double(sectionZ);
    double yOffset = 0.0;
    if (yScale != 0.0) {
        const double limited = yMax >= 0.0 && yMax < localY0Double
                ? yMax : localY0Double;
        yOffset = floor(limited / yScale + double(1.0e-7f)) * yScale;
    }
    const float localX = float(localXDouble);
    const float localY0 = float(localY0Double);
    const float localY = float(localY0Double - yOffset);
    const float localZ = float(localZDouble);

    const int gx0 = permutation(noise, sectionX);
    const int gx1 = permutation(noise, sectionX + 1);
    const int g00 = permutation(noise, gx0 + sectionY);
    const int g01 = permutation(noise, gx0 + sectionY + 1);
    const int g10 = permutation(noise, gx1 + sectionY);
    const int g11 = permutation(noise, gx1 + sectionY + 1);
    const float a = gradientDotFast(permutation(noise, g00 + sectionZ),
                                    localX, localY, localZ);
    const float b = gradientDotFast(permutation(noise, g10 + sectionZ),
                                    localX - 1.0f, localY, localZ);
    const float c = gradientDotFast(permutation(noise, g01 + sectionZ),
                                    localX, localY - 1.0f, localZ);
    const float d = gradientDotFast(permutation(noise, g11 + sectionZ),
                                    localX - 1.0f, localY - 1.0f, localZ);
    const float e = gradientDotFast(permutation(noise, g00 + sectionZ + 1),
                                    localX, localY, localZ - 1.0f);
    const float f = gradientDotFast(permutation(noise, g10 + sectionZ + 1),
                                    localX - 1.0f, localY, localZ - 1.0f);
    const float g = gradientDotFast(permutation(noise, g01 + sectionZ + 1),
                                    localX, localY - 1.0f, localZ - 1.0f);
    const float h = gradientDotFast(permutation(noise, g11 + sectionZ + 1),
                                    localX - 1.0f, localY - 1.0f,
                                    localZ - 1.0f);
    const float fx = localX * localX * localX
            * (localX * (localX * 6.0f - 15.0f) + 10.0f);
    const float fy = localY0 * localY0 * localY0
            * (localY0 * (localY0 * 6.0f - 15.0f) + 10.0f);
    const float fz = localZ * localZ * localZ
            * (localZ * (localZ * 6.0f - 15.0f) + 10.0f);
    const float xy0 = (a + fx * (b - a))
            + fy * ((c + fx * (d - c)) - (a + fx * (b - a)));
    const float xy1 = (e + fx * (f - e))
            + fy * ((g + fx * (h - g)) - (e + fx * (f - e)));
    return xy0 + fz * (xy1 - xy0);
}

HD double maintainPrecision(double value) {
    return value - floor(value / PRECISION_WRAP + 0.5) * PRECISION_WRAP;
}

HD double oldBlendedNoise(
        const TerrainState& state, int32_t blockX,
        int32_t blockY, int32_t blockZ) {
    const int64_t cellX = int64_t(floor(double(blockX) / 4.0));
    const int64_t cellY = int64_t(floor(double(blockY) / 8.0));
    const int64_t cellZ = int64_t(floor(double(blockZ) / 4.0));
    constexpr double xzScale = 684.412;
    constexpr double yScale = 684.412;
    constexpr double xzMainScale = xzScale / 80.0;
    constexpr double yMainScale = yScale / 160.0;

    double interpolation = 0.0;
    double octaveScale = 1.0;
    for (int octave = 0; octave < 8; ++octave) {
        const Perlin& noise = state.interpolation[7 - octave];
        interpolation += perlinSample(
                noise,
                maintainPrecision(double(cellX) * xzMainScale * octaveScale),
                maintainPrecision(double(cellY) * yMainScale * octaveScale),
                maintainPrecision(double(cellZ) * xzMainScale * octaveScale),
                yMainScale * octaveScale,
                double(cellY) * yMainScale * octaveScale) / octaveScale;
        octaveScale *= 0.5;
    }
    const double blend = (interpolation / 10.0 + 1.0) / 2.0;
    const bool upperOnly = blend >= 1.0;
    const bool lowerOnly = blend <= 0.0;

    double lower = 0.0;
    double upper = 0.0;
    octaveScale = 1.0;
    for (int octave = 0; octave < 16; ++octave) {
        const double sx = maintainPrecision(
                double(cellX) * xzScale * octaveScale);
        const double sy = maintainPrecision(
                double(cellY) * yScale * octaveScale);
        const double sz = maintainPrecision(
                double(cellZ) * xzScale * octaveScale);
        const double ys = yScale * octaveScale;
        const double ym = double(cellY) * yScale * octaveScale;
        if (!upperOnly) {
            lower += perlinSample(
                    state.lower[15 - octave], sx, sy, sz, ys, ym)
                    / octaveScale;
        }
        if (!lowerOnly) {
            upper += perlinSample(
                    state.upper[15 - octave], sx, sy, sz, ys, ym)
                    / octaveScale;
        }
        octaveScale *= 0.5;
    }
    const double clampedBlend = blend < 0.0 ? 0.0
            : (blend > 1.0 ? 1.0 : blend);
    return lerp(clampedBlend, lower / 512.0, upper / 512.0) / 128.0;
}

__device__ __forceinline__ float oldBlendedNoiseFast(
        const TerrainState& state, int32_t blockX,
        int32_t blockY, int32_t blockZ) {
    const int64_t cellX = int64_t(floor(double(blockX) / 4.0));
    const int64_t cellY = int64_t(floor(double(blockY) / 8.0));
    const int64_t cellZ = int64_t(floor(double(blockZ) / 4.0));
    constexpr double xzScale = 684.412;
    constexpr double yScale = 684.412;
    constexpr double xzMainScale = xzScale / 80.0;
    constexpr double yMainScale = yScale / 160.0;

    float interpolation = 0.0f;
    double octaveScale = 1.0;
    for (int octave = 0; octave < 8; ++octave) {
        interpolation += perlinSampleFast(
                state.interpolation[7 - octave],
                maintainPrecision(double(cellX) * xzMainScale * octaveScale),
                maintainPrecision(double(cellY) * yMainScale * octaveScale),
                maintainPrecision(double(cellZ) * xzMainScale * octaveScale),
                yMainScale * octaveScale,
                double(cellY) * yMainScale * octaveScale)
                / float(octaveScale);
        octaveScale *= 0.5;
    }
    const float blend = (interpolation / 10.0f + 1.0f) * 0.5f;
    const bool upperOnly = blend >= 1.0f;
    const bool lowerOnly = blend <= 0.0f;
    float lower = 0.0f;
    float upper = 0.0f;
    octaveScale = 1.0;
    for (int octave = 0; octave < 16; ++octave) {
        const double sx = maintainPrecision(
                double(cellX) * xzScale * octaveScale);
        const double sy = maintainPrecision(
                double(cellY) * yScale * octaveScale);
        const double sz = maintainPrecision(
                double(cellZ) * xzScale * octaveScale);
        const double ys = yScale * octaveScale;
        const double ym = double(cellY) * yScale * octaveScale;
        if (!upperOnly) {
            lower += perlinSampleFast(
                    state.lower[15 - octave], sx, sy, sz, ys, ym)
                    / float(octaveScale);
        }
        if (!lowerOnly) {
            upper += perlinSampleFast(
                    state.upper[15 - octave], sx, sy, sz, ys, ym)
                    / float(octaveScale);
        }
        octaveScale *= 0.5;
    }
    const float clamped = blend < 0.0f ? 0.0f
            : (blend > 1.0f ? 1.0f : blend);
    return ((lower / 512.0f)
            + clamped * ((upper - lower) / 512.0f)) / 128.0f;
}

HD int32_t floorMultiple4(int32_t value) {
    int32_t quotient = value / 4;
    if (value < 0 && value % 4 != 0) --quotient;
    return quotient * 4;
}

// A deliberately narrow native pre-gate for the record search.  NoiseChunk
// samples sloped_cheese at 4x8x4 cell corners before interpolation, so the
// relevant reusable piece of the graph is base_3d_noise at the four Y=248
// X/Z corners around the real H52 feature column.  This kernel does not claim
// to implement the climate splines or final terrain density.
__global__ void h52Base3dScoreKernel(
        const TerrainState* state,
        const H52CompactRecord* records,
        uint64_t count,
        H52Base3dScore* scores) {
    const uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    if (index >= count) return;
    const int32_t x = records[index].featureX;
    const int32_t z = records[index].featureZ;
    const int32_t x0 = floorMultiple4(x);
    const int32_t z0 = floorMultiple4(z);
    const float v00 = oldBlendedNoiseFast(*state, x0, 248, z0);
    const float v10 = oldBlendedNoiseFast(*state, x0 + 4, 248, z0);
    const float v01 = oldBlendedNoiseFast(*state, x0, 248, z0 + 4);
    const float v11 = oldBlendedNoiseFast(*state, x0 + 4, 248, z0 + 4);
    const float fx = float(x - x0) * 0.25f;
    const float fz = float(z - z0) * 0.25f;
    const float xLow = v00 + fx * (v10 - v00);
    const float xHigh = v01 + fx * (v11 - v01);
    scores[index].maxCorner = fmaxf(fmaxf(v00, v10), fmaxf(v01, v11));
    scores[index].bilinear = xLow + fz * (xHigh - xLow);
}

__global__ void probeKernel(
        const TerrainState* state, int32_t x, int32_t z,
        ProbeResult* result) {
    if (threadIdx.x == 0 && blockIdx.x == 0) {
        result->base3d = oldBlendedNoise(*state, x, 248, z);
        result->fastBase3d = oldBlendedNoiseFast(*state, x, 248, z);
    }
}

__global__ void scanKernel(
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
    const uint64_t local = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    if (local >= count) return;
    const uint64_t index = startIndex + local;
    const uint64_t ix = index % coordinateCount;
    const uint64_t iz = index / coordinateCount;
    const int32_t x = int32_t(firstCoordinate + int64_t(ix) * step);
    const int32_t z = int32_t(firstCoordinate + int64_t(iz) * step);
    const double value = double(oldBlendedNoiseFast(*state, x, 248, z));
    if (value > threshold) {
        const uint64_t slot = atomicAdd(hitCount, 1ULL);
        if (slot < outputCapacity) {
            output[slot] = Candidate{index, x, z, value};
        }
    }
}

// One block owns one world seed.  The comparatively expensive legacy Perlin
// shuffle is performed once by lane zero into shared memory, then amortized
// over all spatial samples evaluated cooperatively by the block.
__global__ void seedPropensityKernel(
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
    float maximum = -3.402823466e+38F;
    for (uint32_t index = lane; index < pointCount; index += blockDim.x) {
        const float value = oldBlendedNoiseFast(state, xs[index], 248,
                                                zs[index]);
        over07 += value > 0.7f;
        over08 += value > 0.8f;
        over09 += value > 0.9f;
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

__global__ void generateRefineKeysKernel(
        const Candidate* coarse,
        uint64_t coarseCount,
        int32_t radius,
        int32_t refineStep,
        uint32_t side,
        uint64_t* keys) {
    const uint64_t index =
            uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    const uint64_t pointsPerCoarse = uint64_t(side) * side;
    const uint64_t total = coarseCount * pointsPerCoarse;
    if (index >= total) return;
    const uint64_t coarseIndex = index / pointsPerCoarse;
    const uint32_t local = uint32_t(index % pointsPerCoarse);
    const int32_t dx = int32_t(local % side) * refineStep - radius;
    const int32_t dz = int32_t(local / side) * refineStep - radius;
    const int32_t x = coarse[coarseIndex].x + dx;
    const int32_t z = coarse[coarseIndex].z + dz;
    keys[index] = (uint64_t(uint32_t(x)) << 32) | uint32_t(z);
}

__global__ void evaluateRefineKeysKernel(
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
    const double value = double(oldBlendedNoiseFast(*state, x, 248, z));
    if (value > threshold) {
        const uint64_t slot = atomicAdd(hitCount, 1ULL);
        // The output allocation is count records, so every hit fits.
        output[slot] = Candidate{key, x, z, value};
    }
}

// Sample a small, mother-centred base3d height proxy grid.  The grid is
// deliberately returned to the host: contour connectivity and the derived
// shape statistics are tiny compared with the world-wide tile scan, and are
// easier to audit there.  Mothers are processed in bounded batches so the
// sidecar never needs a large device allocation.
__global__ void sampleMotherProfileKernel(
        const TerrainState* state,
        const Candidate* mothers,
        uint32_t motherCount,
        int32_t radius,
        int32_t step,
        uint32_t side,
        float* values) {
    const uint64_t index =
            uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    const uint64_t pointsPerMother = uint64_t(side) * side;
    const uint64_t total = uint64_t(motherCount) * pointsPerMother;
    if (index >= total) return;
    const uint32_t motherIndex = uint32_t(index / pointsPerMother);
    const uint32_t local = uint32_t(index % pointsPerMother);
    const int32_t dx = int32_t(local % side) * step - radius;
    const int32_t dz = int32_t(local / side) * step - radius;
    const Candidate mother = mothers[motherIndex];
    values[index] = oldBlendedNoiseFast(
            *state, mother.x + dx, 248, mother.z + dz);
}

void checkCuda(cudaError_t code, const char* what) {
    if (code != cudaSuccess) {
        std::fprintf(stderr, "%s: %s\n", what, cudaGetErrorString(code));
        std::exit(3);
    }
}

int64_t ceilToStep(int64_t value, int32_t step) {
    int64_t quotient = value / step;
    int64_t remainder = value % step;
    if (remainder > 0) ++quotient;
    return quotient * step;
}

int64_t floorToStep(int64_t value, int32_t step) {
    int64_t quotient = value / step;
    int64_t remainder = value % step;
    if (remainder < 0) --quotient;
    return quotient * step;
}

void printGeometry(int32_t step, int64_t& first, uint64_t& span,
                   uint64_t& total) {
    first = ceilToStep(MIN_BLOCK, step);
    const int64_t last = floorToStep(MAX_BLOCK, step);
    span = uint64_t((last - first) / step + 1);
    if (span != 0 && span > std::numeric_limits<uint64_t>::max() / span) {
        std::fprintf(stderr, "grid size overflow\n");
        std::exit(2);
    }
    total = span * span;
}

void runProbe(int64_t seed, int32_t x, int32_t z) {
    Xoroshiro128pp debugRoot{uint64_t(seed)};
    const uint64_t debugPositionalLo = debugRoot.nextRaw();
    const uint64_t debugPositionalHi = debugRoot.nextRaw();
    Xoroshiro128pp debugPositional(
            debugPositionalLo, debugPositionalHi);
    Xoroshiro128pp debugTerrain(
            debugPositional.lo ^ TERRAIN_HASH_LO,
            debugPositional.hi ^ TERRAIN_HASH_HI);
    std::printf(
            "random positional=(%016llx,%016llx) terrain=(%016llx,%016llx)\n",
            static_cast<unsigned long long>(debugPositional.lo),
            static_cast<unsigned long long>(debugPositional.hi),
            static_cast<unsigned long long>(debugTerrain.lo),
            static_cast<unsigned long long>(debugTerrain.hi));
    TerrainState host = initializeTerrainState(seed);
    const Perlin& first = host.lower[15];
    std::printf(
            "firstLower ox=%.15f oy=%.15f oz=%.15f perm=%u,%u,%u,%u,%u,%u,%u,%u\n",
            first.originX, first.originY, first.originZ,
            unsigned(first.permutations[0]), unsigned(first.permutations[1]),
            unsigned(first.permutations[2]), unsigned(first.permutations[3]),
            unsigned(first.permutations[4]), unsigned(first.permutations[5]),
            unsigned(first.permutations[6]), unsigned(first.permutations[7]));
    const double cpu = oldBlendedNoise(host, x, 248, z);
    TerrainState* deviceState = nullptr;
    ProbeResult* deviceResult = nullptr;
    ProbeResult gpu{};
    checkCuda(cudaMalloc(&deviceState, sizeof(host)), "cudaMalloc state");
    checkCuda(cudaMalloc(&deviceResult, sizeof(gpu)), "cudaMalloc probe");
    checkCuda(cudaMemcpy(deviceState, &host, sizeof(host),
                         cudaMemcpyHostToDevice), "copy state");
    probeKernel<<<1, 1>>>(deviceState, x, z, deviceResult);
    checkCuda(cudaGetLastError(), "probe launch");
    checkCuda(cudaMemcpy(&gpu, deviceResult, sizeof(gpu),
                         cudaMemcpyDeviceToHost), "copy probe");
    std::printf(
            "seed=%lld pos=(%d,%d) y=248 cpu=%.15f gpu=%.15f fast=%.9f fastDelta=%.3g delta=%.3g\n",
            static_cast<long long>(seed), x, z,
            cpu, gpu.base3d, gpu.fastBase3d,
            double(gpu.fastBase3d) - cpu, gpu.base3d - cpu);
    cudaFree(deviceResult);
    cudaFree(deviceState);
}

void runScanGrid(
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

    const uint64_t blocks64 = (count + THREADS - 1) / THREADS;
    if (blocks64 > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr, "count too large for one launch; split it\n");
        std::exit(2);
    }
    checkCuda(cudaDeviceSynchronize(), "pre-scan synchronize");
    const auto started = std::chrono::steady_clock::now();
    scanKernel<<<unsigned(blocks64), THREADS>>>(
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
    for (const Candidate& c : candidates) {
        if (c.base3d > best) {
            best = c.base3d;
            bestCandidate = c;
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
            double(count) / seconds,
            hits, static_cast<unsigned long long>(saved));
    if (saved) {
        std::printf(" best=%.12f@(%d,%d)",
                    best, bestCandidate.x, bestCandidate.z);
    }
    if (!outputPath.empty()) {
        std::printf(" output=%s", outputPath.c_str());
    }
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

void runScan(
        int64_t seed, int32_t step, uint64_t startIndex,
        uint64_t requestedCount, double threshold,
        uint64_t outputCapacity, const std::string& outputPath) {
    int64_t first = 0;
    uint64_t span = 0;
    uint64_t total = 0;
    printGeometry(step, first, span, total);
    runScanGrid(seed, step, first, span, total, "world", startIndex,
                requestedCount, threshold, outputCapacity, outputPath);
}

void runTileScan(
        int64_t seed, int32_t step, double threshold,
        uint64_t outputCapacity, const std::string& outputPath) {
    // OldBlendedNoise's lower/upper lowest-frequency period is
    // 256*32768/xzScale noise cells.  Five such periods equal sixteen
    // lowest-frequency interpolation periods, so this is the shared
    // continuous X/Z period of all 40 component Perlin samplers.  Minecraft
    // samples integer 4-block noise cells, making the tiling approximate but
    // extremely close for the dominant low-frequency octaves.
    constexpr double COMMON_PERIOD_BLOCKS =
            5.0 * 256.0 * 32768.0 * 4.0 / 684.412;
    const int64_t first = ceilToStep(
            int64_t(std::ceil(-COMMON_PERIOD_BLOCKS * 0.5)), step);
    const int64_t last = floorToStep(
            int64_t(std::floor(COMMON_PERIOD_BLOCKS * 0.5)), step);
    const uint64_t span = uint64_t((last - first) / step + 1);
    const uint64_t total = span * span;
    std::printf("tilePeriodBlocks=%.12f\n", COMMON_PERIOD_BLOCKS);
    runScanGrid(seed, step, first, span, total, "base3d-common-tile",
                0, total, threshold, outputCapacity, outputPath);
}

struct TileRefineWorkspace {
    TerrainState* deviceState = nullptr;
    Candidate* deviceCoarse = nullptr;
    unsigned long long* deviceHits = nullptr;
    uint64_t* deviceKeys = nullptr;
    Candidate* deviceRefined = nullptr;
    uint64_t coarseCapacity = 0;
    uint64_t keyCapacity = 0;
    uint64_t refinedCapacity = 0;

    TileRefineWorkspace() {
        checkCuda(cudaMalloc(&deviceState, sizeof(TerrainState)),
                  "cudaMalloc state");
        checkCuda(cudaMalloc(&deviceHits, sizeof(unsigned long long)),
                  "cudaMalloc hit count");
    }

    ~TileRefineWorkspace() {
        // Destructors must not terminate the process.  Errors here can only
        // occur after all useful work and output have already completed.
        if (deviceRefined) cudaFree(deviceRefined);
        if (deviceKeys) cudaFree(deviceKeys);
        if (deviceCoarse) cudaFree(deviceCoarse);
        if (deviceHits) cudaFree(deviceHits);
        if (deviceState) cudaFree(deviceState);
    }

    TileRefineWorkspace(const TileRefineWorkspace&) = delete;
    TileRefineWorkspace& operator=(const TileRefineWorkspace&) = delete;

    void ensureCoarse(uint64_t required) {
        if (required <= coarseCapacity) return;
        if (deviceCoarse) {
            checkCuda(cudaFree(deviceCoarse), "cudaFree old coarse buffer");
            deviceCoarse = nullptr;
        }
        checkCuda(cudaMalloc(&deviceCoarse,
                             size_t(required) * sizeof(Candidate)),
                  "cudaMalloc coarse candidates");
        coarseCapacity = required;
    }

    void ensureKeys(uint64_t required) {
        if (required <= keyCapacity) return;
        if (deviceKeys) {
            checkCuda(cudaFree(deviceKeys), "cudaFree old refinement keys");
            deviceKeys = nullptr;
        }
        checkCuda(cudaMalloc(&deviceKeys,
                             size_t(required) * sizeof(uint64_t)),
                  "cudaMalloc refinement keys");
        keyCapacity = required;
    }

    void ensureRefined(uint64_t required) {
        if (required <= refinedCapacity) return;
        if (deviceRefined) {
            checkCuda(cudaFree(deviceRefined),
                      "cudaFree old refined candidates");
            deviceRefined = nullptr;
        }
        checkCuda(cudaMalloc(&deviceRefined,
                             size_t(required) * sizeof(Candidate)),
                  "cudaMalloc refined candidates");
        refinedCapacity = required;
    }
};

void runTileRefineWithWorkspace(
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
            (coarseTotal + THREADS - 1) / THREADS;
    if (coarseBlocks64 > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr, "coarse grid is too large for one launch\n");
        std::exit(2);
    }
    scanKernel<<<unsigned(coarseBlocks64), THREADS>>>(
            workspace.deviceState, first, span, coarseStep, 0, coarseTotal,
            coarseThreshold, workspace.deviceCoarse, coarseCapacity,
            workspace.deviceHits);
    checkCuda(cudaGetLastError(), "coarse scan launch");
    checkCuda(cudaDeviceSynchronize(), "coarse scan synchronize");
    const double coarseSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - coarseStarted).count();

    unsigned long long coarseHitsRaw = 0;
    checkCuda(cudaMemcpy(&coarseHitsRaw, workspace.deviceHits,
                         sizeof(coarseHitsRaw),
                         cudaMemcpyDeviceToHost), "copy coarse hit count");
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
            (generatedCount + THREADS - 1) / THREADS;
    if (generateBlocks64 > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr,
                "generated refinement grid is too large for one launch\n");
        std::exit(2);
    }
    generateRefineKeysKernel<<<unsigned(generateBlocks64), THREADS>>>(
            workspace.deviceCoarse, coarseHits, refineRadius, refineStep,
            refineSide, workspace.deviceKeys);
    checkCuda(cudaGetLastError(), "generate refinement keys launch");
    thrust::device_ptr<uint64_t> keyBegin(workspace.deviceKeys);
    thrust::device_ptr<uint64_t> keyEnd = keyBegin + generatedCount;
    thrust::sort(keyBegin, keyEnd);
    keyEnd = thrust::unique(keyBegin, keyEnd);
    const uint64_t uniqueCount = uint64_t(keyEnd - keyBegin);
    checkCuda(cudaDeviceSynchronize(), "refinement key dedup synchronize");
    const double dedupSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - dedupStarted).count();

    const auto refineStarted = std::chrono::steady_clock::now();
    workspace.ensureRefined(uniqueCount);
    checkCuda(cudaMemset(workspace.deviceHits, 0,
                         sizeof(unsigned long long)),
              "zero strict hit count");
    const uint64_t refineBlocks64 =
            (uniqueCount + THREADS - 1) / THREADS;
    if (refineBlocks64 > uint64_t(std::numeric_limits<int>::max())) {
        std::fprintf(stderr,
                "unique refinement grid is too large for one launch\n");
        std::exit(2);
    }
    evaluateRefineKeysKernel<<<unsigned(refineBlocks64), THREADS>>>(
            workspace.deviceState, workspace.deviceKeys, uniqueCount,
            strictThreshold, workspace.deviceRefined,
            workspace.deviceHits);
    checkCuda(cudaGetLastError(), "refinement evaluation launch");
    checkCuda(cudaDeviceSynchronize(), "refinement evaluation synchronize");
    const double refineSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - refineStarted).count();

    unsigned long long strictHitsRaw = 0;
    checkCuda(cudaMemcpy(&strictHitsRaw, workspace.deviceHits,
                         sizeof(strictHitsRaw),
                         cudaMemcpyDeviceToHost), "copy strict hit count");
    const uint64_t strictHits = uint64_t(strictHitsRaw);
    std::vector<Candidate> candidates(
            static_cast<size_t>(strictHits));
    if (strictHits != 0) {
        checkCuda(cudaMemcpy(candidates.data(), workspace.deviceRefined,
                             size_t(strictHits) * sizeof(Candidate),
                             cudaMemcpyDeviceToHost),
                  "copy refined candidates");
    }
    const auto rankStarted = std::chrono::steady_clock::now();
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
            "radius=%d refineStep=%d generated=%llu unique=%llu "
            "dedupSeconds=%.6f strictThreshold=%.6f strictHits=%llu "
            "refineSeconds=%.6f topK=%llu saved=%llu rankSeconds=%.6f "
            "totalSeconds=%.6f",
            static_cast<long long>(seed), COMMON_PERIOD_BLOCKS,
            coarseStep, coarseThreshold,
            static_cast<unsigned long long>(coarseTotal),
            static_cast<unsigned long long>(coarseHits), coarseSeconds,
            refineRadius, refineStep,
            static_cast<unsigned long long>(generatedCount),
            static_cast<unsigned long long>(uniqueCount), dedupSeconds,
            strictThreshold,
            static_cast<unsigned long long>(strictHits), refineSeconds,
            static_cast<unsigned long long>(topK),
            static_cast<unsigned long long>(candidates.size()), rankSeconds,
            totalSeconds);
    if (!candidates.empty()) {
        const Candidate& best = candidates.front();
        std::printf(" best=%.12f@(%d,%d)",
                    best.base3d, best.x, best.z);
    }
    if (!outputPath.empty()) {
        std::printf(" output=%s", outputPath.c_str());
    }
    std::printf("\n");

}

void runTileRefine(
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
    runTileRefineWithWorkspace(
            workspace, seed, coarseStep, coarseThreshold, refineRadius,
            refineStep, strictThreshold, topK, coarseCapacity, outputPath);
}

int32_t propensityCoordinate(uint64_t hash) {
    constexpr int64_t cells =
            2 * int64_t(PROPENSITY_BORDER_CELL) + 1;
    int64_t remainder = int64_t(hash) % cells;
    if (remainder < 0) remainder += cells;
    return int32_t(remainder - PROPENSITY_BORDER_CELL) * 4;
}

void makePropensityPoints(
        uint32_t count,
        std::vector<int32_t>& xs,
        std::vector<int32_t>& zs) {
    xs.resize(count);
    zs.resize(count);
    for (uint32_t index = 0; index < count; ++index) {
        const uint64_t hash = stafford13(
                PROPENSITY_POINT_SALT + uint64_t(index));
        xs[index] = propensityCoordinate(hash);
        zs[index] = propensityCoordinate(stafford13(hash));
    }
}

void runSeedPropensity(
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
        seedPropensityKernel<<<current, THREADS>>>(
                startSeed, offset, deviceX, deviceZ, pointCount,
                deviceResults + offset);
        checkCuda(cudaGetLastError(), "seed propensity launch");
    }
    checkCuda(cudaEventRecord(gpuStop), "record propensity stop");
    checkCuda(cudaEventSynchronize(gpuStop), "wait for seed propensity");
    float gpuMilliseconds = 0.0f;
    checkCuda(cudaEventElapsedTime(&gpuMilliseconds, gpuStart, gpuStop),
              "measure seed propensity");

    std::vector<SeedPropensityResult> results(
            static_cast<size_t>(count));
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

uint64_t parseUnsigned(const char* text) {
    char* end = nullptr;
    const unsigned long long value = std::strtoull(text, &end, 0);
    if (!end || *end != '\0') {
        std::fprintf(stderr, "invalid unsigned integer: %s\n", text);
        std::exit(2);
    }
    return uint64_t(value);
}

int64_t parseSigned(const char* text) {
    char* end = nullptr;
    const long long value = std::strtoll(text, &end, 0);
    if (!end || *end != '\0') {
        std::fprintf(stderr, "invalid signed integer: %s\n", text);
        std::exit(2);
    }
    return int64_t(value);
}

struct TileRefineBatchJob {
    int64_t seed;
    std::string outputPath;
};

std::string trimWhitespace(const std::string& text) {
    const size_t first = text.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return std::string();
    const size_t last = text.find_last_not_of(" \t\r\n");
    return text.substr(first, last - first + 1);
}

struct H52CompactFile {
    H52CompactHeader header{};
    int64_t seed = 0;
    std::vector<H52CompactRecord> records;
};

H52CompactFile readH52Compact(const std::string& path) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    if (!input) {
        std::fprintf(stderr, "failed reading H52CAND1 file %s\n", path.c_str());
        std::exit(4);
    }
    const std::streamoff size = input.tellg();
    if (size < std::streamoff(sizeof(H52CompactHeader))) {
        std::fprintf(stderr, "truncated H52CAND1 header in %s\n", path.c_str());
        std::exit(4);
    }
    input.seekg(0);
    H52CompactFile result;
    input.read(reinterpret_cast<char*>(&result.header), sizeof(result.header));
    static constexpr char MAGIC[8] = {'H','5','2','C','A','N','D','1'};
    if (!input || std::memcmp(result.header.magic, MAGIC, 8) != 0
            || result.header.version != 1
            || result.header.headerBytes != sizeof(H52CompactHeader)
            || result.header.recordBytes != sizeof(H52CompactRecord)
            || (result.header.flags & 1U) == 0U) {
        std::fprintf(stderr,
                "unsupported H52CAND1 header in %s (only exact v1/40/52 is accepted)\n",
                path.c_str());
        std::exit(4);
    }
    if (result.header.count > uint64_t(std::numeric_limits<size_t>::max()
                                      / sizeof(H52CompactRecord))) {
        std::fprintf(stderr, "H52CAND1 record count is too large in %s\n",
                     path.c_str());
        std::exit(4);
    }
    const uint64_t expected = uint64_t(sizeof(H52CompactHeader))
            + result.header.count * uint64_t(sizeof(H52CompactRecord));
    if (uint64_t(size) != expected) {
        std::fprintf(stderr,
                "H52CAND1 size mismatch in %s: expected=%llu actual=%llu\n",
                path.c_str(), static_cast<unsigned long long>(expected),
                static_cast<unsigned long long>(size));
        std::exit(4);
    }
    std::memcpy(&result.seed, &result.header.seedBits, sizeof(result.seed));
    result.records.resize(size_t(result.header.count));
    if (!result.records.empty()) {
        input.read(reinterpret_cast<char*>(result.records.data()),
                   std::streamsize(result.records.size()
                                   * sizeof(H52CompactRecord)));
    }
    if (!input) {
        std::fprintf(stderr, "failed reading H52CAND1 records from %s\n",
                     path.c_str());
        std::exit(4);
    }
    return result;
}

void writeH52Compact(
        const std::string& path,
        H52CompactHeader header,
        const std::vector<H52CompactRecord>& records) {
    if (path.empty() || path == "-") return;
    header.count = uint64_t(records.size());
    std::ofstream output(path, std::ios::binary | std::ios::trunc);
    if (!output) {
        std::fprintf(stderr, "failed opening H52CAND1 output %s\n", path.c_str());
        std::exit(4);
    }
    output.write(reinterpret_cast<const char*>(&header), sizeof(header));
    if (!records.empty()) {
        output.write(reinterpret_cast<const char*>(records.data()),
                     std::streamsize(records.size()
                                     * sizeof(H52CompactRecord)));
    }
    output.close();
    if (!output) {
        std::fprintf(stderr, "failed writing H52CAND1 output %s\n", path.c_str());
        std::exit(4);
    }
}

struct H52Base3dWorkspace {
    TerrainState* deviceState = nullptr;
    H52CompactRecord* deviceRecords = nullptr;
    H52Base3dScore* deviceScores = nullptr;
    uint64_t capacity = 0;
    cudaEvent_t started{};
    cudaEvent_t stopped{};

    H52Base3dWorkspace() {
        checkCuda(cudaMalloc(&deviceState, sizeof(TerrainState)),
                  "cudaMalloc H52 base3d state");
        checkCuda(cudaEventCreate(&started), "create H52 base3d start event");
        checkCuda(cudaEventCreate(&stopped), "create H52 base3d stop event");
    }

    ~H52Base3dWorkspace() {
        if (stopped) cudaEventDestroy(stopped);
        if (started) cudaEventDestroy(started);
        if (deviceScores) cudaFree(deviceScores);
        if (deviceRecords) cudaFree(deviceRecords);
        if (deviceState) cudaFree(deviceState);
    }

    H52Base3dWorkspace(const H52Base3dWorkspace&) = delete;
    H52Base3dWorkspace& operator=(const H52Base3dWorkspace&) = delete;

    void ensure(uint64_t required) {
        if (required <= capacity) return;
        if (required > uint64_t(std::numeric_limits<size_t>::max()
                                / sizeof(H52CompactRecord))) {
            std::fprintf(stderr, "H52 base3d input is too large\n");
            std::exit(4);
        }
        if (deviceScores) {
            checkCuda(cudaFree(deviceScores), "free old H52 base3d scores");
            deviceScores = nullptr;
        }
        if (deviceRecords) {
            checkCuda(cudaFree(deviceRecords), "free old H52 base3d records");
            deviceRecords = nullptr;
        }
        checkCuda(cudaMalloc(&deviceRecords,
                             size_t(required) * sizeof(H52CompactRecord)),
                  "allocate H52 base3d records");
        checkCuda(cudaMalloc(&deviceScores,
                             size_t(required) * sizeof(H52Base3dScore)),
                  "allocate H52 base3d scores");
        capacity = required;
    }
};

struct H52Base3dSummary {
    uint64_t input = 0;
    uint64_t kept = 0;
    float gpuMilliseconds = 0.0f;
    double seconds = 0.0;
};

H52Base3dSummary runH52Base3dGateWithWorkspace(
        H52Base3dWorkspace& workspace,
        const std::string& inputPath,
        const std::string& outputPath,
        double maxCornerThreshold,
        double bilinearThreshold,
        double fp32Margin) {
    const auto wallStarted = std::chrono::steady_clock::now();
    H52CompactFile input = readH52Compact(inputPath);
    const uint64_t count = uint64_t(input.records.size());
    std::vector<H52Base3dScore> scores(
            static_cast<std::vector<H52Base3dScore>::size_type>(count),
            H52Base3dScore{});
    float gpuMilliseconds = 0.0f;
    if (count != 0) {
        workspace.ensure(count);
        const TerrainState state = initializeTerrainState(input.seed);
        checkCuda(cudaMemcpy(workspace.deviceState, &state, sizeof(state),
                             cudaMemcpyHostToDevice),
                  "copy H52 base3d state");
        checkCuda(cudaMemcpy(workspace.deviceRecords, input.records.data(),
                             size_t(count) * sizeof(H52CompactRecord),
                             cudaMemcpyHostToDevice),
                  "copy H52 base3d records");
        checkCuda(cudaEventRecord(workspace.started),
                  "record H52 base3d start");
        const uint64_t blocks = (count + THREADS - 1) / THREADS;
        if (blocks > uint64_t(std::numeric_limits<unsigned>::max())) {
            std::fprintf(stderr, "H52 base3d launch is too large\n");
            std::exit(4);
        }
        h52Base3dScoreKernel<<<unsigned(blocks), THREADS>>>(
                workspace.deviceState, workspace.deviceRecords,
                count, workspace.deviceScores);
        checkCuda(cudaGetLastError(), "launch H52 base3d score kernel");
        checkCuda(cudaEventRecord(workspace.stopped),
                  "record H52 base3d stop");
        checkCuda(cudaEventSynchronize(workspace.stopped),
                  "wait for H52 base3d score kernel");
        checkCuda(cudaEventElapsedTime(&gpuMilliseconds,
                                       workspace.started, workspace.stopped),
                  "measure H52 base3d score kernel");
        checkCuda(cudaMemcpy(scores.data(), workspace.deviceScores,
                             size_t(count) * sizeof(H52Base3dScore),
                             cudaMemcpyDeviceToHost),
                  "copy H52 base3d scores");
    }

    static constexpr double HISTOGRAM[] = {
        0.80, 0.90, 0.95, 1.00, 1.05, 1.10, 1.15, 1.17, 1.1765, 1.19,
        1.20
    };
    uint64_t histogram[sizeof(HISTOGRAM) / sizeof(HISTOGRAM[0])]{};
    std::vector<H52CompactRecord> kept;
    kept.reserve(input.records.size());
    for (size_t index = 0; index < input.records.size(); ++index) {
        const H52Base3dScore score = scores[index];
        for (size_t h = 0; h < sizeof(HISTOGRAM) / sizeof(HISTOGRAM[0]); ++h) {
            if (double(score.maxCorner) + fp32Margin >= HISTOGRAM[h]) {
                ++histogram[h];
            }
        }
        if (double(score.maxCorner) + fp32Margin >= maxCornerThreshold
                && double(score.bilinear) + fp32Margin >= bilinearThreshold) {
            kept.push_back(input.records[index]);
        }
    }
    writeH52Compact(outputPath, input.header, kept);
    const double seconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - wallStarted).count();
    std::fprintf(stderr,
            "h52Base3dGate seed=%lld input=%llu kept=%llu keepFraction=%.9f "
            "maxCornerThreshold=%.9f bilinearThreshold=%.9f fp32Margin=%.9g "
            "gpu_ms=%.3f wall_s=%.6f rate=%.1f_candidates/s output=%s",
            static_cast<long long>(input.seed),
            static_cast<unsigned long long>(count),
            static_cast<unsigned long long>(kept.size()),
            count == 0 ? 0.0 : double(kept.size()) / double(count),
            maxCornerThreshold, bilinearThreshold, fp32Margin,
            gpuMilliseconds, seconds,
            count == 0 ? 0.0 : double(count) / seconds,
            outputPath.c_str());
    for (size_t h = 0; h < sizeof(HISTOGRAM) / sizeof(HISTOGRAM[0]); ++h) {
        std::fprintf(stderr, " max4_ge_%.4g=%llu", HISTOGRAM[h],
                static_cast<unsigned long long>(histogram[h]));
    }
    std::fprintf(stderr, "\n");
    return H52Base3dSummary{
        count, uint64_t(kept.size()), gpuMilliseconds, seconds
    };
}

struct H52Base3dBatchJob {
    std::string inputPath;
    std::string outputPath;
};

std::vector<H52Base3dBatchJob> readH52Base3dManifest(
        const std::string& manifestPath) {
    std::ifstream file;
    std::istream* input = &std::cin;
    if (manifestPath != "-") {
        file.open(manifestPath);
        if (!file) {
            std::fprintf(stderr, "failed reading H52 base3d manifest %s\n",
                         manifestPath.c_str());
            std::exit(4);
        }
        input = &file;
    }
    std::vector<H52Base3dBatchJob> jobs;
    std::string line;
    uint64_t lineNumber = 0;
    while (std::getline(*input, line)) {
        ++lineNumber;
        line = trimWhitespace(line);
        if (line.empty() || line[0] == '#') continue;
        std::istringstream fields(line);
        H52Base3dBatchJob job;
        std::string extra;
        if (!(fields >> job.inputPath >> job.outputPath) || (fields >> extra)) {
            std::fprintf(stderr,
                    "invalid H52 base3d manifest row %llu in %s; expected <input.h52bin> <output.h52bin|->\n",
                    static_cast<unsigned long long>(lineNumber),
                    manifestPath.c_str());
            std::exit(4);
        }
        jobs.push_back(std::move(job));
    }
    if (jobs.empty()) {
        std::fprintf(stderr, "H52 base3d manifest has no jobs: %s\n",
                     manifestPath.c_str());
        std::exit(4);
    }
    return jobs;
}

void runH52Base3dBatch(
        const std::string& manifestPath,
        double maxCornerThreshold,
        double bilinearThreshold,
        double fp32Margin) {
    const std::vector<H52Base3dBatchJob> jobs =
            readH52Base3dManifest(manifestPath);
    H52Base3dWorkspace workspace;
    const auto started = std::chrono::steady_clock::now();
    uint64_t totalInput = 0;
    uint64_t totalKept = 0;
    double totalGpuMilliseconds = 0.0;
    for (const H52Base3dBatchJob& job : jobs) {
        H52Base3dSummary result = runH52Base3dGateWithWorkspace(
                workspace, job.inputPath, job.outputPath,
                maxCornerThreshold, bilinearThreshold, fp32Margin);
        totalInput += result.input;
        totalKept += result.kept;
        totalGpuMilliseconds += result.gpuMilliseconds;
    }
    const double seconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started).count();
    std::fprintf(stderr,
            "h52Base3dBatch jobs=%llu input=%llu kept=%llu "
            "keepFraction=%.9f gpu_ms=%.3f wall_s=%.6f "
            "rate=%.1f_candidates/s manifest=%s\n",
            static_cast<unsigned long long>(jobs.size()),
            static_cast<unsigned long long>(totalInput),
            static_cast<unsigned long long>(totalKept),
            totalInput == 0 ? 0.0 : double(totalKept) / double(totalInput),
            totalGpuMilliseconds, seconds,
            totalInput == 0 ? 0.0 : double(totalInput) / seconds,
            manifestPath.c_str());
}

void runH52Base3dProbe(int64_t seed, int32_t x, int32_t z) {
    const TerrainState state = initializeTerrainState(seed);
    const int32_t x0 = floorMultiple4(x);
    const int32_t z0 = floorMultiple4(z);
    const double v00 = oldBlendedNoise(state, x0, 248, z0);
    const double v10 = oldBlendedNoise(state, x0 + 4, 248, z0);
    const double v01 = oldBlendedNoise(state, x0, 248, z0 + 4);
    const double v11 = oldBlendedNoise(state, x0 + 4, 248, z0 + 4);
    const double fx = double(x - x0) / 4.0;
    const double fz = double(z - z0) / 4.0;
    const double bilinear = lerp(fz, lerp(fx, v00, v10),
                                 lerp(fx, v01, v11));
    const double maximum = std::max(std::max(v00, v10),
                                    std::max(v01, v11));
    std::printf(
            "h52Base3dProbe seed=%lld feature=(%d,%d) corner=(%d,%d) "
            "v00=%.15f v10=%.15f v01=%.15f v11=%.15f "
            "max4=%.15f bilinear=%.15f\n",
            static_cast<long long>(seed), x, z, x0, z0,
            v00, v10, v01, v11, maximum, bilinear);
}

void runH52Base3dProbeBatch(const std::string& inputPath) {
    std::ifstream file;
    std::istream* input = &std::cin;
    if (inputPath != "-") {
        file.open(inputPath);
        if (!file) {
            std::fprintf(stderr, "failed reading H52 base3d probe input %s\n",
                         inputPath.c_str());
            std::exit(4);
        }
        input = &file;
    }
    std::printf("seed,feature_x,feature_z,v00,v10,v01,v11,max4,bilinear,label\n");
    std::string line;
    uint64_t lineNumber = 0;
    while (std::getline(*input, line)) {
        ++lineNumber;
        line = trimWhitespace(line);
        if (line.empty() || line[0] == '#') continue;
        std::istringstream fields(line);
        std::string seedText;
        long long xValue = 0;
        long long zValue = 0;
        std::string label;
        std::string extra;
        if (!(fields >> seedText >> xValue >> zValue >> label)
                || (fields >> extra)) {
            std::fprintf(stderr,
                    "invalid H52 probe row %llu in %s; expected "
                    "<seed> <featureX> <featureZ> <label-without-spaces>\n",
                    static_cast<unsigned long long>(lineNumber),
                    inputPath.c_str());
            std::exit(4);
        }
        char* end = nullptr;
        const long long seedValue = std::strtoll(seedText.c_str(), &end, 0);
        if (!end || *end != '\0'
                || xValue < std::numeric_limits<int32_t>::min()
                || xValue > std::numeric_limits<int32_t>::max()
                || zValue < std::numeric_limits<int32_t>::min()
                || zValue > std::numeric_limits<int32_t>::max()
                || label.find(',') != std::string::npos) {
            std::fprintf(stderr, "invalid H52 probe values on row %llu in %s\n",
                    static_cast<unsigned long long>(lineNumber),
                    inputPath.c_str());
            std::exit(4);
        }
        const int64_t seed = int64_t(seedValue);
        const int32_t x = int32_t(xValue);
        const int32_t z = int32_t(zValue);
        const TerrainState state = initializeTerrainState(seed);
        const int32_t x0 = floorMultiple4(x);
        const int32_t z0 = floorMultiple4(z);
        const double v00 = oldBlendedNoise(state, x0, 248, z0);
        const double v10 = oldBlendedNoise(state, x0 + 4, 248, z0);
        const double v01 = oldBlendedNoise(state, x0, 248, z0 + 4);
        const double v11 = oldBlendedNoise(state, x0 + 4, 248, z0 + 4);
        const double fx = double(x - x0) / 4.0;
        const double fz = double(z - z0) / 4.0;
        const double bilinear = lerp(fz, lerp(fx, v00, v10),
                                     lerp(fx, v01, v11));
        const double maximum = std::max(std::max(v00, v10),
                                        std::max(v01, v11));
        std::printf("%lld,%d,%d,%.15f,%.15f,%.15f,%.15f,%.15f,%.15f,%s\n",
                static_cast<long long>(seed), x, z, v00, v10, v01, v11,
                maximum, bilinear, label.c_str());
    }
}

std::vector<TileRefineBatchJob> readTileRefineManifest(
        const std::string& manifestPath) {
    std::ifstream input(manifestPath);
    if (!input) {
        std::fprintf(stderr, "failed reading manifest %s\n",
                     manifestPath.c_str());
        std::exit(4);
    }
    std::vector<TileRefineBatchJob> jobs;
    std::string line;
    uint64_t lineNumber = 0;
    while (std::getline(input, line)) {
        ++lineNumber;
        line = trimWhitespace(line);
        if (line.empty() || line[0] == '#') continue;
        std::istringstream parser(line);
        std::string seedText;
        parser >> seedText;
        std::string outputPath;
        std::getline(parser, outputPath);
        outputPath = trimWhitespace(outputPath);
        char* end = nullptr;
        const long long parsedSeed = std::strtoll(seedText.c_str(), &end, 0);
        if (!end || *end != '\0') {
            std::fprintf(stderr,
                    "invalid seed in manifest %s at line %llu: %s\n",
                    manifestPath.c_str(),
                    static_cast<unsigned long long>(lineNumber),
                    seedText.c_str());
            std::exit(2);
        }
        if (outputPath == "-") outputPath.clear();
        jobs.push_back(TileRefineBatchJob{
                int64_t(parsedSeed), std::move(outputPath)});
    }
    if (!input.eof()) {
        std::fprintf(stderr, "failed while reading manifest %s\n",
                     manifestPath.c_str());
        std::exit(4);
    }
    if (jobs.empty()) {
        std::fprintf(stderr, "manifest contains no jobs: %s\n",
                     manifestPath.c_str());
        std::exit(2);
    }
    return jobs;
}

void runTileRefineBatch(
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
        runTileRefineWithWorkspace(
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

std::vector<Candidate> readMotherCandidates(const std::string& path) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    if (!input) {
        std::fprintf(stderr, "failed reading candidate input %s\n",
                     path.c_str());
        std::exit(4);
    }
    const std::streamoff bytes = input.tellg();
    if (bytes < 0 || bytes % std::streamoff(sizeof(Candidate)) != 0) {
        std::fprintf(stderr,
                "candidate input is not a multiple of 24 bytes: %s\n",
                path.c_str());
        std::exit(4);
    }
    input.seekg(0);
    std::vector<Candidate> result(
            size_t(bytes / std::streamoff(sizeof(Candidate))));
    if (!result.empty()) {
        input.read(reinterpret_cast<char*>(result.data()), bytes);
        if (!input) {
            std::fprintf(stderr, "failed reading candidate records: %s\n",
                         path.c_str());
            std::exit(4);
        }
    }
    return result;
}

int32_t profileFloorDiv(int32_t value, int32_t divisor) {
    int32_t quotient = value / divisor;
    if (value % divisor < 0) --quotient;
    return quotient;
}

uint64_t profileCoordinateKey(int32_t x, int32_t z) {
    return (uint64_t(uint32_t(x)) << 32) | uint32_t(z);
}

// This intentionally matches base3d_tile_h52_expander's greedy Chebyshev
// suppression, including ordering and bucket geometry.  The profile row's
// mother_x/mother_z can therefore be joined directly to H52CAND1 records.
std::vector<Candidate> profileLocalMaxima(
        const std::vector<Candidate>& input,
        int32_t radius,
        uint64_t maximum) {
    std::vector<Candidate> sorted = input;
    std::sort(sorted.begin(), sorted.end(), [](const Candidate& a,
                                               const Candidate& b) {
        if (a.base3d != b.base3d) return a.base3d > b.base3d;
        if (a.x != b.x) return a.x < b.x;
        if (a.z != b.z) return a.z < b.z;
        return a.linearIndex < b.linearIndex;
    });
    const int32_t bucketSize = std::max<int32_t>(1, radius + 1);
    std::unordered_map<uint64_t, std::vector<size_t>> buckets;
    std::vector<Candidate> kept;
    kept.reserve(sorted.size());
    for (const Candidate& candidate : sorted) {
        const int32_t bx = profileFloorDiv(candidate.x, bucketSize);
        const int32_t bz = profileFloorDiv(candidate.z, bucketSize);
        bool suppressed = false;
        for (int32_t dz = -1; dz <= 1 && !suppressed; ++dz) {
            for (int32_t dx = -1; dx <= 1 && !suppressed; ++dx) {
                const auto found = buckets.find(
                        profileCoordinateKey(bx + dx, bz + dz));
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
        buckets[profileCoordinateKey(bx, bz)].push_back(keptIndex);
        if (maximum != 0 && kept.size() >= maximum) break;
    }
    return kept;
}

struct ContourMetrics {
    uint32_t totalPoints = 0;
    uint32_t componentPoints = 0;
    double totalArea = 0.0;
    double componentArea = 0.0;
    double equivalentRadius = 0.0;
    int32_t spanX = 0;
    int32_t spanZ = 0;
    bool touchesEdge = false;
};

ContourMetrics measureContour(
        const float* values,
        uint32_t side,
        int32_t step,
        float threshold) {
    ContourMetrics result;
    const uint32_t points = side * side;
    for (uint32_t index = 0; index < points; ++index) {
        result.totalPoints += values[index] >= threshold;
    }
    const double cellArea = double(step) * step;
    result.totalArea = result.totalPoints * cellArea;

    const uint32_t center = (side / 2) * side + side / 2;
    if (values[center] < threshold) return result;
    std::vector<uint8_t> seen(points, uint8_t(0));
    std::vector<uint32_t> pending;
    pending.reserve(points);
    seen[center] = 1;
    pending.push_back(center);
    uint32_t minX = side;
    uint32_t minZ = side;
    uint32_t maxX = 0;
    uint32_t maxZ = 0;
    while (!pending.empty()) {
        const uint32_t index = pending.back();
        pending.pop_back();
        const uint32_t x = index % side;
        const uint32_t z = index / side;
        ++result.componentPoints;
        minX = std::min(minX, x);
        minZ = std::min(minZ, z);
        maxX = std::max(maxX, x);
        maxZ = std::max(maxZ, z);
        result.touchesEdge |= x == 0 || z == 0
                || x + 1 == side || z + 1 == side;
        const uint32_t neighbours[4] = {
                index - (z != 0 ? side : 0),
                index + (z + 1 != side ? side : 0),
                index - (x != 0 ? 1 : 0),
                index + (x + 1 != side ? 1 : 0)};
        const bool valid[4] = {z != 0, z + 1 != side,
                               x != 0, x + 1 != side};
        for (int direction = 0; direction < 4; ++direction) {
            if (!valid[direction]) continue;
            const uint32_t next = neighbours[direction];
            if (!seen[next] && values[next] >= threshold) {
                seen[next] = 1;
                pending.push_back(next);
            }
        }
    }
    result.componentArea = result.componentPoints * cellArea;
    constexpr double PI = 3.14159265358979323846;
    result.equivalentRadius = std::sqrt(result.componentArea / PI);
    // Inclusive sample-cell spans: a one-sample component is step blocks
    // wide instead of spuriously reporting zero width.
    result.spanX = int32_t(maxX - minX + 1) * step;
    result.spanZ = int32_t(maxZ - minZ + 1) * step;
    return result;
}

struct MotherProfileWorkspace {
    TerrainState* deviceState = nullptr;
    Candidate* deviceMothers = nullptr;
    float* deviceValues = nullptr;
    uint64_t motherCapacity = 0;
    uint64_t valueCapacity = 0;

    MotherProfileWorkspace() {
        checkCuda(cudaMalloc(&deviceState, sizeof(TerrainState)),
                  "cudaMalloc profile state");
    }
    ~MotherProfileWorkspace() {
        if (deviceValues) cudaFree(deviceValues);
        if (deviceMothers) cudaFree(deviceMothers);
        if (deviceState) cudaFree(deviceState);
    }
    MotherProfileWorkspace(const MotherProfileWorkspace&) = delete;
    MotherProfileWorkspace& operator=(const MotherProfileWorkspace&) = delete;

    void ensure(uint64_t mothers, uint64_t values) {
        if (mothers > motherCapacity) {
            if (deviceMothers) checkCuda(cudaFree(deviceMothers),
                                         "cudaFree profile mothers");
            checkCuda(cudaMalloc(&deviceMothers,
                                 size_t(mothers) * sizeof(Candidate)),
                      "cudaMalloc profile mothers");
            motherCapacity = mothers;
        }
        if (values > valueCapacity) {
            if (deviceValues) checkCuda(cudaFree(deviceValues),
                                        "cudaFree profile values");
            checkCuda(cudaMalloc(&deviceValues,
                                 size_t(values) * sizeof(float)),
                      "cudaMalloc profile values");
            valueCapacity = values;
        }
    }
};

void writeContour(FILE* output, const ContourMetrics& contour) {
    std::fprintf(output, ",%.0f,%.0f,%.6f,%d,%d,%d",
            contour.totalArea, contour.componentArea,
            contour.equivalentRadius, contour.spanX, contour.spanZ,
            contour.touchesEdge ? 1 : 0);
}

void runMotherProfileWithWorkspace(
        MotherProfileWorkspace& workspace,
        int64_t seed,
        const std::string& inputPath,
        const std::string& outputPath,
        int32_t clusterRadius,
        uint64_t maximumMothers,
        int32_t profileRadius,
        int32_t profileStep) {
    const auto started = std::chrono::steady_clock::now();
    const std::vector<Candidate> input = readMotherCandidates(inputPath);
    const std::vector<Candidate> mothers = profileLocalMaxima(
            input, clusterRadius, maximumMothers);
    const uint32_t side = uint32_t(
            2 * int64_t(profileRadius) / profileStep + 1);
    const uint64_t pointsPerMother = uint64_t(side) * side;
    constexpr uint32_t MOTHER_BATCH = 256;
    workspace.ensure(MOTHER_BATCH, uint64_t(MOTHER_BATCH) * pointsPerMother);
    const TerrainState hostState = initializeTerrainState(seed);
    checkCuda(cudaMemcpy(workspace.deviceState, &hostState, sizeof(hostState),
                         cudaMemcpyHostToDevice), "copy profile state");

    FILE* output = stdout;
    if (!outputPath.empty() && outputPath != "-") {
        output = std::fopen(outputPath.c_str(), "wb");
        if (!output) {
            std::fprintf(stderr, "failed opening profile output %s\n",
                         outputPath.c_str());
            std::exit(4);
        }
    }
    std::fprintf(output,
            "seed,mother_rank,mother_x,mother_z,mother_base3d,"
            "sampled_center,grid_max,grid_max_dx,grid_max_dz,"
            "gradient,gx,gz,laplacian,dxx,dzz,dxz,"
            "hessian_high,hessian_low,"
            "t100_total_area,t100_component_area,t100_equiv_radius,"
            "t100_span_x,t100_span_z,t100_touches_edge,"
            "t105_total_area,t105_component_area,t105_equiv_radius,"
            "t105_span_x,t105_span_z,t105_touches_edge,"
            "t110_total_area,t110_component_area,t110_equiv_radius,"
            "t110_span_x,t110_span_z,t110_touches_edge\n");

    std::vector<float> hostValues(
            size_t(MOTHER_BATCH) * size_t(pointsPerMother));
    for (size_t offset = 0; offset < mothers.size();
            offset += MOTHER_BATCH) {
        const uint32_t count = uint32_t(std::min<size_t>(
                MOTHER_BATCH, mothers.size() - offset));
        const uint64_t valueCount = uint64_t(count) * pointsPerMother;
        checkCuda(cudaMemcpy(workspace.deviceMothers, mothers.data() + offset,
                             size_t(count) * sizeof(Candidate),
                             cudaMemcpyHostToDevice), "copy profile mothers");
        const uint64_t blocks = (valueCount + THREADS - 1) / THREADS;
        if (blocks > uint64_t(std::numeric_limits<unsigned>::max())) {
            std::fprintf(stderr, "mother profile launch is too large\n");
            std::exit(2);
        }
        sampleMotherProfileKernel<<<unsigned(blocks), THREADS>>>(
                workspace.deviceState, workspace.deviceMothers, count,
                profileRadius, profileStep, side, workspace.deviceValues);
        checkCuda(cudaGetLastError(), "mother profile launch");
        checkCuda(cudaMemcpy(hostValues.data(), workspace.deviceValues,
                             size_t(valueCount) * sizeof(float),
                             cudaMemcpyDeviceToHost), "copy profile values");

        for (uint32_t localMother = 0; localMother < count; ++localMother) {
            const Candidate& mother = mothers[offset + localMother];
            const float* values = hostValues.data()
                    + uint64_t(localMother) * pointsPerMother;
            const uint32_t centreAxis = side / 2;
            const uint32_t centre = centreAxis * side + centreAxis;
            const float centreValue = values[centre];
            float gridMaximum = values[0];
            uint32_t maximumIndex = 0;
            for (uint32_t index = 1; index < pointsPerMother; ++index) {
                if (values[index] > gridMaximum) {
                    gridMaximum = values[index];
                    maximumIndex = index;
                }
            }
            const int32_t maximumDx =
                    (int32_t(maximumIndex % side) - int32_t(centreAxis))
                    * profileStep;
            const int32_t maximumDz =
                    (int32_t(maximumIndex / side) - int32_t(centreAxis))
                    * profileStep;
            const double inverseTwoStep = 1.0 / (2.0 * profileStep);
            const double inverseStepSquared =
                    1.0 / (double(profileStep) * profileStep);
            const double gx = (values[centre + 1] - values[centre - 1])
                    * inverseTwoStep;
            const double gz = (values[centre + side]
                    - values[centre - side]) * inverseTwoStep;
            const double dxx = (values[centre + 1] - 2.0 * centreValue
                    + values[centre - 1]) * inverseStepSquared;
            const double dzz = (values[centre + side] - 2.0 * centreValue
                    + values[centre - side]) * inverseStepSquared;
            const double dxz = (values[centre + side + 1]
                    - values[centre + side - 1]
                    - values[centre - side + 1]
                    + values[centre - side - 1])
                    / (4.0 * profileStep * profileStep);
            const double trace = dxx + dzz;
            const double discriminant = std::sqrt(
                    (dxx - dzz) * (dxx - dzz) + 4.0 * dxz * dxz);
            const double hessianHigh = 0.5 * (trace + discriminant);
            const double hessianLow = 0.5 * (trace - discriminant);
            const ContourMetrics t100 = measureContour(
                    values, side, profileStep, 1.00f);
            const ContourMetrics t105 = measureContour(
                    values, side, profileStep, 1.05f);
            const ContourMetrics t110 = measureContour(
                    values, side, profileStep, 1.10f);

            std::fprintf(output,
                    "%lld,%llu,%d,%d,%.12f,%.9f,%.9f,%d,%d,"
                    "%.9g,%.9g,%.9g,%.9g,%.9g,%.9g,%.9g,%.9g,%.9g",
                    static_cast<long long>(seed),
                    static_cast<unsigned long long>(offset + localMother + 1),
                    mother.x, mother.z, mother.base3d,
                    double(centreValue), double(gridMaximum),
                    maximumDx, maximumDz, std::hypot(gx, gz), gx, gz,
                    trace, dxx, dzz, dxz, hessianHigh, hessianLow);
            writeContour(output, t100);
            writeContour(output, t105);
            writeContour(output, t110);
            std::fputc('\n', output);
        }
    }
    if (output != stdout) {
        if (std::fclose(output) != 0) {
            std::fprintf(stderr, "failed closing profile output %s\n",
                         outputPath.c_str());
            std::exit(4);
        }
    } else {
        std::fflush(stdout);
    }
    const double seconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started).count();
    std::fprintf(stderr,
            "motherProfile seed=%lld input=%llu retained=%llu "
            "clusterRadius=%d profileRadius=%d profileStep=%d "
            "pointsPerMother=%llu seconds=%.6f rate=%.1f_mothers/s "
            "output=%s\n",
            static_cast<long long>(seed),
            static_cast<unsigned long long>(input.size()),
            static_cast<unsigned long long>(mothers.size()), clusterRadius,
            profileRadius, profileStep,
            static_cast<unsigned long long>(pointsPerMother), seconds,
            mothers.empty() ? 0.0 : double(mothers.size()) / seconds,
            outputPath.c_str());
}

struct MotherProfileBatchJob {
    int64_t seed;
    std::string inputPath;
    std::string outputPath;
};

std::vector<MotherProfileBatchJob> readMotherProfileManifest(
        const std::string& manifestPath) {
    std::ifstream input(manifestPath);
    if (!input) {
        std::fprintf(stderr, "failed reading profile manifest %s\n",
                     manifestPath.c_str());
        std::exit(4);
    }
    std::vector<MotherProfileBatchJob> jobs;
    std::string line;
    uint64_t lineNumber = 0;
    while (std::getline(input, line)) {
        ++lineNumber;
        line = trimWhitespace(line);
        if (line.empty() || line[0] == '#') continue;
        std::istringstream parser(line);
        std::string seedText;
        MotherProfileBatchJob job{};
        parser >> seedText >> job.inputPath >> job.outputPath;
        std::string trailing;
        parser >> trailing;
        char* end = nullptr;
        const long long parsedSeed = std::strtoll(seedText.c_str(), &end, 0);
        if (!end || *end != '\0' || job.inputPath.empty()
                || job.outputPath.empty() || !trailing.empty()) {
            std::fprintf(stderr,
                    "profile manifest line %llu must be: "
                    "<seed> <input.bin> <output.csv>\n",
                    static_cast<unsigned long long>(lineNumber));
            std::exit(2);
        }
        job.seed = int64_t(parsedSeed);
        jobs.push_back(std::move(job));
    }
    if (jobs.empty()) {
        std::fprintf(stderr, "profile manifest contains no jobs: %s\n",
                     manifestPath.c_str());
        std::exit(2);
    }
    return jobs;
}

void runMotherProfileBatch(
        const std::string& manifestPath,
        int32_t clusterRadius,
        uint64_t maximumMothers,
        int32_t profileRadius,
        int32_t profileStep) {
    const std::vector<MotherProfileBatchJob> jobs =
            readMotherProfileManifest(manifestPath);
    MotherProfileWorkspace workspace;
    const auto started = std::chrono::steady_clock::now();
    for (const MotherProfileBatchJob& job : jobs) {
        runMotherProfileWithWorkspace(
                workspace, job.seed, job.inputPath, job.outputPath,
                clusterRadius, maximumMothers, profileRadius, profileStep);
    }
    const double seconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started).count();
    std::fprintf(stderr,
            "motherProfileBatch jobs=%llu seconds=%.6f averageMs=%.3f "
            "manifest=%s\n",
            static_cast<unsigned long long>(jobs.size()), seconds,
            1000.0 * seconds / jobs.size(), manifestPath.c_str());
}

} // namespace

int main(int argc, char** argv) {
    if (argc >= 2 && std::string(argv[1]) == "h52-base3d-probe-batch") {
        if (argc != 3) {
            std::fprintf(stderr,
                    "usage: h52-base3d-probe-batch <input.txt|->\n"
                    "rows: <seed> <featureX> <featureZ> "
                    "<label-without-spaces>\n");
            return 2;
        }
        runH52Base3dProbeBatch(argv[2]);
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "h52-base3d-probe") {
        if (argc != 5) {
            std::fprintf(stderr,
                    "usage: h52-base3d-probe <seed> <featureX> <featureZ>\n");
            return 2;
        }
        runH52Base3dProbe(parseSigned(argv[2]),
                          int32_t(parseSigned(argv[3])),
                          int32_t(parseSigned(argv[4])));
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "h52-base3d-gate") {
        if (argc < 4 || argc > 7) {
            std::fprintf(stderr,
                    "usage: h52-base3d-gate <input.h52bin> <output.h52bin|-> "
                    "[maxCornerThreshold=1.0] [bilinearThreshold=-100] "
                    "[fp32Margin=1e-5]\n");
            return 2;
        }
        const double maxCornerThreshold = argc > 4
                ? std::strtod(argv[4], nullptr) : 1.0;
        const double bilinearThreshold = argc > 5
                ? std::strtod(argv[5], nullptr) : -100.0;
        const double fp32Margin = argc > 6
                ? std::strtod(argv[6], nullptr) : 1.0e-5;
        if (!std::isfinite(maxCornerThreshold)
                || !std::isfinite(bilinearThreshold)
                || !std::isfinite(fp32Margin) || fp32Margin < 0.0) {
            std::fprintf(stderr, "H52 base3d thresholds must be finite; margin must be nonnegative\n");
            return 2;
        }
        H52Base3dWorkspace workspace;
        runH52Base3dGateWithWorkspace(
                workspace, argv[2], argv[3], maxCornerThreshold,
                bilinearThreshold, fp32Margin);
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "h52-base3d-gate-batch") {
        if (argc < 3 || argc > 6) {
            std::fprintf(stderr,
                    "usage: h52-base3d-gate-batch <manifest.txt> "
                    "[maxCornerThreshold=1.0] [bilinearThreshold=-100] "
                    "[fp32Margin=1e-5]\n"
                    "manifest (or stdin when path is -): "
                    "<input.h52bin> <output.h52bin|->\n");
            return 2;
        }
        const double maxCornerThreshold = argc > 3
                ? std::strtod(argv[3], nullptr) : 1.0;
        const double bilinearThreshold = argc > 4
                ? std::strtod(argv[4], nullptr) : -100.0;
        const double fp32Margin = argc > 5
                ? std::strtod(argv[5], nullptr) : 1.0e-5;
        if (!std::isfinite(maxCornerThreshold)
                || !std::isfinite(bilinearThreshold)
                || !std::isfinite(fp32Margin) || fp32Margin < 0.0) {
            std::fprintf(stderr, "H52 base3d thresholds must be finite; margin must be nonnegative\n");
            return 2;
        }
        runH52Base3dBatch(argv[2], maxCornerThreshold,
                          bilinearThreshold, fp32Margin);
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "probe") {
        if (argc != 5) {
            std::fprintf(stderr, "usage: probe <seed> <x> <z>\n");
            return 2;
        }
        runProbe(parseSigned(argv[2]), int32_t(parseSigned(argv[3])),
                 int32_t(parseSigned(argv[4])));
        return 0;
    }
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
        const std::string output = argc > 6
                ? argv[6] : std::string();
        if (step <= 0 || capacity == 0) {
            std::fprintf(stderr, "step and capacity must be positive\n");
            return 2;
        }
        runTileScan(seed, step, threshold, capacity, output);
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
        runSeedPropensity(
                startSeed, count, uint32_t(pointsRaw), uint32_t(n08Raw),
                maximumSelected, output, uint32_t(seedBatchRaw));
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "mother-profile") {
        if (argc < 5 || argc > 9) {
            std::fprintf(stderr,
                    "usage: mother-profile <seed> <refine.bin> "
                    "<output.csv|-> [clusterRadius=32] "
                    "[maxMothers=0] [profileRadius=96] "
                    "[profileStep=4]\n");
            return 2;
        }
        const int64_t seed = parseSigned(argv[2]);
        const std::string input = argv[3];
        const std::string output = argv[4];
        const int32_t clusterRadius = argc > 5
                ? int32_t(parseSigned(argv[5])) : 32;
        const uint64_t maximumMothers = argc > 6
                ? parseUnsigned(argv[6]) : 0;
        const int32_t profileRadius = argc > 7
                ? int32_t(parseSigned(argv[7])) : 96;
        const int32_t profileStep = argc > 8
                ? int32_t(parseSigned(argv[8])) : 4;
        if (clusterRadius < 0 || profileRadius < profileStep
                || profileStep <= 0 || profileRadius % profileStep != 0) {
            std::fprintf(stderr,
                    "clusterRadius must be nonnegative; profileRadius must "
                    "be at least one positive step and divisible by it\n");
            return 2;
        }
        MotherProfileWorkspace workspace;
        runMotherProfileWithWorkspace(
                workspace, seed, input, output, clusterRadius,
                maximumMothers, profileRadius, profileStep);
        return 0;
    }
    if (argc >= 2 && std::string(argv[1]) == "mother-profile-batch") {
        if (argc < 3 || argc > 7) {
            std::fprintf(stderr,
                    "usage: mother-profile-batch <manifest.txt> "
                    "[clusterRadius=32] [maxMothers=0] "
                    "[profileRadius=96] [profileStep=4]\n"
                    "manifest: <seed> <refine.bin> <output.csv>\n");
            return 2;
        }
        const std::string manifest = argv[2];
        const int32_t clusterRadius = argc > 3
                ? int32_t(parseSigned(argv[3])) : 32;
        const uint64_t maximumMothers = argc > 4
                ? parseUnsigned(argv[4]) : 0;
        const int32_t profileRadius = argc > 5
                ? int32_t(parseSigned(argv[5])) : 96;
        const int32_t profileStep = argc > 6
                ? int32_t(parseSigned(argv[6])) : 4;
        if (clusterRadius < 0 || profileRadius < profileStep
                || profileStep <= 0 || profileRadius % profileStep != 0) {
            std::fprintf(stderr,
                    "clusterRadius must be nonnegative; profileRadius must "
                    "be at least one positive step and divisible by it\n");
            return 2;
        }
        runMotherProfileBatch(
                manifest, clusterRadius, maximumMothers,
                profileRadius, profileStep);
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
        const std::string output = argc > 10
                ? argv[10] : std::string();
        if (coarseStep <= 0 || refineStep <= 0 || radius < 0 ||
                radius % refineStep != 0 || coarseCapacity == 0) {
            std::fprintf(stderr,
                    "steps and capacity must be positive; radius must be "
                    "nonnegative and divisible by refineStep\n");
            return 2;
        }
        runTileRefine(seed, coarseStep, coarseThreshold, radius,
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
        if (coarseStep <= 0 || refineStep <= 0 || radius < 0 ||
                radius % refineStep != 0 || coarseCapacity == 0) {
            std::fprintf(stderr,
                    "steps and capacity must be positive; radius must be "
                    "nonnegative and divisible by refineStep\n");
            return 2;
        }
        runTileRefineBatch(
                manifest, coarseStep, coarseThreshold, radius, refineStep,
                strictThreshold, topK, coarseCapacity);
        return 0;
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
    runScan(seed, step, start, count, threshold, capacity, output);
    return 0;
}

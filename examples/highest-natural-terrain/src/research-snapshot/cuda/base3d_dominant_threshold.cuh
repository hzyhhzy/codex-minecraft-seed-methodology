#pragma once

// This header is included only after base3d_grid_scan.cu has supplied Perlin,
// TerrainState, perlinSampleFast, and maintainPrecision in the same
// translation unit.  It implements the strict Y248 threshold-aware evaluator
// shared by the standalone production candidate.

namespace dominant_threshold {

constexpr float REJECTED = -3.402823466e+38F;
constexpr double COMPONENT_BOUND = 2.01;
constexpr int DOMINANT_OCTAVES = 4;
constexpr double FP_ENVELOPE_MARGIN = 2.0e-5;
constexpr double NORMALIZER = 65536.0;
constexpr double REMAINING_RAW_WEIGHT_STAGE4 = 4095.0;

__device__ __forceinline__ float sampleLimitRaw(
        const Perlin& noise,
        int64_t cellX, int64_t cellY, int64_t cellZ,
        int index) {
    constexpr double SCALE = 684.412;
    const double octaveScale = ldexp(1.0, index - 15);
    const double sx = maintainPrecision(
            double(cellX) * SCALE * octaveScale);
    const double sy = maintainPrecision(
            double(cellY) * SCALE * octaveScale);
    const double sz = maintainPrecision(
            double(cellZ) * SCALE * octaveScale);
    const double ys = SCALE * octaveScale;
    const double ym = double(cellY) * SCALE * octaveScale;
    return perlinSampleFast(noise, sx, sy, sz, ys, ym)
            / float(octaveScale);
}

// Returns false only when oldBlendedNoiseFast cannot exceed threshold.  On a
// true return, *output is the unchanged evaluator's bit-identical FP32 value;
// the caller must still compare that value with threshold.
//
// noinline is deliberate. Inlining into seedPropensity made ptxas allocate
// 138 registers/thread on sm_89; the device call needs 72 in that kernel and
// has no spills.
__device__ __noinline__ bool evaluate(
        const TerrainState& state,
        int32_t blockX, int32_t blockY, int32_t blockZ,
        double threshold,
        float* output) {
    const int64_t cellX = int64_t(floor(double(blockX) / 4.0));
    const int64_t cellY = int64_t(floor(double(blockY) / 8.0));
    const int64_t cellZ = int64_t(floor(double(blockZ) / 4.0));

    float dominantLower[DOMINANT_OCTAVES];
    float dominantUpper[DOMINANT_OCTAVES];
    double partialLower = 0.0;
    double partialUpper = 0.0;
    #pragma unroll
    for (int index = 0; index < DOMINANT_OCTAVES; ++index) {
        const float lowerTerm = sampleLimitRaw(
                state.lower[index], cellX, cellY, cellZ, index);
        const float upperTerm = sampleLimitRaw(
                state.upper[index], cellX, cellY, cellZ, index);
        dominantLower[index] = lowerTerm;
        dominantUpper[index] = upperTerm;
        partialLower += double(lowerTerm);
        partialUpper += double(upperTerm);
    }

    const double stage4Allowance =
            COMPONENT_BOUND * REMAINING_RAW_WEIGHT_STAGE4 / NORMALIZER
            + FP_ENVELOPE_MARGIN;
    const double stage4Envelope = fmax(
            partialLower / NORMALIZER + stage4Allowance,
            partialUpper / NORMALIZER + stage4Allowance);
    if (stage4Envelope <= threshold) {
        *output = REJECTED;
        return false;
    }

    float lower = 0.0F;
    float upper = 0.0F;
    #pragma unroll
    for (int index = 15; index >= DOMINANT_OCTAVES; --index) {
        lower += sampleLimitRaw(
                state.lower[index], cellX, cellY, cellZ, index);
        upper += sampleLimitRaw(
                state.upper[index], cellX, cellY, cellZ, index);
    }
    #pragma unroll
    for (int index = DOMINANT_OCTAVES - 1; index >= 0; --index) {
        lower += dominantLower[index];
        upper += dominantUpper[index];
    }

    const double limitEnvelope = fmax(
            double(lower) / NORMALIZER,
            double(upper) / NORMALIZER) + FP_ENVELOPE_MARGIN;
    if (limitEnvelope <= threshold) {
        *output = REJECTED;
        return false;
    }

    constexpr double XZ_SCALE = 684.412;
    constexpr double Y_SCALE = 684.412;
    constexpr double XZ_MAIN_SCALE = XZ_SCALE / 80.0;
    constexpr double Y_MAIN_SCALE = Y_SCALE / 160.0;
    float interpolation = 0.0F;
    double octaveScale = 1.0;
    #pragma unroll
    for (int octave = 0; octave < 8; ++octave) {
        interpolation += perlinSampleFast(
                state.interpolation[7 - octave],
                maintainPrecision(
                        double(cellX) * XZ_MAIN_SCALE * octaveScale),
                maintainPrecision(
                        double(cellY) * Y_MAIN_SCALE * octaveScale),
                maintainPrecision(
                        double(cellZ) * XZ_MAIN_SCALE * octaveScale),
                Y_MAIN_SCALE * octaveScale,
                double(cellY) * Y_MAIN_SCALE * octaveScale)
                / float(octaveScale);
        octaveScale *= 0.5;
    }
    const float blend = (interpolation / 10.0F + 1.0F) * 0.5F;
    const bool upperOnly = blend >= 1.0F;
    const bool lowerOnly = blend <= 0.0F;
    const float effectiveLower = upperOnly ? 0.0F : lower;
    const float effectiveUpper = lowerOnly ? 0.0F : upper;
    const float clamped = blend < 0.0F ? 0.0F
            : (blend > 1.0F ? 1.0F : blend);
    *output = ((effectiveLower / 512.0F)
            + clamped * ((effectiveUpper - effectiveLower) / 512.0F))
            / 128.0F;
    return true;
}

}  // namespace dominant_threshold

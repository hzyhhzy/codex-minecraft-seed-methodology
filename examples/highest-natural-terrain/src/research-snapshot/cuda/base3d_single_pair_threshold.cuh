#pragma once

// Offline single-pair prototype. This header is included after
// base3d_grid_scan.cu has supplied Perlin, TerrainState, fade,
// perlinSampleFast, and maintainPrecision in the same translation unit.
//
// It adds a strict fixed-Y gate after TerrainState index 0 (min/max -15),
// reuses those two samples through the established stage-four gate, and then
// restores the unchanged FP32 accumulation order on survivors.

namespace single_pair_threshold {

constexpr float REJECTED = -3.402823466e+38F;
constexpr double COMPONENT_BOUND = 2.01;
constexpr int DOMINANT_OCTAVES = 4;
constexpr double FP_ENVELOPE_MARGIN = 2.0e-5;
constexpr double FIXED_Y_COMPONENT_MARGIN = 1.0e-4;
constexpr double NORMALIZER = 65536.0;
constexpr double REMAINING_RAW_WEIGHT_STAGE4 = 4095.0;

struct Stage1Remainder {
    double lower;
    double upper;
};

// Trilinear fade interpolation is a convex combination of eight gradient
// dots. The fade-weighted absolute X and Z distances are each <= 1/2. At the
// fixed density-cell Y, the vertical smear arguments and origin are known, so
// gY bounds the vertical distance exactly up to floating-point margin. The
// Minecraft gradients use only two axes, while this bound sums all three.
HD double fixedYPerlinBound(
        const Perlin& noise, double y, double yScale, double yMax) {
    const double py = y + noise.originY;
    const double sectionY = floor(py);
    const double localY0 = py - sectionY;
    double yOffset = 0.0;
    if (yScale != 0.0) {
        const double limited = yMax >= 0.0 && yMax < localY0
                ? yMax : localY0;
        yOffset = floor(limited / yScale + double(1.0e-7F)) * yScale;
    }
    const double localY = localY0 - yOffset;
    const double fy = fade(localY0);
    const double gY = (1.0 - fy) * fabs(localY)
            + fy * fabs(localY - 1.0);
    return 1.0 + gY + FIXED_Y_COMPONENT_MARGIN;
}

// This is deliberately evaluated once per TerrainState/seed, never once per
// coordinate. The candidate only calls its evaluator at block Y248, whose
// density cell is 31.
HD Stage1Remainder makeStage1Remainder(const TerrainState& state) {
    constexpr int64_t CELL_Y = 31;
    constexpr double SCALE = 684.412;
    Stage1Remainder result{0.0, 0.0};
    for (int index = 1; index < 16; ++index) {
        const double octaveScale = ldexp(1.0, index - 15);
        const double sy = maintainPrecision(
                double(CELL_Y) * SCALE * octaveScale);
        const double ys = SCALE * octaveScale;
        const double ym = double(CELL_Y) * SCALE * octaveScale;
        const double weight = ldexp(1.0, -index - 1);
        result.lower += weight * fixedYPerlinBound(
                state.lower[index], sy, ys, ym);
        result.upper += weight * fixedYPerlinBound(
                state.upper[index], sy, ys, ym);
    }
    return result;
}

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

// Returns false only when oldBlendedNoiseFast cannot exceed threshold. On a
// true return, output is bit-identical to the unchanged FP32 evaluator.
// noinline retains the proven candidate's propensity register strategy.
__device__ __noinline__ bool evaluate(
        const TerrainState& state,
        const Stage1Remainder& stage1Remainder,
        int32_t blockX, int32_t blockY, int32_t blockZ,
        double threshold,
        float* output) {
    const int64_t cellX = int64_t(floor(double(blockX) / 4.0));
    const int64_t cellY = int64_t(floor(double(blockY) / 8.0));
    const int64_t cellZ = int64_t(floor(double(blockZ) / 4.0));

    float dominantLower[DOMINANT_OCTAVES];
    float dominantUpper[DOMINANT_OCTAVES];

    const float lower0 = sampleLimitRaw(
            state.lower[0], cellX, cellY, cellZ, 0);
    const float upper0 = sampleLimitRaw(
            state.upper[0], cellX, cellY, cellZ, 0);
    dominantLower[0] = lower0;
    dominantUpper[0] = upper0;

    // sampleLimitRaw(index 0) / 65536 equals the 1/2-weighted sampler
    // contribution used by makeStage1Remainder.
    const double stage1Envelope = fmax(
            double(lower0) / NORMALIZER + stage1Remainder.lower,
            double(upper0) / NORMALIZER + stage1Remainder.upper)
            + FP_ENVELOPE_MARGIN;
    if (stage1Envelope <= threshold) {
        *output = REJECTED;
        return false;
    }

    double partialLower = double(lower0);
    double partialUpper = double(upper0);
    #pragma unroll
    for (int index = 1; index < DOMINANT_OCTAVES; ++index) {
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

    // Exactly the established candidate's FP32 order: weak terms 15..4,
    // followed by retained dominant terms 3..0. Index 0 is never recomputed.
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

}  // namespace single_pair_threshold

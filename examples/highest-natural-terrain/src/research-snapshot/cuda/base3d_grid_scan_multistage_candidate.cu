// Offline, configuration-driven multi-stage seed screener.
//
// Stage-plan example (fixed thresholds; no top-N):
//
//   phase octave=-15 model=builtin-progressive-n08ge20
//   phase octave=-14 model=builtin-progressive-n08ge20
//   sample total=25000 predicates=n08>=51
//   sample total=200000 predicates=n09>=50
//   sample total=1000000 predicates=n10>=20
//
// Phase and sample stages share one CandidateState and ping-pong it through
// GPU compaction buffers.  A sample stage evaluates only
// [previousSampleTotal,total), so all counters are cumulative prefixes of the
// same deterministic point sequence.  Backward liveness analysis stops
// updating a counter after its last predicate, and the output records the
// resulting per-counter prefix lengths explicitly.  The scheduler does not
// assume a fixed number of phase or sample stages.

#define BASE3D_PHASE_FIXED_NO_MAIN
#include "base3d_grid_scan_phase_fixed_candidate.cu"

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <filesystem>
#include <fstream>
#include <optional>
#include <sstream>

namespace multistage_candidate {

constexpr int MAX_PHASE_FEATURES = 16;
constexpr int PHASE_THREADS = 256;
#ifndef MULTISTAGE_SAMPLE_THREADS
#define MULTISTAGE_SAMPLE_THREADS 128
#endif
constexpr int SAMPLE_THREADS = MULTISTAGE_SAMPLE_THREADS;
static_assert(SAMPLE_THREADS >= 32 && SAMPLE_THREADS <= 256
              && (SAMPLE_THREADS & (SAMPLE_THREADS - 1)) == 0,
              "sample threads must be a power of two in [32,256]");
constexpr uint64_t DEFAULT_SAMPLE_LAUNCH_POINT_WORK = UINT64_C(50000000);

constexpr uint32_t METRIC_N08 = UINT32_C(1) << 0;
constexpr uint32_t METRIC_N09 = UINT32_C(1) << 1;
constexpr uint32_t METRIC_N10 = UINT32_C(1) << 2;
constexpr uint32_t METRIC_MAX = UINT32_C(1) << 3;
constexpr uint32_t METRIC_COUNTS = METRIC_N08 | METRIC_N09 | METRIC_N10;

struct CandidateState {
    int64_t seed;
    uint32_t n08;
    uint32_t n09;
    uint32_t n10;
    uint32_t sampleTotal;
    float maximum;
    uint8_t phaseBins[MAX_PHASE_FEATURES];
    uint8_t phaseFeatures;
    uint8_t padding[3];
};

static_assert(sizeof(CandidateState) == 48,
              "CandidateState layout changed unexpectedly");

struct DevicePredicates {
    uint32_t minN08;
    uint32_t minN09;
    uint32_t minN10;
    float minMaximum;
};

enum class StageKind { Phase, Sample };

struct PhaseModel {
    uint32_t features = 0;
    float intercept = 0.0F;
    float threshold = 0.0F;
    std::vector<float> weights;
    std::string identity;
};

struct Stage {
    StageKind kind{};
    int octave = 0;
    PhaseModel phase;
    uint32_t totalPoints = 0;
    DevicePredicates predicates{0, 0, 0,
            dominant_threshold::REJECTED};
    uint32_t predicateMask = 0;
    uint32_t liveCountMask = METRIC_COUNTS;
    double evaluationThreshold = 0.8;
    std::string source;
};

__device__ __constant__ float DEVICE_GENERIC_PHASE_WEIGHTS
        [MAX_PHASE_FEATURES][32];

std::string trim(std::string value) {
    const auto first = std::find_if_not(value.begin(), value.end(),
            [](unsigned char c) { return std::isspace(c) != 0; });
    const auto last = std::find_if_not(value.rbegin(), value.rend(),
            [](unsigned char c) { return std::isspace(c) != 0; }).base();
    if (first >= last) return {};
    return std::string(first, last);
}

uint32_t parseU32(const std::string& text, const char* what) {
    if (text.empty() || text[0] == '-') {
        throw std::runtime_error(std::string("invalid ") + what + ": " + text);
    }
    char* end = nullptr;
    errno = 0;
    const unsigned long long value = std::strtoull(text.c_str(), &end, 10);
    if (errno != 0 || !end || *end != '\0'
            || value > std::numeric_limits<uint32_t>::max()) {
        throw std::runtime_error(std::string("invalid ") + what + ": " + text);
    }
    return uint32_t(value);
}

int parseInt(const std::string& text, const char* what) {
    char* end = nullptr;
    errno = 0;
    const long value = std::strtol(text.c_str(), &end, 10);
    if (errno != 0 || !end || *end != '\0'
            || value < std::numeric_limits<int>::min()
            || value > std::numeric_limits<int>::max()) {
        throw std::runtime_error(std::string("invalid ") + what + ": " + text);
    }
    return int(value);
}

float parseFloat(const std::string& text, const char* what) {
    char* end = nullptr;
    errno = 0;
    const float value = std::strtof(text.c_str(), &end);
    if (errno != 0 || !end || *end != '\0' || !std::isfinite(value)) {
        throw std::runtime_error(std::string("invalid ") + what + ": " + text);
    }
    return value;
}

struct DecimalFraction {
    uint64_t numerator;
    uint64_t denominator;
};

DecimalFraction parseFraction(const std::string& text) {
    if (text.empty() || text[0] == '-' || text[0] == '+') {
        throw std::runtime_error("rate must be a decimal fraction in [0,1]");
    }
    const size_t dot = text.find('.');
    if (dot != std::string::npos && text.find('.', dot + 1) != std::string::npos) {
        throw std::runtime_error("invalid decimal rate: " + text);
    }
    std::string digits;
    uint64_t denominator = 1;
    for (size_t i = 0; i < text.size(); ++i) {
        if (text[i] == '.') continue;
        if (!std::isdigit(static_cast<unsigned char>(text[i]))) {
            throw std::runtime_error("invalid decimal rate: " + text);
        }
        digits.push_back(text[i]);
        if (dot != std::string::npos && i > dot) {
            if (denominator >= UINT64_C(1000000000)) {
                throw std::runtime_error(
                        "rate supports at most nine decimal places");
            }
            denominator *= 10;
        }
    }
    if (digits.empty()) throw std::runtime_error("empty decimal rate");
    char* end = nullptr;
    errno = 0;
    const unsigned long long numerator = std::strtoull(
            digits.c_str(), &end, 10);
    if (errno != 0 || !end || *end != '\0' || numerator > denominator) {
        throw std::runtime_error("rate must be in [0,1]: " + text);
    }
    return DecimalFraction{uint64_t(numerator), denominator};
}

uint32_t rateToCount(
        const std::string& rate, uint32_t total, bool strict) {
    const DecimalFraction value = parseFraction(rate);
    // denominator <= 1e9 and total is uint32, so this product is safely
    // below 2^64.  Avoid non-portable host __int128 under MSVC/nvcc.
    const uint64_t product = value.numerator * uint64_t(total);
    uint64_t minimum = 0;
    if (strict) {
        minimum = uint64_t(product / value.denominator) + 1;
    } else {
        minimum = uint64_t((product + value.denominator - 1)
                / value.denominator);
    }
    if (minimum > total) minimum = uint64_t(total) + 1;
    return uint32_t(minimum);
}

std::map<std::string, std::string> parseKeyValues(
        std::istringstream& input) {
    std::map<std::string, std::string> result;
    std::string token;
    while (input >> token) {
        const size_t equal = token.find('=');
        if (equal == std::string::npos || equal == 0
                || equal + 1 == token.size()) {
            throw std::runtime_error("expected key=value token: " + token);
        }
        const std::string key = token.substr(0, equal);
        if (!result.emplace(key, token.substr(equal + 1)).second) {
            throw std::runtime_error("duplicate stage key: " + key);
        }
    }
    return result;
}

template<size_t Rows>
PhaseModel builtinModel(
        const float (&weights)[Rows][32], float intercept, float threshold,
        const std::string& identity) {
    PhaseModel model;
    model.features = uint32_t(Rows);
    model.intercept = intercept;
    model.threshold = threshold;
    model.identity = identity;
    model.weights.reserve(Rows * 32);
    for (size_t feature = 0; feature < Rows; ++feature) {
        model.weights.insert(model.weights.end(), weights[feature],
                             weights[feature] + 32);
    }
    return model;
}

PhaseModel readExternalModel(const std::filesystem::path& path) {
    std::ifstream input(path);
    if (!input) throw std::runtime_error("failed opening phase model: "
                                         + path.string());
    std::string magic;
    uint32_t features = 0;
    float intercept = 0.0F;
    float threshold = 0.0F;
    if (!(input >> magic >> features >> intercept >> threshold)
            || magic != "phase-model-v1" || features == 0
            || features > MAX_PHASE_FEATURES
            || !std::isfinite(intercept) || !std::isfinite(threshold)) {
        throw std::runtime_error("invalid phase-model-v1 header: "
                                 + path.string());
    }
    PhaseModel model;
    model.features = features;
    model.intercept = intercept;
    model.threshold = threshold;
    model.identity = path.string();
    model.weights.resize(size_t(features) * 32);
    for (float& value : model.weights) {
        if (!(input >> value) || !std::isfinite(value)) {
            throw std::runtime_error("invalid phase model weights: "
                                     + path.string());
        }
    }
    std::string trailing;
    if (input >> trailing) {
        throw std::runtime_error("trailing phase model content: "
                                 + path.string());
    }
    return model;
}

PhaseModel resolvePhaseModel(
        const std::string& identity, int octave,
        const std::filesystem::path& planDirectory) {
    if (identity == "builtin-progressive-n08ge20") {
        if (octave == -15) {
            return builtinModel(progressive_phase_add32::kWeight15,
                    progressive_phase_add32::kIntercept15,
                    progressive_phase_add32::kThreshold15,
                    identity + ":-15");
        }
        if (octave == -14) {
            return builtinModel(progressive_phase_add32::kWeight14,
                    progressive_phase_add32::kIntercept14,
                    progressive_phase_add32::kThreshold14,
                    identity + ":-14");
        }
        if (octave == -13) {
            return builtinModel(progressive_phase_add32::kWeight13,
                    progressive_phase_add32::kIntercept13,
                    progressive_phase_add32::kThreshold13,
                    identity + ":-13");
        }
        throw std::runtime_error(
                "builtin-progressive-n08ge20 has no model for octave "
                + std::to_string(octave));
    }
    constexpr const char* prefix = "file:";
    if (identity.rfind(prefix, 0) == 0) {
        std::filesystem::path path = identity.substr(std::strlen(prefix));
        if (path.is_relative()) path = planDirectory / path;
        return readExternalModel(path.lexically_normal());
    }
    throw std::runtime_error("unknown phase model: " + identity);
}

void applyCountPredicate(
        const std::string& expression, const std::string& name,
        uint32_t total, uint32_t& destination) {
    if (expression.rfind(name + ">=", 0) == 0) {
        destination = std::max(destination, parseU32(
                expression.substr(name.size() + 2), "count predicate"));
        return;
    }
    if (expression.rfind(name + ">", 0) == 0) {
        const uint32_t value = parseU32(
                expression.substr(name.size() + 1), "count predicate");
        destination = std::max(destination,
                value == UINT32_MAX ? value : value + 1);
        return;
    }
    const std::string rateName = "r" + name.substr(1);
    if (expression.rfind(rateName + ">=", 0) == 0) {
        destination = std::max(destination, rateToCount(
                expression.substr(rateName.size() + 2), total, false));
        return;
    }
    if (expression.rfind(rateName + ">", 0) == 0) {
        destination = std::max(destination, rateToCount(
                expression.substr(rateName.size() + 1), total, true));
        return;
    }
}

DevicePredicates parsePredicates(
        const std::string& text, uint32_t total) {
    DevicePredicates result{0, 0, 0, dominant_threshold::REJECTED};
    if (text == "none") return result;
    size_t begin = 0;
    while (begin <= text.size()) {
        const size_t separator = text.find(';', begin);
        const std::string expression = text.substr(begin,
                separator == std::string::npos
                        ? std::string::npos : separator - begin);
        if (expression.empty()) throw std::runtime_error("empty predicate");
        const DevicePredicates before = result;
        applyCountPredicate(expression, "n08", total, result.minN08);
        applyCountPredicate(expression, "n09", total, result.minN09);
        applyCountPredicate(expression, "n10", total, result.minN10);
        if (expression.rfind("max>=", 0) == 0) {
            result.minMaximum = std::max(result.minMaximum,
                    parseFloat(expression.substr(5), "maximum predicate"));
        } else if (expression.rfind("max>", 0) == 0) {
            result.minMaximum = std::max(result.minMaximum,
                    std::nextafter(parseFloat(expression.substr(4),
                                                  "maximum predicate"),
                                   std::numeric_limits<float>::infinity()));
        } else if (before.minN08 == result.minN08
                && before.minN09 == result.minN09
                && before.minN10 == result.minN10) {
            throw std::runtime_error("unknown predicate: " + expression);
        }
        if (separator == std::string::npos) break;
        begin = separator + 1;
    }
    if (result.minN08 > total || result.minN09 > total
            || result.minN10 > total) {
        throw std::runtime_error("sample predicate exceeds total points");
    }
    return result;
}

std::vector<Stage> readPlan(const std::filesystem::path& path) {
    std::ifstream input(path);
    if (!input) throw std::runtime_error("failed opening stage plan: "
                                         + path.string());
    std::vector<Stage> stages;
    std::string raw;
    uint32_t previousSampleTotal = 0;
    uint32_t phaseFeatures = 0;
    unsigned lineNumber = 0;
    while (std::getline(input, raw)) {
        ++lineNumber;
        const size_t comment = raw.find('#');
        if (comment != std::string::npos) raw.resize(comment);
        raw = trim(raw);
        if (raw.empty()) continue;
        std::istringstream row(raw);
        std::string kind;
        row >> kind;
        const auto values = parseKeyValues(row);
        Stage stage;
        stage.source = raw;
        if (kind == "phase") {
            stage.kind = StageKind::Phase;
            if (values.count("octave") != 1 || values.count("model") != 1
                    || values.size() > 3) {
                throw std::runtime_error("invalid phase stage at line "
                                         + std::to_string(lineNumber));
            }
            stage.octave = parseInt(values.at("octave"), "phase octave");
            if (stage.octave > 0 || stage.octave < -15) {
                throw std::runtime_error("phase octave must lie in [-15,0]");
            }
            stage.phase = resolvePhaseModel(values.at("model"), stage.octave,
                                            path.parent_path());
            if (const auto found = values.find("threshold");
                    found != values.end()) {
                stage.phase.threshold = parseFloat(found->second,
                                                   "phase threshold");
            }
            phaseFeatures += 2;
            if (stage.phase.features != phaseFeatures) {
                throw std::runtime_error(
                        "phase model feature count does not match stage prefix");
            }
        } else if (kind == "sample") {
            stage.kind = StageKind::Sample;
            if (values.count("total") != 1
                    || values.count("predicates") != 1
                    || values.size() != 2) {
                throw std::runtime_error("invalid sample stage at line "
                                         + std::to_string(lineNumber));
            }
            stage.totalPoints = parseU32(values.at("total"), "sample total");
            if (stage.totalPoints <= previousSampleTotal) {
                throw std::runtime_error(
                        "sample totals must be strictly increasing");
            }
            stage.predicates = parsePredicates(values.at("predicates"),
                                               stage.totalPoints);
            if (stage.predicates.minN08 != 0) {
                stage.predicateMask |= METRIC_N08;
            }
            if (stage.predicates.minN09 != 0) {
                stage.predicateMask |= METRIC_N09;
            }
            if (stage.predicates.minN10 != 0) {
                stage.predicateMask |= METRIC_N10;
            }
            if (stage.predicates.minMaximum
                    != dominant_threshold::REJECTED) {
                stage.predicateMask |= METRIC_MAX;
            }
            previousSampleTotal = stage.totalPoints;
        } else {
            throw std::runtime_error("unknown stage kind at line "
                                     + std::to_string(lineNumber));
        }
        stages.push_back(std::move(stage));
    }
    if (stages.empty()) throw std::runtime_error("stage plan is empty");

    // A count is evaluated only through the last cumulative prefix that can
    // still affect a later predicate.  This is decision-equivalent to
    // evaluating all three nested tails forever, but lets later stages raise
    // the lossless dominant-octave threshold from 0.8 to 0.9 and then 1.0.
    // If the plan has an unconstrained final sample, retain the old behavior
    // and report all three counts through that final prefix.
    uint32_t needed = 0;
    float neededMaximum = std::numeric_limits<float>::infinity();
    for (auto iterator = stages.rbegin(); iterator != stages.rend();
         ++iterator) {
        if (iterator->kind != StageKind::Sample) continue;
        if (needed == 0 && iterator->predicateMask == 0) {
            needed = METRIC_COUNTS;
        }
        needed |= iterator->predicateMask;
        if ((iterator->predicateMask & METRIC_MAX) != 0) {
            neededMaximum = std::min(
                    neededMaximum, iterator->predicates.minMaximum);
        }
        iterator->liveCountMask = needed & METRIC_COUNTS;
        double threshold = std::numeric_limits<double>::infinity();
        if ((needed & METRIC_N08) != 0) threshold = double(0.8F);
        else if ((needed & METRIC_N09) != 0) threshold = double(0.9F);
        else if ((needed & METRIC_N10) != 0) threshold = double(1.0F);
        if ((needed & METRIC_MAX) != 0) {
            threshold = std::min(threshold, double(neededMaximum));
        }
        if (!std::isfinite(threshold)) {
            throw std::runtime_error(
                    "sample stage has no live statistic or predicate");
        }
        iterator->evaluationThreshold = threshold;
    }
    return stages;
}

__host__ __device__ __forceinline__ int64_t directedSeed(
        int64_t startSeed, uint64_t index, int direction) {
    return direction > 0
            ? int64_t(uint64_t(startSeed) + index)
            : startSeed - int64_t(index);
}

__global__ void initializeCandidatesKernel(
        int64_t startSeed, uint64_t count, int direction,
        CandidateState* output) {
    const uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
    if (index >= count) return;
    CandidateState value{};
    value.seed = directedSeed(startSeed, index, direction);
    value.maximum = dominant_threshold::REJECTED;
    output[index] = value;
}

template<typename Record>
__device__ __forceinline__ void warpCompact(
        bool pass, const Record& record, Record* output,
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

progressive_phase_stream::PairJumpMasks makePairMasks(int octave) {
    const int lowerOrdinal = -octave;
    const int upperOrdinal = lowerOrdinal + 16;
    progressive_phase_stream::PairJumpMasks result{};
    result.mask[0] = progressive_phase_stream::jumpPolynomial(
            lowerOrdinal * progressive_phase_stream::PERLIN_DRAWS + 1);
    result.mask[1] = progressive_phase_stream::jumpPolynomial(
            upperOrdinal * progressive_phase_stream::PERLIN_DRAWS + 1);
    return result;
}

__device__ __forceinline__ int phaseBinForOctave(
        progressive_phase_stream::U128 state, int octave) {
    const double originY = double(
            progressive_phase_stream::rngOutput(state) >> 11)
            * 0x1.0p-53 * 256.0;
    const double scale = ldexp(1.0, octave);
    const double shifted = originY + 31.0 * 684.412 * scale;
    const double phase = shifted - floor(shifted);
    int bin = int(phase * 32.0);
    if (bin < 0) bin = 0;
    if (bin > 31) bin = 31;
    return bin;
}

__global__ void phaseStageKernel(
        const CandidateState* input, uint64_t count,
        progressive_phase_stream::PairJumpMasks jumps,
        int octave, uint32_t newFeatureCount, float intercept,
        float threshold, CandidateState* output,
        unsigned long long* outputCount) {
    const uint64_t stride = uint64_t(gridDim.x) * blockDim.x;
    for (uint64_t index = uint64_t(blockIdx.x) * blockDim.x + threadIdx.x;
         index < count; index += stride) {
        CandidateState record = input[index];
        progressive_phase_stream::U128 states[2];
        progressive_phase_stream::jumpPair(
                progressive_phase_stream::deviceTerrainState(record.seed),
                jumps, states);
        record.phaseBins[newFeatureCount - 2] = uint8_t(
                phaseBinForOctave(states[0], octave));
        record.phaseBins[newFeatureCount - 1] = uint8_t(
                phaseBinForOctave(states[1], octave));
        record.phaseFeatures = uint8_t(newFeatureCount);
        float score = intercept;
        for (uint32_t feature = 0; feature < newFeatureCount; ++feature) {
            score += DEVICE_GENERIC_PHASE_WEIGHTS
                    [feature][record.phaseBins[feature]];
        }
        warpCompact(score >= threshold, record, output, outputCount);
    }
}

__device__ __forceinline__ bool passes(
        const CandidateState& value, DevicePredicates predicates) {
    return value.n08 >= predicates.minN08
            && value.n09 >= predicates.minN09
            && value.n10 >= predicates.minN10
            && value.maximum >= predicates.minMaximum;
}

template<uint32_t CountMask>
__global__ void sampleStageKernel(
        const CandidateState* input, uint64_t inputOffset,
        const int32_t* xs, const int32_t* zs,
        uint32_t previousTotal, uint32_t total,
        double evaluationThreshold,
        DevicePredicates predicates, CandidateState* output,
        unsigned long long* outputCount) {
    __shared__ TerrainState terrain;
    __shared__ CandidateState sharedRecord;
    constexpr uint32_t WARPS = (SAMPLE_THREADS + 31) / 32;
    __shared__ uint32_t reduce08[WARPS];
    __shared__ uint32_t reduce09[WARPS];
    __shared__ uint32_t reduce10[WARPS];
    __shared__ float reduceMaximum[WARPS];

    const uint32_t lane = threadIdx.x;
    if (lane == 0) {
        sharedRecord = input[inputOffset + uint64_t(blockIdx.x)];
        initializeTerrainStateInPlace(terrain, sharedRecord.seed);
    }
    __syncthreads();

    uint32_t n08 = 0;
    uint32_t n09 = 0;
    uint32_t n10 = 0;
    float maximum = dominant_threshold::REJECTED;
    for (uint32_t index = previousTotal + lane;
         index < total; index += blockDim.x) {
        float value = dominant_threshold::REJECTED;
        // The strict dominant bound is lossless at the lowest still-live tail
        // threshold.  A retained record also has an exact maximum: its
        // positive tail/max predicate guarantees that the true maximum lies
        // on the evaluator's exact path.
        dominant_threshold::evaluate(
                terrain, xs[index], 248, zs[index],
                evaluationThreshold, &value);
        if constexpr ((CountMask & METRIC_N08) != 0) {
            n08 += value > 0.8F;
        }
        if constexpr ((CountMask & METRIC_N09) != 0) {
            n09 += value > 0.9F;
        }
        if constexpr ((CountMask & METRIC_N10) != 0) {
            n10 += value > 1.0F;
        }
        maximum = fmaxf(maximum, value);
    }
    constexpr unsigned FULL_WARP = 0xffffffffU;
    #pragma unroll
    for (uint32_t offset = 16; offset != 0; offset >>= 1) {
        if constexpr ((CountMask & METRIC_N08) != 0) {
            n08 += __shfl_down_sync(FULL_WARP, n08, offset);
        }
        if constexpr ((CountMask & METRIC_N09) != 0) {
            n09 += __shfl_down_sync(FULL_WARP, n09, offset);
        }
        if constexpr ((CountMask & METRIC_N10) != 0) {
            n10 += __shfl_down_sync(FULL_WARP, n10, offset);
        }
        maximum = fmaxf(maximum,
                __shfl_down_sync(FULL_WARP, maximum, offset));
    }
    const uint32_t warp = lane >> 5;
    if ((lane & 31U) == 0) {
        if constexpr ((CountMask & METRIC_N08) != 0) reduce08[warp] = n08;
        if constexpr ((CountMask & METRIC_N09) != 0) reduce09[warp] = n09;
        if constexpr ((CountMask & METRIC_N10) != 0) reduce10[warp] = n10;
        reduceMaximum[warp] = maximum;
    }
    __syncthreads();
    if (lane < 32) {
        n08 = lane < WARPS && (CountMask & METRIC_N08) != 0
                ? reduce08[lane] : 0;
        n09 = lane < WARPS && (CountMask & METRIC_N09) != 0
                ? reduce09[lane] : 0;
        n10 = lane < WARPS && (CountMask & METRIC_N10) != 0
                ? reduce10[lane] : 0;
        maximum = lane < WARPS ? reduceMaximum[lane]
                               : dominant_threshold::REJECTED;
        #pragma unroll
        for (uint32_t offset = 16; offset != 0; offset >>= 1) {
            if constexpr ((CountMask & METRIC_N08) != 0) {
                n08 += __shfl_down_sync(FULL_WARP, n08, offset);
            }
            if constexpr ((CountMask & METRIC_N09) != 0) {
                n09 += __shfl_down_sync(FULL_WARP, n09, offset);
            }
            if constexpr ((CountMask & METRIC_N10) != 0) {
                n10 += __shfl_down_sync(FULL_WARP, n10, offset);
            }
            maximum = fmaxf(maximum,
                    __shfl_down_sync(FULL_WARP, maximum, offset));
        }
    }
    if (lane == 0) {
        CandidateState record = sharedRecord;
        if constexpr ((CountMask & METRIC_N08) != 0) record.n08 += n08;
        if constexpr ((CountMask & METRIC_N09) != 0) record.n09 += n09;
        if constexpr ((CountMask & METRIC_N10) != 0) record.n10 += n10;
        record.sampleTotal = total;
        record.maximum = fmaxf(record.maximum, maximum);
        if (passes(record, predicates)) {
            const unsigned long long slot = atomicAdd(outputCount, 1ULL);
            output[slot] = record;
        }
    }
}

void launchSampleStage(
        uint32_t countMask, uint32_t blocks,
        const CandidateState* input, uint64_t inputOffset,
        const int32_t* xs, const int32_t* zs,
        uint32_t previousTotal, uint32_t total,
        double evaluationThreshold, DevicePredicates predicates,
        CandidateState* output, unsigned long long* outputCount) {
#define LAUNCH_SAMPLE(MASK) \
    sampleStageKernel<MASK><<<blocks, SAMPLE_THREADS>>>( \
            input, inputOffset, xs, zs, previousTotal, total, \
            evaluationThreshold, predicates, output, outputCount)
    switch (countMask) {
        case 0: LAUNCH_SAMPLE(0); break;
        case METRIC_N08: LAUNCH_SAMPLE(METRIC_N08); break;
        case METRIC_N09: LAUNCH_SAMPLE(METRIC_N09); break;
        case METRIC_N08 | METRIC_N09:
            LAUNCH_SAMPLE(METRIC_N08 | METRIC_N09); break;
        case METRIC_N10: LAUNCH_SAMPLE(METRIC_N10); break;
        case METRIC_N08 | METRIC_N10:
            LAUNCH_SAMPLE(METRIC_N08 | METRIC_N10); break;
        case METRIC_N09 | METRIC_N10:
            LAUNCH_SAMPLE(METRIC_N09 | METRIC_N10); break;
        case METRIC_COUNTS: LAUNCH_SAMPLE(METRIC_COUNTS); break;
        default: throw std::runtime_error("invalid live count mask");
    }
#undef LAUNCH_SAMPLE
}

void writeResults(
        const std::string& path, const std::vector<CandidateState>& rows,
        int64_t startSeed, uint64_t rawCount, int direction,
        const std::array<uint32_t, 3>& countPoints) {
    FILE* output = std::fopen(path.c_str(), "wb");
    if (!output) throw std::runtime_error("failed opening output: " + path);
    std::fprintf(output,
            "raw_offset,seed,total_points,n08,n09,n10,max,phase_features,"
            "n08_points,n09_points,n10_points\n");
    std::unordered_set<int64_t> seen;
    seen.reserve(rows.size());
    for (const CandidateState& row : rows) {
        const uint64_t offset = direction > 0
                ? uint64_t(row.seed) - uint64_t(startSeed)
                : uint64_t(startSeed) - uint64_t(row.seed);
        if (offset >= rawCount || !seen.insert(row.seed).second
                || (countPoints[2] == countPoints[1]
                        && row.n10 > row.n09)
                || (countPoints[1] == countPoints[0]
                        && row.n09 > row.n08)
                || row.sampleTotal == 0
                || row.phaseFeatures > MAX_PHASE_FEATURES) {
            std::fclose(output);
            throw std::runtime_error("invalid final candidate state");
        }
        std::fprintf(output,
                "%llu,%lld,%u,%u,%u,%u,%.9f,%u,%u,%u,%u\n",
                static_cast<unsigned long long>(offset),
                static_cast<long long>(row.seed), row.sampleTotal,
                row.n08, row.n09, row.n10, double(row.maximum),
                unsigned(row.phaseFeatures), countPoints[0], countPoints[1],
                countPoints[2]);
    }
    if (std::fclose(output) != 0) {
        throw std::runtime_error("failed closing output: " + path);
    }
}

int run(
        int64_t startSeed, uint64_t count, int direction,
        const std::filesystem::path& planPath, const std::string& outputPath,
        uint64_t requestedLaunchPointWork) {
    progressive_phase_stream::validateRange(startSeed, count, direction);
    if (count > uint64_t(std::numeric_limits<uint32_t>::max())) {
        throw std::runtime_error("raw count exceeds current uint32 capacity");
    }
    const std::vector<Stage> stages = readPlan(planPath);
    const uint64_t launchPointWork = requestedLaunchPointWork == 0
            ? DEFAULT_SAMPLE_LAUNCH_POINT_WORK
            : requestedLaunchPointWork;
    uint32_t maxPoints = 0;
    for (const Stage& stage : stages) {
        if (stage.kind == StageKind::Sample) {
            maxPoints = std::max(maxPoints, stage.totalPoints);
        }
    }
    if (maxPoints == 0) {
        throw std::runtime_error("plan must contain at least one sample stage");
    }

    std::vector<int32_t> xs;
    std::vector<int32_t> zs;
    makePropensityPoints(maxPoints, xs, zs);
    int32_t* deviceX = nullptr;
    int32_t* deviceZ = nullptr;
    CandidateState* queueA = nullptr;
    CandidateState* queueB = nullptr;
    unsigned long long* deviceCount = nullptr;
    checkCuda(cudaMalloc(&deviceX, xs.size() * sizeof(int32_t)),
              "allocate multistage X");
    checkCuda(cudaMalloc(&deviceZ, zs.size() * sizeof(int32_t)),
              "allocate multistage Z");
    checkCuda(cudaMalloc(&queueA, count * sizeof(CandidateState)),
              "allocate multistage queue A");
    checkCuda(cudaMalloc(&queueB, count * sizeof(CandidateState)),
              "allocate multistage queue B");
    checkCuda(cudaMalloc(&deviceCount, sizeof(unsigned long long)),
              "allocate multistage count");
    checkCuda(cudaMemcpy(deviceX, xs.data(), xs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy multistage X");
    checkCuda(cudaMemcpy(deviceZ, zs.data(), zs.size() * sizeof(int32_t),
                         cudaMemcpyHostToDevice), "copy multistage Z");

    const uint64_t initBlocks = (count + PHASE_THREADS - 1) / PHASE_THREADS;
    initializeCandidatesKernel<<<uint32_t(initBlocks), PHASE_THREADS>>>(
            startSeed, count, direction, queueA);
    checkCuda(cudaGetLastError(), "launch candidate initialization");
    checkCuda(cudaDeviceSynchronize(), "wait candidate initialization");

    CandidateState* input = queueA;
    CandidateState* output = queueB;
    uint64_t active = count;
    uint32_t previousSampleTotal = 0;
    std::array<uint32_t, 3> countPoints{};
    const auto wallStart = std::chrono::steady_clock::now();
    double totalGpuMilliseconds = 0.0;
    for (size_t stageIndex = 0; stageIndex < stages.size(); ++stageIndex) {
        const Stage& stage = stages[stageIndex];
        checkCuda(cudaMemset(deviceCount, 0, sizeof(unsigned long long)),
                  "clear multistage count");
        cudaEvent_t started = nullptr;
        cudaEvent_t stopped = nullptr;
        checkCuda(cudaEventCreate(&started), "create multistage start event");
        checkCuda(cudaEventCreate(&stopped), "create multistage stop event");
        checkCuda(cudaEventRecord(started), "record multistage start");
        if (stage.kind == StageKind::Phase) {
            std::array<float, MAX_PHASE_FEATURES * 32> padded{};
            std::copy(stage.phase.weights.begin(), stage.phase.weights.end(),
                      padded.begin());
            checkCuda(cudaMemcpyToSymbol(
                    DEVICE_GENERIC_PHASE_WEIGHTS, padded.data(),
                    padded.size() * sizeof(float)),
                    "copy generic phase weights");
            const auto jumps = makePairMasks(stage.octave);
            cudaDeviceProp properties{};
            checkCuda(cudaGetDeviceProperties(&properties, 0),
                      "get multistage device properties");
            const uint64_t ordinaryBlocks =
                    (active + PHASE_THREADS - 1) / PHASE_THREADS;
            const uint32_t blocks = uint32_t(std::min<uint64_t>(
                    ordinaryBlocks,
                    uint64_t(properties.multiProcessorCount) * 12));
            phaseStageKernel<<<blocks, PHASE_THREADS>>>(
                    input, active, jumps, stage.octave,
                    stage.phase.features, stage.phase.intercept,
                    stage.phase.threshold, output, deviceCount);
            checkCuda(cudaGetLastError(), "launch generic phase stage");
        } else {
            const uint32_t interval =
                    stage.totalPoints - previousSampleTotal;
            const uint64_t batch = std::max<uint64_t>(1,
                    std::min<uint64_t>(2048,
                            launchPointWork / interval));
            for (uint64_t offset = 0; offset < active; offset += batch) {
                const uint32_t current = uint32_t(std::min<uint64_t>(
                        batch, active - offset));
                launchSampleStage(
                        stage.liveCountMask, current,
                        input, offset, deviceX, deviceZ,
                        previousSampleTotal, stage.totalPoints,
                        stage.evaluationThreshold, stage.predicates,
                        output, deviceCount);
                checkCuda(cudaGetLastError(), "launch generic sample stage");
            }
            previousSampleTotal = stage.totalPoints;
            if ((stage.liveCountMask & METRIC_N08) != 0) {
                countPoints[0] = stage.totalPoints;
            }
            if ((stage.liveCountMask & METRIC_N09) != 0) {
                countPoints[1] = stage.totalPoints;
            }
            if ((stage.liveCountMask & METRIC_N10) != 0) {
                countPoints[2] = stage.totalPoints;
            }
        }
        checkCuda(cudaEventRecord(stopped), "record multistage stop");
        checkCuda(cudaEventSynchronize(stopped), "wait multistage stage");
        float milliseconds = 0.0F;
        checkCuda(cudaEventElapsedTime(&milliseconds, started, stopped),
                  "measure multistage stage");
        cudaEventDestroy(stopped);
        cudaEventDestroy(started);
        unsigned long long next = 0;
        checkCuda(cudaMemcpy(&next, deviceCount, sizeof(next),
                             cudaMemcpyDeviceToHost),
                  "copy multistage survivor count");
        if (next > active) {
            throw std::runtime_error("multistage survivor count grew");
        }
        totalGpuMilliseconds += milliseconds;
        if (stage.kind == StageKind::Sample) {
            std::fprintf(stderr,
                    "multiStage stage=%llu kind=sample input=%llu "
                    "output=%llu gpu_ms=%.6f live_mask=%u eval=%.6f "
                    "spec=%s\n",
                    static_cast<unsigned long long>(stageIndex),
                    static_cast<unsigned long long>(active), next,
                    double(milliseconds), stage.liveCountMask,
                    stage.evaluationThreshold, stage.source.c_str());
        } else {
            std::fprintf(stderr,
                    "multiStage stage=%llu kind=phase input=%llu "
                    "output=%llu gpu_ms=%.6f spec=%s\n",
                    static_cast<unsigned long long>(stageIndex),
                    static_cast<unsigned long long>(active), next,
                    double(milliseconds), stage.source.c_str());
        }
        active = uint64_t(next);
        std::swap(input, output);
        if (active == 0) break;
    }

    std::vector<CandidateState> host(
            static_cast<size_t>(active), CandidateState{});
    if (active != 0) {
        checkCuda(cudaMemcpy(host.data(), input,
                             host.size() * sizeof(CandidateState),
                             cudaMemcpyDeviceToHost),
                  "copy multistage final records");
    }
    writeResults(outputPath, host, startSeed, count, direction, countPoints);

    cudaFree(deviceCount);
    cudaFree(queueB);
    cudaFree(queueA);
    cudaFree(deviceZ);
    cudaFree(deviceX);
    const double wallSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - wallStart).count();
    const int64_t endSeed = directedSeed(startSeed, count - 1, direction);
    std::fprintf(stderr,
            "multiStageComplete start=%lld end=%lld direction=%d raw=%llu "
            "stages=%llu survivors=%llu gpu_ms=%.6f wall_s=%.6f "
            "raw_per_s=%.3f candidates_per_s=%.3f noTopN=1 plan=%s "
            "launch_point_work=%llu output=%s\n",
            static_cast<long long>(startSeed),
            static_cast<long long>(endSeed), direction,
            static_cast<unsigned long long>(count),
            static_cast<unsigned long long>(stages.size()),
            static_cast<unsigned long long>(active), totalGpuMilliseconds,
            wallSeconds, double(count) / wallSeconds,
            double(active) / wallSeconds, planPath.string().c_str(),
            static_cast<unsigned long long>(launchPointWork),
            outputPath.c_str());
    return 0;
}

}  // namespace multistage_candidate

int main(int argc, char** argv) {
    if (argc != 8 || std::string(argv[1]) != "multistage") {
        std::fprintf(stderr,
                "usage: multistage <startSeed> <count> <direction=1|-1> "
                "<stage-plan.txt> <output.csv> "
                "<launchPointWork=0(default-50M)>\n");
        return 2;
    }
    try {
        return multistage_candidate::run(
                progressive_phase_stream::parseSigned(argv[2]),
                progressive_phase_stream::parseUnsigned(argv[3]),
                int(progressive_phase_stream::parseSigned(argv[4])),
                argv[5], argv[6],
                progressive_phase_stream::parseUnsigned(argv[7]));
    } catch (const std::exception& error) {
        std::fprintf(stderr, "multistage failed: %s\n", error.what());
        return 2;
    }
}

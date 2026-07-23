// Experimental, output-equivalent H52 batch accelerator.
//
// It keeps the reviewed implementation in this translation unit as the
// fallback/oracle, but changes the production attempt-1 batch path in three
// ways:
//   1. one 2-D CUDA launch covers every retained mother for a seed;
//   2. the GPU packs the already-computed feature X/Z offsets into RawHit's
//      internal attempt word, avoiding a second Xoroshiro replay on the CPU;
//   3. final de-duplication and output for seed N overlap the GPU scan for
//      seed N+1.
// The external H52CAND1 representation and candidate-selection semantics are
// unchanged.  This file is an offline candidate; the original source remains
// the rollback oracle.

#define main base3d_h52_expander_oracle_main
#include "base3d_tile_h52_expander.cu"
#undef main

#include <atomic>
#include <future>
#include <thread>

namespace {

struct PackedDeviceMother {
    uint32_t xOffset;
    uint32_t zOffset;
    uint32_t xCount;
    uint32_t zCount;
    uint64_t replicas;
};
static_assert(sizeof(PackedDeviceMother) == 24,
              "packed device-mother layout changed");

struct MegaDeviceSeed {
    uint64_t worldSeed;
    uint64_t xMultiplier;
    uint64_t zMultiplier;
};
static_assert(sizeof(MegaDeviceSeed) == 24,
              "mega device-seed layout changed");

struct MegaDeviceMother {
    uint32_t xOffset;
    uint32_t zOffset;
    uint32_t xCount;
    uint32_t zCount;
    uint64_t replicas;
    uint32_t seedIndex;
    uint32_t reserved;
};
static_assert(sizeof(MegaDeviceMother) == 32,
              "mega device-mother layout changed");

// The packed scan only needs the two placement draws when the much rarer H52
// shape gate succeeds.  Advancing the generator without forming its output
// avoids doing the rotate/add output transform for both placement draws on
// every source chunk.  A successful chunk replays those two draws below to
// recover the exact feature offsets; that replay is only about 1 in 28,800.
HD void advanceXoroshiroState(Xoroshiro128pp& random) {
    const uint64_t oldLo = random.lo;
    uint64_t oldHi = random.hi;
    oldHi ^= oldLo;
    random.lo = rotl64(oldLo, 49) ^ oldHi ^ (oldHi << 21);
    random.hi = rotl64(oldHi, 28);
}

HD bool firstAttemptH52FromDecorationSeed(uint64_t decorationSeed) {
    Xoroshiro128pp path(decorationSeed + FEATURE_SALT);
    advanceXoroshiroState(path); // placement X
    advanceXoroshiroState(path); // placement Z
    if ((path.nextRaw() >> 62) != 3) return false;
    if ((path.nextRaw() >> 62) != 3) return false;
    path.nextRaw(); // radius nextInt(2), both radius outcomes are eligible.
    if (nextIntBounded(path, 60) != 0) return false;
    return nextIntBounded(path, 30) == 29;
}

HD uint32_t firstAttemptPackedOffsets(uint64_t decorationSeed) {
    Xoroshiro128pp path(decorationSeed + FEATURE_SALT);
    const uint32_t offsetX = uint32_t(path.nextRaw() >> 60);
    const uint32_t offsetZ = uint32_t(path.nextRaw() >> 60);
    return offsetX | (offsetZ << 4);
}

__global__ void expandPackedMothersKernel(
        uint64_t worldSeed,
        uint64_t xMultiplier,
        uint64_t zMultiplier,
        const AxisCopy* xCopies,
        const AxisCopy* zCopies,
        const PackedDeviceMother* mothers,
        uint32_t motherCount,
        int32_t hotspotRadius,
        RawHit* output,
        uint64_t outputCapacity,
        unsigned long long* hitCount) {
    const uint32_t motherIndex = blockIdx.z;
    if (motherIndex >= motherCount) return;
    const PackedDeviceMother mother = mothers[motherIndex];
    const uint32_t xi = blockIdx.x * blockDim.x + threadIdx.x;
    const uint32_t zi = blockIdx.y * blockDim.y + threadIdx.y;
    if (xi >= mother.xCount || zi >= mother.zCount) return;
    const AxisCopy xc = xCopies[mother.xOffset + xi];
    const AxisCopy zc = zCopies[mother.zOffset + zi];
    const int32_t minChunkX = max(
            MIN_CHUNK, floorDiv16(xc.block - hotspotRadius));
    const int32_t maxChunkX = min(
            MAX_CHUNK, floorDiv16(xc.block + hotspotRadius));
    const int32_t minChunkZ = max(
            MIN_CHUNK, floorDiv16(zc.block - hotspotRadius));
    const int32_t maxChunkZ = min(
            MAX_CHUNK, floorDiv16(zc.block + hotspotRadius));

    // The decoration seed's pre-XOR affine term changes by a constant when
    // moving one chunk.  Carry it across the small R48 rectangle instead of
    // issuing two 64-bit multiplies for every source chunk.
    const uint64_t xStep = xMultiplier * UINT64_C(16);
    const uint64_t zStep = zMultiplier * UINT64_C(16);
    uint64_t rowBase =
            uint64_t(int64_t(minChunkX * 16)) * xMultiplier
            + uint64_t(int64_t(minChunkZ * 16)) * zMultiplier;

    for (int32_t chunkZ = minChunkZ; chunkZ <= maxChunkZ; ++chunkZ) {
        uint64_t affine = rowBase;
        for (int32_t chunkX = minChunkX; chunkX <= maxChunkX; ++chunkX) {
            const uint64_t decorationSeed = affine ^ worldSeed;
            affine += xStep;
            if (!firstAttemptH52FromDecorationSeed(decorationSeed)) {
                continue;
            }
            const int32_t blockX = chunkX * 16;
            const int32_t blockZ = chunkZ * 16;
            const uint32_t packedOffsets =
                    firstAttemptPackedOffsets(decorationSeed);
            const int32_t featureX =
                    blockX + int32_t(packedOffsets & UINT32_C(15));
            const int32_t featureZ =
                    blockZ + int32_t((packedOffsets >> 4) & UINT32_C(15));
            if (featureX < MIN_BLOCK || featureX > MAX_BLOCK
                    || featureZ < MIN_BLOCK || featureZ > MAX_BLOCK) {
                continue;
            }
            const uint64_t slot = atomicAdd(hitCount, 1ULL);
            if (slot < outputCapacity) {
                output[slot] = RawHit{
                        int32_t(motherIndex), chunkX, chunkZ,
                        xc.block, zc.block, xc.tile, zc.tile,
                        int32_t(packedOffsets)};
            }
        }
        rowBase += zStep;
    }
}

__global__ void expandMegaMothersKernel(
        const MegaDeviceSeed* seeds,
        const AxisCopy* xCopies,
        const AxisCopy* zCopies,
        const MegaDeviceMother* mothers,
        uint32_t motherBase,
        uint32_t motherCount,
        int32_t hotspotRadius,
        RawHit* output,
        uint64_t outputCapacity,
        unsigned long long* hitCount) {
    const uint32_t localMotherIndex = blockIdx.z;
    if (localMotherIndex >= motherCount) return;
    const uint32_t motherIndex = motherBase + localMotherIndex;
    const MegaDeviceMother mother = mothers[motherIndex];
    const MegaDeviceSeed seed = seeds[mother.seedIndex];
    const uint32_t xi = blockIdx.x * blockDim.x + threadIdx.x;
    const uint32_t zi = blockIdx.y * blockDim.y + threadIdx.y;
    if (xi >= mother.xCount || zi >= mother.zCount) return;
    const AxisCopy xc = xCopies[mother.xOffset + xi];
    const AxisCopy zc = zCopies[mother.zOffset + zi];
    const int32_t minChunkX = max(
            MIN_CHUNK, floorDiv16(xc.block - hotspotRadius));
    const int32_t maxChunkX = min(
            MAX_CHUNK, floorDiv16(xc.block + hotspotRadius));
    const int32_t minChunkZ = max(
            MIN_CHUNK, floorDiv16(zc.block - hotspotRadius));
    const int32_t maxChunkZ = min(
            MAX_CHUNK, floorDiv16(zc.block + hotspotRadius));
    const uint64_t xStep = seed.xMultiplier * UINT64_C(16);
    const uint64_t zStep = seed.zMultiplier * UINT64_C(16);
    uint64_t rowBase =
            uint64_t(int64_t(minChunkX * 16)) * seed.xMultiplier
            + uint64_t(int64_t(minChunkZ * 16)) * seed.zMultiplier;

    for (int32_t chunkZ = minChunkZ; chunkZ <= maxChunkZ; ++chunkZ) {
        uint64_t affine = rowBase;
        for (int32_t chunkX = minChunkX; chunkX <= maxChunkX; ++chunkX) {
            const uint64_t decorationSeed = affine ^ seed.worldSeed;
            affine += xStep;
            if (!firstAttemptH52FromDecorationSeed(decorationSeed)) continue;
            const uint32_t packedOffsets =
                    firstAttemptPackedOffsets(decorationSeed);
            const int32_t blockX = chunkX * 16;
            const int32_t blockZ = chunkZ * 16;
            const int32_t featureX =
                    blockX + int32_t(packedOffsets & UINT32_C(15));
            const int32_t featureZ =
                    blockZ + int32_t((packedOffsets >> 4) & UINT32_C(15));
            if (featureX < MIN_BLOCK || featureX > MAX_BLOCK
                    || featureZ < MIN_BLOCK || featureZ > MAX_BLOCK) {
                continue;
            }
            const uint64_t slot = atomicAdd(hitCount, 1ULL);
            if (slot < outputCapacity) {
                output[slot] = RawHit{
                        int32_t(motherIndex), chunkX, chunkZ,
                        xc.block, zc.block, xc.tile, zc.tile,
                        int32_t(packedOffsets)};
            }
        }
        rowBase += zStep;
    }
}

struct PackedWorkspace {
    H52Workspace base;
    PackedDeviceMother* deviceMothers = nullptr;
    uint64_t motherCapacity = 0;

    ~PackedWorkspace() {
        if (deviceMothers) cudaFree(deviceMothers);
    }

    void ensureMothers(uint64_t required) {
        if (required <= motherCapacity) return;
        if (deviceMothers) {
            checkCuda(cudaFree(deviceMothers), "free old packed mothers");
            deviceMothers = nullptr;
        }
        checkCuda(cudaMalloc(
                          &deviceMothers,
                          size_t(required) * sizeof(PackedDeviceMother)),
                  "allocate packed mothers");
        motherCapacity = required;
    }
};

struct MegaWorkspace {
    H52Workspace base;
    MegaDeviceSeed* deviceSeeds = nullptr;
    MegaDeviceMother* deviceMothers = nullptr;
    uint64_t seedCapacity = 0;
    uint64_t motherCapacity = 0;

    ~MegaWorkspace() {
        if (deviceMothers) cudaFree(deviceMothers);
        if (deviceSeeds) cudaFree(deviceSeeds);
    }

    void ensureSeeds(uint64_t required) {
        if (required <= seedCapacity) return;
        if (deviceSeeds) checkCuda(cudaFree(deviceSeeds),
                                   "free old mega seeds");
        checkCuda(cudaMalloc(&deviceSeeds,
                             size_t(required) * sizeof(MegaDeviceSeed)),
                  "allocate mega seeds");
        seedCapacity = required;
    }

    void ensureMothers(uint64_t required) {
        if (required <= motherCapacity) return;
        if (deviceMothers) checkCuda(cudaFree(deviceMothers),
                                     "free old mega mothers");
        checkCuda(cudaMalloc(&deviceMothers,
                             size_t(required) * sizeof(MegaDeviceMother)),
                  "allocate mega mothers");
        motherCapacity = required;
    }
};

struct PackedRawResult {
    int64_t signedSeed = 0;
    std::string inputPath;
    std::string outputPath;
    std::string gpuName;
    std::vector<PreparedMother> mothers;
    std::vector<RawHit> raw;
    uint64_t inputRecords = 0;
    uint64_t retainedMothers = 0;
    uint64_t totalReplicas = 0;
    uint64_t totalChunks = 0;
    double prepareSeconds = 0;
    double scanWallSeconds = 0;
    float gpuMilliseconds = 0;
};

struct PackedFinalResult {
    PackedRawResult rawResult;
    uint64_t survivorCount = 0;
    double finalizeSeconds = 0;
};

struct MegaPreparedJob {
    PackedRawResult result;
    std::vector<AxisCopy> xCopies;
    std::vector<AxisCopy> zCopies;
};

uint32_t hostWorkerCount(size_t jobs) {
    if (jobs == 0) return 0;
    uint32_t requested = 0;
    if (const char* text = std::getenv("H52_HOST_THREADS")) {
        const uint64_t parsed = parseU64(text, "H52_HOST_THREADS");
        if (parsed > 256) {
            std::fprintf(stderr, "H52_HOST_THREADS is unreasonably large\n");
            std::exit(2);
        }
        requested = uint32_t(parsed);
    }
    if (requested == 0) {
        requested = std::thread::hardware_concurrency();
        if (requested == 0) requested = 1;
        requested = std::min<uint32_t>(requested, 32);
    }
    return uint32_t(std::min<size_t>(requested, jobs));
}

template <typename Function>
void parallelJobs(size_t jobs, Function function) {
    const uint32_t workers = hostWorkerCount(jobs);
    std::atomic<size_t> next{0};
    std::vector<std::thread> threads;
    threads.reserve(workers);
    for (uint32_t worker = 0; worker < workers; ++worker) {
        threads.emplace_back([&]() {
            while (true) {
                const size_t index = next.fetch_add(1);
                if (index >= jobs) return;
                function(index);
            }
        });
    }
    for (std::thread& thread : threads) thread.join();
}

MegaPreparedJob prepareMegaJob(
        const H52BatchJob& job,
        int32_t clusterRadius,
        int32_t hotspotRadius,
        uint64_t maximumMothers) {
    const auto started = std::chrono::steady_clock::now();
    std::vector<Candidate> input = readCandidates(job.inputPath);
    const uint64_t inputRecords = input.size();
    const std::vector<Candidate> retained = localMaxima(
            std::move(input), clusterRadius, maximumMothers);
    MegaPreparedJob prepared;
    uint64_t totalReplicas = 0;
    uint64_t totalChunks = 0;
    prepared.result.mothers = prepare(
            retained, hotspotRadius, prepared.xCopies, prepared.zCopies,
            totalReplicas, totalChunks);
    prepared.result.signedSeed = job.seed;
    prepared.result.inputPath = job.inputPath;
    prepared.result.outputPath = job.outputPath;
    prepared.result.inputRecords = inputRecords;
    prepared.result.retainedMothers = retained.size();
    prepared.result.totalReplicas = totalReplicas;
    prepared.result.totalChunks = totalChunks;
    prepared.result.prepareSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started).count();
    return prepared;
}

std::vector<Survivor> deduplicatePacked(
        const std::vector<PreparedMother>& mothers,
        std::vector<RawHit>& raw) {
    // Output is required in (chunk Z, chunk X) order.  Sorting the raw hits
    // once and resolving equal-coordinate runs avoids building an unordered
    // map only to sort all of its values immediately afterwards.  It is also
    // deterministic despite the GPU's nondeterministic atomic append order.
    std::sort(raw.begin(), raw.end(), [](const RawHit& a, const RawHit& b) {
        if (a.chunkZ != b.chunkZ) return a.chunkZ < b.chunkZ;
        return a.chunkX < b.chunkX;
    });
    std::vector<Survivor> result;
    result.reserve(raw.size());
    for (const RawHit& hit : raw) {
        if (hit.mother < 0 || size_t(hit.mother) >= mothers.size()) {
            std::fprintf(stderr, "packed GPU returned invalid mother index\n");
            std::exit(1);
        }
        const uint32_t packed = uint32_t(hit.attempt);
        if ((packed & ~UINT32_C(0xff)) != 0) {
            std::fprintf(stderr, "packed GPU returned invalid X/Z offsets\n");
            std::exit(1);
        }
        const int32_t featureX = hit.chunkX * 16 + int32_t(packed & 15);
        const int32_t featureZ = hit.chunkZ * 16
                + int32_t((packed >> 4) & 15);
        Survivor candidate{
                hit, mothers[size_t(hit.mother)].candidate,
                featureX, featureZ};
        if (result.empty()
                || result.back().raw.chunkZ != hit.chunkZ
                || result.back().raw.chunkX != hit.chunkX) {
            result.push_back(candidate);
        } else if (better(candidate, result.back())) {
            result.back() = candidate;
        }
    }
    return result;
}

PackedRawResult scanPackedJob(
        PackedWorkspace& workspace,
        const H52BatchJob& job,
        int32_t clusterRadius,
        int32_t hotspotRadius,
        uint64_t maximumMothers,
        uint64_t requestedCapacity) {
    const auto wallStart = std::chrono::steady_clock::now();
    std::vector<Candidate> input = readCandidates(job.inputPath);
    const uint64_t inputRecords = input.size();
    const std::vector<Candidate> retained = localMaxima(
            std::move(input), clusterRadius, maximumMothers);
    std::vector<AxisCopy> xCopies;
    std::vector<AxisCopy> zCopies;
    xCopies.reserve(retained.size() * 245);
    zCopies.reserve(retained.size() * 245);
    uint64_t totalReplicas = 0;
    uint64_t totalChunks = 0;
    std::vector<PreparedMother> mothers = prepare(
            retained, hotspotRadius, xCopies, zCopies,
            totalReplicas, totalChunks);
    const auto preparedAt = std::chrono::steady_clock::now();

    PackedRawResult result;
    result.signedSeed = job.seed;
    result.inputPath = job.inputPath;
    result.outputPath = job.outputPath;
    result.inputRecords = inputRecords;
    result.retainedMothers = retained.size();
    result.totalReplicas = totalReplicas;
    result.totalChunks = totalChunks;
    result.prepareSeconds = std::chrono::duration<double>(
            preparedAt - wallStart).count();
    result.mothers = std::move(mothers);
    if (result.mothers.empty()) {
        result.scanWallSeconds = result.prepareSeconds;
        return result;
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
                    / sizeof(AxisCopy)
            || result.mothers.size() > 65'535) {
        std::fprintf(stderr, "invalid packed device buffer/grid size\n");
        std::exit(2);
    }

    std::vector<PackedDeviceMother> packedMothers;
    packedMothers.reserve(result.mothers.size());
    uint32_t maximumXCount = 0;
    uint32_t maximumZCount = 0;
    for (const PreparedMother& mother : result.mothers) {
        packedMothers.push_back(PackedDeviceMother{
                mother.xOffset, mother.zOffset,
                mother.xCount, mother.zCount, mother.replicas});
        maximumXCount = std::max(maximumXCount, mother.xCount);
        maximumZCount = std::max(maximumZCount, mother.zCount);
    }

    workspace.base.initialize();
    workspace.base.ensureX(uint64_t(xCopies.size()));
    workspace.base.ensureZ(uint64_t(zCopies.size()));
    workspace.base.ensureOutput(outputCapacity);
    workspace.ensureMothers(packedMothers.size());
    result.gpuName = workspace.base.properties.name;
    checkCuda(cudaMemcpy(
                      workspace.base.deviceX, xCopies.data(),
                      xCopies.size() * sizeof(AxisCopy),
                      cudaMemcpyHostToDevice),
              "copy packed X copies");
    checkCuda(cudaMemcpy(
                      workspace.base.deviceZ, zCopies.data(),
                      zCopies.size() * sizeof(AxisCopy),
                      cudaMemcpyHostToDevice),
              "copy packed Z copies");
    checkCuda(cudaMemcpy(
                      workspace.deviceMothers, packedMothers.data(),
                      packedMothers.size() * sizeof(PackedDeviceMother),
                      cudaMemcpyHostToDevice),
              "copy packed mother descriptors");
    checkCuda(cudaMemset(
                      workspace.base.deviceHits, 0,
                      sizeof(*workspace.base.deviceHits)),
              "reset packed hit counter");

    const uint64_t seed = uint64_t(job.seed);
    const auto constants = decorationConstants(seed);
    checkCuda(cudaEventRecord(workspace.base.gpuStart),
              "record packed GPU start");
    constexpr uint32_t AXIS_THREADS = 16;
    const dim3 block(AXIS_THREADS, AXIS_THREADS, 1);
    const dim3 grid(
            (maximumXCount + AXIS_THREADS - 1) / AXIS_THREADS,
            (maximumZCount + AXIS_THREADS - 1) / AXIS_THREADS,
            uint32_t(result.mothers.size()));
    expandPackedMothersKernel<<<grid, block>>>(
            seed, constants.first, constants.second,
            workspace.base.deviceX, workspace.base.deviceZ,
            workspace.deviceMothers, uint32_t(result.mothers.size()),
            hotspotRadius, workspace.base.deviceOutput, outputCapacity,
            workspace.base.deviceHits);
    checkCuda(cudaGetLastError(), "launch packed H52 mothers");
    checkCuda(cudaEventRecord(workspace.base.gpuStop),
              "record packed GPU stop");
    checkCuda(cudaEventSynchronize(workspace.base.gpuStop),
              "wait for packed GPU");
    checkCuda(cudaEventElapsedTime(
                      &result.gpuMilliseconds,
                      workspace.base.gpuStart, workspace.base.gpuStop),
              "measure packed GPU time");

    unsigned long long rawCount = 0;
    checkCuda(cudaMemcpy(
                      &rawCount, workspace.base.deviceHits,
                      sizeof(rawCount), cudaMemcpyDeviceToHost),
              "copy packed hit count");
    if (rawCount > outputCapacity) {
        std::fprintf(stderr,
                "packed output overflow: raw=%llu capacity=%llu\n",
                rawCount,
                static_cast<unsigned long long>(outputCapacity));
        std::exit(1);
    }
    result.raw.resize(size_t(rawCount));
    if (!result.raw.empty()) {
        checkCuda(cudaMemcpy(
                          result.raw.data(), workspace.base.deviceOutput,
                          result.raw.size() * sizeof(RawHit),
                          cudaMemcpyDeviceToHost),
                  "copy packed raw hits");
    }
    result.scanWallSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - wallStart).count();
    return result;
}

PackedFinalResult finalizePackedJob(PackedRawResult result) {
    const auto started = std::chrono::steady_clock::now();
    const std::vector<Survivor> survivors = deduplicatePacked(
            result.mothers, result.raw);
    writeSurvivors(result.outputPath, result.signedSeed, survivors);
    PackedFinalResult final;
    final.survivorCount = survivors.size();
    final.finalizeSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started).count();
    final.rawResult = std::move(result);
    return final;
}

void printPackedResult(const PackedFinalResult& result) {
    const PackedRawResult& raw = result.rawResult;
    const double gpuSeconds = raw.gpuMilliseconds / 1000.0;
    std::fprintf(stderr,
            "packedPipeline=1 gpu=%s input=%s records=%llu "
            "retainedLocalMaxima=%llu replicaHotspots=%llu "
            "sourceChunksTested=%llu rawH52=%llu uniqueH52=%llu "
            "prepare_s=%.6f gpu_ms=%.3f gpuRate=%.3f_Gchunk/s "
            "scan_wall_s=%.6f finalize_s=%.6f output=%s\n",
            raw.gpuName.empty() ? "none" : raw.gpuName.c_str(),
            raw.inputPath.c_str(),
            static_cast<unsigned long long>(raw.inputRecords),
            static_cast<unsigned long long>(raw.retainedMothers),
            static_cast<unsigned long long>(raw.totalReplicas),
            static_cast<unsigned long long>(raw.totalChunks),
            static_cast<unsigned long long>(raw.raw.size()),
            static_cast<unsigned long long>(result.survivorCount),
            raw.prepareSeconds, raw.gpuMilliseconds,
            raw.totalChunks / std::max(gpuSeconds, 1.0e-12) / 1.0e9,
            raw.scanWallSeconds, result.finalizeSeconds,
            raw.outputPath.c_str());
}

void runPackedPipelineBatch(
        const std::string& manifestPath,
        int32_t clusterRadius,
        int32_t hotspotRadius,
        uint64_t maximumMothers,
        uint64_t requestedCapacity) {
    const std::vector<H52BatchJob> jobs = readBatchManifest(manifestPath);
    const auto batchStart = std::chrono::steady_clock::now();
    PackedWorkspace workspace;
    std::future<PackedFinalResult> pending;
    for (size_t index = 0; index < jobs.size(); ++index) {
        PackedRawResult scanned = scanPackedJob(
                workspace, jobs[index], clusterRadius, hotspotRadius,
                maximumMothers, requestedCapacity);
        if (pending.valid()) printPackedResult(pending.get());
        pending = std::async(
                std::launch::async, finalizePackedJob, std::move(scanned));
    }
    if (pending.valid()) printPackedResult(pending.get());
    checkCuda(cudaDeviceSynchronize(), "packed batch final synchronize");
    const double seconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - batchStart).count();
    std::fprintf(stderr,
            "batchComplete jobs=%llu seconds=%.6f rate=%.6f_seeds/s "
            "averageMs=%.3f packedPipeline=1 manifest=%s\n",
            static_cast<unsigned long long>(jobs.size()), seconds,
            double(jobs.size()) / seconds,
            1000.0 * seconds / double(jobs.size()), manifestPath.c_str());
}

void runMegaPipelineBatch(
        const std::string& manifestPath,
        int32_t clusterRadius,
        int32_t hotspotRadius,
        uint64_t maximumMothers,
        uint64_t requestedCapacity) {
    const std::vector<H52BatchJob> jobs = readBatchManifest(manifestPath);
    const auto batchStart = std::chrono::steady_clock::now();
    std::vector<MegaPreparedJob> prepared(jobs.size());
    parallelJobs(jobs.size(), [&](size_t index) {
        prepared[index] = prepareMegaJob(
                jobs[index], clusterRadius, hotspotRadius, maximumMothers);
    });
    const auto preparedAt = std::chrono::steady_clock::now();

    std::vector<PackedRawResult> results(jobs.size());
    std::vector<MegaDeviceSeed> hostSeeds;
    std::vector<MegaDeviceMother> hostMothers;
    std::vector<AxisCopy> allX;
    std::vector<AxisCopy> allZ;
    std::vector<uint32_t> ownerSeed;
    std::vector<uint32_t> ownerLocalMother;
    hostSeeds.reserve(jobs.size());
    uint64_t totalChunks = 0;
    uint64_t totalReplicas = 0;
    double summedPrepareSeconds = 0;
    uint32_t maximumXCount = 0;
    uint32_t maximumZCount = 0;
    for (size_t seedIndex = 0; seedIndex < prepared.size(); ++seedIndex) {
        MegaPreparedJob& job = prepared[seedIndex];
        if (allX.size() + job.xCopies.size()
                        > std::numeric_limits<uint32_t>::max()
                || allZ.size() + job.zCopies.size()
                        > std::numeric_limits<uint32_t>::max()
                || hostMothers.size() + job.result.mothers.size()
                        > size_t(std::numeric_limits<int32_t>::max())) {
            std::fprintf(stderr, "mega-batch descriptor range overflow\n");
            std::exit(2);
        }
        const uint32_t xBase = uint32_t(allX.size());
        const uint32_t zBase = uint32_t(allZ.size());
        allX.insert(allX.end(), job.xCopies.begin(), job.xCopies.end());
        allZ.insert(allZ.end(), job.zCopies.begin(), job.zCopies.end());
        const auto constants = decorationConstants(
                uint64_t(job.result.signedSeed));
        hostSeeds.push_back(MegaDeviceSeed{
                uint64_t(job.result.signedSeed),
                constants.first, constants.second});
        for (size_t localMother = 0;
                localMother < job.result.mothers.size(); ++localMother) {
            const PreparedMother& mother =
                    job.result.mothers[localMother];
            hostMothers.push_back(MegaDeviceMother{
                    xBase + mother.xOffset, zBase + mother.zOffset,
                    mother.xCount, mother.zCount, mother.replicas,
                    uint32_t(seedIndex), 0});
            ownerSeed.push_back(uint32_t(seedIndex));
            ownerLocalMother.push_back(uint32_t(localMother));
            maximumXCount = std::max(maximumXCount, mother.xCount);
            maximumZCount = std::max(maximumZCount, mother.zCount);
        }
        if (std::numeric_limits<uint64_t>::max() - totalChunks
                        < job.result.totalChunks
                || std::numeric_limits<uint64_t>::max() - totalReplicas
                        < job.result.totalReplicas) {
            std::fprintf(stderr, "mega-batch work counter overflow\n");
            std::exit(2);
        }
        totalChunks += job.result.totalChunks;
        totalReplicas += job.result.totalReplicas;
        summedPrepareSeconds += job.result.prepareSeconds;
        results[seedIndex] = std::move(job.result);
    }
    const auto flattenedAt = std::chrono::steady_clock::now();

    float gpuMilliseconds = 0;
    std::vector<RawHit> globalRaw;
    std::string gpuName = "none";
    if (!hostMothers.empty()) {
        const uint64_t automaticCapacity = std::min(
                totalChunks,
                std::max<uint64_t>(65'536,
                                   totalChunks / 3'600 + 65'536));
        const uint64_t outputCapacity = requestedCapacity == 0
                ? automaticCapacity : requestedCapacity;
        if (outputCapacity == 0
                || outputCapacity > std::numeric_limits<size_t>::max()
                        / sizeof(RawHit)
                || allX.size() > std::numeric_limits<size_t>::max()
                        / sizeof(AxisCopy)
                || allZ.size() > std::numeric_limits<size_t>::max()
                        / sizeof(AxisCopy)
                || hostMothers.size() > std::numeric_limits<size_t>::max()
                        / sizeof(MegaDeviceMother)
                || hostSeeds.size() > std::numeric_limits<size_t>::max()
                        / sizeof(MegaDeviceSeed)) {
            std::fprintf(stderr, "invalid mega-batch device buffer/grid\n");
            std::exit(2);
        }

        MegaWorkspace workspace;
        workspace.base.initialize();
        workspace.base.ensureX(uint64_t(allX.size()));
        workspace.base.ensureZ(uint64_t(allZ.size()));
        workspace.base.ensureOutput(outputCapacity);
        workspace.ensureSeeds(hostSeeds.size());
        workspace.ensureMothers(hostMothers.size());
        gpuName = workspace.base.properties.name;
        checkCuda(cudaMemcpy(
                          workspace.base.deviceX, allX.data(),
                          allX.size() * sizeof(AxisCopy),
                          cudaMemcpyHostToDevice),
                  "copy mega X copies");
        checkCuda(cudaMemcpy(
                          workspace.base.deviceZ, allZ.data(),
                          allZ.size() * sizeof(AxisCopy),
                          cudaMemcpyHostToDevice),
                  "copy mega Z copies");
        checkCuda(cudaMemcpy(
                          workspace.deviceSeeds, hostSeeds.data(),
                          hostSeeds.size() * sizeof(MegaDeviceSeed),
                          cudaMemcpyHostToDevice),
                  "copy mega seeds");
        checkCuda(cudaMemcpy(
                          workspace.deviceMothers, hostMothers.data(),
                          hostMothers.size() * sizeof(MegaDeviceMother),
                          cudaMemcpyHostToDevice),
                  "copy mega mothers");
        checkCuda(cudaMemset(
                          workspace.base.deviceHits, 0,
                          sizeof(*workspace.base.deviceHits)),
                  "reset mega hit counter");
        checkCuda(cudaEventRecord(workspace.base.gpuStart),
                  "record mega GPU start");
        constexpr uint32_t MOTHERS_PER_LAUNCH = 65'535;
        constexpr uint32_t AXIS_THREADS = 16;
        const dim3 block(AXIS_THREADS, AXIS_THREADS, 1);
        for (uint64_t motherBase = 0; motherBase < hostMothers.size();
                motherBase += MOTHERS_PER_LAUNCH) {
            const uint32_t count = uint32_t(std::min<uint64_t>(
                    MOTHERS_PER_LAUNCH, hostMothers.size() - motherBase));
            const dim3 grid(
                    (maximumXCount + AXIS_THREADS - 1) / AXIS_THREADS,
                    (maximumZCount + AXIS_THREADS - 1) / AXIS_THREADS,
                    count);
            expandMegaMothersKernel<<<grid, block>>>(
                    workspace.deviceSeeds,
                    workspace.base.deviceX, workspace.base.deviceZ,
                    workspace.deviceMothers, uint32_t(motherBase), count,
                    hotspotRadius, workspace.base.deviceOutput,
                    outputCapacity, workspace.base.deviceHits);
            checkCuda(cudaGetLastError(), "launch mega H52 mothers");
        }
        checkCuda(cudaEventRecord(workspace.base.gpuStop),
                  "record mega GPU stop");
        checkCuda(cudaEventSynchronize(workspace.base.gpuStop),
                  "wait for mega GPU");
        checkCuda(cudaEventElapsedTime(
                          &gpuMilliseconds,
                          workspace.base.gpuStart, workspace.base.gpuStop),
                  "measure mega GPU time");
        unsigned long long rawCount = 0;
        checkCuda(cudaMemcpy(
                          &rawCount, workspace.base.deviceHits,
                          sizeof(rawCount), cudaMemcpyDeviceToHost),
                  "copy mega hit count");
        if (rawCount > outputCapacity) {
            std::fprintf(stderr,
                    "mega output overflow: raw=%llu capacity=%llu\n",
                    rawCount,
                    static_cast<unsigned long long>(outputCapacity));
            std::exit(1);
        }
        globalRaw.resize(size_t(rawCount));
        if (!globalRaw.empty()) {
            checkCuda(cudaMemcpy(
                              globalRaw.data(), workspace.base.deviceOutput,
                              globalRaw.size() * sizeof(RawHit),
                              cudaMemcpyDeviceToHost),
                      "copy mega raw hits");
        }
    }
    const auto scannedAt = std::chrono::steady_clock::now();

    std::vector<size_t> rawPerSeed(results.size(), 0);
    for (const RawHit& hit : globalRaw) {
        if (hit.mother < 0 || size_t(hit.mother) >= ownerSeed.size()) {
            std::fprintf(stderr, "mega GPU returned invalid mother index\n");
            std::exit(1);
        }
        rawPerSeed[ownerSeed[size_t(hit.mother)]]++;
    }
    for (size_t index = 0; index < results.size(); ++index) {
        results[index].raw.reserve(rawPerSeed[index]);
        results[index].gpuName = gpuName;
        results[index].gpuMilliseconds = totalChunks == 0 ? 0.0f
                : float(double(gpuMilliseconds)
                        * double(results[index].totalChunks)
                        / double(totalChunks));
    }
    for (RawHit hit : globalRaw) {
        const size_t globalMother = size_t(hit.mother);
        const uint32_t seedIndex = ownerSeed[globalMother];
        hit.mother = int32_t(ownerLocalMother[globalMother]);
        results[seedIndex].raw.push_back(hit);
    }
    const auto partitionedAt = std::chrono::steady_clock::now();

    std::vector<PackedFinalResult> finalResults(results.size());
    parallelJobs(results.size(), [&](size_t index) {
        finalResults[index] = finalizePackedJob(std::move(results[index]));
    });
    uint64_t totalUnique = 0;
    for (const PackedFinalResult& result : finalResults) {
        totalUnique += result.survivorCount;
    }
    checkCuda(cudaDeviceSynchronize(), "mega batch final synchronize");
    const auto finishedAt = std::chrono::steady_clock::now();
    const double seconds = std::chrono::duration<double>(
            finishedAt - batchStart).count();
    const double prepareWall = std::chrono::duration<double>(
            preparedAt - batchStart).count();
    const double flattenWall = std::chrono::duration<double>(
            flattenedAt - preparedAt).count();
    const double scanWall = std::chrono::duration<double>(
            scannedAt - flattenedAt).count();
    const double partitionWall = std::chrono::duration<double>(
            partitionedAt - scannedAt).count();
    const double finalizeWall = std::chrono::duration<double>(
            finishedAt - partitionedAt).count();
    std::fprintf(stderr,
            "megaBatch gpu=%s jobs=%llu hostWorkers=%u mothers=%llu "
            "replicas=%llu sourceChunksTested=%llu rawH52=%llu "
            "uniqueH52=%llu summedPrepare_s=%.6f prepareWall_s=%.6f "
            "flattenWall_s=%.6f gpu_ms=%.3f scanWall_s=%.6f "
            "partitionWall_s=%.6f finalizeWall_s=%.6f\n",
            gpuName.c_str(),
            static_cast<unsigned long long>(jobs.size()),
            hostWorkerCount(jobs.size()),
            static_cast<unsigned long long>(hostMothers.size()),
            static_cast<unsigned long long>(totalReplicas),
            static_cast<unsigned long long>(totalChunks),
            static_cast<unsigned long long>(globalRaw.size()),
            static_cast<unsigned long long>(totalUnique),
            summedPrepareSeconds, prepareWall, flattenWall,
            gpuMilliseconds, scanWall, partitionWall, finalizeWall);
    std::fprintf(stderr,
            "batchComplete jobs=%llu seconds=%.6f rate=%.6f_seeds/s "
            "averageMs=%.3f packedPipeline=1 megaPipeline=1 manifest=%s\n",
            static_cast<unsigned long long>(jobs.size()), seconds,
            jobs.empty() ? 0.0 : double(jobs.size()) / seconds,
            jobs.empty() ? 0.0 : 1000.0 * seconds / double(jobs.size()),
            manifestPath.c_str());
}

}  // namespace

int main(int argc, char** argv) {
    if (argc >= 2
            && (std::strcmp(argv[1], "batch") == 0
                || std::strcmp(argv[1], "batch-packed") == 0
                || std::strcmp(argv[1], "batch-mega") == 0)) {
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
            std::fprintf(stderr, "radius is unreasonably large\n");
            return 2;
        }
        selftest(false);
        if (std::strcmp(argv[1], "batch-mega") == 0) {
            runMegaPipelineBatch(
                    manifestPath, clusterRadius, hotspotRadius,
                    maximumMothers, requestedCapacity);
        } else {
            runPackedPipelineBatch(
                    manifestPath, clusterRadius, hotspotRadius,
                    maximumMothers, requestedCapacity);
        }
        return 0;
    }
    return base3d_h52_expander_oracle_main(argc, argv);
}

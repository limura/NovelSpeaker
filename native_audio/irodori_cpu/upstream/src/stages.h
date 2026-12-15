#pragma once

#include <chrono>
#include <cstdint>

namespace irodori {

/**
 * A request's stages, whose time and multiply-adds bench/ divides by the host's peak. The multiply-adds are those of
 * the matrix products and the attention's two products; the element-wise work (norms, activations, softmax, snake) is
 * not counted.
 */
enum class Stage { Text, Duration, Prepare, Sampling, Codec, None };
constexpr int kStages = 5;
constexpr const char * kStageNames[kStages] = {"text", "duration", "prepare", "sampling", "codec"};

struct StageCounts {
    double seconds[kStages] = {};
    double macs[kStages] = {};
};

void count_macs(double macs);

/** Counts the time and multiply-adds of `stage` into `counts` while it lives; stages do not nest. */
class StageScope {
public:
    StageScope(StageCounts & counts, Stage stage);
    ~StageScope();
    StageScope(const StageScope &) = delete;
    StageScope & operator=(const StageScope &) = delete;

private:
    StageCounts & counts_;
    Stage stage_;
    std::chrono::steady_clock::time_point start_;
};

}  // namespace irodori

#include "stages.h"

namespace irodori {

namespace {

// The kernels count from the thread that calls them, before they spread over the threads.
StageCounts * g_counts = nullptr;
Stage g_stage = Stage::None;

}  // namespace

void count_macs(double macs) {
    if (g_counts && g_stage != Stage::None) g_counts->macs[(int) g_stage] += macs;
}

StageScope::StageScope(StageCounts & counts, Stage stage) : counts_(counts), stage_(stage), start_(std::chrono::steady_clock::now()) {
    g_counts = &counts;
    g_stage = stage;
}

StageScope::~StageScope() {
    counts_.seconds[(int) stage_] += std::chrono::duration<double>(std::chrono::steady_clock::now() - start_).count();
    g_counts = nullptr;
    g_stage = Stage::None;
}

}  // namespace irodori

#include "Bridge.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>

static void require(bool condition, const char *operation) {
    if (!condition) { std::fprintf(stderr, "FAIL: %s\n", operation); std::exit(1); }
}
int main(int argc, char **argv) {
    require(argc == 4, "supply MF Q8_0, a verified test .voice.gguf, and its SHA-256");
    NSIrodoriCPUEngine *missing = nullptr;
    const char *diagnostic = nullptr;
    require(nsirodori_cpu_open_with_diagnostic("/nonexistent-irodori-smoke.gguf", &missing, &diagnostic)
            == NSIrodoriCPUFailed && !missing && diagnostic && std::strcmp(diagnostic, "file_open") == 0,
            "missing model is classified without a path");
    NSIrodoriCPUEngine *handle = nullptr;
    require(nsirodori_cpu_open(argv[1], &handle) == NSIrodoriCPUOK && handle, "open");
    std::unique_ptr<NSIrodoriCPUEngine, decltype(&nsirodori_cpu_close)> engine(handle, nsirodori_cpu_close);
    auto prepare = [&](NSIrodoriCPUCheckpoint callback, const char *voice, const char *voice_hash) {
        NSIrodoriCPUPlan *p = nullptr;
        int frames = 0;
        auto status = nsirodori_cpu_prepare(engine.get(), voice, voice_hash, "おはようございます。", nullptr, 1, 4,
                                          callback, nullptr, &p, &frames);
        if (callback) require(status == NSIrodoriCPUCancelled && !p && frames == 0, "cancelled prepare");
        else require(status == NSIrodoriCPUOK && p && frames > 0, "prepare and predict frames");
        return std::unique_ptr<NSIrodoriCPUPlan, decltype(&nsirodori_cpu_discard)>(p, nsirodori_cpu_discard);
    };
    auto alwaysCancel = [](void *) -> int { return 1; };
    (void)prepare(alwaysCancel, argv[2], nullptr);
    auto cancelled = prepare(nullptr, argv[2], nullptr);
    float *samples = nullptr;
    size_t count = 0;
    int checkpoints = 0;
    auto cancelAfterWorkStarts = [](void *context) -> int { return ++*static_cast<int *>(context) >= 3; };
    require(nsirodori_cpu_render(engine.get(), cancelled.get(), cancelAfterWorkStarts, &checkpoints, &samples, &count)
            == NSIrodoriCPUCancelled && !samples && count == 0 && checkpoints == 3, "cancelled render");
    require(nsirodori_cpu_render(engine.get(), cancelled.get(), nullptr, nullptr, &samples, &count)
            == NSIrodoriCPUInvalidInput, "cannot render a consumed plan");
    auto render = [&](size_t &n, const char *voice, const char *voice_hash) {
        auto plan = prepare(nullptr, voice, voice_hash);
        float *p = nullptr;
        require(nsirodori_cpu_render(engine.get(), plan.get(), nullptr, nullptr, &p, &n) == NSIrodoriCPUOK
                && p && n > 0, "render");
        return std::unique_ptr<float, decltype(&nsirodori_cpu_free_pcm)>(p, nsirodori_cpu_free_pcm);
    };
    size_t n1 = 0, n2 = 0, n3 = 0;
    auto a = render(n1, argv[2], nullptr), b = render(n2, argv[2], argv[3]);
    auto c = render(n3, "/nonexistent-cached-test.voice.gguf", argv[3]);
    require(n1 == n2 && n1 == n3 && !std::memcmp(a.get(), b.get(), n1 * sizeof(float)) &&
            !std::memcmp(a.get(), c.get(), n1 * sizeof(float)), "uncached and reused voice have identical PCM");
    NSIrodoriCPUPlan *miss = nullptr;
    int missedFrames = 0;
    const char *otherHash = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    require(nsirodori_cpu_prepare(engine.get(), "/nonexistent-cached-test.voice.gguf", otherHash,
                                  "おはようございます。", nullptr, 1, 4, nullptr, nullptr, &miss, &missedFrames)
            != NSIrodoriCPUOK && !miss && missedFrames == 0, "unrelated hash must miss");
    bool audible = false;
    for (size_t i = 0; i < n1; ++i) {
        require(std::isfinite(a.get()[i]), "finite PCM");
        audible |= std::abs(a.get()[i]) > 1e-4f;
    }
    require(audible, "non-silent PCM");
    std::printf("PASS: prepare, in-flight cancellation, retry, voice cache isolation and identical non-silent PCM: %zu samples\n", n1);
}

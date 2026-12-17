#include "Bridge.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <vector>

static void require(bool passed, const char *phase) {
    if (!passed) { std::fprintf(stderr, "FAIL: %s\n", phase); std::exit(1); }
}
static void writeWave(const char *path, const std::vector<float> &pcm) {
    std::ofstream output(path, std::ios::binary);
    auto put = [&](auto x) { output.write(reinterpret_cast<const char *>(&x), sizeof x); };
    const uint32_t n = static_cast<uint32_t>(pcm.size() * sizeof(int16_t));
    output.write("RIFF", 4); put(uint32_t(36 + n)); output.write("WAVEfmt ", 8);
    put(uint32_t(16)); put(uint16_t(1)); put(uint16_t(1)); put(uint32_t(48000));
    put(uint32_t(96000)); put(uint16_t(2)); put(uint16_t(16)); output.write("data", 4); put(n);
    for (float v : pcm) put(static_cast<int16_t>(std::clamp(v, -1.f, 1.f) * 32767));
    require(bool(output), "write generated WAV");
}
static std::vector<float> render(NSIrodoriCPUEngine *engine, NSIrodoriCPUPlan *plan) {
    std::unique_ptr<NSIrodoriCPUPlan, decltype(&nsirodori_cpu_discard)> owned(plan, nsirodori_cpu_discard);
    float *pcm = nullptr;
    size_t count = 0;
    require(nsirodori_cpu_render(engine, plan, nullptr, nullptr, &pcm, &count) == NSIrodoriCPUOK && pcm && count > 0, "render");
    std::unique_ptr<float, decltype(&nsirodori_cpu_free_pcm)> buffer(pcm, nsirodori_cpu_free_pcm);
    require(std::any_of(pcm, pcm + count, [](float x) { return std::fabs(x) > 0.0001f; }), "audible PCM");
    return {pcm, pcm + count};
}
int main(int argc, char **argv) {
    require(argc == 5, "supply verified Q4_K, verified MF Q8_0, and scratch WAV and voice paths");
    NSIrodoriCPUEngine *q4 = nullptr;
    require(nsirodori_cpu_open(argv[1], &q4) == NSIrodoriCPUOK && q4, "open Q4_K");
    auto caption = [&](const char *description) {
        NSIrodoriCPUPlan *p = nullptr;
        require(nsirodori_cpu_prepare_caption(q4, description, "今朝はよく晴れています。", 42, 8,
                                               nullptr, nullptr, &p) == NSIrodoriCPUOK && p, "description condition");
        return render(q4, p);
    };
    auto a = caption("落ち着いた低めの男性の声。");
    auto b = caption("明るく高めの女性の声。");
    require(a != b, "caption changes the output with a fixed seed");
    nsirodori_cpu_close(q4);
    writeWave(argv[3], a);
    require(nsirodori_cpu_make_voice(argv[2], argv[3], argv[4], nullptr, nullptr) == NSIrodoriCPUOK, "encode WAV using only MF codec");
    NSIrodoriCPUEngine *mf = nullptr;
    require(nsirodori_cpu_open(argv[2], &mf) == NSIrodoriCPUOK && mf, "open MF");
    NSIrodoriCPUPlan *p = nullptr; int frames = 0;
    require(nsirodori_cpu_prepare_caption(mf, "声の説明", "今朝はよく晴れています。", 42, 8,
            nullptr, nullptr, &p) == NSIrodoriCPUUnsupported && p == nullptr, "MF rejects caption");
    require(nsirodori_cpu_prepare(mf, argv[4], nullptr, "新しく作った声の確認です。", nullptr, 42, 4,
            nullptr, nullptr, &p, &frames) == NSIrodoriCPUOK && p && frames == 0, "MF loads generated voice");
    auto audition = render(mf, p);
    nsirodori_cpu_close(mf);
    std::printf("PASS: Q4_K caption PCM %zu / %zu samples; MF voice-file audition %zu samples\n", a.size(), b.size(), audition.size());
}
